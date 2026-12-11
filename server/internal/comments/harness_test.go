package comments_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"github.com/jackc/pgx/v5"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

var (
	enc = base64.RawURLEncoding
	t0  = time.Date(2026, 12, 4, 12, 0, 30, 0, time.UTC)
)

const day = 24 * time.Hour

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

// env is one in-process server: the real app, routes, middleware and
// devices layer, on a fresh database, with a fake clock and bucket.
type env struct {
	t      *testing.T
	app    *app.App
	clock  *clock.Fake
	bucket *bucket.Memory
	logs   *syncBuffer
	base   string
	mu     sync.Mutex
	addrN  int
}

func newEnv(t *testing.T) *env {
	t.Helper()
	return newEnvWith(t, nil)
}

// newEnvWords is newEnv with the word list a config.Load chose.
func newEnvWords(t *testing.T, words wordlist.List) *env {
	t.Helper()
	return newEnvWith(t, func(c *config.Config, _ *app.Deps) { c.BlockedWords = words })
}

// newEnvWith is newEnv with a change to the configuration or the
// dependencies before the start.
func newEnvWith(t *testing.T, change func(*config.Config, *app.Deps)) *env {
	t.Helper()
	e := &env{t: t, clock: clock.NewFake(t0), logs: &syncBuffer{}}
	e.bucket = bucket.NewMemory(e.clock.Now)
	cfg := config.Config{Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 32,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		TrustProxyHeader: true, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com",
		BlockedWords: wordlist.Default()}
	deps := app.Deps{Log: slog.New(slog.NewJSONHandler(e.logs, nil)), Clock: e.clock, Bucket: e.bucket, ManualJobs: true}
	if change != nil {
		change(&cfg, &deps)
	}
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

// user is an account with a bound session, made directly in the database:
// the sign-in flows have their own tests.
type user struct {
	id     ids.ID
	handle string
	token  string
}

// user makes an account that is age old.
func (e *env) user(handle string, age time.Duration) *user {
	e.t.Helper()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	hash := sha256.Sum256(raw)
	u := &user{id: ids.NewV4(), handle: handle, token: enc.EncodeToString(raw)}
	now := e.clock.Now()
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`,
		u.id, now.Add(-age), handle, u.id[:])
	e.exec(`UPDATE account_counter SET n = n + 1`)
	e.exec(`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
		VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, ids.NewV4(), hash[:], u.id, ids.NewV4(), now, now.Add(3650*day)) // the expiry tests move the clock by years
	return u
}

// old is an account past its first week.
func (e *env) old(handle string) *user { return e.user(handle, 30*day) }

type resp struct {
	Status int
	Body   map[string]any
	Raw    string
	Header http.Header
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

func (r resp) num(key string) int {
	f, _ := r.Body[key].(float64)
	return int(f)
}

// call sends one request from its own address, so the per-address read
// limit never couples unrelated calls.
func (e *env) call(method, path, token string, body any) resp {
	e.t.Helper()
	e.mu.Lock()
	e.addrN++
	n := e.addrN
	e.mu.Unlock()
	return e.callFrom(fmt.Sprintf("10.%d.%d.%d", n>>16&255, n>>8&255, n&255), map[string]string{}, method, path, token, body)
}

func (e *env) callFrom(addr string, headers map[string]string, method, path, token string, body any) resp {
	e.t.Helper()
	var rd io.Reader
	if c, ok := body.(chunked); ok {
		// A reader of no known length: sent with chunked encoding.
		rd = struct{ io.Reader }{bytes.NewReader(c)}
	} else if body != nil {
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
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	out := resp{Status: res.StatusCode, Header: res.Header, Raw: string(raw)}
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &out.Body); err != nil {
			e.t.Fatalf("%s %s: body is not JSON: %s", method, path, raw)
		}
	}
	return out
}

// chunked is a raw body sent without a Content-Length.
type chunked []byte

// want fails unless the answer has the status and, for errors, the code.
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

// ops runs one plain-server command against the test's database.
func (e *env) ops(args ...string) (string, error) {
	e.t.Helper()
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out}
	err := env.Run(context.Background(), withTarget(e.app.Pool, args))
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

func (e *env) run(job string) {
	e.t.Helper()
	if err := e.app.Jobs.RunNow(context.Background(), job); err != nil {
		e.t.Fatalf("job %s: %v", job, err)
	}
}

// postBody is a POST /v1/comments body.
func postBody(id ids.ID, host, body string, parent, replyTo *ids.ID) map[string]any {
	m := map[string]any{"id": id, "host": host, "body": body}
	if parent != nil {
		m["parent_id"] = *parent
	}
	if replyTo != nil {
		m["reply_to"] = *replyTo
	}
	return m
}

