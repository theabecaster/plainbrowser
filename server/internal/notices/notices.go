// Package notices is the affected person's side of moderation
// (docs/research/mod-notices-design.md §4, §6, §7; docs/messages-api.md
// "Moderation notices"): the four app routes that list a person's
// notices, acknowledge them and appeal, and the outbox job that sends the
// account push and the ban emails. The decisions themselves are recorded
// by modevents.
package notices

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/ratelimit"
)

// The limits of design §7.
const (
	pageSize        = 50
	seenMax         = 50
	appealMinChars  = 10
	appealMaxChars  = 1000
	appealMaxBytes  = 4000
	bodyLimit       = 16 << 10
	pushesPerDay    = 2
	sendTimeout     = 10 * time.Second
	batchTimeout    = 20 * time.Second
	sendBatch       = 50
	retryFor        = 24 * time.Hour
	staleAfter      = 24 * time.Hour
	collapseAccount = "plain.account"
)

var (
	limRead          = ratelimit.Rule{Bucket: modevents.BucketNoticesRead, Limit: 120, Window: time.Hour}
	limSeen          = ratelimit.Rule{Bucket: modevents.BucketNoticesSeen, Limit: 120, Window: time.Hour}
	limAppealAccount = ratelimit.Rule{Bucket: modevents.BucketAppealAccount, Limit: 3, Window: 24 * time.Hour}
	limAppealDevice  = ratelimit.Rule{Bucket: "appeal_device", Limit: 3, Window: 24 * time.Hour}
	limAppealAddr    = ratelimit.Rule{Bucket: "appeal_addr", Limit: 10, Window: 24 * time.Hour}
)

var errBadRequest = httpx.E(http.StatusBadRequest, "bad_request", "malformed body")

// Service is the notices layer.
type Service struct {
	Pool    *pgxpool.Pool
	Clock   clock.Clock
	Log     *slog.Logger
	Auth    *auth.Service
	RateKey []byte
	// Push sends the account push; nil sends none. Topic is its bundle id.
	Push  apns.Sender
	Topic string
	// Mail sends the ban emails; WebHost names the terms page in them.
	Mail    mail.Sender
	WebHost string

	// betweenSteps, in tests only, runs between a send's mark and its send.
	betweenSteps func()
	// afterReadEvents, in tests only, runs inside HandleList and HandleOne after
	// reading events and before currency, comment visibility, appeals and unseen.
	afterReadEvents func()
	// sendLimit and batchLimit, set by tests only, replace sendTimeout and
	// batchTimeout.
	sendLimit, batchLimit time.Duration
}

func (s *Service) sendTimeout() time.Duration {
	if s.sendLimit > 0 {
		return s.sendLimit
	}
	return sendTimeout
}

func (s *Service) batchTimeout() time.Duration {
	if s.batchLimit > 0 {
		return s.batchLimit
	}
	return batchTimeout
}

func (s *Service) now() time.Time { return s.Clock.Now() }

// Appeal is a Notice's appeal of the current decision.
type Appeal struct {
	State      string  `json:"state"`
	At         int64   `json:"at"`
	AnsweredAt *int64  `json:"answered_at"`
	Answer     *string `json:"answer"`
	Note       *string `json:"note"`
}

// Notice is one entry as the app reads it. No field carries a reporter, a
// report's words or a count of reports; auto (an automatic hold, after
// reports by at least three people) is sent only while the comment is
// hidden.
type Notice struct {
	ID          ids.ID  `json:"id"`
	Rev         int     `json:"rev"`
	Kind        string  `json:"kind"`
	Phase       *string `json:"phase"`
	Rule        *int    `json:"rule"`
	Auto        bool    `json:"auto"`
	Basis       *string `json:"basis"`
	At          int64   `json:"at"`
	ChangedAt   int64   `json:"changed_at"`
	Host        *string `json:"host"`
	Text        *string `json:"text"`
	State       string  `json:"state"`
	Restored    *bool   `json:"restored"`
	Current     bool    `json:"current"`
	Outcome     *string `json:"outcome"`
	Appeal      *Appeal `json:"appeal"`
	CanAppeal   bool    `json:"can_appeal"`
	AppealUntil *int64  `json:"appeal_until"`
	Seen        bool    `json:"seen"`
	Toast       bool    `json:"toast"`
	// Claimed: this session's acknowledgment counted the revision seen.
	// Of two phones that acknowledge at once, only that one shows the toast.
	Claimed bool `json:"claimed"`
}

