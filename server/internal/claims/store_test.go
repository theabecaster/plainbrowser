package claims_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/claims"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

// The edge-case rows of design §9.3 (S and L) against the real app, routes
// and database, with a fake clock and fake resolvers. Live DNS is never
// asked here.

var t0 = time.Date(2026, 12, 10, 12, 0, 30, 0, time.UTC)

const (
	day  = 24 * time.Hour
	host = "example.com"
)

// zone is what the three fake resolvers say. records maps a record name to
// its TXT values; down marks resolvers that answer SERVFAIL; liar marks
// resolvers that answer as if every value asked about were there.
type zone struct {
	mu      sync.Mutex
	records map[string][]string
	down    map[int]bool
	asked   int
	// hold, when set, is called by each question before it is answered.
	hold func()
}

func (z *zone) set(name string, values ...string) {
	z.mu.Lock()
	defer z.mu.Unlock()
	z.records[name] = values
}

func (z *zone) add(name, value string) {
	z.mu.Lock()
	defer z.mu.Unlock()
	z.records[name] = append(z.records[name], value)
}

func (z *zone) remove(name, value string) {
	z.mu.Lock()
	defer z.mu.Unlock()
	var keep []string
	for _, v := range z.records[name] {
		if v != value {
			keep = append(keep, v)
		}
	}
	z.records[name] = keep
}

func (z *zone) setDown(i int, down bool) {
	z.mu.Lock()
	defer z.mu.Unlock()
	z.down[i] = down
}

type fakeResolver struct {
	z *zone
	i int
}

func (f fakeResolver) Ask(ctx context.Context, q []byte) ([]byte, error) {
	f.z.mu.Lock()
	hold := f.z.hold
	f.z.mu.Unlock()
	if hold != nil {
		hold()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	var p dnsmessage.Parser
	if _, err := p.Start(q); err != nil {
		return nil, err
	}
	qu, err := p.Question()
	if err != nil {
		return nil, err
	}
	f.z.mu.Lock()
	f.z.asked++
	down := f.z.down[f.i]
	values := append([]string(nil), f.z.records[strings.TrimSuffix(qu.Name.String(), ".")]...)
	f.z.mu.Unlock()
	h := dnsmessage.Header{Response: true, RecursionDesired: true, RecursionAvailable: true}
	if down {
		h.RCode = dnsmessage.RCodeServerFailure
	} else if len(values) == 0 {
		h.RCode = dnsmessage.RCodeNameError
	}
	b := dnsmessage.NewBuilder(nil, h)
	_ = b.StartQuestions()
	_ = b.Question(qu)
	_ = b.StartAnswers()
	if !down {
		for _, v := range values {
			_ = b.TXTResource(dnsmessage.ResourceHeader{Name: qu.Name, Class: dnsmessage.ClassINET, TTL: 300}, dnsmessage.TXTResource{TXT: []string{v}})
		}
	}
	return b.Finish()
}

type env struct {
	t     *testing.T
	app   *app.App
	clock *clock.Fake
	zone  *zone
	bkt   *bucket.Memory
	base  string
	mu    sync.Mutex
	n     int
}

func newEnv(t *testing.T) *env {
	t.Helper()
	e := &env{t: t, clock: clock.NewFake(t0), zone: &zone{records: map[string][]string{}, down: map[int]bool{}}}
	cfg := config.Config{Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 32,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		TrustProxyHeader: true, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com", BlockedWords: wordlist.Default()}
	e.bkt = bucket.NewMemory(e.clock.Now)
	deps := app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil)), Clock: e.clock, Bucket: e.bkt, ManualJobs: true,
		ClaimResolvers: []claims.Resolver{fakeResolver{e.zone, 0}, fakeResolver{e.zone, 1}, fakeResolver{e.zone, 2}}}
	a, err := app.Start(context.Background(), cfg, deps)
	if err != nil {
		t.Fatal(err)
	}
	e.app, e.base = a, "http://"+a.Addr()
	a.Claims.Jitter = func(time.Duration) time.Duration { return 0 }
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = e.app.Close(ctx)
	})
	return e
}

type user struct {
	id     ids.ID
	handle string
	token  string
}

