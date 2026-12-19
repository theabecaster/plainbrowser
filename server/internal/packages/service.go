package packages

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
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

	locks keyLocks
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
	// unreadable: an entry this build can't read, asked again.
	unreadable bool
}

// usable reports whether the row answers for provider name.
func (rw *row) usable(name string) bool {
	return rw != nil && rw.provider == name && !rw.stopPending && !rw.unreadable
}

// codeMark stands for the code in a stored entry: a carrier's link or
// words may hold the code, and the row must not (wire §16b). The answer
// puts the asked code back. U+E000 is a private-use character no carrier
// writes.
const codeMark = "\ue000"

// scrub replaces the code, in any case, with codeMark.
func scrub(v, code string) string {
	if v == "" {
		return v
	}
	lv, lc := strings.ToLower(v), strings.ToLower(code)
	if !strings.Contains(lv, lc) {
		return v
	}
	var b strings.Builder
	for {
		j := strings.Index(lv, lc)
		if j < 0 {
			b.WriteString(v)
			return b.String()
		}
		b.WriteString(v[:j])
		b.WriteString(codeMark)
		v, lv = v[j+len(code):], lv[j+len(code):]
	}
}

// scrubbed is e with every copy of code replaced by codeMark.
func scrubbed(e stored, code string) stored {
	sp := func(p *string) *string {
		if p == nil {
			return nil
		}
		v := scrub(*p, code)
		return &v
	}
	e.TrackingURL = sp(e.TrackingURL)
	e.Carrier, e.CarrierName = sp(e.Carrier), sp(e.CarrierName)
	if e.LastEvent != nil {
		ev := *e.LastEvent
		ev.Text = scrub(ev.Text, code)
		ev.Place = sp(ev.Place)
		e.LastEvent = &ev
	}
	return e
}

// restored is a stored entry with the asked code put back.
func restored(e stored, code string) stored {
	sp := func(p *string) *string {
		if p == nil {
			return nil
		}
		v := strings.ReplaceAll(*p, codeMark, code)
		return &v
	}
	e.TrackingURL = sp(e.TrackingURL)
	e.Carrier, e.CarrierName = sp(e.Carrier), sp(e.CarrierName)
	if e.LastEvent != nil {
		ev := *e.LastEvent
		ev.Text = strings.ReplaceAll(ev.Text, codeMark, code)
		ev.Place = sp(ev.Place)
		e.LastEvent = &ev
	}
	return e
}

// keyLocks serializes the work on one code in this process (the service
// runs one replica; operations 9.7): one registration per code, and
// forget, refresh and sweep never cross. Across a deploy's overlap two
// processes may each register a code once; AfterShip answers the second
// with the first's tracking (4003).
type keyLocks struct {
	mu sync.Mutex
	m  map[string]*keyLock
}

type keyLock struct {
	sync.Mutex
	n int
}

func (k *keyLocks) lock(key []byte) func() {
	k.mu.Lock()
	if k.m == nil {
		k.m = map[string]*keyLock{}
	}
	l := k.m[string(key)]
	if l == nil {
		l = &keyLock{}
		k.m[string(key)] = l
	}
	l.n++
	k.mu.Unlock()
	l.Lock()
	return func() {
		l.Unlock()
		k.mu.Lock()
		if l.n--; l.n == 0 {
			delete(k.m, string(key))
		}
		k.mu.Unlock()
	}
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
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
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
	// New codes: every code that would need a registration (no usable row,
	// or a cached not_found with nothing registered).
	name := s.Provider.Name()
	misses := 0
	for i := range keys {
		if rw, ok := rows[string(keys[i])]; !ok || !rw.usable(name) || (rw.trackingID == "" && !s.fresh(rw, now)) {
			misses++
		}
	}
	if err := s.count(ctx, sess.Account, now,
		limit{"packages_codes", CodesPerHour, n, ratelimit.Hour},
		limit{"packages_new", NewPerDay, misses, ratelimit.Day}); err != nil {
		return err
	}
	out := make([]any, n)
	callCtx, cancel := context.WithTimeout(ctx, callBudget)
	defer cancel()
	var wg sync.WaitGroup
	sem := make(chan struct{}, workers)
	var mu sync.Mutex
	var firstErr error
	for i, p := range body.Packages {
		wg.Add(1)
		go func(i int, code, carrier string, key []byte) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			v, err := s.one(ctx, callCtx, now, code, carrier, key)
			mu.Lock()
			defer mu.Unlock()
			if err != nil && firstErr == nil {
				firstErr = err
			}
			out[i] = v
		}(i, p.Code, p.Carrier, keys[i])
	}
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"packages": out})
	return nil
}

