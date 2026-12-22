package claims

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// Step 3: claims on the server (§5.3, §5.4, §9). Every time in a query is
// the injected clock, passed as a parameter.

// The numbers of §9.1 this file enforces.
const (
	startsPerDay      = 3  // L1
	startsPerDayNew   = 1  // L1, under 7 days old
	openPerAccount    = 5  // L2
	openPerAccountNew = 1  // L2
	heldPerAccount    = 20 // L3
	heldOnServer      = 20000
	lookCooldown      = 30 * time.Second // L7
	looksPerClaim     = 30               // L8, a day
	looksPerHost      = 20               // L9, an hour
	retriesPerDay     = 4                // L17
	hostsPerRun       = 120              // L18
	checksAtOnce      = 16
	expireBatches     = 4
	runFor            = 20 * time.Second
	leaseFor          = 2 * time.Minute
	heldChecksPerDay  = 250000 // L19
	otherChecksPerDay = 100000
	ownerPushEvery    = time.Hour            // L20
	logLife           = 400 * 24 * time.Hour // L21
	neverHeldLife     = 30 * 24 * time.Hour  // L22
	heldLife          = 400 * 24 * time.Hour
	batch             = 500
	newAccountAge     = 7 * 24 * time.Hour
	listEndedFor      = 30 * 24 * time.Hour
	modesPerDay       = 6      // L24
	chanPush          = "push" // the devices layer's push channel (hub.go)
)

var (
	errBadHost       = httpx.E(http.StatusBadRequest, "bad_host", "not a Site Comments host key")
	errNotClaimable  = httpx.E(http.StatusForbidden, "not_claimable", "this site can't be claimed")
	errAccountBanned = httpx.E(http.StatusForbidden, "account_banned", "account_banned")
)

// limited is 429 rate_limited with the limit that was hit (§5.3).
func limited(limit string, retryAfter int) *httpx.Error {
	e := httpx.RateLimited(retryAfter)
	e.Details = map[string]any{"limit": limit}
	return e
}

// Checker is what the service asks; *Checker in production, a fake in
// tests.
type Lookuper interface {
	Check(ctx context.Context, host string) Lookup
}

// Service is site claims.
type Service struct {
	Pool    *pgxpool.Pool
	Clock   clock.Clock
	Log     *slog.Logger
	Auth    *auth.Service
	Checker Lookuper
	// ValidKey is Site Comments' host-key test (comments.ValidKey).
	ValidKey func(string) bool
	// NewValue makes a record value (NewValue); tests may fix it.
	NewValue func() string
	// Jitter returns a duration in [0, n); tests fix it.
	Jitter func(time.Duration) time.Duration
}

func (s *Service) now() time.Time { return s.Clock.Now() }

// row is a claim as stored.
type row struct {
	Claim
	Host     string
	Problem  string
	LookedAt time.Time
	EndedAt  time.Time
	// Mode is what the holder set for the thread: "", ModeSlow or ModeOff.
	Mode string
}

const rowSelect = `SELECT id, host, account_id, record_value, state, end_reason, problem, created_at, expires_at,
	active_at, confirmed_until, effects_until, replace_after, looked_at, ended_at, owner_mode FROM site_claims `

func scanRow(r pgx.Row) (*row, error) {
	var c row
	var account *ids.ID
	var value, reason, problem, mode *string
	var expires, activeAt, conf, eff, repl, looked, ended *time.Time
	if err := r.Scan(&c.ID, &c.Host, &account, &value, &c.State, &reason, &problem, &c.CreatedAt, &expires,
		&activeAt, &conf, &eff, &repl, &looked, &ended, &mode); err != nil {
		return nil, err
	}
	if account != nil {
		c.Account = *account
	}
	c.Value, c.EndReason, c.Problem, c.Mode = deref(value), deref(reason), deref(problem), deref(mode)
	c.ExpiresAt, c.ActiveAt, c.ConfirmedUntil = tval(expires), tval(activeAt), tval(conf)
	c.EffectsUntil, c.ReplaceAfter, c.LookedAt, c.EndedAt = tval(eff), tval(repl), tval(looked), tval(ended)
	return &c, nil
}

func scanRows(rows pgx.Rows, err error) ([]*row, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (*row, error) { return scanRow(r) })
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func tval(t *time.Time) time.Time {
	if t == nil {
		return time.Time{}
	}
	return t.UTC()
}

