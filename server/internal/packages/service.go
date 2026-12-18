package packages

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"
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

// The limits of wire §16b.
const (
	// StatusMax is the most codes one status request asks about.
	StatusMax = 20
	// ForgetMax is the most codes one forget names.
	ForgetMax = 100
	// CodesPerHour is codes asked an hour per account, cached answers too.
	CodesPerHour = 600
	// NewPerDay is codes the server was not tracking, a UTC day per account.
	NewPerDay = 50
	// ForgetPerHour is codes forgotten an hour per account.
	ForgetPerHour = 600
	// DefaultDailyBudget is PLAIN_PACKAGES_DAILY_BUDGET's default: new codes a
	// UTC day for everyone.
	DefaultDailyBudget = 500
	// The retention of wire §16b "What the server keeps".
	KeepDelivered = 7 * 24 * time.Hour
	KeepIdle      = 14 * 24 * time.Hour
	KeepMax       = 60 * 24 * time.Hour
	// GiveUp: a row whose aggregator tracking could not be stopped for this
	// long after registration is deleted anyway (the aggregator ends idle
	// trackings by itself).
	GiveUp = 90 * 24 * time.Hour
	// UnavailableRetry is retry_after_s of an unavailable entry, and the
	// refresh_after_s of a stale answer served because the aggregator failed.
	UnavailableRetry = 300
	// workers bounds the aggregator calls one request runs at once.
	workers = 4
	// callBudget bounds one request's aggregator work.
	callBudget = 25 * time.Second
	bodyLimit  = 16 << 10
)

// Service holds the package status endpoints and the sweep.
type Service struct {
	Pool     *pgxpool.Pool
	Clock    clock.Clock
	Auth     *auth.Service
	Provider Provider
	// RateKey is PLAIN_RATE_KEY; the code hash key is derived from it.
	RateKey []byte
	// DailyBudget is new codes a UTC day for everyone; 0 is the default.
	DailyBudget int
}

// CodeKey is the stored key of a code: HMAC-SHA256 under a key derived from
// the rate key, so a database copy alone can't test guessed codes.
func CodeKey(rateKey []byte, code string) []byte {
	k := hmac.New(sha256.New, rateKey)
	k.Write([]byte("plain.packages.code-key.v1"))
	m := hmac.New(sha256.New, k.Sum(nil))
	m.Write([]byte(code))
	return m.Sum(nil)
}

// ValidCode is wire §16b's code rule: 6 to 40 uppercase ASCII letters and digits.
func ValidCode(s string) bool {
	if len(s) < 6 || len(s) > 40 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// stored is a row's entry: the answer without the code and the times.
type stored struct {
	Status      Status  `json:"status"`
	Carrier     *string `json:"carrier"`
	CarrierName *string `json:"carrier_name"`
	TrackingURL *string `json:"tracking_url"`
	LastEvent   *Event  `json:"last_event"`
	ETA         *ETA    `json:"estimated_delivery"`
}

// Entry is one answered package (wire §16b "A package entry").
type Entry struct {
	Code string `json:"code"`
	stored
	UpdatedAt     int64 `json:"updated_at"`
	CheckedAt     int64 `json:"checked_at"`
	RefreshAfterS int   `json:"refresh_after_s"`
}

// MarshalJSON flattens the embedded entry.
func (e Entry) MarshalJSON() ([]byte, error) {
	return json.Marshal(struct {
		Code          string  `json:"code"`
		Status        Status  `json:"status"`
		Carrier       *string `json:"carrier"`
		CarrierName   *string `json:"carrier_name"`
		TrackingURL   *string `json:"tracking_url"`
		LastEvent     *Event  `json:"last_event"`
		ETA           *ETA    `json:"estimated_delivery"`
		UpdatedAt     int64   `json:"updated_at"`
		CheckedAt     int64   `json:"checked_at"`
		RefreshAfterS int     `json:"refresh_after_s"`
	}{e.Code, e.Status, e.Carrier, e.CarrierName, e.TrackingURL, e.LastEvent, e.ETA, e.UpdatedAt, e.CheckedAt, e.RefreshAfterS})
}

// Failed is an entry the server could not answer.
type Failed struct {
	Code        string `json:"code"`
	Error       string `json:"error"`
	RetryAfterS int    `json:"retry_after_s"`
}

func opt(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func storedOf(r Result) stored {
	return stored{Status: r.Status, Carrier: opt(r.Carrier), CarrierName: opt(r.CarrierName),
		TrackingURL: opt(r.TrackingURL), LastEvent: r.Last, ETA: r.ETA}
}

// row is a package_status row.
type row struct {
	provider    string
	trackingID  string
	entry       stored
	checkedAt   time.Time
	updatedAt   time.Time
	stopPending bool
}

func (s *Service) budget() int {
	if s.DailyBudget > 0 {
		return s.DailyBudget
	}
	return DefaultDailyBudget
}

// guard takes the account's account_guard row, which ratelimit.Count needs.
func guard(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account)
	return err
}

// count applies the account's limits in one transaction, before any
// aggregator work, so a refused request costs nothing.
func (s *Service) count(ctx context.Context, account ids.ID, now time.Time, counts ...limit) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := guard(ctx, tx, account); err != nil {
			return err
		}
		for _, c := range counts {
			if c.n == 0 {
				continue
			}
			if err := ratelimit.Count(ctx, tx, now, account, c.kind, c.limit, c.n, c.w); err != nil {
				return err
			}
		}
		return nil
	})
}