func msp(t *time.Time) *int64 {
	if t == nil {
		return nil
	}
	v := t.UnixMilli()
	return &v
}

// needsCommentCheck reports whether a reversed comment event recorded the
// comment as restored and therefore needs its live row checked now.
func needsCommentCheck(ev *modevents.Event) bool {
	return ev.Kind == modevents.KindComment && ev.State == modevents.StateReversed && ev.Restored != nil && *ev.Restored && ev.Comment != nil
}

// commentReadableSQL finds comments that still have a readable visible row
// now, by the Site Comments visibility rule: visible, author not banned,
// root live and not expired, and comments not off globally or for the host.
const commentReadableSQL = `SELECT c.id FROM comments c
	LEFT JOIN accounts a ON a.id = c.account_id
	LEFT JOIN comments p ON p.id = c.parent_id
	LEFT JOIN accounts pa ON pa.id = p.account_id
	WHERE c.id = ANY($1)
		AND c.state = 'visible'
		AND a.banned_at IS NULL
		AND CASE WHEN c.parent_id IS NULL
			THEN c.expires_at > $2
			ELSE (p.id IS NOT NULL AND p.parent_id IS NULL AND p.state IN ('visible', 'deleted') AND p.expires_at > $2 AND pa.banned_at IS NULL)
		END
		AND EXISTS (SELECT 1 FROM settings s WHERE s.comments_mode <> 'off')
		AND NOT EXISTS (SELECT 1 FROM comment_optouts o WHERE o.host = c.host)
		AND NOT EXISTS (SELECT 1 FROM comment_hosts h WHERE h.host = c.host AND h.state = 'off')`

// commentsVisibleAll says, in one query, which of the given comments still
// have a readable visible row now.
func commentsVisibleAll(ctx context.Context, q db.Querier, list []ids.ID, now time.Time) (map[ids.ID]bool, error) {
	out := make(map[ids.ID]bool, len(list))
	if len(list) == 0 {
		return out, nil
	}
	rows, err := q.Query(ctx, commentReadableSQL, list, now)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id ids.ID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out[id] = true
	}
	return out, rows.Err()
}

func commentVisible(ctx context.Context, q db.Querier, id ids.ID, now time.Time) (bool, error) {
	m, err := commentsVisibleAll(ctx, q, []ids.ID{id}, now)
	return m[id], err
}

// NoticeOf builds an event's Notice for the session that asks. q reads
// its appeal.
func NoticeOf(ctx context.Context, q db.Querier, ev *modevents.Event, session ids.ID, now time.Time) (*Notice, error) {
	return noticeOf(ctx, q, ev, session, now, nil, nil)
}

