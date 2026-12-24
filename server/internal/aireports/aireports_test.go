package aireports_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/aireports"
	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

// fixture is docs/messages-fixtures/ai-reports.json, shared with the app.
type fixture struct {
	URLs []struct {
		URL  string  `json:"url"`
		Sent *string `json:"sent"`
	} `json:"urls"`
	Bodies []struct {
		Name   string         `json:"name"`
		Body   map[string]any `json:"body"`
		Status int            `json:"status"`
	} `json:"bodies"`
}

func load(t *testing.T) fixture {
	t.Helper()
	b, err := os.ReadFile("../../../docs/messages-fixtures/ai-reports.json")
	if err != nil {
		t.Fatal(err)
	}
	var f fixture
	if err := json.Unmarshal(b, &f); err != nil {
		t.Fatal(err)
	}
	return f
}

func TestURLRuleMatchesFixture(t *testing.T) {
	for _, c := range load(t).URLs {
		got, ok := aireports.SanitizeURL(c.URL)
		switch {
		case c.Sent == nil && ok:
			t.Errorf("%.60s: kept as %q, want dropped", c.URL, got)
		case c.Sent != nil && (!ok || got != *c.Sent):
			t.Errorf("%.60s: %q %v, want %q", c.URL, got, ok, *c.Sent)
		}
		if c.Sent != nil {
			// The rule is stable: a sent address passes the server's check as it is.
			if again, ok := aireports.SanitizeURL(*c.Sent); !ok || again != *c.Sent {
				t.Errorf("%q changes under the rule: %q", *c.Sent, again)
			}
		}
	}
}

// env is one in-process server on a fresh database with a fake clock.
type env struct {
	t     *testing.T
	app   *app.App
	clock *clock.Fake
	base  string
	mu    sync.Mutex
	addrN int
}

var t0 = time.Date(2026, 12, 8, 12, 0, 30, 0, time.UTC)

func newEnv(t *testing.T) *env {
	t.Helper()
	e := &env{t: t, clock: clock.NewFake(t0)}
	cfg := config.Config{Env: "prod", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 32,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		TrustProxyHeader: true, LogLevel: "info", ShutdownGrace: 5 * time.Second,
		WebHost: "plainbrowser.com", APIHost: "api.plainbrowser.com",
		BlockedWords: wordlist.Default()}
	a, err := app.Start(context.Background(), cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil)),
		Clock: e.clock, Bucket: bucket.NewMemory(e.clock.Now), ManualJobs: true})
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