// fresh reports whether a usable row still answers from the cache.
func (s *Service) fresh(rw row, now time.Time) bool {
	f := freshFor(rw.entry)
	return f == 0 || now.Before(rw.checkedAt.Add(f))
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
			rw.unreadable = true
		}
		out[string(key)] = rw
	}
	return out, rs.Err()
}

// one answers one code under its lock: from the cache, by a refresh, or by
// a registration. Aggregator failures become entries (unavailable, quota);
// only database errors are returned. ctx is the request's; callCtx bounds
// the aggregator calls.
func (s *Service) one(ctx, callCtx context.Context, now time.Time, code, carrier string, key []byte) (any, error) {
	unlock := s.locks.lock(key)
	defer unlock()
	unavailable := Failed{Code: code, Error: "unavailable", RetryAfterS: UnavailableRetry}
	rows, err := s.read(ctx, [][]byte{key})
	if err != nil {
		return nil, err
	}
	var prev *row
	if rw, ok := rows[string(key)]; ok {
		prev = &rw
	}
	name := s.Provider.Name()
	if prev.usable(name) && s.fresh(*prev, now) {
		if _, err := s.Pool.Exec(ctx, `UPDATE package_status SET asked_at = $2 WHERE key = $1 AND asked_at < $2`, key, now); err != nil {
			return nil, err
		}
		return s.entry(code, prev.entry, prev.updatedAt, prev.checkedAt, refreshAfter(prev.entry, prev.checkedAt, now)), nil
	}
	if callCtx.Err() != nil {
		return unavailable, nil
	}
	if prev.usable(name) && prev.trackingID != "" {
		res, err := s.Provider.Get(callCtx, prev.trackingID, code)
		switch {
		case err == nil:
			return s.save(ctx, now, code, key, res, prev, false)
		case errors.Is(err, ErrGone):
			// The aggregator dropped it: register again below.
		default:
			// Serve what the cache has, and ask again soon.
			return s.entry(code, prev.entry, prev.updatedAt, prev.checkedAt, UnavailableRetry), nil
		}
	}
	if _, none := s.Provider.(Unconfigured); none {
		return unavailable, nil
	}
	// A forgotten row whose stop failed: stop it first, so its id is
	// never lost under a new registration.
	if prev != nil && prev.stopPending && prev.trackingID != "" {
		if err := s.stop(callCtx, prev.provider, prev.trackingID, code); err != nil {
			return unavailable, nil
		}
	}
	ok, retry, err := ratelimit.Take(ctx, s.Pool, now, ids.ID{}, "packages_budget", "", s.budget(), ratelimit.Day)
	if err != nil {
		return nil, err
	}
	if !ok {
		return Failed{Code: code, Error: "quota", RetryAfterS: retry}, nil
	}
	res, err := s.Provider.Register(callCtx, code, carrier)
	if err != nil {
		return unavailable, nil
	}
	if prev != nil && !prev.usable(name) {
		prev = nil // another provider's or a forgotten row: its history says nothing here
	}
	// The registration happened: record it even if the request went away,
	// and stop it if it can't be recorded, so no tracking is left behind.
	saveCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	v, err := s.save(saveCtx, now, code, key, res, prev, true)
	if err != nil && res.ID != "" {
		_ = s.Provider.Stop(saveCtx, res.ID, code)
	}
	return v, err
}