// noticeOf is NoticeOf with the decision's currency (modevents.Current)
// and, for a reversed comment recorded as restored, whether its comment
// row is still readable now already read, or nil to read each.
func noticeOf(ctx context.Context, q db.Querier, ev *modevents.Event, session ids.ID, now time.Time, current, visible *bool) (*Notice, error) {
	n := &Notice{ID: ev.ID, Rev: ev.Rev, Kind: ev.Kind, Phase: ev.Phase, Rule: ev.Rule, At: ev.At.UnixMilli(), ChangedAt: ev.ChangedAt.UnixMilli(),
		Host: ev.Host, State: ev.State, AppealUntil: msp(ev.AppealUntil), Seen: ev.SeenRev >= ev.Rev,
		Toast:   ev.ToastRev == ev.Rev && ev.SeenRev < ev.Rev,
		Claimed: ev.SeenRev >= ev.Rev && ev.SeenBy != nil && *ev.SeenBy == session}
	switch ev.Kind {
	case modevents.KindComment:
		n.Text = ev.Body
		n.Auto = ev.Auto && ev.State == modevents.StateActive && ev.Phase != nil && *ev.Phase == modevents.PhaseHidden
		if ev.State == modevents.StateReversed {
			restored := false
			if needsCommentCheck(ev) {
				if visible == nil {
					v, err := commentVisible(ctx, q, *ev.Comment, now)
					if err != nil {
						return nil, err
					}
					visible = &v
				}
				restored = *visible
			}
			n.Restored = &restored
		}
	case modevents.KindBan:
		n.Basis = ev.Basis
	case modevents.KindReport:
		n.Outcome, n.Rule, n.Phase = ev.Outcome, nil, nil
	}
	if ev.Kind == modevents.KindReport {
		n.Current = true
		return n, nil
	}
	// A toast tells the decision's change as the target stands now. One
	// whose target changed since (the account banned again after an unban
	// the person has not seen, a restored comment held again) is no longer
	// its target's (modevents.Lock's rule): no toast is asked for, and none
	// is claimed, so no app says "open again" to a banned person. The
	// outbox drops its push and email by the same rule.
	if current == nil {
		c, err := modevents.Current(ctx, q, ev.ID)
		if err != nil {
			return nil, err
		}
		current = &c
	}
	n.Current = *current
	if !*current {
		n.Toast, n.Claimed = false, false
	}
	ap, err := modevents.AppealOf(ctx, q, ev.ID, ev.AppealPhase(), false)
	if err != nil {
		return nil, err
	}
	// After a reversal, an appeal that was upheld before is the
	// operator's record only: the entry shows the reversal.
	if ap != nil && !(ev.State == modevents.StateReversed && ap.State == modevents.AppealUpheld) {
		n.Appeal = &Appeal{State: ap.State, At: ap.At.UnixMilli(), AnsweredAt: msp(ap.AnsweredAt), Answer: ap.Code, Note: ap.Note}
	}
	n.CanAppeal = ev.State == modevents.StateActive && !ev.Silent && ap == nil && ev.AppealUntil != nil && now.Before(*ev.AppealUntil)
	return n, nil
}

// listed is the filter of what a person may see: their own, never a
// silent or a retracted entry.
const listed = `account_id = $1 AND NOT silent AND state <> 'retracted'`

// group orders the list (design §6): the standing ban, then entries with
// a waiting appeal, then unseen ones, then the rest. It is judged as of the
// first page ($3): an entry acknowledged or appealed while the person
// scrolls keeps its place, so the pages never repeat one.
const group = `CASE WHEN kind = 'ban' AND state = 'active' THEN 0
	WHEN EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = mod_events.id AND p.state = 'waiting' AND p.at <= $3) THEN 1
	WHEN seen_rev < rev OR seen_at >= $3 THEN 2 ELSE 3 END`

type cursor struct {
	asOf time.Time // the first page's time
	g    int
	at   time.Time
	id   ids.ID
}

func (c cursor) String() string {
	return base64.RawURLEncoding.EncodeToString([]byte(fmt.Sprintf("%d.%d.%d.%s", c.asOf.UnixMicro(), c.g, c.at.UnixMicro(), c.id)))
}

func parseCursor(s string) (*cursor, error) {
	raw, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil {
		return nil, errBadRequest
	}
	parts := strings.SplitN(string(raw), ".", 4)
	if len(parts) != 4 {
		return nil, errBadRequest
	}
	asOf, err0 := strconv.ParseInt(parts[0], 10, 64)
	g, err1 := strconv.Atoi(parts[1])
	micros, err2 := strconv.ParseInt(parts[2], 10, 64)
	id, err3 := ids.Parse(parts[3])
	if err0 != nil || err1 != nil || err2 != nil || err3 != nil || g < 0 || g > 3 {
		return nil, errBadRequest
	}
	// Both times within what a cursor this server wrote can hold (review
	// 80): the epoch to the year 9999, which the database stores too.
	const maxMicros = 253402300799999999
	if asOf < 0 || asOf > maxMicros || micros < 0 || micros > maxMicros {
		return nil, errBadRequest
	}
	return &cursor{asOf: time.UnixMicro(asOf), g: g, at: time.UnixMicro(micros), id: id}, nil
}

