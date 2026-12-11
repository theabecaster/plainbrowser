package ratelimit_test

import (
	"bytes"
	"context"
	"errors"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ratelimit"
	"plainbrowser.com/server/internal/testpg"
)

var rateKey = bytes.Repeat([]byte{7}, 32)

func retry(t *testing.T, err error) int {
	t.Helper()
	var e *httpx.Error
	if !errors.As(err, &e) || e.Code != "rate_limited" || e.Status != 429 {
		t.Fatalf("want rate_limited, got %v", err)
	}
	return e.RetryAfter
}

func TestAddressKey(t *testing.T) {
	k := func(s string) []byte { return ratelimit.AddressKey(rateKey, netip.MustParseAddr(s)) }
	if !bytes.Equal(k("2001:db8:1:2::1"), k("2001:db8:1:2:ffff:ffff:ffff:ffff")) {
		t.Error("one /64 gives two keys")
	}
	if bytes.Equal(k("2001:db8:1:2::1"), k("2001:db8:1:3::1")) {
		t.Error("two /64s share a key")
	}
	if bytes.Equal(k("192.0.2.1"), k("192.0.2.2")) {
		t.Error("two IPv4 addresses share a key")
	}
	if !bytes.Equal(k("192.0.2.1"), k("::ffff:192.0.2.1")) {
		t.Error("a mapped IPv4 address differs from its IPv4 form")
	}
	if bytes.Equal(k("192.0.2.1"), ratelimit.AddressKey(bytes.Repeat([]byte{8}, 32), netip.MustParseAddr("192.0.2.1"))) {
		t.Error("the key does not depend on RATE_KEY")
	}
	if len(k("192.0.2.1")) != 32 || bytes.Contains(k("192.0.2.1"), []byte{192, 0, 2, 1}) {
		t.Error("key is not an HMAC")
	}
}

func TestHitFixedWindow(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	rule := ratelimit.Rule{Bucket: "apple_nonce_min", Limit: 3, Window: time.Minute}
	key := []byte("k")
	t0 := time.Date(2026, 12, 4, 11, 59, 40, 0, time.UTC)
	for i := 0; i < 3; i++ {
		if err := ratelimit.Hit(ctx, pool, t0, rule, key); err != nil {
			t.Fatalf("hit %d: %v", i, err)
		}
	}
	if got := retry(t, ratelimit.Hit(ctx, pool, t0, rule, key)); got != 20 {
		t.Errorf("retry_after_s = %d, want 20 (to the window's end)", got)
	}
	if got := retry(t, ratelimit.Hit(ctx, pool, t0.Add(19500*time.Millisecond), rule, key)); got != 1 {
		t.Errorf("retry_after_s = %d, want 1", got)
	}
	// Another key and another bucket are separate.
	if err := ratelimit.Hit(ctx, pool, t0, rule, []byte("other")); err != nil {
		t.Fatal(err)
	}
	if err := ratelimit.Hit(ctx, pool, t0, ratelimit.Rule{Bucket: "b2", Limit: 1, Window: time.Minute}, key); err != nil {
		t.Fatal(err)
	}
	// The next clock minute is a new window.
	if err := ratelimit.Hit(ctx, pool, t0.Add(20*time.Second), rule, key); err != nil {
		t.Fatalf("new window: %v", err)
	}
}

func TestHitAllStopsAtFirstRefusal(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	minute := ratelimit.Rule{Bucket: "m", Limit: 1, Window: time.Minute}
	day := ratelimit.Rule{Bucket: "d", Limit: 100, Window: 24 * time.Hour}
	key := []byte("k")
	if err := ratelimit.HitAll(ctx, pool, now, key, minute, day); err != nil {
		t.Fatal(err)
	}
	retry(t, ratelimit.HitAll(ctx, pool, now, key, minute, day))
	var n int
	_ = pool.QueryRow(ctx, `SELECT n FROM rate_limits WHERE bucket = 'd'`).Scan(&n)
	if n != 1 {
		t.Fatalf("a refused request counted in a later bucket: %d", n)
	}
}

