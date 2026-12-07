// Package ratelimit holds the two counting primitives of the specs:
//
//   - Limiter: auth §11. Fixed windows in rate_limits, keyed by a bucket and
//     an opaque key (the HMAC of a source address, an account id, a
//     credential tag). Counted outside the action's transaction, before any
//     expensive work.
//   - Count: moderation 4.2. Fixed UTC-aligned windows in rate_counters,
//     checked and incremented inside the action's transaction while it
//     holds the account's account_guard row, so a refused or rolled-back
//     action counts nothing.
package ratelimit

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"net/netip"
	"time"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
)

// Rule is one row of auth §11's table.
type Rule struct {
	Bucket string
	Limit  int
	Window time.Duration
}

// AddressKey is the stored key of a source address: HMAC-SHA256(rateKey,
// address), with IPv6 cut to its /64 (auth §11). An IPv4-mapped IPv6
// address counts as its IPv4 address.
func AddressKey(rateKey []byte, addr netip.Addr) []byte {
	addr = addr.Unmap().WithZone("")
	var raw []byte
	switch {
	case !addr.IsValid():
		raw = []byte("unknown")
	case addr.Is4():
		a := addr.As4()
		raw = a[:]
	default:
		a := addr.As16()
		raw = a[:8]
	}
	m := hmac.New(sha256.New, rateKey)
	m.Write([]byte("plain.rate.address.v1\x00"))
	m.Write(raw)
	return m.Sum(nil)
}

// windowOf returns the fixed window holding now. Windows are aligned to the
// Unix epoch, so minutes, hours and days are the UTC clock's.
func windowOf(now time.Time, d time.Duration) (start, end time.Time) {
	start = now.UTC().Truncate(d)
	return start, start.Add(d)
}

// retryAfter is the whole seconds until end, at least 1.
func retryAfter(now, end time.Time) int {
	s := int((end.Sub(now) + time.Second - 1) / time.Second)
	if s < 1 {
		s = 1
	}
	return s
}

// Hit counts one use of rule for key and refuses with 429 rate_limited when
// the window's count is over the limit.
func Hit(ctx context.Context, q db.Querier, now time.Time, rule Rule, key []byte) error {
	start, end := windowOf(now, rule.Window)
	var n int
	err := q.QueryRow(ctx, `INSERT INTO rate_limits (bucket, key, window_start, window_end, n)
		VALUES ($1, $2, $3, $4, 1)
		ON CONFLICT (bucket, key, window_start) DO UPDATE SET n = rate_limits.n + 1
		RETURNING n`, rule.Bucket, key, start, end).Scan(&n)
	if err != nil {
		return err
	}
	if n > rule.Limit {
		return httpx.RateLimited(retryAfter(now, end))
	}
	return nil
}

// HitAll applies rules in order and stops at the first refusal, so a
// refused request counts in no later bucket.
func HitAll(ctx context.Context, q db.Querier, now time.Time, key []byte, rules ...Rule) error {
	for _, r := range rules {
		if err := Hit(ctx, q, now, r, key); err != nil {
			return err
		}
	}
	return nil
}

// Check refuses when rule's window already holds its limit, without
// counting. It guards "failures only" buckets, which Add fills.
func Check(ctx context.Context, q db.Querier, now time.Time, rule Rule, key []byte) error {
	start, end := windowOf(now, rule.Window)
	var n int
	err := q.QueryRow(ctx, `SELECT coalesce((SELECT n FROM rate_limits
		WHERE bucket = $1 AND key = $2 AND window_start = $3), 0)`, rule.Bucket, key, start).Scan(&n)
	if err != nil {
		return err
	}
	if n >= rule.Limit {
		return httpx.RateLimited(retryAfter(now, end))
	}
	return nil
}

// Current returns rule's count for key in the window holding now.
func Current(ctx context.Context, q db.Querier, now time.Time, rule Rule, key []byte) (int, error) {
	start, _ := windowOf(now, rule.Window)
	var n int
	err := q.QueryRow(ctx, `SELECT coalesce((SELECT n FROM rate_limits
		WHERE bucket = $1 AND key = $2 AND window_start = $3), 0)`, rule.Bucket, key, start).Scan(&n)
	return n, err
}

// Add counts one event in rule's window without refusing.
func Add(ctx context.Context, q db.Querier, now time.Time, rule Rule, key []byte) error {
	start, end := windowOf(now, rule.Window)
	_, err := q.Exec(ctx, `INSERT INTO rate_limits (bucket, key, window_start, window_end, n)
		VALUES ($1, $2, $3, $4, 1)
		ON CONFLICT (bucket, key, window_start) DO UPDATE SET n = rate_limits.n + 1`,
		rule.Bucket, key, start, end)
	return err
}