func tptr(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

func sptr(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// Record is the claim's DNS record as the app shows it.
type Record struct {
	Type     string `json:"type"`
	Name     string `json:"name"`
	FullName string `json:"full_name"`
	Value    string `json:"value"`
}

// Answer is a claim in an answer (§5.3).
type Answer struct {
	ID          ids.ID  `json:"id"`
	Host        string  `json:"host"`
	State       string  `json:"state"`
	Record      *Record `json:"record,omitempty"`
	Problem     *string `json:"problem,omitempty"`
	ExpiresAt   *int64  `json:"expires_at,omitempty"`
	PausedUntil *int64  `json:"paused_until,omitempty"`
	EndReason   *string `json:"end_reason,omitempty"`
	Other       *struct {
		Value string `json:"value"`
	} `json:"other,omitempty"`
	// CanManage: the holder may hide, pin and switch now. Mode is what it
	// set. CanTurnOn: its own Off is all that keeps the thread closed.
	CanManage bool   `json:"can_manage,omitempty"`
	Mode      string `json:"mode,omitempty"`
	CanTurnOn bool   `json:"can_turn_on,omitempty"`
}

func millis(t time.Time) *int64 {
	if t.IsZero() {
		return nil
	}
	v := t.UnixMilli()
	return &v
}

// answer builds a claim's answer. holderValue is the host's holder's
// value, shown only to a waiting claim (§2.6).
func answerOf(c *row, holderValue string) Answer {
	a := Answer{ID: c.ID, Host: c.Host, State: c.State, EndReason: sptr(c.EndReason)}
	if c.Value != "" {
		a.Record = &Record{Type: "TXT", Name: ShortName(c.Host), FullName: RecordName(c.Host), Value: c.Value}
	}
	switch c.State {
	case Pending, Waiting:
		a.ExpiresAt = millis(c.ExpiresAt)
		if c.State == Pending && c.Problem != "" {
			a.Problem = sptr(c.Problem)
		}
	case Paused:
		a.PausedUntil = millis(c.EffectsUntil)
	}
	if c.State == Waiting && holderValue != "" {
		a.Other = &struct {
			Value string `json:"value"`
		}{holderValue}
	}
	return a
}

func (s *Service) answer(ctx context.Context, q db.Querier, c *row) (Answer, error) {
	var hv string
	if c.State == Waiting {
		err := q.QueryRow(ctx, `SELECT coalesce(record_value, '') FROM site_claims WHERE host = $1 AND state IN ('active', 'paused')`, c.Host).Scan(&hv)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return Answer{}, err
		}
	}
	a := answerOf(c, hv)
	if !c.Holds() {
		return a, nil
	}
	a.CanManage = c.Powers(s.now())
	if a.Mode = c.Mode; a.Mode == "" {
		a.Mode = ModeOpen
	}
	if a.CanManage && c.Mode == ModeOff {
		err := q.QueryRow(ctx, `SELECT s.comments_mode <> 'off' AND NOT EXISTS (SELECT 1 FROM comment_optouts WHERE host = $1)
			AND NOT EXISTS (SELECT 1 FROM comment_hosts WHERE host = $1 AND state = 'off') FROM settings s`, c.Host).Scan(&a.CanTurnOn)
		if err != nil {
			return Answer{}, err
		}
	}
	return a, nil
}

// What a holder sets for its thread (§3.2). The strictest of Plain's switches
// and this one wins (comments' threadOf).
const (
	ModeOpen = "open"
	ModeSlow = "slow"
	ModeOff  = "off"
)

// HandleMode is PUT /v1/sites/claims/{id}/mode: Slow Mode, Turn Off and Turn
// On Comments. 6 changes a day a host, whoever holds it (L24).
func (s *Service) HandleMode(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Mode string `json:"mode"`
	}
	if err := decode(w, r, &req); err != nil {
		return err
	}
	if req.Mode != ModeOpen && req.Mode != ModeSlow && req.Mode != ModeOff {
		return httpx.ErrMalformed
	}
	var out Answer
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		stored := req.Mode
		if stored == ModeOpen {
			stored = ""
		}
		c, err := s.own(ctx, tx, r, sess.Account, "")
		if err != nil {
			return err
		}
		if !c.Powers(now) {
			return httpx.ErrForbidden
		}
		if c.Mode != stored {
			// The counter before the claim's row (lock order).
			ok, wait, err := ratelimit.Take(ctx, tx, now, ids.Nil, "claim_mode", c.Host, modesPerDay, ratelimit.Day)
			if err != nil {
				return err
			}
			if !ok {
				return httpx.RateLimited(wait)
			}
			if c, err = s.own(ctx, tx, r, sess.Account, " FOR UPDATE"); err != nil {
				return err
			}
			if !c.Powers(now) {
				return httpx.ErrForbidden // it ended or paused meanwhile
			}
			if _, err := tx.Exec(ctx, `UPDATE site_claims SET owner_mode = $2 WHERE id = $1`, c.ID, sptr(stored)); err != nil {
				return err
			}
			if err := logRow(ctx, tx, now, c.ID, c.Host, &sess.Account, "mode", req.Mode); err != nil {
				return err
			}
			c.Mode = stored
		}
		out, err = s.answer(ctx, tx, c)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// guard takes an account's account_guard row (wire §5 lock 1).
func guard(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account)
	return err
}

// enter is the start of every claim write: the guard, the ban check and
// the session recheck. It reports whether the account is under 7 days old.
func (s *Service) enter(ctx context.Context, tx pgx.Tx, sess *auth.Session, now time.Time) (bool, error) {
	if err := guard(ctx, tx, sess.Account); err != nil {
		return false, err
	}
	var banned bool
	var created time.Time
	err := tx.QueryRow(ctx, `SELECT banned_at IS NOT NULL, created_at FROM accounts WHERE id = $1`, sess.Account).Scan(&banned, &created)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, httpx.ErrSessionInvalid
	}
	if err != nil {
		return false, err
	}
	if banned {
		return false, errAccountBanned
	}
	if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
		return false, err
	}
	return now.Sub(created) < newAccountAge, nil
}

// deniedSQL is true when a denied-list entry covers host $1 for account $2
// (§2.7): an entry for everyone or for that account, at the host or, not
// exact, at a parent.
const deniedSQL = `EXISTS (SELECT 1 FROM site_claim_denied d WHERE (d.account_id IS NULL OR d.account_id = $2)
	AND (d.host = $1 OR (NOT d.exact AND right($1, length(d.host) + 1) = '.' || d.host)))`

func denied(ctx context.Context, q db.Querier, host string, account ids.ID) (bool, error) {
	var v bool
	err := q.QueryRow(ctx, `SELECT `+deniedSQL, host, account).Scan(&v)
	return v, err
}