func TestCheckAndAddForFailureBuckets(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	now := time.Date(2026, 12, 4, 12, 30, 0, 0, time.UTC)
	rule := ratelimit.Rule{Bucket: "finish_fail", Limit: 2, Window: time.Hour}
	key := []byte("cred")
	for i := 0; i < 5; i++ { // checks alone never count
		if err := ratelimit.Check(ctx, pool, now, rule, key); err != nil {
			t.Fatal(err)
		}
	}
	_ = ratelimit.Add(ctx, pool, now, rule, key)
	if err := ratelimit.Check(ctx, pool, now, rule, key); err != nil {
		t.Fatal(err)
	}
	_ = ratelimit.Add(ctx, pool, now, rule, key)
	if got := retry(t, ratelimit.Check(ctx, pool, now, rule, key)); got != 1800 {
		t.Errorf("retry_after_s = %d", got)
	}
}

func TestHitConcurrentNeverPassesMoreThanLimit(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	now := time.Date(2026, 12, 4, 12, 0, 1, 0, time.UTC)
	rule := ratelimit.Rule{Bucket: "c", Limit: 10, Window: time.Minute}
	var passed atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if ratelimit.Hit(ctx, pool, now, rule, []byte("k")) == nil {
				passed.Add(1)
			}
		}()
	}
	wg.Wait()
	if passed.Load() != 10 {
		t.Fatalf("passed %d, want 10", passed.Load())
	}
}

func TestSweep(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	t0 := time.Date(2026, 12, 4, 12, 0, 30, 0, time.UTC)
	rule := ratelimit.Rule{Bucket: "m", Limit: 5, Window: time.Minute}
	_ = ratelimit.Hit(ctx, pool, t0, rule, []byte("k"))
	acct := [16]byte{1}
	_ = ratelimit.Count(ctx, pool, t0, acct, "message", 30, 1, ratelimit.Minute)
	count := func(table string) (n int) {
		_ = pool.QueryRow(ctx, `SELECT count(*) FROM `+table).Scan(&n)
		return
	}
	// 59 minutes after the window's end: kept.
	_ = ratelimit.Sweep(ctx, pool, t0.Add(60*time.Minute))
	if count("rate_limits") != 1 || count("rate_counters") != 1 {
		t.Fatal("swept too early")
	}
	_ = ratelimit.Sweep(ctx, pool, t0.Add(62*time.Minute))
	if count("rate_limits") != 0 || count("rate_counters") != 1 {
		t.Fatal("rate_limits not swept one hour after the window")
	}
	_ = ratelimit.Sweep(ctx, pool, t0.Add(49*time.Hour))
	if count("rate_counters") != 0 {
		t.Fatal("rate_counters not swept after 2 days")
	}
}

func TestCountWindowsAndRollback(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	acct := [16]byte{9}
	t0 := time.Date(2026, 12, 4, 11, 59, 59, 0, time.UTC)
	for i := 0; i < 30; i++ {
		if err := ratelimit.Count(ctx, pool, t0, acct, "message", 30, 1, ratelimit.Minute); err != nil {
			t.Fatalf("%d: %v", i, err)
		}
	}
	if got := retry(t, ratelimit.Count(ctx, pool, t0, acct, "message", 30, 1, ratelimit.Minute)); got != 1 {
		t.Errorf("retry_after_s = %d", got)
	}
	// The honest bound: the next clock minute allows 30 more at once.
	if err := ratelimit.Count(ctx, pool, t0.Add(time.Second), acct, "message", 30, 30, ratelimit.Minute); err != nil {
		t.Fatal(err)
	}
	// Another kind and another account are separate.
	if err := ratelimit.Count(ctx, pool, t0, acct, "control", 120, 1, ratelimit.Minute); err != nil {
		t.Fatal(err)
	}
	if err := ratelimit.Count(ctx, pool, t0, [16]byte{8}, "message", 30, 1, ratelimit.Minute); err != nil {
		t.Fatal(err)
	}
	// A batch that would cross the limit counts nothing.
	day := time.Date(2026, 12, 4, 23, 0, 0, 0, time.UTC)
	if err := ratelimit.Count(ctx, pool, day, acct, "members_added", 100, 99, ratelimit.Day); err != nil {
		t.Fatal(err)
	}
	if got := retry(t, ratelimit.Count(ctx, pool, day, acct, "members_added", 100, 2, ratelimit.Day)); got != 3600 {
		t.Errorf("retry_after_s to the end of the UTC day = %d", got)
	}
	if err := ratelimit.Count(ctx, pool, day, acct, "members_added", 100, 1, ratelimit.Day); err != nil {
		t.Fatalf("the refused batch counted: %v", err)
	}
	// A rolled-back action counts nothing.
	boom := errors.New("boom")
	hour := time.Date(2026, 12, 4, 10, 15, 0, 0, time.UTC)
	_ = db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := ratelimit.Count(ctx, tx, hour, acct, "lookup", 60, 60, ratelimit.Hour); err != nil {
			return err
		}
		return boom
	})
	if err := ratelimit.Count(ctx, pool, hour, acct, "lookup", 60, 60, ratelimit.Hour); err != nil {
		t.Fatalf("a rolled-back action counted: %v", err)
	}
}