func (e *env) user(handle string, age time.Duration) *user {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	u := &user{id: ids.NewV4(), handle: handle, token: base64.RawURLEncoding.EncodeToString(raw)}
	now := e.clock.Now()
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`, u.id, now.Add(-age), handle, u.id[:])
	e.exec(`UPDATE account_counter SET n = n + 1`)
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], u.id, ids.NewV4(), now, now.Add(3650*day))
	return u
}

func (e *env) old(handle string) *user { return e.user(handle, 30*day) }

type resp struct {
	Status int
	Body   map[string]any
	Raw    string
}

func (r resp) code() string { s, _ := r.Body["error"].(string); return s }
func (r resp) str(k string) string {
	s, _ := r.Body[k].(string)
	return s
}

func (e *env) call(method, path string, u *user, body any) resp {
	e.t.Helper()
	e.mu.Lock()
	e.n++
	addr := fmt.Sprintf("10.9.%d.%d", e.n>>8&255, e.n&255)
	e.mu.Unlock()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, e.base+path, rd)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("X-Real-IP", addr)
	if u != nil {
		req.Header.Set("Authorization", "Bearer "+u.token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	out := resp{Status: res.StatusCode, Raw: string(raw)}
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &out.Body)
	}
	return out
}

func (e *env) want(r resp, status int, code string) resp {
	e.t.Helper()
	if r.Status != status || r.code() != code {
		e.t.Fatalf("got %d %q, want %d %q (%s)", r.Status, r.code(), status, code, r.Raw)
	}
	return r
}

func (e *env) exec(sql string, args ...any) {
	e.t.Helper()
	if _, err := e.app.Pool.Exec(context.Background(), sql, args...); err != nil {
		e.t.Fatal(err)
	}
}

func (e *env) count(sql string, args ...any) int {
	e.t.Helper()
	var n int
	if err := e.app.Pool.QueryRow(context.Background(), sql, args...).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func (e *env) text(sql string, args ...any) string {
	e.t.Helper()
	var s *string
	if err := e.app.Pool.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		e.t.Fatal(err)
	}
	if s == nil {
		return "<null>"
	}
	return *s
}

func (e *env) ops(args ...string) (string, error) {
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bkt, Clock: e.clock, Auth: e.app.Auth, Out: &out, Claims: e.app.Claims}
	err := env.Run(context.Background(), args)
	return out.String(), err
}

// job runs check_site_claims once.
func (e *env) job() {
	e.t.Helper()
	if err := e.app.Jobs.RunNow(context.Background(), "check_site_claims"); err != nil {
		e.t.Fatal(err)
	}
}

// later moves the clock and runs the job.
func (e *env) later(d time.Duration) {
	e.t.Helper()
	e.clock.Advance(d)
	e.job()
}

type started struct {
	id, value string
}

func (e *env) start(u *user, h string) started {
	e.t.Helper()
	r := e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": h}), 201, "")
	rec, _ := r.Body["record"].(map[string]any)
	v, _ := rec["value"].(string)
	return started{id: r.str("id"), value: v}
}

func (e *env) state(c started) string {
	return e.text(`SELECT state FROM site_claims WHERE id = $1`, c.id)
}

func (e *env) reason(c started) string {
	return e.text(`SELECT end_reason FROM site_claims WHERE id = $1`, c.id)
}

func name(h string) string { return claims.RecordName(h) }

// prove starts a claim, adds its record and runs the job until the first
// look, so the claim is active (or waiting).
func (e *env) prove(u *user, h string) started {
	e.t.Helper()
	c := e.start(u, h)
	e.zone.add(name(h), c.value)
	e.later(claims.FirstLook)
	return c
}

// S1, S2: a claim starts pending with its record; the same start again
// answers the same claim; the first look is 5 minutes later.
func TestStart(t *testing.T) {
	e := newEnv(t)
	u := e.old("ana")
	r := e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "cooking." + host}), 201, "")
	rec, _ := r.Body["record"].(map[string]any)
	if r.str("state") != "pending" || rec["name"] != "_plain.cooking" || rec["full_name"] != "_plain.cooking.example.com" ||
		rec["type"] != "TXT" || !claims.ValidValue(rec["value"].(string)) || r.Body["expires_at"] == nil {
		t.Fatalf("%s", r.Raw)
	}
	again := e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "cooking." + host}), 200, "")
	if again.str("id") != r.str("id") || again.Raw != r.Raw {
		t.Fatalf("not the same claim: %s", again.Raw)
	}
	if n := e.count(`SELECT count(*) FROM site_claim_hosts WHERE host = $1 AND next_check = $2`, "cooking."+host, t0.Add(claims.FirstLook)); n != 1 {
		t.Fatal("first look not at 5 minutes")
	}
}

// S3: refusals at the start.
func TestStartRefusals(t *testing.T) {
	e := newEnv(t)
	u := e.old("ana")
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "www.example.com"}), 400, "bad_host")
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "co.uk"}), 403, "not_claimable")
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "alice.github.io"}), 403, "not_claimable")
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "x.substack.com"}), 403, "not_claimable") // seeded
	if _, err := e.ops("claims", "deny", "bad.com", "add", "--note", "test"); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "bad.com"}), 403, "not_claimable")
	e.want(e.call("POST", "/v1/sites/claims", u, map[string]any{"host": "shop.bad.com"}), 403, "not_claimable")
	e.want(e.call("POST", "/v1/sites/claims", nil, map[string]any{"host": host}), 401, "session_invalid")
}

// S5, S6, S7, S8, S36 (claim answers): the life of a holder and a rival.
func TestHolderAndRival(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.prove(ana, host)
	if e.state(a) != "active" {
		t.Fatalf("S5: %s", e.state(a))
	}
	if e.text(`SELECT claims_push_at::text FROM settings`) == "<null>" {
		t.Fatal("S5: no owner push")
	}
	b := e.prove(ben, host)
	if e.state(b) != "waiting" {
		t.Fatalf("S6: %s", e.state(b))
	}
	r := e.want(e.call("POST", "/v1/sites/claims", ben, map[string]any{"host": host}), 200, "")
	other, _ := r.Body["other"].(map[string]any)
	if other["value"] != a.value || strings.Contains(r.Raw, ana.handle) || strings.Contains(r.Raw, ana.id.String()) {
		t.Fatalf("S6/S36: %s", r.Raw)
	}
	// S7: the holder's record goes.
	e.zone.remove(name(host), a.value)
	e.later(time.Hour)
	if e.state(a) != "paused" {
		t.Fatalf("S7: %s", e.state(a))
	}
	// S8: it comes back.
	e.zone.add(name(host), a.value)
	e.later(6 * time.Hour)
	if e.state(a) != "active" || e.text(`SELECT replace_after::text FROM site_claims WHERE id = $1`, a.id) != "<null>" {
		t.Fatalf("S8: %s", e.state(a))
	}
}

// S10: settings ran out with the job stopped; a later check finding the
// record ends the claim instead of renewing it.
func TestLapsedNotRenewed(t *testing.T) {
	e := newEnv(t)
	u := e.old("ana")
	c := e.prove(u, host)
	e.clock.Advance(8 * day) // nothing ran for 8 days; the record is still there
	e.job()
	if e.state(c) != "ended" || e.reason(c) != "lapsed" {
		t.Fatalf("%s %s", e.state(c), e.reason(c))
	}
	// A new claim by the same account gets a new value (S20).
	n := e.start(u, host)
	if n.value == c.value {
		t.Fatal("S20: a dead token came back")
	}
	e.later(claims.FirstLook)
	if e.state(n) != "pending" {
		t.Fatalf("S20: the old record proved the new claim: %s", e.state(n))
	}
}

// S11: only unknown answers for 7 days: the clock ends the claim.
func TestUnknownLapses(t *testing.T) {
	e := newEnv(t)
	u := e.old("ana")
	c := e.prove(u, host)
	e.zone.setDown(0, true)
	e.zone.setDown(1, true)
	for i := 0; i < 8; i++ {
		e.later(day)
	}
	if e.reason(c) != "lapsed" {
		t.Fatalf("%s %s", e.state(c), e.reason(c))
	}
}

// S12: replacement after the notice.
func TestReplacement(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.prove(ana, host)
	b := e.prove(ben, host)
	e.zone.remove(name(host), a.value)
	e.later(time.Hour) // paused, and ben confirmed: notice starts
	if e.state(a) != "paused" || e.text(`SELECT replace_after::text FROM site_claims WHERE id = $1`, a.id) == "<null>" {
		t.Fatalf("%s", e.state(a))
	}
	e.later(25 * time.Hour)
	e.job()
	if e.reason(a) != "replaced" || e.state(b) != "active" {
		t.Fatalf("%s %s / %s", e.state(a), e.reason(a), e.state(b))
	}
}

// S19: one friendly resolver confirms nothing.
func TestOneResolverConfirmsNothing(t *testing.T) {
	e := newEnv(t)
	u := e.old("ana")
	c := e.start(u, host)
	e.zone.add(name(host), c.value)
	e.zone.setDown(1, true)
	e.zone.setDown(2, true)
	e.later(claims.FirstLook)
	if e.state(c) != "pending" {
		t.Fatalf("%s", e.state(c))
	}
}

// S21, S22: Stop Managing.
func TestRelease(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.old("ana"), e.old("ben"), e.old("cy")
	a := e.prove(ana, host)
	b := e.prove(ben, host)
	e.want(e.call("DELETE", "/v1/sites/claims/"+a.id, cy, nil), 404, "not_found")
	e.want(e.call("DELETE", "/v1/sites/claims/"+a.id, ana, nil), 204, "")
	if e.reason(a) != "released" {
		t.Fatal(e.reason(a))
	}
	e.job() // the host is due at once
	if e.state(b) != "active" {
		t.Fatalf("S21: %s", e.state(b))
	}
	p := e.start(cy, "cy.com")
	e.want(e.call("DELETE", "/v1/sites/claims/"+p.id, cy, nil), 204, "")
	if e.count(`SELECT count(*) FROM site_claims WHERE id = $1`, p.id)+e.count(`SELECT count(*) FROM site_claim_log WHERE claim_id = $1`, p.id) != 0 {
		t.Fatal("S22: a pending claim was kept")
	}
}

// S23, S24, S25: revoke.
func TestRevoke(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	if _, err := e.ops("claims", "revoke", host, "--note", "x"); err == nil {
		t.Fatal("S24: revoke without a holder")
	}
	a := e.prove(ana, host)
	b := e.prove(ben, host)
	if _, err := e.ops("claims", "revoke", host, "--note", "abuse"); err != nil {
		t.Fatal(err)
	}
	if e.reason(a) != "revoked" {
		t.Fatal(e.reason(a))
	}
	e.want(e.call("POST", "/v1/sites/claims", ana, map[string]any{"host": host}), 403, "not_claimable")
	e.job()
	if e.state(b) != "active" {
		t.Fatalf("S23: %s", e.state(b))
	}
	x := e.prove(ben, "ben.com")
	if _, err := e.ops("claims", "revoke", "--account", "@ben", "--note", "x"); err != nil {
		t.Fatal(err)
	}
	if e.reason(x) != "revoked" || e.reason(b) != "revoked" {
		t.Fatal("S25")
	}
	e.want(e.call("POST", "/v1/sites/claims", ben, map[string]any{"host": "ben.com"}), 403, "not_claimable")
}

// S26: deny. A name that is no host key (com, a typo) is refused: it would
// cover every site under it.
func TestDeny(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	for _, h := range []string{"org", "Example.org", "www.example.org"} {
		if _, err := e.ops("claims", "deny", h, "add", "--note", "x"); err == nil {
			t.Fatalf("denied %s", h)
		}
	}
	a := e.prove(ana, "example.org")
	b := e.prove(ana, "blog.example.org")
	if _, err := e.ops("claims", "deny", "example.org", "add", "--exact", "yes", "--note", "x"); err != nil {
		t.Fatal(err)
	}
	if e.reason(a) != "denied" || e.state(b) != "active" {
		t.Fatal("--exact")
	}
	if _, err := e.ops("claims", "deny", "example.org", "add", "--note", "x"); err != nil {
		t.Fatal(err)
	}
	if e.reason(b) != "denied" {
		t.Fatal("parent deny")
	}
	if _, err := e.ops("claims", "deny", "example.org", "remove", "--note", "x"); err != nil {
		t.Fatal(err)
	}
	if e.state(b) != "ended" {
		t.Fatal("remove changed an ended claim")
	}
}

// S27: a ban ends claims; a banned candidate is passed over.
func TestBan(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.old("ana"), e.old("ben"), e.old("cy")
	a := e.prove(ana, host)
	if _, err := e.ops("ban", "@ana", "--rule", "3", "--reason", "account"); err != nil {
		t.Fatal(err)
	}
	if e.reason(a) != "banned" {
		t.Fatal(e.reason(a))
	}
	b := e.start(ben, "z.com")
	e.clock.Advance(time.Second) // ben's claim is the older: it is offered first
	c := e.start(cy, "z.com")
	e.zone.add(name("z.com"), b.value)
	e.zone.add(name("z.com"), c.value)
	e.exec(`UPDATE accounts SET banned_at = $1 WHERE id = $2`, t0, ben.id) // banned out of band, claims untouched
	e.later(claims.FirstLook)
	if e.reason(b) != "banned" || e.state(c) != "active" {
		t.Fatalf("%s %s / %s", e.state(b), e.reason(b), e.state(c))
	}
}

// S28: Delete Account clears the account from claims and the log.
func TestDeleteAccount(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	a := e.prove(ana, host)
	e.want(e.call("DELETE", "/v1/sites/claims/"+a.id, ana, nil), 204, "")
	e.prove(ana, "three.com")
	if _, err := e.ops("claims", "revoke", "three.com", "--note", "x"); err != nil {
		t.Fatal(err)
	}
	e.start(ana, "two.com")
	if r := e.call("POST", "/v1/account/delete", ana, map[string]any{}); r.Status/100 != 2 {
		t.Fatalf("delete: %d %s", r.Status, r.Raw)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE command LIKE 'claims %' AND account_id IS NOT NULL`); n != 0 {
		t.Fatal("the operator's log still ties the site to the account")
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE command = 'claims revoke three.com'`); n != 1 {
		t.Fatal("the revoke is not in the operator's log")
	}
	if n := e.count(`SELECT count(*) FROM site_claims WHERE account_id IS NOT NULL OR (record_value IS NOT NULL AND state = 'ended')`); n != 0 {
		t.Fatalf("%d rows name the account", n)
	}
	if n := e.count(`SELECT count(*) FROM site_claim_log WHERE actor IS NOT NULL`); n != 0 {
		t.Fatal("log names the account")
	}
	if e.count(`SELECT count(*) FROM site_claims WHERE state <> 'ended'`) != 0 {
		t.Fatal("a claim lives on")
	}
	if e.count(`SELECT count(*) FROM site_claim_denied WHERE account_id IS NOT NULL`)+
		e.count(`SELECT count(*) FROM site_claim_denied WHERE host = 'three.com'`) != 0 {
		t.Fatal("its bar outlived the account, or became everyone's")
	}
}

// S29: the cap of 20 keeps the 21st waiting.
func TestHeldCap(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	var first started
	for i := 0; i < 20; i++ {
		h := fmt.Sprintf("s%d.com", i)
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, active_at, confirmed_until, effects_until)
			VALUES ($1, $2, $3, $4, 'active', $5, $5, $6, $7)`, ids.NewV4(), h, ana.id, claims.NewValue(), t0, t0.Add(72*time.Hour), t0.Add(7*day))
		if i == 0 {
			first.id = e.text(`SELECT id::text FROM site_claims WHERE host = $1`, h)
		}
	}
	e.want(e.call("POST", "/v1/sites/claims", ana, map[string]any{"host": "s20.com"}), 429, "rate_limited") // L3
	e.exec(`UPDATE site_claims SET state = 'paused' WHERE id = $1`, first.id)
	e.exec(`UPDATE site_claims SET state = 'ended', end_reason = 'released', ended_at = $2 WHERE id = $1`, first.id, t0)
	c := e.start(ana, "s20.com")
	e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, active_at, confirmed_until, effects_until)
		VALUES ($1, 'extra.com', $2, $3, 'active', $4, $4, $5, $6)`, ids.NewV4(), ana.id, claims.NewValue(), t0, t0.Add(72*time.Hour), t0.Add(7*day))
	e.zone.add(name("s20.com"), c.value)
	e.later(claims.FirstLook)
	if e.state(c) != "waiting" {
		t.Fatalf("S29: %s", e.state(c))
	}
	e.exec(`UPDATE site_claims SET state = 'ended', end_reason = 'released', ended_at = $1 WHERE host = 'extra.com'`, e.clock.Now())
	e.later(day)
	if e.state(c) != "active" {
		t.Fatalf("S29 after a release: %s", e.state(c))
	}
}

// S32, S33, S34, L8: look now.
func TestLookNow(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	c := e.start(ana, host)
	e.want(e.call("POST", "/v1/sites/claims/"+c.id+"/check", ben, nil), 404, "not_found")
	e.zone.set(name(host), "plain-site="+strings.Repeat("q", 32))
	r := e.want(e.call("POST", "/v1/sites/claims/"+c.id+"/check", ana, nil), 200, "")
	if r.str("problem") != "wrong_value" {
		t.Fatalf("S33: %s", r.Raw)
	}
	// S32: in the cooldown nothing is asked.
	asked := e.zone.asked
	e.zone.add(name(host), c.value)
	r = e.want(e.call("POST", "/v1/sites/claims/"+c.id+"/check", ana, nil), 200, "")
	if e.zone.asked != asked || r.str("state") != "pending" {
		t.Fatal("S32: looked in the cooldown")
	}
	e.clock.Advance(31 * time.Second)
	r = e.want(e.call("POST", "/v1/sites/claims/"+c.id+"/check", ana, nil), 200, "")
	if r.str("state") != "active" {
		t.Fatalf("look now did not activate: %s", r.Raw)
	}
	// S32: while the job holds the lease.
	d := e.start(ben, "ben.com")
	e.exec(`UPDATE site_claim_hosts SET leased_until = $2 WHERE host = $1`, "ben.com", e.clock.Now().Add(time.Minute))
	asked = e.zone.asked
	e.want(e.call("POST", "/v1/sites/claims/"+d.id+"/check", ben, nil), 200, "")
	if e.zone.asked != asked {
		t.Fatal("S32: looked under the job's lease")
	}
	// L9: 20 an hour per account and host, then L8: 30 a day per claim.
	// A refused look asks nothing and counts nothing.
	e.exec(`UPDATE site_claim_hosts SET leased_until = NULL`)
	e.clock.Set(e.clock.Now().Truncate(day).Add(day)) // a fresh UTC day and hour
	looks := func(n int, step time.Duration) int {
		asked := 0
		for i := 0; i < n; i++ {
			e.clock.Advance(step)
			before := e.zone.asked
			e.want(e.call("POST", "/v1/sites/claims/"+d.id+"/check", ben, nil), 200, "")
			if e.zone.asked > before {
				asked++
			}
		}
		return asked
	}
	if n := looks(25, 31*time.Second); n != 20 {
		t.Fatalf("L9: %d looks in an hour, want 20", n)
	}
	if n := e.count(`SELECT coalesce(sum(n), 0) FROM rate_counters WHERE kind = 'claim_look_host' AND scope = 'ben.com'`); n != 20 {
		t.Fatalf("L9: %d counted", n)
	}
	if n := looks(15, time.Hour); n != 10 {
		t.Fatalf("L8: %d more looks that day, want 10", n)
	}
	if n := e.count(`SELECT coalesce(sum(n), 0) FROM rate_counters WHERE kind = 'claim_look' AND scope = $1`, d.id); n != 30 {
		t.Fatalf("L8: %d counted", n)
	}
}

// S35: GET lists one's own open claims and those ended in 30 days.
func TestList(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.prove(ana, host)
	e.start(ana, "two.com")
	e.start(ben, "ben.com")
	e.want(e.call("DELETE", "/v1/sites/claims/"+a.id, ana, nil), 204, "")
	r := e.want(e.call("GET", "/v1/sites/claims", ana, nil), 200, "")
	if list, _ := r.Body["claims"].([]any); len(list) != 2 {
		t.Fatalf("%s", r.Raw)
	}
	e.clock.Advance(31 * day)
	r = e.want(e.call("GET", "/v1/sites/claims", ana, nil), 200, "")
	if list, _ := r.Body["claims"].([]any); len(list) != 1 || strings.Contains(r.Raw, "ben.com") {
		t.Fatalf("%s", r.Raw)
	}
}

// S36: no Site Comments answer changes by one byte when a host is claimed,
// paused or released, whoever asks: a stranger, the holder, an old build.
func TestReadUnchanged(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	post := func(u *user, body string, parent any) string {
		id := ids.NewV7(e.clock.Now()).String()
		b := map[string]any{"id": id, "host": host, "body": body}
		if parent != nil {
			b["parent_id"] = parent
		}
		e.want(e.call("POST", "/v1/comments", u, b), 201, "")
		return id
	}
	root := post(ana, "From the owner", nil)
	reply := post(ben, "A reply", root)
	eight := []string{root, reply} // the route takes exactly 8
	for len(eight) < 8 {
		eight = append(eight, ids.NewV7(e.clock.Now()).String())
	}
	read := func() string {
		all := ""
		for _, u := range []*user{nil, ana, ben} {
			for _, q := range []struct {
				path string
				body map[string]any
			}{
				{"/v1/comments/read", map[string]any{"host": host}},
				{"/v1/comments/replies", map[string]any{"host": host, "parent_id": root}},
				{"/v1/comments/get", map[string]any{"host": host, "ids": eight}},
				{"/v1/comments/one", map[string]any{"host": host, "id": reply}},
			} {
				r := e.call("POST", q.path, u, q.body)
				if r.Status != 200 {
					t.Fatalf("%s: %d %s", q.path, r.Status, r.Raw)
				}
				all += q.path + r.Raw + "\n"
			}
		}
		return all
	}
	before := read()
	c := e.prove(ana, host)
	if got := read(); got != before {
		t.Fatalf("claimed: %s vs %s", before, got)
	}
	e.zone.remove(name(host), c.value)
	e.later(time.Hour)
	if got := read(); e.state(c) != "paused" || got != before {
		t.Fatalf("paused (%s): %s vs %s", e.state(c), before, got)
	}
	e.want(e.call("DELETE", "/v1/sites/claims/"+c.id, ana, nil), 204, "")
	if got := read(); got != before {
		t.Fatalf("released: %s vs %s", before, got)
	}
}

// device gives the account a signed-in device with a push token.
func (e *env) device(u *user) ids.ID {
	id := ids.NewV4()
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment, push_secret)
		VALUES ($1, $2, $3, 1, $4, 'production', $5)`, id, u.id, make([]byte, 32), id.String(), make([]byte, 32))
	return id
}

