package flowtest_test

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/packages"
)

// countingProvider is the fake provider with call counts and a failure switch.
type countingProvider struct {
	packages.Fake
	mu                  sync.Mutex
	register, get, stop int
	stopped             []string
	stopCodes           []string
	down                bool
	needCode            bool // stops by code, as 17TRACK does
}

func (c *countingProvider) Register(ctx context.Context, code, carrier string) (packages.Result, error) {
	c.mu.Lock()
	c.register++
	down := c.down
	c.mu.Unlock()
	if down {
		return packages.Result{}, packages.ErrUnavailable
	}
	r, err := c.Fake.Register(ctx, code, carrier)
	if err == nil && r.Last != nil {
		// As carriers do: the code in the link (lowercased) and the words.
		r.TrackingURL = "https://www.ups.com/track?tracknum=" + strings.ToLower(code)
		if r.Carrier != "ups" {
			r.TrackingURL = "https://track.aftership.com/x/" + strings.ToLower(code) // never kept
		}
		r.Last.Text += " (" + code + ")"
	}
	return r, err
}

func (c *countingProvider) Get(ctx context.Context, id, code string) (packages.Result, error) {
	c.mu.Lock()
	c.get++
	down := c.down
	c.mu.Unlock()
	if down {
		return packages.Result{}, packages.ErrUnavailable
	}
	return c.Fake.Get(ctx, id, code)
}

func (c *countingProvider) Stop(ctx context.Context, id, code string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.stop++
	if c.down {
		return packages.ErrUnavailable
	}
	if c.needCode && code == "" {
		return packages.ErrNeedsCode
	}
	c.stopped = append(c.stopped, id)
	c.stopCodes = append(c.stopCodes, code)
	return nil
}

func (c *countingProvider) counts() (int, int, int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.register, c.get, c.stop
}

func (c *countingProvider) codes() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]string(nil), c.stopCodes...)
}

func (c *countingProvider) setDown(v bool) {
	c.mu.Lock()
	c.down = v
	c.mu.Unlock()
}

// packagesEnv is an env whose server uses a counting fake provider.
func packagesEnv(t *testing.T) (*env, *countingProvider) {
	e := newDeviceEnv(t)
	e.gateOff()
	p := &countingProvider{Fake: packages.Fake{Now: e.clock.Now}}
	e.deps.Packages = p
	e.restart(nil)
	return e, p
}

func pkgs(codes ...string) map[string]any {
	var list []map[string]any
	for _, c := range codes {
		list = append(list, map[string]any{"code": c})
	}
	return map[string]any{"packages": list}
}

func entries(r resp) []map[string]any {
	var out []map[string]any
	list, _ := r.Body["packages"].([]any)
	for _, x := range list {
		m, _ := x.(map[string]any)
		out = append(out, m)
	}
	return out
}

