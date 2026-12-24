package app_test

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

func testConfig(t *testing.T) config.Config {
	return config.Config{Env: "dev", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 8,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		AppleAudiences: []string{"dev.abrahamgonzalez.plainbrowser.dev"}, PasskeyRPID: "dev.plainbrowser.com",
		PasskeyOrigin: "https://dev.plainbrowser.com", LogLevel: "info", ShutdownGrace: 5 * time.Second,
		BlockedWords: wordlist.Default()}
}

func start(t *testing.T, cfg config.Config, logs io.Writer) *app.App {
	t.Helper()
	if logs == nil {
		logs = io.Discard
	}
	a, err := app.Start(context.Background(), cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(logs, nil))})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = a.Close(ctx)
	})
	return a
}

func get(t *testing.T, c *http.Client, url string) (int, string, http.Header) {
	t.Helper()
	resp, err := c.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b), resp.Header
}

func TestHealthAndReady(t *testing.T) {
	a := start(t, testConfig(t), nil)
	base := "http://" + a.Addr()
	if code, body, _ := get(t, http.DefaultClient, base+"/healthz"); code != 200 || body != "ok" {
		t.Fatalf("healthz: %d %q", code, body)
	}
	code, body, h := get(t, http.DefaultClient, base+"/readyz")
	if code != 200 || body != `{"status":"ok"}` || h.Get("Content-Type") != "application/json" {
		t.Fatalf("readyz: %d %q", code, body)
	}
}

func TestSeparateHealthListener(t *testing.T) {
	cfg := testConfig(t)
	cfg.HealthAddr = "127.0.0.1:0"
	a := start(t, cfg, nil)
	if a.HealthAddr() == a.Addr() {
		t.Fatal("no separate listener")
	}
	if code, body, _ := get(t, http.DefaultClient, "http://"+a.HealthAddr()+"/readyz"); code != 200 {
		t.Fatalf("%d %s", code, body)
	}
	if code, _, _ := get(t, http.DefaultClient, "http://"+a.HealthAddr()+"/v1/anything"); code != 404 {
		t.Fatalf("API reachable on the health listener: %d", code)
	}
}

func TestUnknownRouteHasWireBody(t *testing.T) {
	var logs bytes.Buffer
	a := start(t, testConfig(t), &logs)
	code, body, h := get(t, http.DefaultClient, "http://"+a.Addr()+"/v1/nope/SENTINEL77?x=SENTINEL77")
	var m map[string]any
	if err := json.Unmarshal([]byte(body), &m); err != nil || code != 404 || m["error"] != "not_found" {
		t.Fatalf("%d %s", code, body)
	}
	if h.Get("Plain-Request-Id") == "" {
		t.Fatal("no request id")
	}
	if strings.Contains(logs.String(), "SENTINEL77") || !strings.Contains(logs.String(), `"route":"/"`) {
		t.Fatalf("log: %s", logs.String())
	}
}

// The wire is HTTP/2 (§3). Behind an edge that ends TLS the service speaks
// cleartext HTTP/2 as well as HTTP/1.1.
func TestServesHTTP2Cleartext(t *testing.T) {
	a := start(t, testConfig(t), nil)
	var protocols http.Protocols
	protocols.SetUnencryptedHTTP2(true)
	c := &http.Client{Transport: &http.Transport{Protocols: &protocols, TLSClientConfig: &tls.Config{}}}
	resp, err := c.Get("http://" + a.Addr() + "/readyz")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != 200 {
		t.Fatalf("proto %s status %d", resp.Proto, resp.StatusCode)
	}
}

func TestStartFailsWithoutDatabaseAndFreesThePort(t *testing.T) {
	cfg := testConfig(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Addr = ln.Addr().String()
	_ = ln.Close()
	cfg.DatabaseURL = "postgres://plain@127.0.0.1:1/none?sslmode=disable"
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if _, err := app.Start(ctx, cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil))}); err == nil {
		t.Fatal("started without a database")
	}
	ln, err = net.Listen("tcp", cfg.Addr)
	if err != nil {
		t.Fatalf("the listener leaked: %v", err)
	}
	_ = ln.Close()
}

func TestGracefulShutdown(t *testing.T) {
	a := start(t, testConfig(t), nil)
	base := "http://" + a.Addr()
	if code, _, _ := get(t, http.DefaultClient, base+"/readyz"); code != 200 {
		t.Fatal("not ready")
	}
	select {
	case <-a.StreamContext().Done():
		t.Fatal("stream context ended early")
	default:
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := a.Close(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case <-a.StreamContext().Done():
	default:
		t.Fatal("streams were not told to end")
	}
	c := &http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{}}
	if _, err := c.Get(base + "/healthz"); err == nil {
		t.Fatal("still listening after Close")
	}
	if err := a.Close(ctx); err != nil { // a second Close is a no-op
		t.Fatal(err)
	}
}