func (s *Service) session(r *http.Request) (*auth.Session, error) {
	return s.Auth.Authenticate(r.Context(), r, auth.NeedBanOK)
}

func accountKey(id ids.ID) []byte { return id[:] }

// HandleList is GET /v1/account/notices[?before=<cursor>].
func (s *Service) HandleList(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.session(r)
	if err != nil {
		return err
	}
	ctx := r.Context()
	if err := s.hit(ctx, limRead, sess.Account); err != nil {
		return err
	}
	var after *cursor
	if v := r.URL.Query().Get("before"); v != "" {
		if after, err = parseCursor(v); err != nil {
			return err
		}
	}
	asOf := s.now()
	args := []any{sess.Account, pageSize + 1, asOf}
	where := ""
	if after != nil {
		// Later pages walk the list as it stood at the first: an entry that
		// changed since waits for the next read.
		asOf = after.asOf
		args[2] = asOf
		where = ` AND changed_at <= $3 AND (g > $4 OR (g = $4 AND (changed_at < $5 OR (changed_at = $5 AND id < $6))))`
		args = append(args, after.g, after.at, after.id)
	}
	var out []*Notice
	var next *string
	var unseen int
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		out = []*Notice{}
		next = nil
		unseen = 0
		rows, err := tx.Query(ctx, `SELECT `+modevents.Columns+`, g FROM (SELECT *, `+group+` AS g FROM mod_events WHERE `+listed+`) x
			WHERE true`+where+` ORDER BY g, changed_at DESC, id DESC LIMIT $2`, args...)
		if err != nil {
			return err
		}
		type withG struct {
			ev *modevents.Event
			g  int
		}
		list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (withG, error) {
			var x withG
			ev, err := modevents.Scan(row, &x.g)
			x.ev = ev
			return x, err
		})
		if err != nil {
			return err
		}
		now := s.now()
		if s.afterReadEvents != nil {
			s.afterReadEvents()
		}
		if len(list) > pageSize {
			list = list[:pageSize]
			last := list[pageSize-1]
			c := cursor{asOf: asOf, g: last.g, at: last.ev.ChangedAt, id: last.ev.ID}.String()
			next = &c
		}
		var check []ids.ID
		var checkComments []ids.ID
		for _, x := range list {
			if x.ev.Kind != modevents.KindReport {
				check = append(check, x.ev.ID)
			}
			if needsCommentCheck(x.ev) {
				checkComments = append(checkComments, *x.ev.Comment)
			}
		}
		current, err := modevents.CurrentAll(ctx, tx, check)
		if err != nil {
			return err
		}
		visible, err := commentsVisibleAll(ctx, tx, checkComments, now)
		if err != nil {
			return err
		}
		for _, x := range list {
			var cur *bool
			if x.ev.Kind != modevents.KindReport {
				c := current[x.ev.ID]
				cur = &c
			}
			var vis *bool
			if needsCommentCheck(x.ev) {
				v := visible[*x.ev.Comment]
				vis = &v
			}
			n, err := noticeOf(ctx, tx, x.ev, sess.ID, now, cur, vis)
			if err != nil {
				return err
			}
			out = append(out, n)
		}
		return tx.QueryRow(ctx, `SELECT count(*) FROM mod_events WHERE `+listed+` AND seen_rev < rev`, sess.Account).Scan(&unseen)
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"notices": out, "unseen": unseen, "next": next})
	return nil
}

func pathID(r *http.Request) (ids.ID, error) {
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return id, httpx.ErrNotFound
	}
	return id, nil
}

// own reads one of the caller's listed entries, or nil.
func own(ctx context.Context, q db.Querier, account, id ids.ID, lock bool) (*modevents.Event, error) {
	sql := `SELECT ` + modevents.Columns + ` FROM mod_events WHERE ` + listed + ` AND id = $2`
	if lock {
		sql += ` FOR UPDATE`
	}
	return modevents.Scan(q.QueryRow(ctx, sql, account, id))
}