// TestPackagesStatus: who may call, the batch's shape and order, the
// normalized entries, and the request rules (wire §16b).
func TestPackagesStatus(t *testing.T) {
	e, _ := packagesEnv(t)
	_, _, tok := e.signUp("ana")
	codes := []string{e.secret("1Z999AA10123456781"), e.secret("1Z999AA10123456784"), e.secret("1Z999AA10123456785"),
		e.secret("1Z999AA10123456787"), e.secret("1Z999AA10123456788"), e.secret("PQ12345678ES0J")}
	// No session; an unknown one.
	e.want(e.call("POST", "/v1/packages/status", "", pkgs(codes[0])), 401, "session_invalid")
	e.want(e.call("POST", "/v1/packages/status", strings.Repeat("A", 43), pkgs(codes[0])), 401, "session_invalid")
	// An unbound session of a signed-in account is enough (no Messages device).
	r := e.want(e.call("POST", "/v1/packages/status", tok, map[string]any{"packages": []map[string]any{
		{"code": codes[0]}, {"code": codes[1], "carrier": "ups"}, {"code": codes[2]}, {"code": codes[3]},
		{"code": codes[4]}, {"code": codes[5], "carrier": "a-carrier-from-the-future"}}}), 200, "")
	got := entries(r)
	want := []string{"in_transit", "out_for_delivery", "delivered", "exception", "not_found", "pending"}
	if len(got) != len(codes) {
		t.Fatalf("%d entries", len(got))
	}
	for i, g := range got {
		if g["code"] != codes[i] || g["status"] != want[i] {
			t.Fatalf("entry %d: %v", i, g)
		}
		for _, k := range []string{"carrier", "carrier_name", "tracking_url", "last_event", "estimated_delivery", "updated_at", "checked_at", "refresh_after_s"} {
			if _, ok := g[k]; !ok {
				t.Fatalf("entry %d lacks %s: %v", i, k, g)
			}
		}
	}
	if got[0]["carrier"] != "ups" || got[0]["carrier_name"] != "UPS" || got[5]["carrier"] != nil {
		t.Fatalf("carriers: %v %v", got[0], got[5])
	}
	if ev, _ := got[0]["last_event"].(map[string]any); ev == nil || !strings.Contains(ev["text"].(string), codes[0]) || ev["at"] == nil {
		t.Fatalf("event: %v", got[0])
	}
	if got[0]["tracking_url"] != "https://www.ups.com/track?tracknum="+codes[0] || got[5]["tracking_url"] != nil {
		t.Fatalf("links: %v %v", got[0]["tracking_url"], got[5]["tracking_url"])
	}
	if got[2]["refresh_after_s"] != float64(0) || got[1]["refresh_after_s"] != float64(600) || got[0]["refresh_after_s"] != float64(1800) {
		t.Fatalf("refresh: %v %v %v", got[0]["refresh_after_s"], got[1]["refresh_after_s"], got[2]["refresh_after_s"])
	}
	if got[4]["last_event"] != nil || got[4]["carrier"] != "ups" {
		t.Fatalf("not found: %v", got[4])
	}
	// The request rules.
	for _, body := range []any{
		map[string]any{"packages": []any{}},
		pkgs("short"),
		pkgs("1z999aa10123456784"),
		pkgs("1Z 999AA10123456784"),
		pkgs(codes[0], codes[0]),
		pkgs(strings.Split(strings.Repeat("ABCDEFG1,", 21), ",")[:21]...),
		map[string]any{"packages": []map[string]any{{"code": codes[0], "carrier": strings.Repeat("x", 33)}}},
		map[string]any{"codes": []string{codes[0]}},
	} {
		e.want(e.call("POST", "/v1/packages/status", tok, body), 400, "malformed")
	}
	// The same rules on forget.
	e.want(e.call("POST", "/v1/packages/forget", "", map[string]any{"codes": []string{codes[0]}}), 401, "session_invalid")
	e.want(e.call("POST", "/v1/packages/forget", tok, map[string]any{"codes": []string{}}), 400, "malformed")
	e.want(e.call("POST", "/v1/packages/forget", tok, map[string]any{"codes": []string{"bad code"}}), 400, "malformed")
	// A banned account is refused.
	e.exec(`UPDATE accounts SET banned_at = $2 WHERE id = $1`, e.accountID(tok), e.clock.Now())
	e.want(e.call("POST", "/v1/packages/status", tok, pkgs(codes[0])), 403, "account_banned")
}