func TestRunStopsOnContext(t *testing.T) {
	cfg := testConfig(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Addr = ln.Addr().String()
	_ = ln.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- app.Run(ctx, cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil))}) }()
	c := &http.Client{Timeout: time.Second}
	ready := false
	for i := 0; i < 100 && !ready; i++ {
		if resp, err := c.Get("http://" + cfg.Addr + "/readyz"); err == nil {
			ready = resp.StatusCode == 200
			resp.Body.Close()
		}
		if !ready {
			time.Sleep(50 * time.Millisecond)
		}
	}
	if !ready {
		t.Fatal("never ready")
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not stop")
	}
}

// net/http's own diagnostics quote peer addresses; the log keeps a class
// only (operations 9.4).
func TestTransportDiagnosticsAreSanitized(t *testing.T) {
	var logs syncBuffer
	a := start(t, testConfig(t), &logs)
	// A cleartext HTTP/2 preface followed by garbage: an http2 protocol error.
	for i := 0; i < 3; i++ {
		conn, err := net.Dial("tcp", a.Addr())
		if err != nil {
			t.Fatal(err)
		}
		_, _ = conn.Write([]byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + strings.Repeat("\xff", 64)))
		_, _ = io.ReadAll(conn)
		local := conn.LocalAddr().String()
		_ = conn.Close()
		time.Sleep(50 * time.Millisecond)
		if strings.Contains(logs.String(), local) || strings.Contains(logs.String(), "127.0.0.1") {
			t.Fatalf("log holds an address:\n%s", logs.String())
		}
	}
}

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

// G5: host routing. G8: the sentinel reaches no log line.
func TestHostRouting(t *testing.T) {
	var logs syncBuffer
	cfg := testConfig(t)
	cfg.HostRouting, cfg.APIHost, cfg.WebHost = true, "api.plainbrowser.com", "plainbrowser.com"
	cfg.GetPlainURL, cfg.GetPlainAuto, cfg.AppScheme = "https://testflight.apple.com/join/AbCd1234", true, "plainbrowser"
	a := start(t, cfg, &logs)
	c := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	call := func(host, method, path, body string) (int, string, http.Header) {
		var rd io.Reader
		if body != "" {
			rd = strings.NewReader(body)
		}
		req, _ := http.NewRequest(method, "http://"+a.Addr()+path, rd)
		req.Host = host
		req.Header.Set("Referer", "https://SENTINEL88.example/")
		req.Header.Set("Plain-Client", "ios/1/1")
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b), resp.Header
	}
	// The apex serves the web routes.
	if code, body, h := call("plainbrowser.com", "GET", "/get?x=SENTINEL88", ""); code != 200 || !strings.Contains(body, "og:title") || h.Get("Set-Cookie") != "" {
		t.Fatalf("/get on the apex: %d", code)
	}
	if code, _, h := call("PlainBrowser.com:443", "GET", "/get/go", ""); code != 302 || h.Get("Location") != cfg.GetPlainURL {
		t.Fatalf("/get/go: %d %q", code, h.Get("Location"))
	}
	if code, _, _ := call("plainbrowser.com", "GET", "/@SENTINEL88", ""); code != 200 {
		t.Fatalf("/@handle: %d", code)
	}
	if code, _, _ := call("plainbrowser.com", "GET", "/join?c=SENTINEL88", ""); code != 200 {
		t.Fatalf("/join: %d", code)
	}
	// /v1 on the apex: 404. Web routes on the API host: 404.
	if code, _, _ := call("plainbrowser.com", "POST", "/v1/invites/preview", `{"code":"SENTINEL88XY"}`); code != 404 {
		t.Fatalf("/v1 on the apex: %d", code)
	}
	for _, path := range []string{"/get", "/get/go", "/get.png", "/join", "/@ana"} {
		if code, _, _ := call("api.plainbrowser.com", "GET", path, ""); code != 404 {
			t.Fatalf("%s on the API host: %d", path, code)
		}
	}
	// The API host serves /v1: a preview of an unknown code is 404 not_found
	// from the API, with the code only in the body.
	if code, body, _ := call("api.plainbrowser.com", "POST", "/v1/invites/preview", `{"code":"SENT1NE188XY"}`); code != 404 || !strings.Contains(body, `"not_found"`) {
		t.Fatalf("preview: %d %s", code, body)
	}
	// Any other Host: 421, empty body. Health answers on every host.
	for _, host := range []string{"evil.example", "www.plainbrowser.com", "plainbrowser.com.evil.example", a.Addr()} {
		if code, body, _ := call(host, "GET", "/get", ""); code != 421 || body != "" {
			t.Fatalf("host %s: %d %q", host, code, body)
		}
	}
	if code, body, _ := call("healthcheck.railway.app", "GET", "/healthz", ""); code != 200 || body != "ok" {
		t.Fatalf("healthz: %d", code)
	}
	if code, _, _ := call("anything.example", "GET", "/readyz", ""); code != 200 {
		t.Fatalf("readyz: %d", code)
	}
	out := logs.String()
	for _, secret := range []string{"SENTINEL88", "SENT1NE188XY", "sentinel88", "testflight", "evil.example", "plainbrowser.com"} {
		if strings.Contains(out, secret) {
			t.Fatalf("the log holds %q:\n%s", secret, out)
		}
	}
	for _, route := range []string{`"route":"/get"`, `"route":"/get/go"`, `"route":"/@{handle}"`, `"route":"/join"`,
		`"route":"/v1/invites/preview"`, `"route":"misdirected"`} {
		if !strings.Contains(out, route) {
			t.Fatalf("no log line for %s:\n%s", route, out)
		}
	}
}