// HandleStart is POST /v1/sites/claims.
func (s *Service) HandleStart(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Host string `json:"host"`
	}
	if err := decode(w, r, &req); err != nil {
		return err
	}
	switch Check(req.Host, s.ValidKey) {
	case Claimable:
	case NotAKey:
		return errBadHost
	default:
		return errNotClaimable
	}
	var out Answer
	status := http.StatusOK
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		young, err := s.enter(ctx, tx, sess, now)
		if err != nil {
			return err
		}
		if d, err := denied(ctx, tx, req.Host, sess.Account); err != nil || d {
			if err != nil {
				return err
			}
			return errNotClaimable
		}
		existing, err := scanRow(tx.QueryRow(ctx, rowSelect+`WHERE host = $1 AND account_id = $2 AND state <> 'ended'`, req.Host, sess.Account))
		if err == nil {
			out, err = s.answer(ctx, tx, existing)
			return err
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		var open, held int
		if err := tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE state IN ('pending', 'waiting')),
				count(*) FILTER (WHERE state IN ('active', 'paused'))
			FROM site_claims WHERE account_id = $1 AND state <> 'ended'`, sess.Account).Scan(&open, &held); err != nil {
			return err
		}
		if open >= pick(young, openPerAccountNew, openPerAccount) {
			return limited("open", 1)
		}
		if held >= heldPerAccount {
			return limited("held", 1)
		}
		var hosts int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM site_claims WHERE state IN ('active', 'paused')`).Scan(&hosts); err != nil {
			return err
		}
		if hosts >= heldOnServer {
			return limited("server", 3600)
		}
		if err := ratelimit.CountScoped(ctx, tx, now, sess.Account, "claim_start", "", pick(young, startsPerDayNew, startsPerDay), 1, ratelimit.Day); err != nil {
			var he *httpx.Error
			if errors.As(err, &he) && he.Code == "rate_limited" {
				return limited("daily", he.RetryAfter)
			}
			return err
		}
		// The host's row (lock order: guard, counters, host, claims).
		if _, err := tx.Exec(ctx, `INSERT INTO site_claim_hosts (host, next_check) VALUES ($1, $2)
			ON CONFLICT (host) DO UPDATE SET next_check = least(site_claim_hosts.next_check, EXCLUDED.next_check)`,
			req.Host, now.Add(FirstLook)); err != nil {
			return err
		}
		c := &row{Claim: Claim{ID: ids.NewV4(), Account: sess.Account, Value: s.NewValue(), State: Pending,
			CreatedAt: now, ExpiresAt: now.Add(PendingLife)}, Host: req.Host}
		if _, err := tx.Exec(ctx, `INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, expires_at)
			VALUES ($1, $2, $3, $4, 'pending', $5, $6)`, c.ID, c.Host, c.Account, c.Value, now, c.ExpiresAt); err != nil {
			return err
		}
		if err := logRow(ctx, tx, now, c.ID, c.Host, &sess.Account, "started", ""); err != nil {
			return err
		}
		status = http.StatusCreated
		out = answerOf(c, "")
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, status, out)
	return nil
}

func pick(young bool, a, b int) int {
	if young {
		return a
	}
	return b
}

// HandleList is GET /v1/sites/claims: the account's claims.
func (s *Service) HandleList(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	rows, err := scanRows(s.Pool.Query(ctx, rowSelect+`WHERE account_id = $1 AND (state <> 'ended' OR ended_at > $2)
		ORDER BY created_at, id`, sess.Account, s.now().Add(-listEndedFor)))
	if err != nil {
		return err
	}
	out := []Answer{}
	for _, c := range rows {
		a, err := s.answer(ctx, s.Pool, c)
		if err != nil {
			return err
		}
		out = append(out, a)
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"claims": out})
	return nil
}

// own reads the caller's claim by the path's id, or 404.
func (s *Service) own(ctx context.Context, q db.Querier, r *http.Request, account ids.ID, lock string) (*row, error) {
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return nil, httpx.ErrNotFound
	}
	c, err := scanRow(q.QueryRow(ctx, rowSelect+`WHERE id = $1 AND account_id = $2`+lock, id, account))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, httpx.ErrNotFound
	}
	return c, err
}

// HandleLook is POST /v1/sites/claims/{id}/check: one look now (§5.3).
// Every limit answers the claim as it stands, never an error.
func (s *Service) HandleLook(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	if err := noBody(w, r); err != nil {
		return err
	}
	var c *row
	var seq int64
	look := false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		if c, err = s.own(ctx, tx, r, sess.Account, ""); err != nil {
			return err
		}
		if c.State == Ended || (!c.LookedAt.IsZero() && now.Sub(c.LookedAt) < lookCooldown) {
			return nil
		}
		for _, l := range []struct {
			kind, scope string
			n           int
			w           ratelimit.Window
		}{{"claim_look", c.ID.String(), looksPerClaim, ratelimit.Day}, {"claim_look_host", c.Host, looksPerHost, ratelimit.Hour}} {
			if err := ratelimit.CountScoped(ctx, tx, now, sess.Account, l.kind, l.scope, l.n, 1, l.w); err != nil {
				var he *httpx.Error
				if errors.As(err, &he) && he.Code == "rate_limited" {
					return errAsItStands // rolled back: nothing counted
				}
				return err
			}
		}
		if ok, _, err := ratelimit.Take(ctx, tx, now, ids.Nil, "claim_checks", "other", otherChecksPerDay, ratelimit.Day); err != nil || !ok {
			if err == nil {
				err = errAsItStands
			}
			return err
		}
		// The host's row before the claim's (lock order).
		err := tx.QueryRow(ctx, `UPDATE site_claim_hosts SET leased_until = $2, lease_seq = lease_seq + 1
			WHERE host = $1 AND (leased_until IS NULL OR leased_until <= $3) RETURNING lease_seq`,
			c.Host, now.Add(leaseFor), now).Scan(&seq)
		if errors.Is(err, pgx.ErrNoRows) {
			return errAsItStands // the job is looking: rolled back, nothing counted
		}
		if err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `UPDATE site_claims SET looked_at = $2 WHERE id = $1 AND state <> 'ended'`, c.ID, now)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return errAsItStands // it ended before the host's lock
		}
		look = true
		return nil
	})
	if errors.Is(err, errAsItStands) {
		err = nil
	}
	if err != nil {
		return err
	}
	if look {
		// The lookup outlives the request: one dropped halfway would read as
		// "every service failed" (Check ends by itself in 4 seconds).
		l := s.Checker.Check(context.WithoutCancel(ctx), c.Host)
		if err := s.apply(context.WithoutCancel(ctx), c.Host, seq, l, c.ID); err != nil {
			return err
		}
		if c, err = s.own(ctx, s.Pool, r, sess.Account, ""); err != nil {
			return err
		}
	}
	a, err := s.answer(ctx, s.Pool, c)
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, a)
	return nil
}

// errAsItStands rolls a "look now" back and answers the claim as it stands.
var errAsItStands = errors.New("claims: as it stands")

