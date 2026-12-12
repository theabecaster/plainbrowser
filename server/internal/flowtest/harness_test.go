package flowtest_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/apple/appletest"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

const (
	prodAud    = "dev.abrahamgonzalez.plainbrowser"
	prodRP     = "plainbrowser.com"
	prodOrigin = "https://plainbrowser.com"
)

var (
	enc = base64.RawURLEncoding
	t0  = time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	// tombstoneKey is vector V10's key: bytes 00 01 … 1f.
	tombstoneKey = func() []byte {
		b := make([]byte, 32)
		for i := range b {
			b[i] = byte(i)
		}
		return b
	}()
)

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// hooks records what auth asked of the devices layer.
type hooks struct {
	mu        sync.Mutex
	signedOut []ids.ID
	deleted   []ids.ID
}

func (h *hooks) DevicesSignedOut(_ context.Context, _ pgx.Tx, _ ids.ID, devices []ids.ID, _ time.Time) error {
	h.mu.Lock()
	h.signedOut = append(h.signedOut, devices...)
	h.mu.Unlock()
	return nil
}

func (h *hooks) SessionsEnded(context.Context, pgx.Tx, ids.ID, []ids.ID) error { return nil }

func (h *hooks) DeleteAccountData(_ context.Context, _ pgx.Tx, account ids.ID, _ time.Time) error {
	h.mu.Lock()
	h.deleted = append(h.deleted, account)
	h.mu.Unlock()
	return nil
}

func (h *hooks) PreserveForReports(context.Context, pgx.Tx, ids.ID, [][]byte, []byte, time.Time) error {
	return nil
}

func (h *hooks) devicesSignedOut() []ids.ID {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]ids.ID(nil), h.signedOut...)
}

// env is one in-process server with fakes for Apple and the bucket.
type env struct {
	t      *testing.T
	app    *app.App
	clock  *clock.Fake
	signer *appletest.Signer
	apple  *appletest.API
	bucket *bucket.Memory
	push   *apnstest.Fake
	mail   *mail.Recorder
	cfg    config.Config
	deps   app.Deps
	pushN  int // pushes a test has already looked at
	hooks  *hooks
	logs   *syncBuffer
	base   string
	// secrets collects every token, nonce, challenge, code, credential id
	// and sub the tests used; test X1 scans the log for them.
	secrets []string
	codeN   int
	mu      sync.Mutex
	addrN   int
}

func newEnv(t *testing.T) *env { return newEnvWith(t, false) }

// newDeviceEnv runs the real devices layer as auth's hooks.
func newDeviceEnv(t *testing.T) *env { return newEnvWith(t, true) }