// limit is one account counter of wire §16b "Limits".
type limit struct {
	kind  string
	limit int
	n     int
	w     ratelimit.Window
}

// freshFor is how long an entry is served from the cache.
func freshFor(e stored) time.Duration { return freshness(e.Status, e.LastEvent != nil) }

// refreshAfter is the app's wait: what is left of the entry's freshness,
// at least a minute; 0 for a final entry.
func refreshAfter(e stored, checked, now time.Time) int {
	f := freshFor(e)
	if f == 0 {
		return 0
	}
	left := checked.Add(f).Sub(now)
	if left < time.Minute {
		left = time.Minute
	}
	return int(left / time.Second)
}

// HandleStatus is POST /v1/packages/status (wire §16b).
func (s *Service) HandleStatus(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedAccount)
	if err != nil {
		return err
	}
	var body struct {
		Packages []struct {
			Code    string `json:"code"`
			Carrier string `json:"carrier"`
		} `json:"packages"`
	}
	if err := httpx.Body(w, r, bodyLimit, &body); err != nil {
		return err
	}
	n := len(body.Packages)
	if n == 0 || n > StatusMax {
		return httpx.ErrMalformed
	}
	keys := make([][]byte, n)
	seen := make(map[string]bool, n)
	for i, p := range body.Packages {
		if !ValidCode(p.Code) || len(p.Carrier) > 32 || seen[p.Code] {
			return httpx.ErrMalformed
		}
		seen[p.Code] = true
		keys[i] = CodeKey(s.RateKey, p.Code)
	}
	now := s.Clock.Now()
	rows, err := s.read(ctx, keys)
	if err != nil {
		return err
	}
	name := s.Provider.Name()
	misses := 0
	for i := range keys {
		if rw, ok := rows[string(keys[i])]; !ok || rw.provider != name || rw.stopPending {
			misses++
		}
	}
	if err := s.count(ctx, sess.Account, now,
		limit{"packages_codes", CodesPerHour, n, ratelimit.Hour},
		limit{"packages_new", NewPerDay, misses, ratelimit.Day}); err != nil {
		return err
	}
	out := make([]any, n)
	var hits [][]byte
	callCtx, cancel := context.WithTimeout(ctx, callBudget)
	defer cancel()
	var wg sync.WaitGroup
	sem := make(chan struct{}, workers)
	var mu sync.Mutex
	var firstErr error
	for i, p := range body.Packages {
		rw, ok := rows[string(keys[i])]
		if ok && rw.provider == name && !rw.stopPending && (freshFor(rw.entry) == 0 || now.Before(rw.checkedAt.Add(freshFor(rw.entry)))) {
			out[i] = Entry{Code: p.Code, stored: rw.entry, UpdatedAt: rw.updatedAt.UnixMilli(),
				CheckedAt: rw.checkedAt.UnixMilli(), RefreshAfterS: refreshAfter(rw.entry, rw.checkedAt, now)}
			hits = append(hits, keys[i])
			continue
		}
		var prev *row
		if ok {
			prev = &rw
		}
		wg.Add(1)
		go func(i int, code, carrier string, key []byte, prev *row) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			v, err := s.answer(callCtx, now, code, carrier, key, prev)
			mu.Lock()
			defer mu.Unlock()
			if err != nil && firstErr == nil {
				firstErr = err
			}
			out[i] = v
		}(i, p.Code, p.Carrier, keys[i], prev)
	}
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	if len(hits) > 0 {
		if _, err := s.Pool.Exec(ctx, `UPDATE package_status SET asked_at = $2 WHERE key = ANY($1) AND asked_at < $2`, hits, now); err != nil {
			return err
		}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"packages": out})
	return nil
}