// entry is the answer of a stored entry for the asked code.
func (s *Service) entry(code string, e stored, updated, checked time.Time, refresh int) Entry {
	return Entry{Code: code, stored: restored(e, code), UpdatedAt: updated.UnixMilli(),
		CheckedAt: checked.UnixMilli(), RefreshAfterS: refresh}
}

// save writes the row (with the code scrubbed out) and answers the entry.
func (s *Service) save(ctx context.Context, now time.Time, code string, key []byte, res Result, prev *row, registered bool) (any, error) {
	if !Known(res.Status) {
		res.Status = Pending
	}
	carrier := res.Carrier
	if carrier == "" && prev != nil && prev.entry.Carrier != nil {
		carrier = *prev.entry.Carrier
	}
	// Only the carrier's own page, never an aggregator's (owner, 2026-12-18).
	res.TrackingURL = carrierURL(carrier, res.TrackingURL)
	e := scrubbed(storedOf(res), code)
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
	return s.entry(code, e, updated, now, refreshAfter(e, now, now)), nil
}

// HandleForget is POST /v1/packages/forget (wire §16b): stop tracking each
// code now, whoever asked for it.
func (s *Service) HandleForget(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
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
	callCtx, cancel := context.WithTimeout(ctx, callBudget)
	defer cancel()
	if !s.forgetAll(ctx, callCtx, keys, body.Codes) {
		// Entries are cleared; the stops that failed wait for the app's
		// next forget (or a status ask) with the code.
		return httpx.ErrUnavailable
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// forgetAll clears each code's entry at once and stops its tracking, in
// one batch when the provider can. It answers false when a stop this
// provider owns failed: those rows stay marked (stop_pending), and asking
// again with the code stops them. Rows of the fake, of no provider or
// with no tracking go at once; rows of another aggregator (after a
// switch) stay for the sweep.
func (s *Service) forgetAll(ctx, callCtx context.Context, keys [][]byte, codes []string) bool {
	// Locks in key order: forgets never wait on each other in a cycle, and
	// every other path holds one key at a time.
	order := make([]int, len(keys))
	for i := range order {
		order[i] = i
	}
	sort.Slice(order, func(a, b int) bool { return bytes.Compare(keys[order[a]], keys[order[b]]) < 0 })
	for _, i := range order {
		defer s.locks.lock(keys[i])()
	}
	now := s.Clock.Now()
	var items []StopItem
	var at []int
	var gone [][]byte
	ok := true
	for i, key := range keys {
		var provider, id string
		err := s.Pool.QueryRow(ctx, `UPDATE package_status SET stop_pending = true, entry = '{}'::jsonb,
			status = 'forgotten', asked_at = $2 WHERE key = $1 RETURNING provider, tracking_id`, key, now).Scan(&provider, &id)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
		case err != nil:
			ok = false // entry kept as it was; the app asks again
		case id == "":
			gone = append(gone, key)
		case provider == s.Provider.Name():
			items, at = append(items, StopItem{ID: id, Code: codes[i]}), append(at, i)
		case provider == FakeName || provider == (Unconfigured{}).Name():
			gone = append(gone, key)
		}
	}
	if len(items) > 0 {
		var errs []error
		if bs, isBatch := s.Provider.(BatchStopper); isBatch {
			errs = bs.StopAll(callCtx, items)
		} else {
			errs = make([]error, len(items))
			for k, it := range items {
				if errs[k] = callCtx.Err(); errs[k] == nil {
					errs[k] = s.Provider.Stop(callCtx, it.ID, it.Code)
				}
			}
		}
		for k, i := range at {
			if errs[k] == nil {
				gone = append(gone, keys[i])
			} else {
				ok = false
			}
		}
	}
	for _, key := range gone {
		if _, err := s.Pool.Exec(ctx, `DELETE FROM package_status WHERE key = $1 AND stop_pending`, key); err != nil {
			ok = false
		}
	}
	return ok
}

// stop ends a row's tracking at the aggregator. A row with no tracking, or
// of the fake or of no provider, has nothing to stop. A row of another real
// aggregator (after a switch) can't be stopped by this one: it stays until
// GiveUp.
func (s *Service) stop(ctx context.Context, provider, id, code string) error {
	switch {
	case id == "":
		return nil
	case provider == s.Provider.Name():
		return s.Provider.Stop(ctx, id, code)
	case provider == FakeName || provider == (Unconfigured{}).Name():
		return nil
	}
	return ErrUnavailable
}

// Sweep is the packages_sweep job (wire §16b "What the server keeps"):
// every row past its life has its aggregator tracking stopped and is
// deleted. Each eligible row is tried once a run.
func (s *Service) Sweep(ctx context.Context) error {
	now := s.Clock.Now()
	var afterAt time.Time
	afterKey := []byte{}
	for {
		rs, err := s.Pool.Query(ctx, `SELECT key, registered_at FROM package_status
			WHERE (stop_pending OR delivered_at < $1 OR asked_at < $2 OR registered_at < $3)
				AND (registered_at, key) > ($4, $5)
			ORDER BY registered_at, key LIMIT 200`,
			now.Add(-KeepDelivered), now.Add(-KeepIdle), now.Add(-KeepMax), afterAt, afterKey)
		if err != nil {
			return err
		}
		var keys [][]byte
		for rs.Next() {
			var key []byte
			if err := rs.Scan(&key, &afterAt); err != nil {
				rs.Close()
				return err
			}
			keys = append(keys, key)
		}
		rs.Close()
		if err := rs.Err(); err != nil {
			return err
		}
		for _, key := range keys {
			if err := s.sweepOne(ctx, now, key); err != nil {
				return err
			}
		}
		if len(keys) < 200 {
			return nil
		}
		afterKey = keys[len(keys)-1]
	}
}

// sweepOne ends one row under its lock, reading it again: a request may
// have renewed it since the list was read.
func (s *Service) sweepOne(ctx context.Context, now time.Time, key []byte) error {
	unlock := s.locks.lock(key)
	defer unlock()
	var provider, id string
	var registered, asked time.Time
	var pending bool
	err := s.Pool.QueryRow(ctx, `SELECT provider, tracking_id, registered_at, asked_at, stop_pending FROM package_status
		WHERE key = $1 AND (stop_pending OR delivered_at < $2 OR asked_at < $3 OR registered_at < $4)`,
		key, now.Add(-KeepDelivered), now.Add(-KeepIdle), now.Add(-KeepMax)).Scan(&provider, &id, &registered, &asked, &pending)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	callCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	err = s.stop(callCtx, provider, id, "")
	cancel()
	if errors.Is(err, ErrNeedsCode) {
		// The aggregator stops by code and the sweep has none. A forgotten
		// row whose stop failed waits 14 days for the app's retry (which
		// carries the code); otherwise the row goes and the aggregator's
		// own lifecycle ends the tracking (17TRACK: 30 days without an
		// event, 15 days after delivery; deleted 90 days after it stops).
		if pending && now.Sub(asked) < KeepIdle && now.Sub(registered) < GiveUp {
			return nil
		}
		err = nil
	}
	if err != nil && now.Sub(registered) < GiveUp {
		// Keep it marked, entry cleared; the next run tries again.
		_, err := s.Pool.Exec(ctx, `UPDATE package_status SET stop_pending = true, entry = '{}'::jsonb,
			status = 'forgotten' WHERE key = $1`, key)
		return err
	}
	_, err = s.Pool.Exec(ctx, `DELETE FROM package_status WHERE key = $1`, key)
	return err
}