func newEnvWith(t *testing.T, realDevices bool) *env {
	t.Helper()
	e := &env{t: t, clock: clock.NewFake(t0), signer: appletest.NewSigner("kid1"), hooks: &hooks{}, logs: &syncBuffer{}}
	e.apple = appletest.NewAPI(e.signer)
	e.bucket = bucket.NewMemory(e.clock.Now)
	e.push = apnstest.New(e.clock.Now)
	e.mail = &mail.Recorder{}
	cfg := config.Config{Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 16,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: tombstoneKey, AppleAudiences: []string{prodAud},
		TrustProxyHeader: true, PasskeyRPID: prodRP, PasskeyOrigin: prodOrigin, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		APNs: config.APNs{Topic: prodAud}, WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com",
		BlockedWords: wordlist.Default()}
	deps := app.Deps{Log: slog.New(slog.NewJSONHandler(e.logs, nil)), Clock: e.clock,
		AppleKeys: e.signer, Apple: e.apple, Bucket: e.bucket, Push: e.push, Mail: e.mail, ManualJobs: true}
	if !realDevices {
		deps.Hooks = e.hooks
	}
	a, err := app.Start(context.Background(), cfg, deps)
	if err != nil {
		t.Fatal(err)
	}
	e.cfg, e.deps = cfg, deps
	e.app, e.base = a, "http://"+a.Addr()
	a.Auth.Sleep = func(context.Context, time.Duration) {}
	// The flow tests make more calls than the limits of auth §11 allow.
	// A trigger keeps every counter at zero until a test turns limits on.
	e.exec(`CREATE FUNCTION test_zero() RETURNS trigger AS $$ BEGIN NEW.n := 0; RETURN NEW; END $$ LANGUAGE plpgsql`)
	e.exec(`CREATE TRIGGER test_zero BEFORE INSERT OR UPDATE ON rate_limits FOR EACH ROW EXECUTE FUNCTION test_zero()`)
	t.Cleanup(func() {
		// X1: no test's log holds a secret the test handled.
		logs := e.logs.String()
		e.mu.Lock()
		secrets := append([]string(nil), e.secrets...)
		e.mu.Unlock()
		seen := make(map[string]struct{}, len(secrets))
		for _, s := range secrets {
			if s == "" {
				continue
			}
			if _, dup := seen[s]; dup {
				continue
			}
			seen[s] = struct{}{}
			if hit, ok := findSecretInLogs(logs, s, secrets...); ok {
				t.Error(hit.Report())
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = e.app.Close(ctx)
	})
	return e
}

// restart stops the server and starts it again on the same database, with
// the configuration changed by edit: a deploy, or a start after a restore.
func (e *env) restart(edit func(*config.Config)) {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = e.app.Close(ctx)
	cfg := e.cfg
	if edit != nil {
		edit(&cfg)
	}
	a, err := app.Start(context.Background(), cfg, e.deps)
	if err != nil {
		e.t.Fatal(err)
	}
	e.app, e.base = a, "http://"+a.Addr()
	if a.Auth != nil {
		a.Auth.Sleep = func(context.Context, time.Duration) {}
	}
}

// ops runs one plain-server command against the test's database and
// bucket and returns what it printed.
func (e *env) ops(args ...string) (string, error) {
	e.t.Helper()
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out}
	err := env.Run(context.Background(), withTarget(e.app.Pool, args))
	return out.String(), err
}

// mustOps fails the test when the command fails.
func (e *env) mustOps(args ...string) string {
	e.t.Helper()
	out, err := e.ops(args...)
	if err != nil {
		e.t.Fatalf("plain-server %v: %v", args, err)
	}
	return out
}

func (e *env) secret(s string) string {
	e.mu.Lock()
	e.secrets = append(e.secrets, s)
	e.mu.Unlock()
	return s
}

// resp is a decoded answer.
type resp struct {
	Status int
	Body   map[string]any
	Header http.Header
}

func (r resp) code() string {
	s, _ := r.Body["error"].(string)
	return s
}

func (r resp) str(path ...string) string {
	var v any = r.Body
	for _, p := range path {
		m, _ := v.(map[string]any)
		v = m[p]
	}
	s, _ := v.(string)
	return s
}

// call sends one request. token "" sends no Authorization header.
func (e *env) call(method, path, token string, body any) resp {
	e.t.Helper()
	return e.callFrom("", method, path, token, body)
}

func (e *env) callFrom(addr, method, path, token string, body any) resp {
	e.t.Helper()
	return e.callHeaders(nil, addr, method, path, token, body)
}

// callWith sends one request with extra headers.
func (e *env) callWith(headers map[string]string, method, path, token string, body any) resp {
	e.t.Helper()
	return e.callHeaders(headers, "", method, path, token, body)
}

func (e *env) callHeaders(headers map[string]string, addr, method, path, token string, body any) resp {
	e.t.Helper()
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			e.t.Fatal(err)
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, e.base+path, rd)
	if err != nil {
		e.t.Fatal(err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Plain-Client", "ios/412/1")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	// Every call comes from its own address unless the test pins one, so
	// the per-address limits never couple unrelated calls.
	if addr == "" {
		e.mu.Lock()
		e.addrN++
		n := e.addrN
		e.mu.Unlock()
		addr = fmt.Sprintf("10.%d.%d.%d", n>>16&255, n>>8&255, n&255)
	}
	req.Header.Set("X-Real-IP", addr)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	out := resp{Status: res.StatusCode, Header: res.Header}
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &out.Body); err != nil {
			e.t.Fatalf("%s %s: body is not JSON: %s", method, path, raw)
		}
	}
	if out.Status >= 200 && out.Status < 300 {
		if tok := out.str("session_token"); tok != "" {
			e.secret(tok)
		}
	}
	return out
}