// Moderation 4.2: under the account's guard row, two concurrent actions of
// one account cannot both pass a limit.
func TestCountUnderGuardLockIsExact(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	if _, err := pool.Exec(ctx, `CREATE TABLE guard (id uuid PRIMARY KEY); INSERT INTO guard VALUES ('00000000-0000-0000-0000-000000000001')`); err != nil {
		t.Fatal(err)
	}
	acct := [16]byte{15: 1}
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	var passed atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				if _, err := tx.Exec(ctx, `SELECT 1 FROM guard WHERE id = $1 FOR UPDATE`, acct); err != nil {
					return err
				}
				return ratelimit.Count(ctx, tx, now, acct, "message", 10, 1, ratelimit.Minute)
			})
			if err == nil {
				passed.Add(1)
			}
		}()
	}
	wg.Wait()
	if passed.Load() != 10 {
		t.Fatalf("passed %d, want exactly 10", passed.Load())
	}
}

// Review N18: Reserve never passes more than the limit, even at once, a
// refusal counts nothing, and Release gives a use back.
func TestReserveIsExactAndReleases(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	rule := ratelimit.Rule{Bucket: "r", Limit: 10, Window: 24 * time.Hour}
	var passed atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if ratelimit.Reserve(ctx, pool, now, rule, []byte("k")) == nil {
				passed.Add(1)
			}
		}()
	}
	wg.Wait()
	if passed.Load() != 10 {
		t.Fatalf("passed %d, want exactly 10", passed.Load())
	}
	if n, _ := ratelimit.Current(ctx, pool, now, rule, []byte("k")); n != 10 {
		t.Fatalf("refusals counted: n = %d", n)
	}
	if got := retry(t, ratelimit.Reserve(ctx, pool, now, rule, []byte("k"))); got != 12*3600 {
		t.Errorf("retry_after_s = %d", got)
	}
	// A lower limit on the same bucket stops earlier: a pool inside a budget.
	if err := ratelimit.Reserve(ctx, pool, now, ratelimit.Rule{Bucket: "r", Limit: 8, Window: 24 * time.Hour}, []byte("k")); err == nil {
		t.Fatal("a lower limit passed")
	}
	if err := ratelimit.Release(ctx, pool, now, rule, []byte("k")); err != nil {
		t.Fatal(err)
	}
	if err := ratelimit.Reserve(ctx, pool, now, rule, []byte("k")); err != nil {
		t.Fatalf("a released use did not come back: %v", err)
	}
	// Release never goes below zero; a zero limit passes nothing.
	for i := 0; i < 20; i++ {
		_ = ratelimit.Release(ctx, pool, now, rule, []byte("k"))
	}
	if n, _ := ratelimit.Current(ctx, pool, now, rule, []byte("k")); n != 0 {
		t.Fatalf("n = %d after releases", n)
	}
	if ratelimit.Reserve(ctx, pool, now, ratelimit.Rule{Bucket: "z", Limit: 0, Window: time.Hour}, []byte("k")) == nil {
		t.Fatal("a zero limit passed")
	}
}