// HandleOne is GET /v1/account/notices/{id}.
func (s *Service) HandleOne(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.session(r)
	if err != nil {
		return err
	}
	ctx := r.Context()
	if err := s.hit(ctx, limRead, sess.Account); err != nil {
		return err
	}
	id, err := pathID(r)
	if err != nil {
		return err
	}
	var n *Notice
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		n = nil
		ev, err := own(ctx, tx, sess.Account, id, false)
		if err != nil {
			return err
		}
		if ev == nil {
			return httpx.ErrNotFound
		}
		now := s.now()
		if s.afterReadEvents != nil {
			s.afterReadEvents()
		}
		n, err = NoticeOf(ctx, tx, ev, sess.ID, now)
		return err
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"notice": n})
	return nil
}

// lockAccount takes the account's row lock, first in the notices routes'
// transactions (design §6's order), as Delete Account and a ban do.
// hit counts one call of the account's (rule keyed by its id) under a key
// share lock on its row: Delete Account, which locks the row, either waits
// for it and then deletes the count, or goes first and the call is refused.
// No count outlives the account. A call over the limit is counted too, as
// ratelimit.Hit counts it, and refused once the count is stored.
func (s *Service) hit(ctx context.Context, rule ratelimit.Rule, account ids.ID) error {
	var refused error
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		refused = nil
		var one int
		err := tx.QueryRow(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, account).Scan(&one)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrSessionInvalid
		}
		if err != nil {
			return err
		}
		err = ratelimit.Hit(ctx, tx, s.now(), rule, accountKey(account))
		var e *httpx.Error
		if errors.As(err, &e) && e.Code == "rate_limited" {
			refused = err
			return nil
		}
		return err
	})
	if err != nil {
		return err
	}
	return refused
}