// TestPackagesCache: one aggregator call per freshness window for everyone,
// delivered is final, updated_at moves only on a change, and a failing
// aggregator serves the cache or an unavailable entry (wire §16b).
func TestPackagesCache(t *testing.T) {
	e, p := packagesEnv(t)
	_, _, ana := e.signUp("ana")
	_, _, ben := e.signUp("ben")
	inTransit, delivered := e.secret("CACHECODE1"), e.secret("CACHECODE5")
	first := entries(e.want(e.call("POST", "/v1/packages/status", ana, pkgs(inTransit, delivered)), 200, ""))
	if reg, get, _ := p.counts(); reg != 2 || get != 0 {
		t.Fatalf("calls %d %d", reg, get)
	}
	// Another account, five minutes on: the cache answers, no call.
	e.clock.Advance(5 * time.Minute)
	again := entries(e.want(e.call("POST", "/v1/packages/status", ben, pkgs(inTransit, delivered)), 200, ""))
	if reg, get, _ := p.counts(); reg != 2 || get != 0 {
		t.Fatalf("cached calls %d %d", reg, get)
	}
	if again[0]["checked_at"] != first[0]["checked_at"] || again[0]["refresh_after_s"] != float64(25*60) {
		t.Fatalf("cached entry %v", again[0])
	}
	// Past 30 minutes: in transit is asked again; delivered never is.
	e.clock.Advance(26 * time.Minute)
	third := entries(e.want(e.call("POST", "/v1/packages/status", ana, pkgs(inTransit, delivered)), 200, ""))
	if reg, get, _ := p.counts(); reg != 2 || get != 1 {
		t.Fatalf("refresh calls %d %d", reg, get)
	}
	if third[0]["checked_at"] == first[0]["checked_at"] || third[0]["updated_at"] != first[0]["updated_at"] {
		t.Fatalf("times: %v then %v", first[0], third[0])
	}
	if third[1]["checked_at"] != first[1]["checked_at"] || third[1]["refresh_after_s"] != float64(0) {
		t.Fatalf("delivered was asked again: %v", third[1])
	}
	// The aggregator fails: the stale cache answers with a short refresh; a
	// new code gets unavailable.
	e.clock.Advance(31 * time.Minute)
	p.setDown(true)
	fresh := e.secret("CACHECODE2")
	got := entries(e.want(e.call("POST", "/v1/packages/status", ana, pkgs(inTransit, fresh)), 200, ""))
	if got[0]["status"] != "in_transit" || got[0]["refresh_after_s"] != float64(packages.UnavailableRetry) {
		t.Fatalf("stale: %v", got[0])
	}
	if got[1]["error"] != "unavailable" || got[1]["retry_after_s"] != float64(packages.UnavailableRetry) || got[1]["status"] != nil {
		t.Fatalf("unavailable: %v", got[1])
	}
	p.setDown(false)
	// The database holds no code: only hashes and the fake's ids.
	rows := e.count(`SELECT count(*) FROM package_status`)
	if rows != 2 {
		t.Fatalf("%d rows", rows)
	}
	// (The provider puts each code in its link and words; the rows must not.)
	for _, c := range []string{inTransit, delivered, fresh} {
		if e.count(`SELECT count(*) FROM package_status WHERE position(lower($1) in lower(key::text || provider || tracking_id || entry::text)) > 0`, c) != 0 {
			t.Fatalf("a row holds %s", c)
		}
	}
}