// post posts a comment a second later than the last one, so stored times
// differ, and returns its id.
func (e *env) post(u *user, host, body string) ids.ID {
	e.t.Helper()
	e.clock.Advance(time.Second)
	id := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments", u.token, postBody(id, host, body, nil, nil)), 201, "")
	return id
}

func (e *env) reply(u *user, host string, parent ids.ID, body string, replyTo *ids.ID) ids.ID {
	e.t.Helper()
	e.clock.Advance(time.Second)
	id := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments", u.token, postBody(id, host, body, &parent, replyTo)), 201, "")
	return id
}

// seed inserts n top-level comments by u straight into the database,
// one second apart, past every limit. It returns their ids, oldest first.
func (e *env) seed(u *user, host string, n int) []ids.ID {
	e.t.Helper()
	var out []ids.ID
	for i := 0; i < n; i++ {
		e.clock.Advance(time.Second)
		now := e.clock.Now()
		id := ids.NewV7(now)
		e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, $2, $3, $4, '\x00', 'visible', $5, $6, $6, $7)`, id, host, u.id, fmt.Sprintf("seeded %s %d", u.handle, i),
			comments.AuthorTag(host, u.id), now, now.Add(365*day))
		out = append(out, id)
	}
	return out
}

func (e *env) read(host string) resp {
	e.t.Helper()
	return e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host}), 200, "")
}

func (e *env) replies(host string, parent ids.ID) resp {
	e.t.Helper()
	return e.call("POST", "/v1/comments/replies", "", map[string]any{"host": host, "parent_id": parent})
}

func (e *env) one(host string, id ids.ID) resp {
	e.t.Helper()
	return e.call("POST", "/v1/comments/one", "", map[string]any{"host": host, "id": id})
}

// get asks for id among 8 ids, as the friends lookup does.
func (e *env) get(host string, id ids.ID) resp {
	e.t.Helper()
	list := []ids.ID{id}
	for len(list) < 8 {
		list = append(list, ids.NewV7(e.clock.Now()))
	}
	return e.call("POST", "/v1/comments/get", "", map[string]any{"host": host, "ids": list})
}

// idsOf lists the ids of an answer's comments.
func idsOf(list []map[string]any) []string {
	var out []string
	for _, c := range list {
		s, _ := c["id"].(string)
		out = append(out, s)
	}
	return out
}

func has(list []map[string]any, id ids.ID) bool {
	for _, s := range idsOf(list) {
		if s == id.String() {
			return true
		}
	}
	return false
}

// indexIDs decodes a read answer's index into its comment ids.
func (e *env) indexIDs(r resp) map[string][]byte {
	e.t.Helper()
	s, ok := r.Body["index"].(string)
	if !ok {
		e.t.Fatalf("no index in %s", r.Raw)
	}
	b, err := enc.DecodeString(s)
	if err != nil || len(b)%20 != 0 {
		e.t.Fatalf("index %q", s)
	}
	out := map[string][]byte{}
	for i := 0; i < len(b); i += 20 {
		var id ids.ID
		copy(id[:], b[i+4:i+20])
		out[id.String()] = b[i : i+4]
	}
	return out
}

// seen reports where a comment is readable: in the first page, the index,
// get and one.
func (e *env) seen(host string, id ids.ID) (read, index, get, one bool) {
	e.t.Helper()
	r := e.read(host)
	read = has(r.list("comments"), id)
	if _, ok := r.Body["index"]; ok {
		_, index = e.indexIDs(r)[id.String()]
	}
	g := e.get(host, id)
	get = g.Status == 200 && has(g.list("comments"), id)
	one = e.one(host, id).Status == 200
	return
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
			if q.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE comment_id::text = $1 AND kind = 'comment'), 0),
				coalesce((SELECT max(rev) FROM mod_targets WHERE target IN ('c:' || $1, 'h:' || encode(sha256(uuid_send($1::uuid)), 'hex'))), 0))`, args[2]).Scan(&rev) == nil && rev > 0 {
				args = append(args, "--rev", strconv.Itoa(rev))
			}
		}
	}
	if len(args) >= 2 && args[0] == "ban" && !has("--rev") {
		// An account banned before: its last ban decision's revision
		// (account history's ban_rev), unless it is banned now (a repeat).
		var rev int
		if q.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE account_id = a.id AND kind = 'ban'), 0),
				coalesce((SELECT rev FROM mod_targets WHERE target = 'b:' || a.id::text), 0))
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