func lockAccount(ctx context.Context, tx pgx.Tx, id ids.ID) (bool, error) {
	var one int
	err := tx.QueryRow(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, id).Scan(&one)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

// HandleSeen is POST /v1/account/notices/seen {"seen": [{"id", "rev"}]}:
// the app says it is about to show these entries at these revisions. Only
// a revision equal to the entry's counts: it marks it seen and, the first
// time the current decision is shown, starts its appeal window. An older
// revision changes nothing; a higher one refuses the whole call.
func (s *Service) HandleSeen(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.session(r)
	if err != nil {
		return err
	}
	ctx := r.Context()
	if err := s.hit(ctx, limSeen, sess.Account); err != nil {
		return err
	}
	var req struct {
		Seen []struct {
			ID  *ids.ID `json:"id"`
			Rev *int    `json:"rev"`
		} `json:"seen"`
	}
	if err := httpx.Body(w, r, bodyLimit, &req); err != nil {
		if errors.Is(err, httpx.ErrTooLarge) {
			return err
		}
		return errBadRequest
	}
	if len(req.Seen) == 0 || len(req.Seen) > seenMax {
		return errBadRequest
	}
	want := map[ids.ID]int{}
	var order []ids.ID
	for _, x := range req.Seen {
		if x.ID == nil || x.Rev == nil || *x.Rev < 1 {
			return errBadRequest
		}
		if old, dup := want[*x.ID]; !dup {
			order = append(order, *x.ID)
		} else if old > *x.Rev {
			continue
		}
		want[*x.ID] = *x.Rev
	}
	var out []*Notice
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		out = []*Notice{}
		now := s.now()
		if ok, err := lockAccount(ctx, tx, sess.Account); err != nil || !ok {
			if err == nil {
				err = httpx.ErrSessionInvalid
			}
			return err
		}
		// Under the account's lock, the session again (wire §3): one signed
		// out or moved while the request was on its way changes nothing.
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		list, err := modevents.ScanAll(tx.Query(ctx, `SELECT `+modevents.Columns+` FROM mod_events WHERE `+listed+` AND id = ANY($2)
			ORDER BY id FOR UPDATE`, sess.Account, order))
		if err != nil {
			return err
		}
		// Again after the decisions' locks, which a send may have held
		// (review 78, as HandleAppeal): the session and the window's start
		// at the moment the acknowledgment acts.
		now = s.now()
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		byID := map[ids.ID]*modevents.Event{}
		for _, ev := range list {
			if want[ev.ID] > ev.Rev {
				return httpx.E(http.StatusBadRequest, "bad_request", "a revision above the entry's")
			}
			byID[ev.ID] = ev
		}
		// Whether each decision is its target's, read once under its lock:
		// the claim recorded below and the answer's claimed agree.
		var check []ids.ID
		var checkComments []ids.ID
		for _, ev := range list {
			if ev.Kind != modevents.KindReport {
				check = append(check, ev.ID)
			}
			if needsCommentCheck(ev) {
				checkComments = append(checkComments, *ev.Comment)
			}
		}
		current, err := modevents.CurrentAll(ctx, tx, check)
		if err != nil {
			return err
		}
		visible, err := commentsVisibleAll(ctx, tx, checkComments, now)
		if err != nil {
			return err
		}
		for _, ev := range list {
			if ev.Kind == modevents.KindReport {
				current[ev.ID] = true
			}
		}
		for _, ev := range list {
			if want[ev.ID] != ev.Rev {
				continue
			}
			firstAck := ev.SeenRev < ev.Rev
			ev.SeenRev = max(ev.SeenRev, ev.Rev)
			if firstAck {
				// Only an acknowledgment of a decision that is its target's
				// claims its toast. One that is not counts the entry seen and
				// claims nothing (seen_by stays empty): if the backfill takes
				// the decision as it stands (adopt), its toast is owed again.
				ev.SeenBy = nil
				if current[ev.ID] {
					ev.SeenBy = &sess.ID
				}
			}
			// The window starts at the first acknowledgment of the decision
			// as its target's: one that claims nothing starts none (if the
			// backfill takes the decision as it stands, it is a new
			// revision, shown and acknowledged again).
			if ev.ShownAt == nil && current[ev.ID] && ev.State == modevents.StateActive && ev.Kind != modevents.KindReport && !ev.Silent {
				until := now.Add(modevents.AppealWindow)
				ev.ShownAt, ev.AppealUntil = &now, &until
			}
			if !firstAck {
				continue // already acknowledged: nothing changes, the pages keep their order
			}
			if _, err := tx.Exec(ctx, `UPDATE mod_events SET seen_rev = $2, shown_at = $3, appeal_until = $4, seen_at = $5, seen_by = $6 WHERE id = $1`,
				ev.ID, ev.SeenRev, ev.ShownAt, ev.AppealUntil, now, ev.SeenBy); err != nil {
				return err
			}
		}
		for _, id := range order {
			ev := byID[id]
			if ev == nil {
				continue
			}
			c := current[id]
			var vis *bool
			if needsCommentCheck(ev) {
				v := visible[*ev.Comment]
				vis = &v
			}
			n, err := noticeOf(ctx, tx, ev, sess.ID, now, &c, vis)
			if err != nil {
				return err
			}
			out = append(out, n)
		}
		return nil
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"notices": out})
	return nil
}

// CleanAppeal is design §7's rule for an appeal's text: line breaks become
// spaces, control, format and bidi characters are dropped, the ends are
// trimmed; then 10 to 1,000 characters and at most 4,000 bytes.
func CleanAppeal(raw string) (string, bool) {
	t := modevents.CleanText(raw)
	n := utf8.RuneCountInString(t)
	return t, n >= appealMinChars && n <= appealMaxChars && len(t) <= appealMaxBytes
}

func conflict(code string, n *Notice) error {
	return httpx.E(http.StatusConflict, code, code).With("notice", n)
}