// TestPackagesLimits: the per-account hour and day limits, and the
// service's daily budget (wire §16b "Limits").
func TestPackagesLimits(t *testing.T) {
	e, p := packagesEnv(t)
	_, _, ana := e.signUp("ana")
	_, _, ben := e.signUp("ben")
	// 50 new codes a day per account: the 51st is refused before any call.
	var batch []string
	for i := 0; i < 50; i++ {
		batch = append(batch, e.secret("NEWCODE"+string(rune('A'+i/26))+string(rune('A'+i%26))+"1"))
		if len(batch) == 20 || i == 49 {
			e.want(e.call("POST", "/v1/packages/status", ana, pkgs(batch...)), 200, "")
			batch = nil
		}
	}
	reg, _, _ := p.counts()
	r := e.want(e.call("POST", "/v1/packages/status", ana, pkgs(e.secret("NEWCODEZZ1"))), 429, "rate_limited")
	if r.Body["retry_after_s"] == nil {
		t.Fatal("no retry_after_s")
	}
	if again, _, _ := p.counts(); again != reg {
		t.Fatal("a refused request reached the aggregator")
	}
	// Known codes still answer (they are not new).
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs("NEWCODEAA1")), 200, "")
	// 600 codes an hour: cached answers count too.
	for n := 51; n < 600; n++ {
		e.want(e.call("POST", "/v1/packages/status", ana, pkgs("NEWCODEAA1")), 200, "")
	}
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs("NEWCODEAA1")), 429, "rate_limited")
	// Another account is not limited by Ana's counts.
	e.want(e.call("POST", "/v1/packages/status", ben, pkgs("NEWCODEAA1")), 200, "")
	// The service budget: over it, new codes answer quota.
	e.exec(`DELETE FROM rate_counters`)
	e.exec(`INSERT INTO rate_counters (account_id, kind, scope, window_start, n) VALUES ($1, 'packages_budget', '', $2, $3)`,
		[16]byte{}, e.clock.Now().UTC().Truncate(24*time.Hour), packages.DefaultDailyBudget)
	got := entries(e.want(e.call("POST", "/v1/packages/status", ben, pkgs(e.secret("BUDGETCODE1"), "NEWCODEAA1")), 200, ""))
	if got[0]["error"] != "quota" || got[0]["retry_after_s"] == nil || got[1]["status"] != "in_transit" {
		t.Fatalf("budget: %v", got)
	}
	// Forget: 600 codes an hour.
	e.exec(`DELETE FROM rate_counters`)
	var codes []string
	for i := 0; i < 100; i++ {
		codes = append(codes, "FORGETCODE"+string(rune('A'+i/26))+string(rune('A'+i%26)))
	}
	for i := 0; i < 6; i++ {
		e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": codes}), 204, "")
	}
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": codes[:1]}), 429, "rate_limited")
}

// TestPackagesForgetAndSweep: forget stops the aggregator's tracking and
// deletes the row; a failed stop is retried by the sweep; the sweep ends
// rows past their life (wire §16b "What the server keeps").
func TestPackagesForgetAndSweep(t *testing.T) {
	e, p := packagesEnv(t)
	person, _, ana := e.signUp("ana")
	person.first(ana) // a bound session, kept alive across the clock's jumps
	a, b, c, d := e.secret("SWEEPCODE1"), e.secret("SWEEPCODE2"), e.secret("SWEEPCODE5"), e.secret("SWEEPCODE3")
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(a, b, c, d)), 200, "")
	if n := e.count(`SELECT count(*) FROM package_status`); n != 4 {
		t.Fatalf("%d rows", n)
	}
	// Forget a: stopped and gone at once. An unknown code is the same 204.
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": []string{a, "NEVERSEEN1"}}), 204, "")
	if _, _, stop := p.counts(); stop != 1 || e.count(`SELECT count(*) FROM package_status`) != 3 {
		t.Fatalf("forget: %d stops, %d rows", stop, e.count(`SELECT count(*) FROM package_status`))
	}
	if got := p.codes(); len(got) != 1 || got[0] != a {
		t.Fatal("forget's stop did not carry the code")
	}
	// Forget b while the aggregator is down: the entry is gone at once, the
	// answer says to retry, and the sweep retries the stop too.
	p.setDown(true)
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": []string{b}}), 503, "unavailable")
	if e.count(`SELECT count(*) FROM package_status WHERE stop_pending AND entry = '{}'::jsonb`) != 1 {
		t.Fatal("no pending stop")
	}
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status WHERE stop_pending`) != 1 {
		t.Fatal("a failed stop was dropped")
	}
	p.setDown(false)
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status`) != 2 {
		t.Fatalf("%d rows after the retried stop", e.count(`SELECT count(*) FROM package_status`))
	}
	// Asking after a forget registers again.
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(a)), 200, "")
	// 7 days after delivery, c goes; d and a, asked within 14 days, stay.
	e.clock.Advance(7*24*time.Hour + time.Minute)
	e.bindAlive(ana)
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(a, d)), 200, "")
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status`) != 2 {
		t.Fatalf("delivered: %d rows", e.count(`SELECT count(*) FROM package_status`))
	}
	// 14 days with nobody asking: both go.
	e.clock.Advance(14*24*time.Hour + time.Minute)
	e.bindAlive(ana)
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status`) != 0 {
		t.Fatalf("idle: %d rows", e.count(`SELECT count(*) FROM package_status`))
	}
	// 60 days at most, however often someone asks.
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(d)), 200, "")
	for i := 0; i < 6; i++ {
		e.clock.Advance(10*24*time.Hour + time.Minute)
		e.bindAlive(ana)
		e.want(e.call("POST", "/v1/packages/status", ana, pkgs(d)), 200, "")
		e.run("packages_sweep")
	}
	if e.count(`SELECT count(*) FROM package_status`) != 0 {
		t.Fatal("a row outlived 60 days")
	}
}