// pushes are the bodies queued for a device, oldest first.
func (e *env) pushes(d ids.ID) string {
	return e.text(`SELECT coalesce(string_agg(replace(body, '%@', coalesce(site, '')), '|' ORDER BY id), '') FROM push_jobs WHERE device_id = $1 AND kind = 'o' AND seq = 1`, d)
}

// §3.5, §5.4: a claim's pushes go to the claimant's own devices and name
// the site only; Plain's owner gets "New site claim", which names nothing.
// A rival is told nothing. Each has a collapse id of its own (seq 1).
func TestPushes(t *testing.T) {
	e := newEnv(t)
	ana, ben, staff := e.old("ana"), e.old("ben"), e.old("staff")
	e.exec(`INSERT INTO moderators (account_id, since) VALUES ($1, $2)`, staff.id, t0)
	da, db, ds := e.device(ana), e.device(ben), e.device(staff)
	a := e.prove(ana, host)
	b := e.prove(ben, host)
	e.zone.remove(name(host), a.value)
	e.later(time.Hour)
	if e.state(b) != "waiting" || e.pushes(db) != "" {
		t.Fatalf("the rival was told: %q", e.pushes(db))
	}
	if _, err := e.ops("claims", "revoke", host, "--note", "x"); err != nil {
		t.Fatal(err)
	}
	if got := e.pushes(da); got != "example.com is yours to manage.|Plain can't find example.com's record.|You no longer manage example.com." {
		t.Fatalf("claimant: %q", got)
	}
	if got := e.pushes(ds); got != "New site claim" {
		t.Fatalf("owner: %q", got)
	}
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE kind = 'o' AND seq = 0`); n != 0 {
		t.Fatalf("%d claim pushes share the report alert's collapse id", n)
	}
}

// A ban or a deletion that ran without this service's step (a restore's
// ApplyBanObject, a build from before site claims) still ends the claims at
// the next hourly reconcile, which also takes a gone account's name away.
func TestBannedOrGoneElsewhere(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a, b := e.prove(ana, host), e.prove(ben, "ben.com")
	e.exec(`UPDATE accounts SET banned_at = $1, ban_rule = 3 WHERE id = $2`, e.clock.Now(), ana.id)
	e.exec(`DELETE FROM sessions WHERE account_id = $1`, ben.id)
	e.exec(`DELETE FROM accounts WHERE id = $1`, ben.id)
	if err := e.app.Jobs.RunNow(context.Background(), "reconcile_site_claims"); err != nil {
		t.Fatal(err)
	}
	if e.reason(a) != "banned" || e.reason(b) != "account_deleted" {
		t.Fatalf("%s %s / %s %s", e.state(a), e.reason(a), e.state(b), e.reason(b))
	}
	if n := e.count(`SELECT (SELECT count(*) FROM site_claims WHERE account_id = $1) + (SELECT count(*) FROM site_claim_log WHERE actor = $1)`, ben.id); n != 0 {
		t.Fatalf("%d rows still name a gone account", n)
	}
	if n := e.count(`SELECT count(*) FROM site_claims WHERE account_id = $1`, ana.id); n != 1 {
		t.Fatal("a banned account's claim lost its account")
	}
}

// A site just proved is looked at next an hour later, not sooner: its own
// answer was known, so no retry is due.
func TestFirstRecheck(t *testing.T) {
	e := newEnv(t)
	e.prove(e.old("ana"), host)
	var next, active time.Time
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT h.next_check, c.active_at FROM site_claim_hosts h JOIN site_claims c USING (host) WHERE host = $1`, host).Scan(&next, &active); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT retries FROM site_claim_hosts WHERE host = $1`, host); n != 0 || next.Sub(active) != time.Hour {
		t.Fatalf("%d retries, next look %s after", n, next.Sub(active))
	}
}

// A rival's look that learns nothing never puts the holder's next look off
// and spends none of its retries.
func TestBlindLookKeepsHoldersSchedule(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	e.prove(ana, host)
	e.later(time.Hour)
	b := e.start(ben, host)
	e.clock.Advance(2 * time.Hour)
	soon := e.clock.Now().Add(5 * time.Minute)
	e.exec(`UPDATE site_claim_hosts SET next_check = $1, retries = 0`, soon)
	for i := range 3 {
		e.zone.setDown(i, true)
	}
	for range 6 {
		e.want(e.call("POST", "/v1/sites/claims/"+b.id+"/check", ben, nil), 200, "")
		e.clock.Advance(31 * time.Second)
	}
	if n := e.count(`SELECT count(*) FROM site_claim_hosts WHERE next_check <= $1 AND retries = 0`, soon); n != 1 {
		t.Fatalf("the holder's look moved: %s", e.text(`SELECT next_check::text || ' ' || retries FROM site_claim_hosts`))
	}
}

// A phone that hangs up during "look now" does not make the look fail.
func TestLookOutlivesTheRequest(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	c := e.start(ana, host)
	e.zone.add(name(host), c.value)
	entered, release := make(chan struct{}, 8), make(chan struct{})
	e.zone.mu.Lock()
	e.zone.hold = func() { entered <- struct{}{}; <-release }
	e.zone.mu.Unlock()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "POST", e.base+"/v1/sites/claims/"+c.id+"/check", nil)
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("X-Real-IP", "10.8.0.1")
	req.Header.Set("Authorization", "Bearer "+ana.token)
	done := make(chan struct{})
	go func() {
		if res, err := http.DefaultClient.Do(req); err == nil {
			res.Body.Close()
		}
		close(done)
	}()
	<-entered
	cancel()
	<-done
	time.Sleep(200 * time.Millisecond) // the server sees the hang-up
	close(release)
	for i := 0; e.state(c) != "active"; i++ {
		if i == 200 {
			t.Fatalf("%s, problem %s", e.state(c), e.text(`SELECT problem FROM site_claims WHERE id = $1`, c.id))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// A claim that slipped past a deny ends at the next reconcile, and starting
// it again is refused meanwhile.
func TestReconcileDenied(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	a, b := e.prove(ana, "blog.example.org"), e.start(ana, "example.org")
	c := e.start(ana, host)
	e.exec(`INSERT INTO site_claim_denied (host, at) VALUES ('example.org', $1)`, t0)
	e.want(e.call("POST", "/v1/sites/claims", ana, map[string]any{"host": "example.org"}), 403, "not_claimable")
	if err := e.app.Jobs.RunNow(context.Background(), "reconcile_site_claims"); err != nil {
		t.Fatal(err)
	}
	if e.reason(a) != "denied" || e.reason(b) != "denied" || e.state(c) != "pending" {
		t.Fatalf("%s %s %s", e.state(a), e.state(b), e.state(c))
	}
}

// A run that could look at nothing because the database failed is a failed
// run, never a good one.
func TestRunReportsCounterError(t *testing.T) {
	e := newEnv(t)
	e.start(e.old("ana"), host)
	e.exec(`UPDATE site_claim_hosts SET next_check = $1`, t0.Add(-time.Minute))
	e.exec(`ALTER TABLE rate_counters RENAME TO rate_counters_gone`)
	if err := e.app.Jobs.RunNow(context.Background(), "check_site_claims"); err == nil {
		t.Fatal("reported as a good run")
	}
}

// S27: the guard inside the activation itself refuses a banned account.
func TestActivationRefusesBanned(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	c := e.start(ana, host)
	e.zone.add(name(host), c.value)
	e.exec(`UPDATE accounts SET banned_at = $1 WHERE id = $2`, t0, ana.id)
	if err := claims.ApplyForTest(e.app.Claims, context.Background(), host, 0); err != nil {
		t.Fatal(err)
	}
	if e.reason(c) != "banned" {
		t.Fatalf("%s", e.state(c))
	}
}

// S38: strangers' pending claims on a held host are not loaded or moved.
func TestStrangersCostNothing(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	a := e.prove(ana, host)
	for i := 0; i < 600; i++ {
		who := ids.NewV4()
		e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`, who, t0, fmt.Sprintf("s%d", i), who[:])
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, expires_at)
			VALUES ($1, $2, $3, $4, 'pending', $5, $6)`, ids.NewV4(), host, who, claims.NewValue(), e.clock.Now(), e.clock.Now().Add(7*day))
	}
	e.later(time.Hour)
	if e.state(a) != "active" || e.count(`SELECT count(*) FROM site_claims WHERE state = 'pending'`) != 600 {
		t.Fatal("pending claims moved")
	}
	if e.count(`SELECT count(*) FROM site_claim_log WHERE action <> 'started' AND claim_id NOT IN (SELECT id FROM site_claims WHERE id = $1)`, a.id) != 0 {
		t.Fatal("pending claims logged")
	}
}

// S18 (with the store), S39: expiry and the sweep.
func TestExpiryAndSweep(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	p := e.start(ana, host)
	e.clock.Advance(7 * day)
	e.zone.add(name(host), p.value)
	e.job()
	if e.reason(p) != "expired" {
		t.Fatalf("S18: %s", e.reason(p))
	}
	e.clock.Advance(31 * day)
	if err := e.app.Jobs.RunNow(context.Background(), "sweep_site_claims"); err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM site_claims`)+e.count(`SELECT count(*) FROM site_claim_hosts`) != 0 {
		t.Fatal("S39: not swept")
	}
}