// Sweep deletes rate_limits rows one hour after their window ended (auth
// §11) and rate_counters rows older than 2 days (moderation 4.2).
func Sweep(ctx context.Context, q db.Querier, now time.Time) error {
	if _, err := q.Exec(ctx, `DELETE FROM rate_limits WHERE window_end < $1`, now.Add(-time.Hour)); err != nil {
		return err
	}
	_, err := q.Exec(ctx, `DELETE FROM rate_counters WHERE window_start < $1`, now.Add(-48*time.Hour))
	return err
}

// Reserve counts one use of rule for key only while the window holds fewer
// than rule.Limit: the look and the count are one statement, so concurrent
// callers never pass more than the limit, and a refusal counts nothing
// (review N18). Release gives the use back.
func Reserve(ctx context.Context, q db.Querier, now time.Time, rule Rule, key []byte) error {
	start, end := windowOf(now, rule.Window)
	tag, err := q.Exec(ctx, `INSERT INTO rate_limits AS r (bucket, key, window_start, window_end, n)
		SELECT $1, $2, $3, $4, 1 WHERE $5::int > 0
		ON CONFLICT (bucket, key, window_start) DO UPDATE SET n = r.n + 1 WHERE r.n < $5::int`,
		rule.Bucket, key, start, end, rule.Limit)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return httpx.RateLimited(retryAfter(now, end))
	}
	return nil
}

// Release gives back one use that Reserve counted at the time at (the same
// window), for an action that then did not happen.
func Release(ctx context.Context, q db.Querier, at time.Time, rule Rule, key []byte) error {
	start, _ := windowOf(at, rule.Window)
	_, err := q.Exec(ctx, `UPDATE rate_limits SET n = n - 1 WHERE bucket = $1 AND key = $2 AND window_start = $3 AND n > 0`,
		rule.Bucket, key, start)
	return err
}

// Window is a moderation window: the clock minute, the clock hour or the
// UTC day.
type Window time.Duration

// The three windows of moderation 4.2.
const (
	Minute = Window(time.Minute)
	Hour   = Window(time.Hour)
	Day    = Window(24 * time.Hour)
)

// Count checks and counts n uses of kind by account in the window holding
// now. It must run in the action's transaction after that transaction holds
// the account's account_guard row FOR UPDATE (wire §5 lock 1); the lock is
// what stops two concurrent actions from both passing. Over the limit it
// returns 429 rate_limited and counts nothing.
func Count(ctx context.Context, tx db.Querier, now time.Time, account [16]byte, kind string, limit, n int, w Window) error {
	return CountScoped(ctx, tx, now, account, kind, "", limit, n, w)
}

// CountScoped is Count for a counter with a scope: the host of a per-host
// counter (Site Comments §10), or "" for a per-account one.
func CountScoped(ctx context.Context, tx db.Querier, now time.Time, account [16]byte, kind, scope string, limit, n int, w Window) error {
	start, end := windowOf(now, time.Duration(w))
	var cur int
	err := tx.QueryRow(ctx, `SELECT coalesce((SELECT n FROM rate_counters
		WHERE account_id = $1 AND kind = $2 AND scope = $3 AND window_start = $4), 0)`, account, kind, scope, start).Scan(&cur)
	if err != nil {
		return err
	}
	if cur+n > limit {
		return httpx.RateLimited(retryAfter(now, end))
	}
	return AddScoped(ctx, tx, now, account, kind, scope, n, w)
}

// AddScoped counts n uses without a limit: for an action that is never
// refused but still counts (an unlike).
func AddScoped(ctx context.Context, tx db.Querier, now time.Time, account [16]byte, kind, scope string, n int, w Window) error {
	start, _ := windowOf(now, time.Duration(w))
	_, err := tx.Exec(ctx, `INSERT INTO rate_counters (account_id, kind, scope, window_start, n)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (account_id, kind, scope, window_start) DO UPDATE SET n = rate_counters.n + $5`,
		account, kind, scope, start, n)
	return err
}

// Take counts one use of a counter that no account_guard protects (the
// host-wide counter of Site Comments, under the nil account id). The
// upsert is atomic: concurrent callers wait on the row, so exactly limit
// pass in a window. It reports whether this use passed and, when not, the
// seconds until the window ends.
func Take(ctx context.Context, tx db.Querier, now time.Time, account [16]byte, kind, scope string, limit int, w Window) (ok bool, retryAfterS int, err error) {
	start, end := windowOf(now, time.Duration(w))
	tag, err := tx.Exec(ctx, `INSERT INTO rate_counters AS c (account_id, kind, scope, window_start, n)
		VALUES ($1, $2, $3, $4, 1)
		ON CONFLICT (account_id, kind, scope, window_start) DO UPDATE SET n = c.n + 1 WHERE c.n < $5`,
		account, kind, scope, start, limit)
	if err != nil {
		return false, 0, err
	}
	if tag.RowsAffected() == 0 {
		return false, retryAfter(now, end), nil
	}
	return true, 0, nil
}
