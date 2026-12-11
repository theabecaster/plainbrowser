package notices_test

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
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

var (
	enc = base64.RawURLEncoding
	t0  = time.Date(2026, 12, 9, 12, 0, 30, 0, time.UTC)
)

const (
	day  = 24 * time.Hour
	host = "example.com"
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

// env is one in-process server with the notices routes on (mode all), a
// fake clock, bucket, push and mail.
type env struct {
	t      *testing.T
	app    *app.App
	clock  *clock.Fake
	bucket *bucket.Memory
	push   *apnstest.Fake
	mail   *mail.Recorder
	base   string
	mu     sync.Mutex
	addrN  int
	mode   string
	// warned holds what the operator commands wrote to stderr.
	warned bytes.Buffer
	// afterRead, when set, runs between a show command's reads (ops.Env.AfterRead).
	afterRead func(step string)
}

func newEnv(t *testing.T) *env { return newEnvMode(t, "all") }

func newEnvMode(t *testing.T, mode string, change ...func(*config.Config)) *env {
	t.Helper()
	e := &env{t: t, clock: clock.NewFake(t0), mail: &mail.Recorder{}, mode: mode}
	e.bucket = bucket.NewMemory(e.clock.Now)
	e.push = apnstest.New(e.clock.Now)
	cfg := config.Config{Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 32,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		TrustProxyHeader: true, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com", ModNotices: mode, BlockedWords: wordlist.Default()}
	cfg.APNs.Topic = "com.plainbrowser.app"
	for _, c := range change {
		c(&cfg)
	}
	deps := app.Deps{Log: slog.New(slog.NewJSONHandler(&syncBuffer{}, nil)), Clock: e.clock, Bucket: e.bucket, ManualJobs: true,
		Push: e.push, Mail: e.mail}
	a, err := app.Start(context.Background(), cfg, deps)
	if err != nil {
		t.Fatal(err)
	}
	e.app, e.base = a, "http://"+a.Addr()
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
	device ids.ID
}

// user makes an active account, 30 days old, with a bound session and a
// device that has a push token.
func (e *env) user(handle string) *user {
	e.t.Helper()
	return e.userAs(handle, ids.NewV4())
}

// userAs is user with the account id given.
func (e *env) userAs(handle string, id ids.ID) *user {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	u := &user{id: id, handle: handle, token: enc.EncodeToString(raw), device: ids.NewV4()}
	now := e.clock.Now()
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`,
		u.id, now.Add(-30*day), handle, u.id[:])
	e.exec(`UPDATE account_counter SET n = n + 1`)
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], u.id, u.device, now, now.Add(3650*day))
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment)
		VALUES ($1, $2, '\x01', 1, $3, 'production')`, u.device, u.id, fmt.Sprintf("%064x", u.device[:]))
	return u
}

// session makes another bound session of u, on a new device, and
// returns its token.
func (e *env) session(u *user) string {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	now := e.clock.Now()
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], u.id, ids.NewV4(), now, now.Add(3650*day))
	return enc.EncodeToString(raw)
}

// withEmail gives the account an email sign-in address.
func (e *env) withEmail(u *user) {
	e.exec(`INSERT INTO email_identities (account_id, email, created_at, verified_at) VALUES ($1, $2, $3, $3)`,
		u.id, u.handle+"@example.org", e.clock.Now())
}

type resp struct {
	Status int
	Body   map[string]any
	Raw    string
}

func (r resp) code() string {
	s, _ := r.Body["error"].(string)
	return s
}

func (r resp) list(key string) []map[string]any {
	var out []map[string]any
	items, _ := r.Body[key].([]any)
	for _, it := range items {
		m, _ := it.(map[string]any)
		out = append(out, m)
	}
	return out
}

func (r resp) obj(key string) map[string]any {
	m, _ := r.Body[key].(map[string]any)
	return m
}

func (e *env) call(method, path, token string, body any) resp {
	e.t.Helper()
	e.mu.Lock()
	e.addrN++
	n := e.addrN
	e.mu.Unlock()
	return e.callFrom(fmt.Sprintf("10.%d.%d.%d", n>>16&255, n>>8&255, n&255), method, path, token, body)
}