// HandleAppeal is POST /v1/account/notices/{id}/appeal {"text", "phase",
// "rev"}: one appeal per decision (A1).
func (s *Service) HandleAppeal(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.session(r)
	if err != nil {
		return err
	}
	ctx := r.Context()
	// Every call, refused or not, counts as a read, before anything else is
	// looked at: a malformed or refused request repeated (a stale revision,
	// a bad body) is bounded too, as on the other routes. The appeal limits
	// below count only an appeal that is stored.
	if err := s.hit(ctx, limRead, sess.Account); err != nil {
		return err
	}
	id, err := pathID(r)
	if err != nil {
		return err
	}
	var req struct {
		Text  *string `json:"text"`
		Phase *string `json:"phase"`
		Rev   *int    `json:"rev"`
	}
	if err := httpx.Body(w, r, bodyLimit, &req); err != nil {
		if errors.Is(err, httpx.ErrTooLarge) {
			return err
		}
		return errBadRequest
	}
	if req.Text == nil || req.Phase == nil || req.Rev == nil || *req.Rev < 1 {
		return errBadRequest
	}
	switch *req.Phase {
	case modevents.PhaseHidden, modevents.PhaseRemoved, modevents.PhaseBan:
	default:
		return errBadRequest
	}
	text, ok := CleanAppeal(*req.Text)
	if !ok {
		return errBadRequest
	}
	addr := ratelimit.AddressKey(s.RateKey, httpx.ClientAddr(r))
	var out *Notice
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if ok, err := lockAccount(ctx, tx, sess.Account); err != nil || !ok {
			if err == nil {
				err = httpx.ErrSessionInvalid
			}
			return err
		}
		// The time is read once the locks are held: a request that waited
		// for them past the session's end or the appeal window is judged at
		// the moment it acts, not when it arrived.
		now := s.now()
		// Under the account's lock, the session again (wire §3): one signed
		// out or moved while the request was on its way changes nothing.
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		ev, err := own(ctx, tx, sess.Account, id, true)
		if err != nil {
			return err
		}
		// Again after the decision's lock, which a send may have held: the
		// session and every check below at the moment the appeal acts.
		now = s.now()
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		if ev == nil || ev.Kind == modevents.KindReport {
			return httpx.ErrNotFound
		}
		n, err := NoticeOf(ctx, tx, ev, sess.ID, now)
		if err != nil {
			return err
		}
		if ev.AppealPhase() != *req.Phase || ev.Rev != *req.Rev {
			return conflict("changed", n)
		}
		if ap, err := modevents.AppealOf(ctx, tx, ev.ID, ev.AppealPhase(), true); err != nil {
			return err
		} else if ap != nil {
			return conflict("appeal_exists", n)
		}
		if ev.State != modevents.StateActive || ev.AppealUntil == nil || !now.Before(*ev.AppealUntil) {
			return conflict("appeal_closed", n)
		}
		// The one rule of every action on a decision (modevents.Lock): an
		// active decision whose target the previous build changed since (a
		// ban it lifted and replaced during the deploy overlap) takes no
		// appeal until the backfill decides again: 409 moved with the entry,
		// a code the app does not know, so it keeps the words and offers Try
		// Again (not a 5xx: an expected refusal must not count toward the
		// server's failure rate). Checked last, so the answers above (a newer
		// revision, an appeal already sent, a closed window) stay as they
		// are: a decision no longer active is never decided again.
		if _, err := modevents.Lock(ctx, tx, ev.ID); errors.Is(err, modevents.ErrMoved) {
			return conflict("moved", n)
		} else if err != nil {
			return err
		}
		// The limits count only an appeal that is stored: a refusal above or
		// a rollback counts nothing.
		if err := ratelimit.Reserve(ctx, tx, now, limAppealAccount, accountKey(sess.Account)); err != nil {
			return err
		}
		if sess.Device != nil {
			if err := ratelimit.Reserve(ctx, tx, now, limAppealDevice, sess.Device[:]); err != nil {
				return err
			}
		}
		if err := ratelimit.Reserve(ctx, tx, now, limAppealAddr, addr); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO mod_appeals (event_id, phase, account_id, text, at, state) VALUES ($1, $2, $3, $4, $5, 'waiting')`,
			ev.ID, ev.AppealPhase(), sess.Account, text, now); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE mod_events SET changed_at = $2 WHERE id = $1`, ev.ID, now); err != nil {
			return err
		}
		ev.ChangedAt = now
		cur := true
		out, err = noticeOf(ctx, tx, ev, sess.ID, now, &cur, nil)
		return err
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"notice": out})
	return nil
}