// HandleRelease is DELETE /v1/sites/claims/{id}: Stop Managing.
func (s *Service) HandleRelease(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	if err := noBody(w, r); err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		c, err := s.own(ctx, tx, r, sess.Account, "")
		if err != nil {
			return err
		}
		if c.Holds() && c.Mode != "" {
			// Ending it changes the thread's mode: it counts, and is never
			// refused (L24).
			if err := ratelimit.AddScoped(ctx, tx, now, ids.Nil, "claim_mode", c.Host, 1, ratelimit.Day); err != nil {
				return err
			}
		}
		if err := lockHost(ctx, tx, c.Host); err != nil {
			return err
		}
		if c, err = s.own(ctx, tx, r, sess.Account, " FOR UPDATE"); err != nil {
			return err
		}
		switch c.State {
		case Ended:
			return nil
		case Pending, Waiting:
			// It never held the thread: nothing is kept (§2.6).
			if _, err := tx.Exec(ctx, `DELETE FROM site_claim_log WHERE claim_id = $1`, c.ID); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `DELETE FROM site_claims WHERE id = $1`, c.ID)
			return err
		}
		return s.endHeld(ctx, tx, now, []*row{c}, Released, &sess.Account, false)
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func lockHost(ctx context.Context, tx pgx.Tx, host string) error {
	_, err := tx.Exec(ctx, `SELECT 1 FROM site_claim_hosts WHERE host = $1 FOR UPDATE`, host)
	return err
}

// endHeld ends claims for reason in a transaction that holds their hosts'
// rows: each claim's row, its log, and for a holder a look within a minute (so a
// waiting claim can take over) and the claimant's push.
func (s *Service) endHeld(ctx context.Context, tx pgx.Tx, now time.Time, cs []*row, reason string, actor *ids.ID, push bool) error {
	for _, c := range cs {
		if c.State == Ended {
			continue
		}
		if _, err := tx.Exec(ctx, `UPDATE site_claims SET state = 'ended', end_reason = $2, ended_at = $3, expires_at = NULL
			WHERE id = $1 AND state <> 'ended'`, c.ID, reason, now); err != nil {
			return err
		}
		if err := logRow(ctx, tx, now, c.ID, c.Host, actor, Ended, reason); err != nil {
			return err
		}
		if c.Holds() {
			if _, err := tx.Exec(ctx, `UPDATE site_claim_hosts SET next_check = $2, held_until = NULL WHERE host = $1`, c.Host, now); err != nil {
				return err
			}
			if push && c.Account != ids.Nil {
				if err := pushTo(ctx, tx, now, c.Account, c.Host, pushEnded); err != nil {
					return err
				}
			}
		}
		c.State, c.EndReason = Ended, reason
	}
	return nil
}

func logRow(ctx context.Context, tx db.Querier, now time.Time, claim ids.ID, host string, actor *ids.ID, action, detail string) error {
	_, err := tx.Exec(ctx, `INSERT INTO site_claim_log (at, claim_id, host, actor, action, detail) VALUES ($1, $2, $3, $4, $5, $6)`,
		now, claim, host, actor, action, sptr(detail))
	return err
}

// What a claim tells its account. The words are keys of the app's own
// strings, with %@ for the site.
const (
	pushFound   = "%@ is yours to manage."
	pushMissing = "Plain can't find %@'s record."
	pushEnded   = "You no longer manage %@."
)