func (e *env) callFrom(addr, method, path, token string, body any) resp {
	e.t.Helper()
	var rd io.Reader
	if body != nil {
		b, ok := body.([]byte)
		if !ok {
			var err error
			if b, err = json.Marshal(body); err != nil {
				e.t.Fatal(err)
			}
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
	req.Header.Set("X-Real-IP", addr)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	out := resp{Status: res.StatusCode, Raw: string(raw)}
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &out.Body); err != nil {
			e.t.Fatalf("%s %s: body is not JSON: %s", method, path, raw)
		}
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

func (e *env) str(sql string, args ...any) string {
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

// ops runs one plain-server command as the operator "owner", exactly as
// given: these tests pass --account and --rev themselves.
func (e *env) ops(args ...string) (string, error) {
	e.t.Helper()
	e.clock.Advance(time.Second) // each command a second later, so stored times order
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Warn: &e.warned, AfterRead: e.afterRead, Operator: "owner", Notices: e.mode, ServerEnv: "prod", Version: "test"}
	err := env.Run(context.Background(), args)
	return out.String(), err
}

func (e *env) mustOps(args ...string) string {
	e.t.Helper()
	out, err := e.ops(args...)
	if err != nil {
		e.t.Fatalf("plain-server %v: %v", args, err)
	}
	return out
}

// refused runs a command that must fail with want in its error and
// change nothing that snapshot reads.
func (e *env) refused(want string, args ...string) {
	e.t.Helper()
	before := e.snapshot()
	_, err := e.ops(args...)
	if err == nil || !strings.Contains(err.Error(), want) {
		e.t.Fatalf("plain-server %v: %v, want %q", args, err, want)
	}
	if after := e.snapshot(); after != before {
		e.t.Fatalf("plain-server %v changed something:\n%s\n%s", args, before, after)
	}
}

// snapshot is every moderation row that a refused command must not
// change, whole rows (counts, times and revisions included), and the number
// of operator log rows (a command that ran logs itself; a refused one does not).
func (e *env) snapshot() string {
	e.t.Helper()
	return e.rows() + "|" + e.str(`SELECT count(*)::text FROM ops_log`)
}

// rows is every moderation row, whole: what a command that changes nothing
// leaves as it was (its own log row aside).
func (e *env) rows() string {
	e.t.Helper()
	var s string
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT concat_ws('|',
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM comments t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM target_changes t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM mod_events t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM mod_floor t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM target_stamps t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM stamp_floor t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM mod_appeals t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM mod_outbox t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM report_holds t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM report_keeps t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM comment_reports t),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM reports t),
		(SELECT string_agg(id || coalesce(banned_at::text, '-'), ',' ORDER BY id) FROM accounts),
		(SELECT string_agg(t::text, ',' ORDER BY t::text) FROM sanctions t))`).Scan(&s); err != nil {
		e.t.Fatal(err)
	}
	return s
}

// post seeds a visible top-level comment by u.
func (e *env) post(u *user, body string) ids.ID {
	e.t.Helper()
	e.clock.Advance(time.Second)
	now := e.clock.Now()
	id := ids.NewV7(now)
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, $2, $3, $4, '\x00', 'visible', $5, $6, $6, $7)`, id, host, u.id, body, comments.AuthorTag(host, u.id), now, now.Add(365*day))
	return id
}

// report files a comment report by u.
func (e *env) report(u *user, comment ids.ID) ids.ID {
	e.t.Helper()
	e.clock.Advance(time.Second)
	id := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+comment.String()+"/report", u.token, map[string]any{"report_id": id, "category": 4}), 202, "")
	return id
}

// event reads a comment's or an account's latest decision.
type event struct {
	ID       string
	Phase    string
	State    string
	Rev      int
	ToastRev int
	SeenRev  int
	Silent   bool
	Shown    bool
}

func (e *env) eventOf(where string, arg any) event {
	e.t.Helper()
	var ev event
	var phase *string
	var shown *time.Time
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT id::text, phase, state, rev, toast_rev, seen_rev, silent, shown_at FROM mod_events
		WHERE `+where+` ORDER BY at DESC, id DESC LIMIT 1`, arg).Scan(&ev.ID, &phase, &ev.State, &ev.Rev, &ev.ToastRev, &ev.SeenRev, &ev.Silent, &shown); err != nil {
		e.t.Fatalf("no event where %s: %v", where, err)
	}
	if phase != nil {
		ev.Phase = *phase
	}
	ev.Shown = shown != nil
	return ev
}

func (e *env) commentEvent(c ids.ID) event {
	return e.eventOf(`comment_id = $1 AND kind = 'comment'`, c)
}
func (e *env) banEvent(u *user) event { return e.eventOf(`account_id = $1 AND kind = 'ban'`, u.id) }

func (e *env) state(c ids.ID) string {
	e.t.Helper()
	if e.count(`SELECT count(*) FROM comments WHERE id = $1`, c) == 0 {
		return "gone"
	}
	return e.str(`SELECT state FROM comments WHERE id = $1`, c)
}

// notices reads the person's list.
func (e *env) notices(u *user) resp {
	e.t.Helper()
	return e.want(e.call("GET", "/v1/account/notices", u.token, nil), 200, "")
}

// seen acknowledges one entry at a revision and returns its notice.
func (e *env) seen(u *user, id string, rev int) map[string]any {
	e.t.Helper()
	r := e.want(e.call("POST", "/v1/account/notices/seen", u.token, map[string]any{"seen": []any{map[string]any{"id": id, "rev": rev}}}), 200, "")
	list := r.list("notices")
	if len(list) != 1 {
		e.t.Fatalf("seen answered %s", r.Raw)
	}
	return list[0]
}

func (e *env) appeal(u *user, id, phase string, rev int, text string) resp {
	e.t.Helper()
	return e.call("POST", "/v1/account/notices/"+id+"/appeal", u.token, map[string]any{"text": text, "phase": phase, "rev": rev})
}

func (e *env) runJob(name string) {
	e.t.Helper()
	if err := e.app.Jobs.RunNow(context.Background(), name); err != nil {
		e.t.Fatalf("job %s: %v", name, err)
	}
}

func itoa(n int) string { return strconv.Itoa(n) }

// crev and mrev are a comment report's and a Messages report's revision
// now, as reports show says it (one sequence for every report).
func (e *env) crev(id ids.ID) int {
	return e.count(`SELECT rev FROM comment_reports WHERE id = $1`, id)
}

// targetRev is comments show's target_rev and account history's ban_rev:
// what a new decision on a target that had one passes as --rev.
func (e *env) commentRev(c ids.ID) string {
	return itoa(e.count(`SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE comment_id = $1 AND kind = 'comment'), 0), 0)`, c))
}

func (e *env) banRev(u *user) string {
	return itoa(e.count(`SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE account_id = $1 AND kind = 'ban'), 0), 0)`, u.id))
}

func (e *env) mrev(id ids.ID) int {
	return e.count(`SELECT rev FROM reports WHERE report_id = $1`, id)
}