// L1, L2, L4: the start's limits.
func TestStartLimits(t *testing.T) {
	e := newEnv(t)
	ana, kid := e.old("ana"), e.user("kid", day)
	for i := 0; i < 3; i++ {
		e.start(ana, fmt.Sprintf("a%d.com", i))
	}
	r := e.want(e.call("POST", "/v1/sites/claims", ana, map[string]any{"host": "a3.com"}), 429, "rate_limited")
	if r.Body["limit"] != "daily" {
		t.Fatalf("L1: %s", r.Raw)
	}
	e.start(kid, "k0.com")
	r = e.want(e.call("POST", "/v1/sites/claims", kid, map[string]any{"host": "k1.com"}), 429, "rate_limited")
	if r.Body["limit"] != "open" {
		t.Fatalf("L2 young: %s", r.Raw)
	}
	e.clock.Advance(day)
	e.start(ana, "a3.com")
	e.start(ana, "a4.com")
	e.clock.Advance(day)
	r = e.want(e.call("POST", "/v1/sites/claims", ana, map[string]any{"host": "a5.com"}), 429, "rate_limited")
	if r.Body["limit"] != "open" {
		t.Fatalf("L2: %s", r.Raw)
	}
	_ = ana
}

// S31: an answer whose lease was taken over is dropped.
func TestStaleAnswerDropped(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	c := e.start(ana, host)
	e.zone.add(name(host), c.value)
	// Lease 1 is taken, then lease 2 after lease 1 ran out; lease 1's
	// answer arrives last.
	e.exec(`UPDATE site_claim_hosts SET lease_seq = 1, leased_until = $2 WHERE host = $1`, host, e.clock.Now().Add(-time.Second))
	e.exec(`UPDATE site_claim_hosts SET lease_seq = 2, leased_until = $2 WHERE host = $1`, host, e.clock.Now().Add(time.Minute))
	if err := claims.ApplyForTest(e.app.Claims, context.Background(), host, 1); err != nil {
		t.Fatal(err)
	}
	if e.state(c) != "pending" {
		t.Fatal("a stale answer was applied")
	}
	if err := claims.ApplyForTest(e.app.Claims, context.Background(), host, 2); err != nil {
		t.Fatal(err)
	}
	if e.state(c) != "active" {
		t.Fatal("the live answer was not applied")
	}
}