func (s *Service) read(ctx context.Context, keys [][]byte) (map[string]row, error) {
	rs, err := s.Pool.Query(ctx, `SELECT key, provider, tracking_id, entry, checked_at, updated_at, stop_pending
		FROM package_status WHERE key = ANY($1)`, keys)
	if err != nil {
		return nil, err
	}
	defer rs.Close()
	out := make(map[string]row, len(keys))
	for rs.Next() {
		var key, entry []byte
		var rw row
		if err := rs.Scan(&key, &rw.provider, &rw.trackingID, &entry, &rw.checkedAt, &rw.updatedAt, &rw.stopPending); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(entry, &rw.entry); err != nil || !Known(rw.entry.Status) {
			// A row this build can't read is a miss: asked again.
			rw.stopPending = true
		}
		out[string(key)] = rw
	}
	return out, rs.Err()
}

// answer refreshes a stale row or registers a new code. Aggregator failures
// become entries (unavailable, quota); only database errors are returned.
func (s *Service) answer(ctx context.Context, now time.Time, code, carrier string, key []byte, prev *row) (any, error) {
	name := s.Provider.Name()
	if prev != nil && prev.provider == name && !prev.stopPending && prev.trackingID != "" {
		res, err := s.Provider.Get(ctx, prev.trackingID)
		switch {
		case err == nil:
			return s.save(ctx, now, code, key, res, prev, false)
		case errors.Is(err, ErrGone):
			// The aggregator dropped it: register again below.
		default:
			// Serve what the cache has, and ask again soon.
			return Entry{Code: code, stored: prev.entry, UpdatedAt: prev.updatedAt.UnixMilli(),
				CheckedAt: prev.checkedAt.UnixMilli(), RefreshAfterS: UnavailableRetry}, nil
		}
	}
	ok, retry, err := ratelimit.Take(ctx, s.Pool, now, ids.ID{}, "packages_budget", "", s.budget(), ratelimit.Day)
	if err != nil {
		return nil, err
	}
	if !ok {
		return Failed{Code: code, Error: "quota", RetryAfterS: retry}, nil
	}
	res, err := s.Provider.Register(ctx, code, carrier)
	if err != nil {
		return Failed{Code: code, Error: "unavailable", RetryAfterS: UnavailableRetry}, nil
	}
	if prev != nil && prev.provider != name {
		prev = nil // another provider's row: its history says nothing here
	}
	return s.save(ctx, now, code, key, res, prev, true)
}

// save writes the row and answers the entry.
func (s *Service) save(ctx context.Context, now time.Time, code string, key []byte, res Result, prev *row, registered bool) (any, error) {
	if !Known(res.Status) {
		res.Status = Pending
	}
	e := storedOf(res)
	if prev != nil && e.Carrier == nil {
		e.Carrier, e.CarrierName = prev.entry.Carrier, prev.entry.CarrierName
	}
	updated := now
	if prev != nil && prev.entry.Status == e.Status && !prev.updatedAt.IsZero() {
		updated = prev.updatedAt
	}
	var delivered *time.Time
	if e.Status == Delivered {
		delivered = &now
	}
	raw, err := json.Marshal(e)
	if err != nil {
		return nil, err
	}
	if registered {
		_, err = s.Pool.Exec(ctx, `INSERT INTO package_status
			(key, provider, tracking_id, status, entry, registered_at, asked_at, checked_at, updated_at, delivered_at)
			VALUES ($1, $2, $3, $4, $5, $6, $6, $6, $7, $8)
			ON CONFLICT (key) DO UPDATE SET provider = EXCLUDED.provider, tracking_id = EXCLUDED.tracking_id,
				status = EXCLUDED.status, entry = EXCLUDED.entry, registered_at = EXCLUDED.registered_at,
				asked_at = EXCLUDED.asked_at, checked_at = EXCLUDED.checked_at, updated_at = EXCLUDED.updated_at,
				delivered_at = EXCLUDED.delivered_at, stop_pending = false`,
			key, s.Provider.Name(), res.ID, string(e.Status), raw, now, updated, delivered)
	} else {
		_, err = s.Pool.Exec(ctx, `UPDATE package_status SET status = $2, entry = $3, asked_at = $4, checked_at = $4,
			updated_at = $5, delivered_at = coalesce(delivered_at, $6) WHERE key = $1`,
			key, string(e.Status), raw, now, updated, delivered)
	}
	if err != nil {
		return nil, err
	}
	return Entry{Code: code, stored: e, UpdatedAt: updated.UnixMilli(), CheckedAt: now.UnixMilli(),
		RefreshAfterS: refreshAfter(e, now, now)}, nil
}