// Without host routing (a local run) the web routes and /v1 share a host.
func TestNoHostRouting(t *testing.T) {
	a := start(t, testConfig(t), nil)
	if code, body, _ := get(t, http.DefaultClient, "http://"+a.Addr()+"/get"); code != 200 || !strings.Contains(body, "Plain isn't available yet.") {
		t.Fatalf("%d %s", code, body)
	}
}

// B2: every apex path the app and the emails use answers on the web host,
// as the plainbrowser.com Worker passes it through (Host kept). M33: the
// deploy check answers on every host once startup finished.
func TestApexPaths(t *testing.T) {
	cfg := testConfig(t)
	cfg.HostRouting, cfg.APIHost, cfg.WebHost = true, "api.plainbrowser.com", "plainbrowser.com"
	cfg.GetPlainURL, cfg.GetPlainAuto, cfg.AppScheme = "https://testflight.apple.com/join/AbCd1234", true, "plainbrowser"
	cfg.SupportEmail, cfg.AASAApps = "help@example.com", []string{"TEAM123456.dev.abrahamgonzalez.plainbrowser"}
	a := start(t, cfg, nil)
	c := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	call := func(host, path string) int {
		req, _ := http.NewRequest("GET", "http://"+a.Addr()+path, nil)
		req.Host = host
		resp, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp.StatusCode
	}
	for path, want := range map[string]int{
		"/get": 200, "/get/go": 302, "/get.png": 200, "/join": 200, "/@ana": 200, "/support": 200, "/site": 200, "/c": 200, "/privacy": 200, "/terms": 200,
		"/brand/mark@2x.png": 200, "/.well-known/apple-app-site-association": 200, "/startz": 200,
	} {
		if got := call("plainbrowser.com", path); got != want {
			t.Errorf("%s on the apex: %d, want %d", path, got, want)
		}
	}
	if got := call("healthcheck.railway.app", "/startz"); got != 200 {
		t.Errorf("/startz for Railway's check: %d", got)
	}
}

// A config with no word list is a start error before the database is
// opened: the filter never runs empty (docs/research/private-tuning-design.md
// §2). With a list, the start log names its source, count and hash, never a
// word.
func TestStartNeedsAWordList(t *testing.T) {
	cfg := testConfig(t)
	cfg.DatabaseURL = testpg.EmptyURL(t)
	cfg.BlockedWords = wordlist.List{}
	if _, err := app.Start(context.Background(), cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil))}); err == nil ||
		!strings.Contains(err.Error(), "word list") {
		t.Fatalf("started without a word list: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := pgx.Connect(ctx, cfg.DatabaseURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	var tables int
	if err := conn.QueryRow(ctx, `SELECT count(*) FROM pg_tables WHERE schemaname = 'public'`).Scan(&tables); err != nil {
		t.Fatal(err)
	}
	if tables != 0 {
		t.Fatalf("the database was touched: %d tables", tables)
	}

	cfg = testConfig(t)
	cfg.BlockedWords = wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"zqxv token", "frobnitz"}}
	var logs syncBuffer
	start(t, cfg, &logs)
	line := `"msg":"word list","source":"env","entries":2,"sha256":"` + cfg.BlockedWords.Hash() + `"`
	if !strings.Contains(logs.String(), line) {
		t.Fatalf("no word list line in the start log:\n%s", logs.String())
	}
	if strings.Contains(logs.String(), "frobnitz") || strings.Contains(logs.String(), "zqxv") {
		t.Fatal("the log names an entry")
	}
}

func TestStartCountdownPublishConcurrencyValidation(t *testing.T) {
	cfg := testConfig(t)
	cfg.DBMaxConns = 4
	cfg.CountdownPublishConcurrency = 3
	if a, err := app.Start(context.Background(), cfg, app.Deps{Log: slog.New(slog.NewJSONHandler(io.Discard, nil))}); err == nil {
		_ = a.Close(context.Background())
		t.Fatal("started with publish concurrency exceeding pool headroom")
	} else if !strings.Contains(err.Error(), "PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY") ||
		!strings.Contains(err.Error(), "PLAIN_DB_MAX_CONNS") {
		t.Fatalf("unexpected error: %v", err)
	}

	cfg.CountdownPublishConcurrency = 2
	a := start(t, cfg, nil)
	if a.Devs.CountdownPublishConcurrency != 2 {
		t.Fatalf("publish cap: %d, want 2", a.Devs.CountdownPublishConcurrency)
	}
}