// pushTo queues one alert to the account's own devices (§3.5: pushes go
// to the claimant only and name the host, never an account). seq 1 gives
// each its own collapse id (devices' preparePush): one never replaces a
// "New report" alert or another site's. A tap opens the site's comments.
func pushTo(ctx context.Context, tx pgx.Tx, now time.Time, account ids.ID, site, body string) error {
	tag, err := tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, kind, seq, body, site, created_at, due_at)
		SELECT d.device_id, d.account_id, 'o', 1, $2, $4, $3, $3 FROM devices d
		WHERE d.account_id = $1 AND d.push_token IS NOT NULL AND d.in_list AND d.signed_out_at IS NULL`, account, body, now, site)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// ownerPush is "New site claim" to Plain's owner, at most one an hour,
// apart from the report pushes' cap (L20).
func ownerPush(ctx context.Context, tx pgx.Tx, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE settings SET claims_push_at = $1 WHERE claims_push_at IS NULL OR claims_push_at <= $2 OR claims_push_at > $1`,
		now, now.Add(-ownerPushEvery))
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	tag, err = tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, kind, seq, body, created_at, due_at)
		SELECT d.device_id, d.account_id, 'o', 1, 'New site claim', $1, $1 FROM moderators m JOIN devices d ON d.account_id = m.account_id
		WHERE d.push_token IS NOT NULL AND d.in_list AND d.signed_out_at IS NULL`, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// apply writes one check's answer for host under the lease seq (§5.4,
// §9.2). looker is the claim whose "look now" asked, or ids.Nil: its
// problem line is set.
func (s *Service) apply(ctx context.Context, host string, seq int64, l Lookup, looker ids.ID) error {
	found := l.Values()
	load := func(q db.Querier, lock string) ([]*row, error) {
		return scanRows(q.Query(ctx, rowSelect+`WHERE host = $1 AND state <> 'ended'
			AND (state IN ('active', 'paused', 'waiting') OR record_value = ANY($2) OR id = $3)
			ORDER BY id`+lock, host, found, looker))
	}
	verdict := func(c *Claim) Verdict { return l.Verdict(c.Value) }
	// Decide without locks which accounts may become active, so their
	// guards can be taken first, in ascending id (§5.3 lock order). They
	// are few: waiting claims and claims whose value was found.
	pre, err := load(s.Pool, "")
	if err != nil {
		return err
	}
	guarded := map[ids.ID]bool{}
	var accounts []ids.ID
	if o := Plan(s.now(), claimsOf(pre), verdict); len(o.Candidates) > 0 {
		for _, i := range o.Candidates {
			if a := o.Claims[i].Account; !guarded[a] {
				guarded[a] = true
				accounts = append(accounts, a)
			}
		}
	}
	sort.Slice(accounts, func(i, j int) bool { return bytes.Compare(accounts[i][:], accounts[j][:]) < 0 })
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		for _, a := range accounts {
			if err := guard(ctx, tx, a); err != nil {
				return err
			}
		}
		var retryDay *time.Time
		var retries int
		err := tx.QueryRow(ctx, `SELECT retry_day, retries FROM site_claim_hosts WHERE host = $1 AND lease_seq = $2 FOR UPDATE`,
			host, seq).Scan(&retryDay, &retries)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil // a later check owns the host: this answer is stale
		}
		if err != nil {
			return err
		}
		rows, err := load(tx, " FOR UPDATE")
		if err != nil {
			return err
		}
		before := claimsOf(rows)
		o := Plan(now, before, verdict)
		lookAgain := o.LookNow
		// Settle the candidates, best first, against the guards. Only an
		// account whose guard this transaction holds may activate; one that
		// appeared since the decision above waits for the next look.
		activated := false
		for _, i := range o.Candidates {
			c := &o.Claims[i]
			if activated {
				o.Wait(i)
				continue
			}
			if !guarded[c.Account] {
				o.Wait(i)
				lookAgain = true
				continue
			}
			reason, err := activationRefusal(ctx, tx, host, c.Account)
			if err != nil {
				return err
			}
			if reason == "" {
				o.Activate(i, now)
				activated = true
				lookAgain = false
				continue
			}
			if reason == "cap" {
				reason = "" // stays or becomes waiting
			}
			o.Refuse(i, reason, now)
		}
		// Write the rows and their log, and queue the pushes.
		// A replaced holder ends before its successor activates: the
		// one-holder index sees at most one at every statement.
		for pass := 0; pass < 2; pass++ {
			for i := range o.Claims {
				c := &o.Claims[i]
				if !o.Changed[i] || (c.State == Active) != (pass == 1) {
					continue
				}
				var ended *time.Time
				if c.State == Ended {
					ended = &now
				}
				if _, err := tx.Exec(ctx, `UPDATE site_claims SET state = $2, end_reason = $3, expires_at = $4, active_at = $5,
					confirmed_until = $6, effects_until = $7, replace_after = $8, ended_at = coalesce(ended_at, $9) WHERE id = $1`,
					c.ID, c.State, sptr(c.EndReason), tptr(c.ExpiresAt), tptr(c.ActiveAt), tptr(c.ConfirmedUntil),
					tptr(c.EffectsUntil), tptr(c.ReplaceAfter), ended); err != nil {
					return err
				}
			}
		}
		holderVerdict := Unknown
		if o.Holder >= 0 {
			holderVerdict = verdict(&o.Claims[o.Holder])
		}
		for i := range o.Claims {
			c := &o.Claims[i]
			if c.ID == looker && c.State != Ended {
				if _, err := tx.Exec(ctx, `UPDATE site_claims SET problem = $2 WHERE id = $1`, c.ID, sptr(l.Problem(c.Value))); err != nil {
					return err
				}
			}
		}
		for _, e := range o.Events {
			c := &o.Claims[e.Index]
			detail := l.Detail(c.Value)
			if e.Action == Ended {
				detail = c.EndReason + " " + detail
			}
			if err := logRow(ctx, tx, now, c.ID, host, nil, e.Action, detail); err != nil {
				return err
			}
			switch {
			case e.Action == Active:
				if err := pushTo(ctx, tx, now, c.Account, host, pushFound); err != nil {
					return err
				}
				if err := ownerPush(ctx, tx, now); err != nil {
					return err
				}
			case e.Action == Paused:
				if err := pushTo(ctx, tx, now, c.Account, host, pushMissing); err != nil {
					return err
				}
			case e.Action == Ended && before[e.Index].Holds():
				if err := pushTo(ctx, tx, now, c.Account, host, pushEnded); err != nil {
					return err
				}
			}
		}
		// The schedule.
		today := now.Truncate(24 * time.Hour)
		if retryDay == nil || !retryDay.Equal(today) {
			retries = 0
		}
		retryOK := retries < retriesPerDay
		// A look anyone's claim asked for that learned nothing about the
		// holder changes nothing for the holder: it spends no retry and
		// never puts the host's next look off, or a rival could keep a good
		// record from being read until it lapses.
		blind := looker != ids.Nil && o.Holder >= 0 && holderVerdict == Unknown
		if holderVerdict == Unknown && o.Holder >= 0 && retryOK && !blind {
			retries++
		}
		marks, err := pendingMarks(ctx, tx, host, now)
		if err != nil {
			return err
		}
		next := NextLook(now, append(append([]Claim(nil), o.Claims...), marks...), holderVerdict, retryOK, s.Jitter)
		if lookAgain {
			next = now
		}
		var heldUntil *time.Time
		if o.Holder >= 0 {
			heldUntil = tptr(o.Claims[o.Holder].ConfirmedUntil)
		}
		_, err = tx.Exec(ctx, `UPDATE site_claim_hosts SET next_check = CASE WHEN $7 THEN least(next_check, $2) ELSE $2 END, held_until = $3, leased_until = NULL, checked_at = $4,
			retry_day = $5, retries = $6 WHERE host = $1`, host, next, heldUntil, now, today, retries, blind)
		return err
	})
}

// pendingMarks stands for the host's pending claims in NextLook without
// loading them (S38): one claim per step of the schedule that some pending
// claim is in, at that step's earliest creation time.
func pendingMarks(ctx context.Context, tx pgx.Tx, host string, now time.Time) ([]Claim, error) {
	args := []any{host}
	var cols []string
	for i := 0; i <= len(pendingSteps); i++ {
		cond := "true"
		if i > 0 { // at least as old as the step before
			args = append(args, now.Add(-pendingSteps[i-1].until))
			cond = fmt.Sprintf("created_at <= $%d", len(args))
		}
		if i < len(pendingSteps) {
			args = append(args, now.Add(-pendingSteps[i].until))
			cond += fmt.Sprintf(" AND created_at > $%d", len(args))
		}
		cols = append(cols, "min(created_at) FILTER (WHERE "+cond+")")
	}
	firsts := make([]*time.Time, len(cols))
	dest := make([]any, len(cols))
	for i := range firsts {
		dest[i] = &firsts[i]
	}
	if err := tx.QueryRow(ctx, `SELECT `+strings.Join(cols, ", ")+` FROM site_claims WHERE host = $1 AND state = 'pending'`, args...).Scan(dest...); err != nil {
		return nil, err
	}
	var out []Claim
	for _, t := range firsts {
		if t != nil {
			out = append(out, Claim{State: Pending, CreatedAt: *t})
		}
	}
	return out, nil
}

func claimsOf(rows []*row) []Claim {
	out := make([]Claim, len(rows))
	for i, r := range rows {
		out[i] = r.Claim
	}
	return out
}

// activationRefusal is §2.6's guards, read under the account's guard:
// "cap", Denied, Banned or "".
func activationRefusal(ctx context.Context, tx pgx.Tx, host string, account ids.ID) (string, error) {
	var banned *bool // nil: the account is gone
	var isDenied bool
	var held int
	err := tx.QueryRow(ctx, `SELECT (SELECT banned_at IS NOT NULL FROM accounts WHERE id = $2), `+deniedSQL+`,
		(SELECT count(*) FROM site_claims WHERE account_id = $2 AND state IN ('active', 'paused'))`, host, account).Scan(&banned, &isDenied, &held)
	switch {
	case err != nil:
		return "", err
	case banned == nil:
		return AccountDeleted, nil
	case *banned:
		return Banned, nil
	case isDenied:
		return Denied, nil
	case held >= heldPerAccount:
		return "cap", nil
	}
	return "", nil
}

// Run is the check_site_claims job (§5.4): the clock's ends, then up to
// 120 due hosts, 16 at once, starting none after 20 seconds.
func (s *Service) Run(ctx context.Context) error {
	wall := time.Now()
	if err := s.expire(ctx); err != nil {
		return err
	}
	now := s.now()
	rows, err := s.Pool.Query(ctx, `UPDATE site_claim_hosts h SET leased_until = $2, lease_seq = h.lease_seq + 1
		FROM (SELECT host FROM site_claim_hosts WHERE next_check <= $1 AND (leased_until IS NULL OR leased_until <= $1)
			ORDER BY (held_until IS NULL), held_until, next_check LIMIT $3 FOR UPDATE SKIP LOCKED) d
		WHERE h.host = d.host RETURNING h.host, h.lease_seq, h.held_until IS NOT NULL`, now, now.Add(leaseFor), hostsPerRun)
	if err != nil {
		return err
	}
	type lease struct {
		host string
		seq  int64
		held bool
	}
	var leases []lease
	var l lease
	if _, err := pgx.ForEachRow(rows, []any{&l.host, &l.seq, &l.held}, func() error {
		leases = append(leases, l)
		return nil
	}); err != nil {
		return err
	}
	var (
		wg   sync.WaitGroup
		sem  = make(chan struct{}, checksAtOnce)
		mu   sync.Mutex
		errs []error
	)
	fail := func(err error) {
		if err != nil {
			mu.Lock()
			errs = append(errs, err)
			mu.Unlock()
		}
	}
	tomorrow := now.Truncate(24 * time.Hour).Add(24 * time.Hour)
	for _, l := range leases {
		sem <- struct{}{}
		next := time.Time{} // out of time: due again at once
		budget := time.Since(wall) <= runFor
		if budget {
			lane, limit := "other", otherChecksPerDay
			if l.held {
				lane, limit = "held", heldChecksPerDay
			}
			ok, _, err := ratelimit.Take(ctx, s.Pool, s.now(), ids.Nil, "claim_checks", lane, limit, ratelimit.Day)
			fail(err)
			if budget = err == nil && ok; err == nil && !ok {
				// The lane's day is spent: its hosts wait for the next UTC
				// day, so they never crowd out the other lane (L19).
				next = tomorrow.Add(s.Jitter(time.Hour))
			}
		}
		if !budget {
			<-sem
			_, err := s.Pool.Exec(ctx, `UPDATE site_claim_hosts SET leased_until = NULL, next_check = CASE WHEN $3::timestamptz IS NULL THEN next_check ELSE $3 END
				WHERE host = $1 AND lease_seq = $2`, l.host, l.seq, tptr(next))
			fail(err)
			continue
		}
		wg.Add(1)
		go func(l lease) {
			defer wg.Done()
			defer func() { <-sem }()
			lk := s.Checker.Check(ctx, l.host)
			fail(s.apply(ctx, l.host, l.seq, lk, ids.Nil))
		}(l)
	}
	wg.Wait()
	return errors.Join(errs...)
}

// expire is the clock events of §9.2 outside any check: unfinished claims
// past their life, holders past their settings' clock. 500 rows a
// statement and expireBatches statements a rule: a backlog waits for the
// next minute and never takes the checks' time. The hosts' rows are locked
// first (lock order).
func (s *Service) expire(ctx context.Context) error {
	return s.endWhere(ctx, []endRule{
		{`state IN ('pending', 'waiting') AND expires_at <= $1`, Expired},
		{`state IN ('active', 'paused') AND effects_until <= $1`, Lapsed},
	}, true, expireBatches)
}

// Reconcile is the hourly reconcile_site_claims job: it ends the claims of
// an account that is banned or gone without this service's own step having
// run. A restore re-applies bans from the banned/ objects
// (auth.ApplyBanObject), and a build from before site claims bans and
// deletes without the step. Nobody is told: the account cannot sign in.
// What is left of a gone account then loses it, as DeleteAccountTx does.
// It also ends a claim on a denied host that a deny missed: one started
// while the deny ran, or left when it failed halfway.
func (s *Service) Reconcile(ctx context.Context) error {
	if err := s.endWhere(ctx, []endRule{
		{`$1::timestamptz IS NOT NULL AND EXISTS (SELECT 1 FROM accounts a WHERE a.id = site_claims.account_id AND a.banned_at IS NOT NULL)`, Banned},
		{`$1::timestamptz IS NOT NULL AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = site_claims.account_id)`, AccountDeleted},
	}, false, 0); err != nil {
		return err
	}
	if err := s.endWhere(ctx, []endRule{
		{`$1::timestamptz IS NOT NULL AND EXISTS (SELECT 1 FROM site_claim_denied d WHERE (d.account_id IS NULL OR d.account_id = site_claims.account_id)
			AND (d.host = site_claims.host OR (NOT d.exact AND right(site_claims.host, length(d.host) + 1) = '.' || d.host)))`, Denied},
	}, true, 0); err != nil {
		return err
	}
	for _, q := range []string{
		`UPDATE site_claims c SET account_id = NULL, record_value = NULL WHERE state = 'ended' AND account_id IS NOT NULL
			AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = c.account_id)`,
		`UPDATE site_claim_log l SET actor = NULL WHERE actor IS NOT NULL AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = l.actor)`,
		`DELETE FROM site_claim_denied d WHERE account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = d.account_id)`,
	} {
		if _, err := s.Pool.Exec(ctx, q); err != nil {
			return fmt.Errorf("claims reconcile: %w", err)
		}
	}
	return nil
}

// endRule ends the live claims where selects ($1 is the time) for reason.
type endRule struct{ where, reason string }

// endWhere runs each rule in batches: at most most of them (0: until none
// is left).
func (s *Service) endWhere(ctx context.Context, rules []endRule, push bool, most int) error {
	for _, q := range rules {
		for i := 0; most == 0 || i < most; i++ {
			n := 0
			err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				now := s.now()
				var err error
				n, _, err = s.endBatch(ctx, tx, now, q.where, now, q.reason, push, batch)
				return err
			})
			if err != nil {
				return err
			}
			if n < batch {
				break
			}
		}
	}
	return nil
}

// Sweep is the daily sweep_site_claims job (§5.4, L21, L22).
func (s *Service) Sweep(ctx context.Context) error {
	now := s.now()
	held, never := now.Add(-heldLife), now.Add(-neverHeldLife)
	for _, q := range []struct {
		sql  string
		args []any
	}{
		{`DELETE FROM site_claim_log WHERE at < $1`, []any{held}},
		// Hides of ended claims mean nothing already (0052).
		{`DELETE FROM site_claim_hides WHERE comment_id IN (SELECT h.comment_id FROM site_claim_hides h
			WHERE NOT EXISTS (SELECT 1 FROM site_claims c WHERE c.id = h.claim_id AND c.state IN ('active', 'paused'))
			FOR UPDATE SKIP LOCKED)`, nil},
		{`DELETE FROM site_claim_log WHERE claim_id IN (SELECT id FROM site_claims WHERE state = 'ended' AND active_at IS NULL AND ended_at < $1)`, []any{never}},
		{`DELETE FROM site_claims WHERE state = 'ended' AND active_at IS NULL AND ended_at < $1`, []any{never}},
		{`DELETE FROM site_claim_log WHERE claim_id IN (SELECT id FROM site_claims WHERE state = 'ended' AND ended_at < $1)`, []any{held}},
		{`DELETE FROM site_claims WHERE state = 'ended' AND ended_at < $1`, []any{held}},
	} {
		if _, err := s.Pool.Exec(ctx, q.sql, q.args...); err != nil {
			return fmt.Errorf("claims sweep: %w", err)
		}
	}
	// Host rows with no live claim go. The rows are locked first and the
	// claims checked again in a later statement, so a claim started
	// meanwhile (which holds its host's row) is always seen.
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT host FROM site_claim_hosts h WHERE NOT EXISTS (SELECT 1 FROM site_claims c WHERE c.host = h.host AND c.state <> 'ended')
			AND (h.leased_until IS NULL OR h.leased_until <= $1) ORDER BY host FOR UPDATE SKIP LOCKED`, now)
		if err != nil {
			return err
		}
		hosts, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil || len(hosts) == 0 {
			return err
		}
		_, err = tx.Exec(ctx, `DELETE FROM site_claim_hosts h WHERE host = ANY($1)
			AND NOT EXISTS (SELECT 1 FROM site_claims c WHERE c.host = h.host AND c.state <> 'ended')`, hosts)
		return err
	})
	if err != nil {
		return fmt.Errorf("claims sweep: %w", err)
	}
	return nil
}