// want fails unless the answer has the status and, for errors, the code.
func (e *env) want(r resp, status int, code string) resp {
	e.t.Helper()
	if r.Status != status || r.code() != code {
		e.t.Fatalf("got %d %q, want %d %q (%v)", r.Status, r.code(), status, code, r.Body)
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

func (e *env) gateOff() { e.exec(`UPDATE settings SET invite_gate = false`) }

// gateOn turns the invite gate back on: sign-up is open by default
// (migration 0012), and these tests cover the gate the owner can restore.
func (e *env) gateOn() { e.exec(`UPDATE settings SET invite_gate = true`) }

// invite mints an owner code.
func (e *env) invite() string {
	e.t.Helper()
	_, code, err := auth.MintInvite(context.Background(), e.app.Pool, nil, e.clock.Now())
	if err != nil {
		e.t.Fatal(err)
	}
	return e.secret(code)
}

// --- Apple ---

func (e *env) nonce(purpose, token string) string {
	e.t.Helper()
	r := e.want(e.call("POST", "/v1/auth/apple/nonce", token, map[string]any{"purpose": purpose}), 200, "")
	return e.secret(r.str("nonce"))
}

func (e *env) claims(sub, nonce string, over map[string]any) map[string]any {
	now := e.clock.Now().Unix()
	c := map[string]any{"iss": apple.Issuer, "aud": prodAud, "exp": now + 600, "iat": now,
		"sub": sub, "nonce": apple.NonceHex(nonce), "nonce_supported": true}
	for k, v := range over {
		if v == nil {
			delete(c, k)
		} else {
			c[k] = v
		}
	}
	return c
}

// appleBody builds a POST /v1/auth/apple body with a fresh nonce and a code
// the fake endpoint will exchange.
func (e *env) appleBody(purpose, sub, token string, over map[string]any) map[string]any {
	e.t.Helper()
	nonce := e.nonce(purpose, token)
	e.mu.Lock()
	e.codeN++
	n := e.codeN
	e.mu.Unlock()
	code := e.secret(fmt.Sprintf("authcode-%d-%s", n, enc.EncodeToString([]byte(sub))))
	e.secret("refresh-" + code)
	e.apple.AddCode(code, e.claims(sub, nonce, nil))
	e.secret(sub)
	return map[string]any{"purpose": purpose, "nonce": nonce,
		"identity_token": e.secret(e.signer.Token(e.claims(sub, nonce, over))), "authorization_code": code}
}

// appleSignIn signs in (creating the account when the gate is off) and
// returns the session token.
func (e *env) appleSignIn(sub string) (string, resp) {
	e.t.Helper()
	r := e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", sub, "", nil))
	if r.Status != 200 && r.Status != 201 {
		e.t.Fatalf("apple sign-in: %d %v", r.Status, r.Body)
	}
	return e.secret(r.str("session_token")), r
}

// appleSignUp runs the gate-on path: ticket, then the invite code.
func (e *env) appleSignUp(sub, code string) (string, resp) {
	e.t.Helper()
	r := e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", sub, "", nil)), 403, "invite_required")
	ticket := e.secret(r.str("signup_ticket"))
	r = e.call("POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": ticket, "invite_code": code})
	return e.secret(r.str("session_token")), r
}

func (e *env) appleReauth(sub, token string) {
	e.t.Helper()
	e.want(e.call("POST", "/v1/auth/apple", token, e.appleBody("reauth", sub, token, nil)), 204, "")
}

func (e *env) setHandle(token, handle string) {
	e.t.Helper()
	e.want(e.call("PUT", "/v1/account/handle", token, map[string]any{"handle": handle}), 200, "")
}

func (e *env) accountID(token string) ids.ID {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/account", token, nil), 200, "")
	id, err := ids.Parse(r.str("account", "id"))
	if err != nil {
		e.t.Fatal(err)
	}
	return id
}

// bind binds the token's session to a new device id, as enrollment will.
func (e *env) bind(token string) ids.ID {
	e.t.Helper()
	raw, _ := enc.DecodeString(token)
	h := sha256.Sum256(raw)
	var session ids.ID
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT id FROM sessions WHERE token_hash = $1`, h[:]).Scan(&session); err != nil {
		e.t.Fatal(err)
	}
	device := ids.NewV4()
	tx, err := e.app.Pool.Begin(context.Background())
	if err != nil {
		e.t.Fatal(err)
	}
	if err := auth.BindSession(context.Background(), tx, session, device, e.clock.Now()); err != nil {
		e.t.Fatal(err)
	}
	if err := tx.Commit(context.Background()); err != nil {
		e.t.Fatal(err)
	}
	return device
}

// --- Passkeys ---

// passkey is a test authenticator: one P-256 key and credential id.
type passkey struct {
	key     *ecdsa.PrivateKey
	id      []byte
	counter uint32
	flags   byte // without AT
	userID  []byte
}

func newPasskey() *passkey {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	id := make([]byte, 20)
	_, _ = rand.Read(id)
	return &passkey{key: key, id: id, flags: 0x1d}
}

func (p *passkey) cose() []byte {
	b := []byte{0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20}
	b = append(b, p.key.X.FillBytes(make([]byte, 32))...)
	b = append(b, 0x22, 0x58, 0x20)
	return append(b, p.key.Y.FillBytes(make([]byte, 32))...)
}

func rpHash(rp string) []byte {
	h := sha256.Sum256([]byte(rp))
	return h[:]
}

func clientData(typ, challenge, origin string) []byte {
	return []byte(`{"type":"` + typ + `","challenge":"` + challenge + `","origin":"` + origin + `"}`)
}

// attestation builds a fmt "none" attestation object.
func (p *passkey) attestation(rp string) []byte {
	ad := append([]byte{}, rpHash(rp)...)
	ad = append(ad, p.flags|0x40, 0, 0, 0, 0)
	ad = append(ad, make([]byte, 16)...)
	ad = append(ad, byte(len(p.id)>>8), byte(len(p.id)))
	ad = append(ad, p.id...)
	ad = append(ad, p.cose()...)
	out := []byte{0xa3, 0x63, 'f', 'm', 't', 0x64, 'n', 'o', 'n', 'e', 0x67, 'a', 't', 't', 'S', 't', 'm', 't', 0xa0,
		0x68, 'a', 'u', 't', 'h', 'D', 'a', 't', 'a', 0x58, byte(len(ad))}
	return append(out, ad...)
}

// assertion signs authenticator data and client data.
func (p *passkey) assertion(rp string, cd []byte) (authData, sig []byte) {
	authData = append([]byte{}, rpHash(rp)...)
	authData = append(authData, p.flags, byte(p.counter>>24), byte(p.counter>>16), byte(p.counter>>8), byte(p.counter))
	c := sha256.Sum256(cd)
	d := sha256.Sum256(append(append([]byte{}, authData...), c[:]...))
	sig, _ = ecdsa.SignASN1(rand.Reader, p.key, d[:])
	return authData, sig
}

func b(v []byte) string { return enc.EncodeToString(v) }

// passkeyRegisterBegin returns the begin answer.
func (e *env) passkeyRegisterBegin(purpose, token, invite string) resp {
	e.t.Helper()
	body := map[string]any{"purpose": purpose}
	if invite != "" {
		body["invite_code"] = invite
	}
	r := e.call("POST", "/v1/auth/passkey/register/begin", token, body)
	e.secret(r.str("challenge"))
	return r
}

func (e *env) passkeyRegisterFinish(p *passkey, begin resp, token string) resp {
	e.t.Helper()
	e.secret(b(p.id))
	p.userID, _ = enc.DecodeString(begin.str("user_id"))
	return e.call("POST", "/v1/auth/passkey/register/finish", token, map[string]any{
		"challenge_id": begin.str("challenge_id"), "credential_id": b(p.id),
		"client_data_json":   b(clientData("webauthn.create", begin.str("challenge"), prodOrigin)),
		"attestation_object": b(p.attestation(prodRP))})
}

// passkeySignUp creates an account with a new passkey.
func (e *env) passkeySignUp(invite string) (*passkey, string, resp) {
	e.t.Helper()
	p := newPasskey()
	begin := e.want(e.passkeyRegisterBegin("sign_up", "", invite), 200, "")
	r := e.passkeyRegisterFinish(p, begin, "")
	return p, e.secret(r.str("session_token")), r
}

func (e *env) passkeyBegin(purpose, token string) resp {
	e.t.Helper()
	r := e.call("POST", "/v1/auth/passkey/sign-in/begin", token, map[string]any{"purpose": purpose})
	e.secret(r.str("challenge"))
	return r
}

func (e *env) passkeyFinish(p *passkey, begin resp, token string, mutate func(body map[string]any)) resp {
	e.t.Helper()
	cd := clientData("webauthn.get", begin.str("challenge"), prodOrigin)
	ad, sig := p.assertion(prodRP, cd)
	body := map[string]any{"challenge_id": begin.str("challenge_id"), "credential_id": b(p.id),
		"client_data_json": b(cd), "authenticator_data": b(ad), "signature": b(sig), "user_handle": b(p.userID)}
	if mutate != nil {
		mutate(body)
	}
	return e.call("POST", "/v1/auth/passkey/sign-in/finish", token, body)
}

func (e *env) passkeySignIn(p *passkey) (string, resp) {
	e.t.Helper()
	r := e.passkeyFinish(p, e.want(e.passkeyBegin("sign_in", ""), 200, ""), "", nil)
	return e.secret(r.str("session_token")), r
}

func (e *env) passkeyReauth(p *passkey, token string) {
	e.t.Helper()
	e.want(e.passkeyFinish(p, e.want(e.passkeyBegin("reauth", token), 200, ""), token, nil), 204, "")
}

// run runs a job by name.
func (e *env) run(job string) {
	e.t.Helper()
	if err := e.app.Jobs.RunNow(context.Background(), job); err != nil {
		e.t.Fatalf("job %s: %v", job, err)
	}
}

// limitsOn makes the rate limits count again.
func (e *env) limitsOn() { e.exec(`DROP TRIGGER test_zero ON rate_limits`) }

// resetLimits clears the rate-limit counters, for tests that make more
// failing calls than an hour allows.
func (e *env) resetLimits() { e.exec(`DELETE FROM rate_limits`) }

// request builds a bare request carrying the token, for calling
// Authenticate as a wire endpoint would.
func (e *env) request(token string) *http.Request {
	req, _ := http.NewRequest("GET", e.base+"/v1/x", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	return req
}

// tagFor computes a tombstone tag with the exact bytes of auth §6.3.
func tagFor(key []byte, kind string, value []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte("plain-tombstone-v1\x00" + kind + "\x00"))
	m.Write(value)
	return m.Sum(nil)
}

// bindAlive keeps a bound session alive across a long clock jump in a
// test: its expiry moves to 90 days from the fake now.
func (e *env) bindAlive(token string) {
	e.t.Helper()
	raw, _ := enc.DecodeString(token)
	h := sha256.Sum256(raw)
	e.exec(`UPDATE sessions SET expires_at = $2, last_seen_at = $3 WHERE token_hash = $1`, h[:], e.clock.Now().Add(90*24*time.Hour), e.clock.Now())
}

// withTarget adds what an operator reads before a change: --account (the
// comment's author, or the account) and --rev when there is a decision.
// reports close gets the report's --rev. Tests of the target check pass
// their own; the others predate it.
func withTarget(q interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}, args []string) []string {
	has := func(f string) bool {
		for _, a := range args {
			if a == f {
				return true
			}
		}
		return false
	}
	ctx := context.Background()
	if len(args) >= 3 && args[0] == "comments" && (args[1] == "hold" || args[1] == "remove" || args[1] == "restore" || args[1] == "unsilence") {
		var author *string
		if err := q.QueryRow(ctx, `SELECT account_id::text FROM comments WHERE id::text = $1`, args[2]).Scan(&author); err != nil {
			return args
		}
		if !has("--account") {
			acc := "none"
			if author != nil {
				acc = *author
			}
			args = append(append([]string(nil), args...), "--account", acc)
		}
		var rev int
		if !has("--rev") && q.QueryRow(ctx, `SELECT rev FROM mod_events WHERE comment_id::text = $1 AND kind = 'comment' AND state = 'active'`, args[2]).Scan(&rev) == nil {
			args = append(args, "--rev", strconv.Itoa(rev))
		} else if !has("--rev") && (args[1] == "hold" || args[1] == "remove") {
			// A new decision on a comment that had one: its last revision
			// (comments show's target_rev).
			if q.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE comment_id::text = $1 AND kind = 'comment'), 0), 0)`, args[2]).Scan(&rev) == nil && rev > 0 {
				args = append(args, "--rev", strconv.Itoa(rev))
			}
		}
	}
	if len(args) >= 2 && args[0] == "ban" && !has("--rev") {
		// An account banned before: its last ban decision's revision
		// (account history's ban_rev), unless it is banned now (a repeat).
		var rev int
		if q.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE account_id = a.id AND kind = 'ban'), 0), 0)
			FROM accounts a WHERE (a.id::text = $1 OR '@' || a.handle = $1) AND a.banned_at IS NULL`, args[1]).Scan(&rev) == nil && rev > 0 {
			args = append(append([]string(nil), args...), "--rev", strconv.Itoa(rev))
		}
	}
	if len(args) >= 2 && args[0] == "unban" && !has("--rev") {
		var rev int
		if q.QueryRow(ctx, `SELECT e.rev FROM mod_events e WHERE e.kind = 'ban' AND e.state = 'active' AND (e.account_id::text = $1
			OR e.account_id = (SELECT id FROM accounts WHERE '@' || handle = $1))`, args[1]).Scan(&rev) == nil {
			args = append(append([]string(nil), args...), "--rev", strconv.Itoa(rev))
		}
	}
	if len(args) >= 3 && args[0] == "reports" && args[1] == "close" && !has("--rev") {
		var rev int
		if q.QueryRow(ctx, `SELECT rev FROM reports WHERE report_id::text = $1 UNION ALL SELECT rev FROM comment_reports WHERE id::text = $1
			UNION ALL SELECT rev FROM ai_reports WHERE report_id::text = $1`, args[2]).Scan(&rev) == nil {
			args = append(append([]string(nil), args...), "--rev", strconv.Itoa(rev))
		}
	}
	return args
}