// TestPackagesSweepWithoutCode: an aggregator that stops by code (17TRACK)
// gets the code from forget. A forget whose stop failed answers 503 and
// waits, marked, for the app's retry; the sweep, which has no code, drops
// it after 14 days and leaves the tracking to the aggregator's lifecycle.
func TestPackagesSweepWithoutCode(t *testing.T) {
	e, p := packagesEnv(t)
	p.mu.Lock()
	p.needCode = true
	p.mu.Unlock()
	person, _, ana := e.signUp("ana")
	person.first(ana)
	a, b, c := e.secret("NEEDCODE11"), e.secret("NEEDCODE12"), e.secret("NEEDCODE13")
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(a, b, c)), 200, "")
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": []string{a}}), 204, "")
	if got := p.codes(); len(got) != 1 || got[0] != a || e.count(`SELECT count(*) FROM package_status`) != 2 {
		t.Fatalf("forget: %d rows", e.count(`SELECT count(*) FROM package_status`))
	}
	p.setDown(true)
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": []string{b, c}}), 503, "unavailable")
	p.setDown(false)
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status WHERE stop_pending AND entry = '{}'::jsonb`) != 2 {
		t.Fatal("the sweep dropped a stop it can't make")
	}
	// The app's retry carries the code: stopped and gone.
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": []string{b}}), 204, "")
	if got := p.codes(); len(got) != 2 || got[1] != b || e.count(`SELECT count(*) FROM package_status`) != 1 {
		t.Fatalf("retry: %d rows", e.count(`SELECT count(*) FROM package_status`))
	}
	// No retry in 14 days: the row goes, unstopped.
	e.clock.Advance(14*24*time.Hour + time.Minute)
	e.run("packages_sweep")
	if e.count(`SELECT count(*) FROM package_status`) != 0 || len(p.codes()) != 2 {
		t.Fatalf("sweep: %d rows, %d stops", e.count(`SELECT count(*) FROM package_status`), len(p.codes()))
	}
}

// TestPackagesNoLogs: no code reaches the log, on success, on failure, on
// a refusal or in a job (X1 also scans for every e.secret at cleanup).
func TestPackagesNoLogs(t *testing.T) {
	e, p := packagesEnv(t)
	_, _, ana := e.signUp("ana")
	codes := []string{e.secret("LOGCHECK00001"), e.secret("LOGCHECK00007"), e.secret("LOGCHECK00008")}
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(codes...)), 200, "")
	p.setDown(true)
	e.clock.Advance(2 * time.Hour)
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(codes...)), 200, "")
	e.want(e.call("POST", "/v1/packages/forget", ana, map[string]any{"codes": codes}), 503, "unavailable")
	e.run("packages_sweep")
	p.setDown(false)
	e.want(e.call("POST", "/v1/packages/status", ana, pkgs(codes[0], codes[0])), 400, "malformed")
	logs := e.logs.String()
	if !strings.Contains(logs, "/v1/packages/status") {
		t.Fatal("the request log is missing: the check proves nothing")
	}
	for _, c := range codes {
		if strings.Contains(logs, c) {
			t.Fatalf("the log holds %s", c)
		}
	}
}
