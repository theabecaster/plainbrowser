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

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/testpg"
)

func testConfig(t *testing.T) config.Config {
	return config.Config{Env: "dev", Addr: "127.0.0.1:0", DatabaseURL: testpg.URL(t), DBMaxConns: 8,
		RateKey: bytes.Repeat([]byte{1}, 32), TombstoneKey: bytes.Repeat([]byte{2}, 32),
		AppleAudiences: []string{"dev.abrahamgonzalez.plainbrowser.dev"}, PasskeyRPID: "dev.plainbrowser.com",
		PasskeyOrigin: "https://dev.plainbrowser.com", LogLevel: "info", ShutdownGrace: 5 * time.Second}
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

func TestGetPage(t *testing.T) {
	var logs syncBuffer
	cfg := testConfig(t)
	cfg.GetURL = "https://beta.example.net/join/xyz123?a=1&b=2"
	a := start(t, cfg, &logs)
	req, _ := http.NewRequest("GET", "http://"+a.Addr()+"/get?src=SENTINEL55", nil)
	req.Host = "plainbrowser.com"
	req.Header.Set("Cookie", "id=SENTINEL55")
	req.Header.Set("Referer", "https://SENTINEL55.example/")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	page := string(raw)
	if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "text/html; charset=utf-8" ||
		resp.Header.Get("Cache-Control") != "public, max-age=300" || resp.Header.Get("Set-Cookie") != "" ||
		resp.Header.Get("Location") != "" {
		t.Fatalf("%d %v", resp.StatusCode, resp.Header)
	}
	// The redirect: a meta refresh 0 and a plain link, both to the target
	// (HTML-escaped). No script.
	target := "https://beta.example.net/join/xyz123?a=1&amp;b=2"
	refresh := `<meta http-equiv="refresh" content="0; url=` + target + `">`
	link := `<a href="` + target + `" rel="noreferrer">`
	if !strings.Contains(page, refresh) || !strings.Contains(page, link) {
		t.Fatalf("redirect missing:\n%s", page)
	}
	if strings.Contains(strings.ToLower(page), "<script") {
		t.Fatal("the page has a script")
	}
	// Outside the redirect, no part of the target appears: a preview shows
	// Plain's own tags only.
	rest := strings.Replace(strings.Replace(page, refresh, "", 1), link, "", 1)
	for _, part := range []string{"beta.example.net", "example.net", "join", "xyz123", "a=1"} {
		if strings.Contains(rest, part) {
			t.Fatalf("the page reveals %q outside the redirect:\n%s", part, rest)
		}
	}
	for _, want := range []string{`<meta property="og:title" content="Plain">`, `<meta property="og:description" content="`,
		`<meta property="og:image" content="https://plainbrowser.com/get/plain.png">`, `<title>Plain</title>`} {
		if !strings.Contains(page, want) {
			t.Fatalf("missing %s", want)
		}
	}
	if strings.Contains(page, "SENTINEL55") || strings.Contains(logs.String(), "SENTINEL55") ||
		strings.Contains(logs.String(), "plainbrowser.com") || !strings.Contains(logs.String(), `"route":"/get"`) {
		t.Fatalf("request data leaked: %s", logs.String())
	}
	// The same handler answers on the API host; a hostile Host header is
	// not reflected.
	for host, wantImage := range map[string]string{
		"api.plainbrowser.com":   `content="https://api.plainbrowser.com/get/plain.png"`,
		`evil.example"><script>`: `content="/get/plain.png"`,
	} {
		req, _ := http.NewRequest("GET", "http://"+a.Addr()+"/get", nil)
		req.Host = host
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			continue // the server may refuse a malformed Host outright
		}
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode == 200 && (!strings.Contains(string(raw), wantImage) || strings.Contains(string(raw), "<script")) {
			t.Fatalf("host %q: %s", host, raw)
		}
	}
	// The image is served by the server.
	code, body, h := get(t, http.DefaultClient, "http://"+a.Addr()+"/get/plain.png")
	if code != 200 || h.Get("Content-Type") != "image/png" || !strings.HasPrefix(body, "\x89PNG") {
		t.Fatalf("image: %d %s", code, h.Get("Content-Type"))
	}
	// Without a configured URL the route does not exist.
	b := start(t, testConfig(t), nil)
	if code, _, _ := get(t, http.DefaultClient, "http://"+b.Addr()+"/get"); code != 404 {
		t.Fatalf("unconfigured /get: %d", code)
	}
}