// S30: one account with 19 held; two hosts try to activate it at once.
func TestConcurrentActivation(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	for i := 0; i < 19; i++ {
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, active_at, confirmed_until, effects_until)
			VALUES ($1, $2, $3, $4, 'active', $5, $5, $6, $7)`, ids.NewV4(), fmt.Sprintf("h%d.com", i), ana.id, claims.NewValue(), t0, t0.Add(72*time.Hour), t0.Add(7*day))
	}
	e.exec(`UPDATE site_claims SET created_at = $1`, t0.Add(-day)) // keep the start limits out of the way
	var cs []started
	for _, h := range []string{"x1.com", "x2.com"} {
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, expires_at)
			VALUES ($1, $2, $3, $4, 'pending', $5, $6)`, ids.NewV4(), h, ana.id, claims.NewValue(), t0, t0.Add(7*day))
		e.exec(`INSERT INTO site_claim_hosts (host, next_check, lease_seq, leased_until) VALUES ($1, $2, 1, $3)`, h, t0, t0.Add(time.Minute))
		id := e.text(`SELECT id::text FROM site_claims WHERE host = $1`, h)
		v := e.text(`SELECT record_value FROM site_claims WHERE host = $1`, h)
		e.zone.add(name(h), v)
		cs = append(cs, started{id: id, value: v})
	}
	var wg sync.WaitGroup
	for _, h := range []string{"x1.com", "x2.com"} {
		wg.Add(1)
		go func(h string) {
			defer wg.Done()
			if err := claims.ApplyForTest(e.app.Claims, context.Background(), h, 1); err != nil {
				t.Error(err)
			}
		}(h)
	}
	wg.Wait()
	states := e.state(cs[0]) + "," + e.state(cs[1])
	if states != "active,waiting" && states != "waiting,active" {
		t.Fatalf("S30: %s", states)
	}
}