// post sends body from addr ("" picks a fresh address) and answers the status and error code.
func (e *env) post(addr string, body any, headers map[string]string) (int, string) {
	e.t.Helper()
	if addr == "" {
		e.mu.Lock()
		e.addrN++
		addr = fmt.Sprintf("10.9.%d.%d", e.addrN>>8&255, e.addrN&255)
		e.mu.Unlock()
	}
	raw, ok := body.([]byte)
	if !ok {
		var err error
		if raw, err = json.Marshal(body); err != nil {
			e.t.Fatal(err)
		}
	}
	req, _ := http.NewRequest("POST", e.base+"/v1/ai-reports", bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("X-Real-IP", addr)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(res.Body).Decode(&out)
	code, _ := out["error"].(string)
	return res.StatusCode, code
}

func (e *env) count(where string, args ...any) int {
	e.t.Helper()
	var n int
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT count(*) FROM ai_reports WHERE `+where, args...).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

// body is a valid summarize report with a fresh id.
func (e *env) body() map[string]any {
	return map[string]any{"report_id": ids.NewV7(e.clock.Now()).String(), "feature": "summarize", "reason": 2,
		"answer": "• A point.", "model": "apple-intelligence 27.2", "platform": "ios", "created_at": 1796745600,
		"page_url": "https://example.com/a"}
}

func TestBodiesFromFixture(t *testing.T) {
	e := newEnv(t)
	for _, c := range load(t).Bodies {
		status, code := e.post("", c.Body, nil)
		if status != c.Status || (status == 400 && code != "malformed") {
			t.Errorf("%s: %d %q, want %d", c.Name, status, code, c.Status)
		}
	}
	// The valid bodies share two report ids: the first of each is stored, the rest are repeats.
	if n := e.count(`true`); n != 2 {
		t.Fatalf("%d rows", n)
	}
}

func TestStoredAsSentAndNothingElse(t *testing.T) {
	e := newEnv(t)
	b := e.body()
	b["feature"], b["reason"] = "browse", 4
	delete(b, "page_url")
	b["query"], b["sources"] = "trail shoes", []string{"https://a.example/x", "https://b.example/"}
	// A signed-in caller's token is never read: the report is the same without it.
	if status, code := e.post("", b, map[string]string{"Authorization": "Bearer nonsense"}); status != 200 {
		t.Fatalf("%d %s", status, code)
	}
	var feature, answer, model, platform string
	var reason int
	var page, query *string
	var sources []string
	var created int64
	err := e.app.Pool.QueryRow(context.Background(), `SELECT feature, reason, answer, page_url, query, sources, model, platform, created_at
		FROM ai_reports WHERE report_id = $1`, b["report_id"]).Scan(&feature, &reason, &answer, &page, &query, &sources, &model, &platform, &created)
	if err != nil {
		t.Fatal(err)
	}
	if feature != "browse" || reason != 4 || answer != "• A point." || page != nil || query == nil || *query != "trail shoes" ||
		!slices.Equal(sources, []string{"https://a.example/x", "https://b.example/"}) || model != "apple-intelligence 27.2" || platform != "ios" || created != 1796745600 {
		t.Fatalf("stored %v %v %q %v %v %v %q %q %d", feature, reason, answer, page, query, sources, model, platform, created)
	}
}

func TestRepeatIsANoOpAndCountsNothing(t *testing.T) {
	e := newEnv(t)
	b := e.body()
	for i := 0; i < 12; i++ {
		if status, _ := e.post("10.1.1.1", b, nil); status != 200 {
			t.Fatalf("try %d: %d", i, status)
		}
	}
	if n := e.count(`true`); n != 1 {
		t.Fatalf("%d rows", n)
	}
	// The same address still has its day's reports: the repeats counted nothing.
	if status, _ := e.post("10.1.1.1", e.body(), nil); status != 200 {
		t.Fatalf("a new report after repeats: %d", status)
	}
}

func TestPerAddressLimit(t *testing.T) {
	e := newEnv(t)
	for i := 0; i < 10; i++ {
		if status, _ := e.post("10.2.2.2", e.body(), nil); status != 200 {
			t.Fatalf("report %d: %d", i, status)
		}
	}
	if status, code := e.post("10.2.2.2", e.body(), nil); status != 429 || code != "rate_limited" {
		t.Fatalf("11th: %d %s", status, code)
	}
	// Another address is not held back, and the next day the first one may report again.
	if status, _ := e.post("10.2.2.3", e.body(), nil); status != 200 {
		t.Fatalf("other address: %d", status)
	}
	e.clock.Advance(24 * time.Hour)
	if status, _ := e.post("10.2.2.2", e.body(), nil); status != 200 {
		t.Fatalf("next day: %d", status)
	}
	// The address is never stored: only its keyed hash, in the rate limit's own table.
	if n := e.count(`answer LIKE '%10.2.2.2%' OR model LIKE '%10.2.2.2%'`); n != 0 {
		t.Fatal("address stored")
	}
}

func TestGlobalCapAndHealthCode(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	start := e.clock.Now().UTC().Truncate(24 * time.Hour)
	if _, err := e.app.Pool.Exec(ctx, `INSERT INTO rate_limits (bucket, key, window_start, window_end, n) VALUES ('ai_reports_all', 'all', $1, $2, 500)`,
		start, start.Add(24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if status, code := e.post("", e.body(), nil); status != 429 || code != "rate_limited" {
		t.Fatalf("over the cap: %d %s", status, code)
	}
	if n := e.count(`true`); n != 0 {
		t.Fatalf("%d rows", n)
	}
	e.app.Health.Evaluate(ctx)
	if !slices.Contains(e.app.Health.Codes(), "ai_reports_cap") {
		t.Fatalf("codes %v", e.app.Health.Codes())
	}
}

func TestBodyTooLarge(t *testing.T) {
	e := newEnv(t)
	b := e.body()
	b["answer"] = strings.Repeat("a", aireports.BodyLimit)
	if status, code := e.post("", b, nil); status != 413 {
		t.Fatalf("%d %s", status, code)
	}
}

func TestNeedsPlainClient(t *testing.T) {
	e := newEnv(t)
	if status, code := e.post("", e.body(), map[string]string{"Plain-Client": ""}); status != 400 || code != "malformed" {
		t.Fatalf("%d %s", status, code)
	}
}

func TestExpireAfter90Days(t *testing.T) {
	e := newEnv(t)
	old := e.body()
	if status, _ := e.post("", old, nil); status != 200 {
		t.Fatal(status)
	}
	e.clock.Advance(60 * 24 * time.Hour)
	fresh := e.body()
	if status, _ := e.post("", fresh, nil); status != 200 {
		t.Fatal(status)
	}
	e.clock.Advance(31 * 24 * time.Hour)
	if err := e.app.AIRep.Expire(context.Background()); err != nil {
		t.Fatal(err)
	}
	if e.count(`report_id = $1`, old["report_id"]) != 0 || e.count(`report_id = $1`, fresh["report_id"]) != 1 {
		t.Fatal("expiry")
	}
}

func TestOwnerListShowClose(t *testing.T) {
	e := newEnv(t)
	b := e.body()
	b["answer"] = "Heading\n• A point‮ with a bidi control."
	if status, _ := e.post("", b, nil); status != 200 {
		t.Fatal(status)
	}
	id := b["report_id"].(string)
	run := func(args ...string) string {
		var out bytes.Buffer
		env := &ops.Env{Pool: e.app.Pool, Clock: e.clock, Auth: e.app.Auth, Out: &out}
		if err := env.Run(context.Background(), args); err != nil {
			t.Fatalf("%v: %v", args, err)
		}
		return out.String()
	}
	if out := run("reports", "list"); !strings.Contains(out, id) || !strings.Contains(out, "1 AI summary reports") || !strings.Contains(out, "offensive") {
		t.Fatalf("list:\n%s", out)
	}
	out := run("reports", "show", id)
	if !strings.Contains(out, "Page: https://example.com/a") || !strings.Contains(out, `\u{202E}`) || strings.Contains(out, "‮") {
		t.Fatalf("show:\n%s", out)
	}
	var env ops.Env = ops.Env{Pool: e.app.Pool, Clock: e.clock, Auth: e.app.Auth, Out: io.Discard}
	if err := env.Run(context.Background(), []string{"reports", "close", id, "--outcome", "banned", "--rev", "1"}); err == nil {
		t.Fatal("banned accepted for an AI report")
	}
	var rev int
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT rev FROM ai_reports WHERE report_id = $1`, id).Scan(&rev); err != nil {
		t.Fatal(err)
	}
	run("reports", "close", id, "--outcome", "no_action", "--rev", strconv.Itoa(rev), "--note", "prompt change")
	if e.count(`state = 'closed' AND report_id = $1`, id) != 1 {
		t.Fatal("not closed")
	}
	if out := run("reports", "list"); strings.Contains(out, id) {
		t.Fatalf("closed report still listed:\n%s", out)
	}
}

// Copies of one new report sent at once are stored once and count once.
func TestConcurrentCopiesCountOnce(t *testing.T) {
	e := newEnv(t)
	b := e.body()
	var wg sync.WaitGroup
	codes := make([]int, 8)
	for i := range codes {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes[i], _ = e.post("10.3.3.3", b, nil)
		}()
	}
	wg.Wait()
	for i, c := range codes {
		if c != 200 {
			t.Fatalf("copy %d: %d", i, c)
		}
	}
	var n int
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT coalesce(sum(n), 0) FROM rate_limits WHERE bucket = 'ai_reports_addr'`).Scan(&n); err != nil || n != 1 {
		t.Fatalf("counted %d (%v)", n, err)
	}
	if e.count(`true`) != 1 {
		t.Fatal("rows")
	}
}