// HandleForget is POST /v1/packages/forget (wire §16b): stop tracking each
// code now, whoever asked for it.
func (s *Service) HandleForget(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedAccount)
	if err != nil {
		return err
	}
	var body struct {
		Codes []string `json:"codes"`
	}
	if err := httpx.Body(w, r, bodyLimit, &body); err != nil {
		return err
	}
	n := len(body.Codes)
	if n == 0 || n > ForgetMax {
		return httpx.ErrMalformed
	}
	keys := make([][]byte, n)
	seen := make(map[string]bool, n)
	for i, c := range body.Codes {
		if !ValidCode(c) || seen[c] {
			return httpx.ErrMalformed
		}
		seen[c] = true
		keys[i] = CodeKey(s.RateKey, c)
	}
	if err := s.count(ctx, sess.Account, s.Clock.Now(), limit{"packages_forget", ForgetPerHour, n, ratelimit.Hour}); err != nil {
		return err
	}
	// Mark first: the entry is gone at once, and a stop that fails is
	// tried again by the sweep.
	rs, err := s.Pool.Query(ctx, `UPDATE package_status SET stop_pending = true, entry = '{}'::jsonb, status = 'forgotten'
		WHERE key = ANY($1) RETURNING key, provider, tracking_id`, keys)
	if err != nil {
		return err
	}
	type target struct {
		key          []byte
		provider, id string
	}
	var ts []target
	for rs.Next() {
		var t target
		if err := rs.Scan(&t.key, &t.provider, &t.id); err != nil {
			rs.Close()
			return err
		}
		ts = append(ts, t)
	}
	rs.Close()
	if err := rs.Err(); err != nil {
		return err
	}
	callCtx, cancel := context.WithTimeout(ctx, callBudget)
	defer cancel()
	for _, t := range ts {
		if err := s.stop(callCtx, t.provider, t.id); err != nil {
			continue // stop_pending stays: the sweep retries
		}
		if _, err := s.Pool.Exec(ctx, `DELETE FROM package_status WHERE key = $1 AND stop_pending`, t.key); err != nil {
			return err
		}
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// stop ends a row's tracking at the aggregator. A row of another provider,
// or with no tracking, has nothing this build can stop.
func (s *Service) stop(ctx context.Context, provider, id string) error {
	if id == "" || provider != s.Provider.Name() {
		return nil
	}
	return s.Provider.Stop(ctx, id)
}

// Sweep is the packages_sweep job (wire §16b "What the server keeps"):
// every row past its life has its aggregator tracking stopped and is deleted.
func (s *Service) Sweep(ctx context.Context) error {
	now := s.Clock.Now()
	for {
		rs, err := s.Pool.Query(ctx, `SELECT key, provider, tracking_id, registered_at FROM package_status
			WHERE stop_pending OR delivered_at < $1 OR asked_at < $2 OR registered_at < $3
			ORDER BY registered_at LIMIT 200`,
			now.Add(-KeepDelivered), now.Add(-KeepIdle), now.Add(-KeepMax))
		if err != nil {
			return err
		}
		type target struct {
			key          []byte
			provider, id string
			registered   time.Time
		}
		var ts []target
		for rs.Next() {
			var t target
			if err := rs.Scan(&t.key, &t.provider, &t.id, &t.registered); err != nil {
				rs.Close()
				return err
			}
			ts = append(ts, t)
		}
		rs.Close()
		if err := rs.Err(); err != nil {
			return err
		}
		done := 0
		for _, t := range ts {
			callCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
			err := s.stop(callCtx, t.provider, t.id)
			cancel()
			if err != nil && now.Sub(t.registered) < GiveUp {
				// Keep it marked, entry cleared; the next run tries again.
				if _, err := s.Pool.Exec(ctx, `UPDATE package_status SET stop_pending = true, entry = '{}'::jsonb,
					status = 'forgotten', asked_at = $2 WHERE key = $1`, t.key, now); err != nil {
					return err
				}
				continue
			}
			if _, err := s.Pool.Exec(ctx, `DELETE FROM package_status WHERE key = $1 AND tracking_id = $2`, t.key, t.id); err != nil {
				return err
			}
			done++
		}
		if len(ts) < 200 || done == 0 {
			return nil
		}
	}
}