// endAll ends every live claim that where selects ($1 is the argument),
// host rows first, for reason. It returns how many it ended.
func (s *Service) endAll(ctx context.Context, tx pgx.Tx, now time.Time, where string, arg any, reason string, push bool) (int, error) {
	_, ended, err := s.endBatch(ctx, tx, now, where, arg, reason, push, 0)
	return ended, err
}

// endBatch is endAll for at most limit claims (0: all). It picks one set
// of ids, locks their hosts' rows, then locks those claims and checks them
// again, so it never waits for a host while holding a claim. It returns
// how many ids it picked (fewer than limit: none is left) and how many it
// ended.
func (s *Service) endBatch(ctx context.Context, tx pgx.Tx, now time.Time, where string, arg any, reason string, push bool, limit int) (picks, ended int, err error) {
	q := `SELECT id FROM site_claims WHERE state <> 'ended' AND ` + where + ` ORDER BY id`
	if limit > 0 {
		q += fmt.Sprintf(" LIMIT %d", limit)
	}
	rows, err := tx.Query(ctx, q, arg)
	if err != nil {
		return 0, 0, err
	}
	picked, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil || len(picked) == 0 {
		return 0, 0, err
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM site_claim_hosts WHERE host IN (SELECT host FROM site_claims WHERE id = ANY($1))
		ORDER BY host FOR UPDATE`, picked); err != nil {
		return 0, 0, err
	}
	cs, err := scanRows(tx.Query(ctx, rowSelect+`WHERE id = ANY($2) AND state <> 'ended' AND `+where+` ORDER BY id FOR UPDATE`, arg, picked))
	if err != nil {
		return 0, 0, err
	}
	return len(picked), len(cs), s.endHeld(ctx, tx, now, cs, reason, nil, push)
}

// BanTx is the ban's step (moderation 7.1), after auth's locks: every
// live claim of the account ends `banned`.
func (s *Service) BanTx(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	_, err := s.endAll(ctx, tx, s.now(), `account_id = $1`, account, Banned, false)
	return err
}

// DeleteAccountTx is Delete Account's step: the claims end, and nothing
// left names the account (§5.4).
func (s *Service) DeleteAccountTx(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := s.endAll(ctx, tx, s.now(), `account_id = $1`, account, AccountDeleted, false); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE site_claims SET account_id = NULL, record_value = NULL WHERE account_id = $1`, account); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE site_claim_log SET actor = NULL WHERE actor = $1`, account); err != nil {
		return err
	}
	// Its bars go too: nulling the account would bar everyone.
	_, err := tx.Exec(ctx, `DELETE FROM site_claim_denied WHERE account_id = $1`, account)
	return err
}

// decode reads a JSON body of at most 16 KiB.
func decode(w http.ResponseWriter, r *http.Request, v any) error {
	b, err := httpx.ReadBody(w, r, 16<<10)
	if err != nil {
		return err
	}
	if len(b) == 0 {
		return httpx.ErrMalformed
	}
	return httpx.DecodeJSON(b, v)
}

// noBody drops a body of at most 16 KiB.
func noBody(w http.ResponseWriter, r *http.Request) error {
	if r.ContentLength > 16<<10 {
		return httpx.ErrTooLarge
	}
	b := http.MaxBytesReader(w, r.Body, 16<<10)
	buf := make([]byte, 4096)
	for {
		_, err := b.Read(buf)
		if err != nil {
			var tooBig *http.MaxBytesError
			if errors.As(err, &tooBig) {
				return httpx.ErrTooLarge
			}
			return nil
		}
	}
}

// ErrNoHolder: claims revoke <host> found no holder; nothing was written.
var ErrNoHolder = errors.New("no claim holds this host")

// Audit writes a command's ops_log row in the command's transaction.
type Audit func(ctx context.Context, tx pgx.Tx, account *ids.ID) error

// Revoke ends the host's holder (`revoked`) and bars its account from the
// host (§2.7). It returns the account. log writes the command's audit row
// last in the same transaction, so a revoke is never committed without it.
func (s *Service) Revoke(ctx context.Context, host, note string, log Audit) (ids.ID, error) {
	var account ids.ID
	holderOf := func(q db.Querier) (ids.ID, error) {
		var holder *ids.ID
		err := q.QueryRow(ctx, `SELECT account_id FROM site_claims WHERE host = $1 AND state IN ('active', 'paused')`, host).Scan(&holder)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && holder == nil) {
			return ids.Nil, ErrNoHolder
		}
		if err != nil {
			return ids.Nil, err
		}
		return *holder, nil
	}
	for try := 0; try < 3; try++ {
		moved := false
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			now := s.now()
			var err error
			if account, err = holderOf(tx); err != nil {
				return err
			}
			if err := guard(ctx, tx, account); err != nil {
				return err
			}
			if err := lockHost(ctx, tx, host); err != nil {
				return err
			}
			// The holder may have changed before the locks: never bar
			// an account that no longer holds the host.
			again, err := holderOf(tx)
			if err != nil {
				return err
			}
			if again != account {
				moved = true
				return nil
			}
			if _, err := s.endAll(ctx, tx, now, `host = $1 AND state IN ('active', 'paused')`, host, Revoked, true); err != nil {
				return err
			}
			if err := bar(ctx, tx, now, host, account, note); err != nil {
				return err
			}
			return log(ctx, tx, &account)
		})
		if err != nil || !moved {
			return account, err
		}
	}
	return ids.Nil, errors.New("claims revoke: the holder keeps changing; try again")
}

func bar(ctx context.Context, tx pgx.Tx, now time.Time, host string, account ids.ID, note string) error {
	_, err := tx.Exec(ctx, `INSERT INTO site_claim_denied (host, account_id, exact, note, at) VALUES ($1, $2, true, $3, $4)
		ON CONFLICT (host, coalesce(account_id, '00000000-0000-0000-0000-000000000000')) DO NOTHING`, host, account, sptr(note), now)
	return err
}

// RevokeAccount ends every live claim of the account and bars it from
// each of those hosts. It returns how many claims ended.
func (s *Service) RevokeAccount(ctx context.Context, account ids.ID, note string, log Audit) (int, error) {
	n := 0
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if err := guard(ctx, tx, account); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT DISTINCT host FROM site_claims WHERE account_id = $1 AND state <> 'ended'`, account)
		if err != nil {
			return err
		}
		hosts, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			return err
		}
		if n, err = s.endAll(ctx, tx, now, `account_id = $1`, account, Revoked, true); err != nil {
			return err
		}
		for _, h := range hosts {
			if err := bar(ctx, tx, now, h, account, note); err != nil {
				return err
			}
		}
		return log(ctx, tx, &account)
	})
	return n, err
}