// S40: the owner's "New site claim" push at most once an hour.
func TestOwnerPushCap(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	e.prove(ana, host)
	first := e.text(`SELECT claims_push_at::text FROM settings`)
	e.prove(ben, "ben.com")
	if got := e.text(`SELECT claims_push_at::text FROM settings`); got != first {
		t.Fatal("two owner pushes within an hour")
	}
}

// L17: unknown answers retry at most 4 times a day.
func TestRetryCap(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	e.prove(ana, host)
	e.later(13 * time.Hour) // past the first re-checks
	e.zone.setDown(0, true)
	e.zone.setDown(1, true)
	start := e.clock.Now().Truncate(day).Add(day) // a fresh UTC day
	e.clock.Set(start)
	e.exec(`UPDATE site_claim_hosts SET next_check = $1`, start)
	looks := 0
	for i := 0; i < 24*4; i++ { // every 15 minutes for a day
		before := e.zone.asked
		e.job()
		if e.zone.asked > before {
			looks++
		}
		e.clock.Advance(15 * time.Minute)
	}
	if looks > 1+4+1 {
		t.Fatalf("L17: %d looks in a day", looks)
	}
}

// S12 in both id orders: the replaced holder ends before its successor
// activates, whichever row comes first.
func TestReplacementIDOrder(t *testing.T) {
	for _, holderFirst := range []bool{true, false} {
		e := newEnv(t)
		ana, ben := e.old("ana"), e.old("ben")
		lo, hi := ids.ID{15: 1}, ids.ID{0: 0xff, 15: 2}
		holder, rival := lo, hi
		if !holderFirst {
			holder, rival = hi, lo
		}
		now := e.clock.Now()
		va, vb := claims.NewValue(), claims.NewValue()
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, active_at, confirmed_until, effects_until, replace_after)
			VALUES ($1, $2, $3, $4, 'paused', $5, $5, $6, $7, $8)`, holder, host, ana.id, va, now.Add(-5*day), now.Add(-time.Hour), now.Add(5*day), now.Add(-time.Minute))
		e.exec(`INSERT INTO site_claims (id, host, account_id, record_value, state, created_at, expires_at)
			VALUES ($1, $2, $3, $4, 'waiting', $5, $6)`, rival, host, ben.id, vb, now.Add(-2*day), now.Add(20*day))
		e.exec(`INSERT INTO site_claim_hosts (host, next_check, held_until) VALUES ($1, $2, $3)`, host, now, now.Add(-time.Hour))
		e.zone.set(name(host), vb)
		e.job()
		h, r := started{id: holder.String()}, started{id: rival.String()}
		if e.reason(h) != "replaced" || e.state(r) != "active" {
			t.Fatalf("holder first %v: %s %s / %s", holderFirst, e.state(h), e.reason(h), e.state(r))
		}
	}
}

// A pending claim not yet proved keeps its schedule: 5, 15, 30 and 60
// minutes after the start, though its row is never loaded.
func TestPendingSchedule(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	e.start(ana, host)
	at := time.Duration(0)
	for _, next := range []time.Duration{5 * time.Minute, 15 * time.Minute, 30 * time.Minute, time.Hour, 90 * time.Minute} {
		if n := e.count(`SELECT count(*) FROM site_claim_hosts WHERE host = $1 AND next_check = $2`, host, t0.Add(next)); n != 1 {
			t.Fatalf("at %v the next look is at %s, want %v after the start", at, e.text(`SELECT next_check::text FROM site_claim_hosts WHERE host = $1`, host), next)
		}
		e.later(next - at)
		at = next
	}
}

// L19: a spent lane waits for the next UTC day and never crowds out the
// other lane.
func TestBudgetLanes(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	e.prove(ana, host)
	e.later(time.Hour) // a held check: the held lane's counter exists
	e.exec(`UPDATE rate_counters SET n = 250000 WHERE kind = 'claim_checks' AND scope = 'held'`)
	e.exec(`UPDATE site_claim_hosts SET next_check = $2 WHERE host = $1`, host, e.clock.Now())
	b := e.start(ben, "ben.com")
	e.zone.add(name("ben.com"), b.value)
	e.later(claims.FirstLook)
	if e.state(b) != "active" {
		t.Fatalf("the other lane starved: %s", e.state(b))
	}
	tomorrow := e.clock.Now().Truncate(day).Add(day)
	if n := e.count(`SELECT count(*) FROM site_claim_hosts WHERE host = $1 AND next_check >= $2`, host, tomorrow); n != 1 {
		t.Fatal("the spent lane's host is due again today")
	}
}