// Deny adds or removes a denied-list entry for everyone (§2.7). add ends
// every live claim the entry covers, 500 a transaction. It returns how
// many claims ended.
func (s *Service) Deny(ctx context.Context, host string, add, exact bool, note string, log Audit) (int, error) {
	if add && !s.ValidKey(host) {
		return 0, errors.New("not a host key (lowercase, no www., no port)")
	}
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var err error
		if add {
			_, err = tx.Exec(ctx, `INSERT INTO site_claim_denied (host, exact, note, at) VALUES ($1, $2, $3, $4)
				ON CONFLICT (host, coalesce(account_id, '00000000-0000-0000-0000-000000000000')) DO UPDATE SET exact = EXCLUDED.exact, note = EXCLUDED.note`,
				host, exact, sptr(note), s.now())
		} else {
			_, err = tx.Exec(ctx, `DELETE FROM site_claim_denied WHERE host = $1 AND account_id IS NULL`, host)
		}
		if err != nil {
			return err
		}
		return log(ctx, tx, nil)
	})
	if err != nil || !add {
		return 0, err
	}
	where := `host = $1`
	if !exact {
		where = `(host = $1 OR right(host, length($1) + 1) = '.' || $1)`
	}
	total := 0
	for {
		n, ended := 0, 0
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var err error
			n, ended, err = s.endBatch(ctx, tx, s.now(), where, host, Denied, true, batch)
			return err
		})
		if err != nil {
			return total, err
		}
		total += ended
		if n < batch {
			return total, nil
		}
	}
}
