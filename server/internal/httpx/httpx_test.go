package httpx

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestWriteErrorBody(t *testing.T) {
	rec := httptest.NewRecorder()
	WriteError(rec, httptest.NewRequest("GET", "/", nil),
		E(409, "membership_stale", "stale").With("membership_version", 4))
	if rec.Code != 409 || rec.Header().Get("Content-Type") != "application/json" {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	var body map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body["error"] != "membership_stale" || body["message"] != "stale" || body["membership_version"] != float64(4) {
		t.Fatalf("%v", body)
	}
}

func TestRateLimitedCarriesRetryAfter(t *testing.T) {
	rec := httptest.NewRecorder()
	WriteError(rec, httptest.NewRequest("GET", "/", nil), RateLimited(17))
	if rec.Code != 429 || rec.Header().Get("Retry-After") != "17" {
		t.Fatalf("%d %q", rec.Code, rec.Header().Get("Retry-After"))
	}
	var body map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &body)
	if body["error"] != "rate_limited" || body["retry_after_s"] != float64(17) {
		t.Fatalf("%v", body)
	}
}

func TestUnknownErrorIsInternalWithoutText(t *testing.T) {
	rec := httptest.NewRecorder()
	WriteError(rec, httptest.NewRequest("GET", "/", nil), errors.New("secret-detail"))
	if rec.Code != 500 || strings.Contains(rec.Body.String(), "secret-detail") {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
}

func TestDetailsCannotOverrideCode(t *testing.T) {
	rec := httptest.NewRecorder()
	WriteError(rec, httptest.NewRequest("GET", "/", nil), E(400, "malformed", "m").With("error", "ok"))
	if !strings.Contains(rec.Body.String(), `"error":"malformed"`) {
		t.Fatal(rec.Body.String())
	}
}

func TestParseClient(t *testing.T) {
	if c, ok := ParseClient("ios/412/1"); !ok || c.Build != 412 || c.Protocol != 1 || c.Platform != "ios" {
		t.Fatalf("%+v %v", c, ok)
	}
	for _, bad := range []string{"", "ios", "ios/412", "ios/412/1/2", "web/1/1", "ios/x/1", "ios/1/0",
		"ios/-1/1", "ios/01/1", "ios/1/+1", "ios/1/ 1", "ios/" + strings.Repeat("1", 70) + "/1"} {
		if _, ok := ParseClient(bad); ok {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestRequireClient(t *testing.T) {
	h := RequireClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))
	for header, want := range map[string]int{"ios/412/1": 204, "ios/412/2": 426, "": 400, "junk": 400} {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest("GET", "/", nil)
		if header != "" {
			req.Header.Set("Plain-Client", header)
		}
		h.ServeHTTP(rec, req)
		if rec.Code != want {
			t.Errorf("%q: %d, want %d", header, rec.Code, want)
		}
	}
}

func TestBodyLimitAndContentType(t *testing.T) {
	post := func(body string, ct string) error {
		req := httptest.NewRequest("POST", "/", strings.NewReader(body))
		if ct != "" {
			req.Header.Set("Content-Type", ct)
		}
		var v map[string]any
		return Body(httptest.NewRecorder(), req, 16, &v)
	}
	if err := post(`{"a":1}`, "application/json; charset=utf-8"); err != nil {
		t.Fatal(err)
	}
	if err := post(`{"a":1}`, "text/plain"); err != ErrMalformed {
		t.Fatalf("content type: %v", err)
	}
	if err := post(`{"a":"`+strings.Repeat("x", 20)+`"}`, "application/json"); err != ErrTooLarge {
		t.Fatalf("limit: %v", err)
	}
	// A chunked body with no declared length is cut at the limit too.
	req := httptest.NewRequest("POST", "/", io.NopCloser(strings.NewReader(strings.Repeat("x", 100))))
	req.ContentLength = -1
	req.Header.Set("Content-Type", "application/json")
	if _, err := ReadBody(httptest.NewRecorder(), req, 16); err != ErrTooLarge {
		t.Fatalf("chunked limit: %v", err)
	}
}

type secretErr struct{ s string }

func (e secretErr) Error() string { return e.s }

// Operations 9.4: a request with a sentinel token, id, body, path and
// address logs none of them; the line has the route template, status,
// duration, request id and error code.
func TestRequestLogCarriesNoRequestData(t *testing.T) {
	const sentinel = "SENTINEL0123"
	var buf bytes.Buffer
	mw := &Middleware{Log: slog.New(slog.NewJSONHandler(&buf, nil)), Now: time.Now, Stats: &Stats{}, TrustProxy: true}
	mux := http.NewServeMux()
	mux.Handle("POST /v1/things/{id}", Handler(func(w http.ResponseWriter, r *http.Request) error {
		b, _ := io.ReadAll(r.Body)
		switch r.PathValue("id") {
		case sentinel + "-panic":
			panic(fmt.Sprintf("boom %s %s", sentinel, b))
		case sentinel + "-500":
			return fmt.Errorf("wrapped: %w", secretErr{sentinel})
		}
		return E(403, "forbidden", "no")
	}))
	mux.HandleFunc("/", NotFound)
	h := mw.Wrap(mux)
	for _, path := range []string{"/v1/things/" + sentinel, "/v1/things/" + sentinel + "-500",
		"/v1/things/" + sentinel + "-panic", "/nowhere/" + sentinel} {
		req := httptest.NewRequest("POST", path+"?q="+sentinel, strings.NewReader(`{"body":"`+sentinel+`"}`))
		req.Header.Set("Authorization", "Bearer "+sentinel)
		req.Header.Set("X-Real-IP", "203.0.113.77")
		req.Header.Set("Plain-Request-Id", sentinel)
		req.Header.Set("User-Agent", sentinel)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if id := rec.Header().Get("Plain-Request-Id"); len(id) != 24 || id == sentinel {
			t.Errorf("request id %q", id)
		}
	}
	logs := buf.String()
	if strings.Contains(logs, sentinel) || strings.Contains(logs, "203.0.113") {
		t.Fatalf("log leaks request data:\n%s", logs)
	}
	var lines []map[string]any
	for _, l := range strings.Split(strings.TrimSpace(logs), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatalf("log line is not JSON: %s", l)
		}
		if m["msg"] == "request" {
			lines = append(lines, m)
		}
	}
	if len(lines) != 4 {
		t.Fatalf("want 4 request lines, got %d:\n%s", len(lines), logs)
	}
	want := []struct {
		route  string
		status float64
		code   string
	}{{"/v1/things/{id}", 403, "forbidden"}, {"/v1/things/{id}", 500, "internal"},
		{"/v1/things/{id}", 500, "internal"}, {"/", 404, "not_found"}}
	for i, w := range want {
		m := lines[i]
		if m["route"] != w.route || m["status"] != w.status || m["error"] != w.code ||
			m["request_id"] == "" || m["time"] == nil || m["duration_ms"] == nil {
			t.Errorf("line %d: %v", i, m)
		}
	}
}

func TestClientAddr(t *testing.T) {
	get := func(trust bool, remote, header string) string {
		var got string
		mw := &Middleware{Log: slog.New(slog.NewJSONHandler(io.Discard, nil)), Now: time.Now, TrustProxy: trust}
		h := mw.Wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { got = ClientAddr(r).String() }))
		req := httptest.NewRequest("GET", "/", nil)
		req.RemoteAddr = remote
		if header != "" {
			req.Header.Set("X-Real-IP", header)
		}
		req.Header.Set("X-Forwarded-For", "198.51.100.9")
		h.ServeHTTP(httptest.NewRecorder(), req)
		return got
	}
	if got := get(false, "192.0.2.1:555", "203.0.113.7"); got != "192.0.2.1" {
		t.Errorf("untrusted edge used a client header: %s", got)
	}
	if got := get(true, "192.0.2.1:555", "203.0.113.7"); got != "203.0.113.7" {
		t.Errorf("trusted edge: %s", got)
	}
	if got := get(true, "192.0.2.1:555", "not-an-address"); got != "192.0.2.1" {
		t.Errorf("bad header: %s", got)
	}
	if got := get(false, "[::ffff:192.0.2.1]:555", ""); got != "192.0.2.1" {
		t.Errorf("mapped address: %s", got)
	}
}

// The client behind Cloudflare (the apex Worker): CF-Connecting-IP counts
// only with the flag on and only from a Cloudflare peer.
func TestClientAddrCloudflare(t *testing.T) {
	get := func(trustCF bool, realIP, cf string) string {
		var got string
		mw := &Middleware{Log: slog.New(slog.NewJSONHandler(io.Discard, nil)), Now: time.Now, TrustProxy: true, TrustCloudflare: trustCF}
		h := mw.Wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { got = ClientAddr(r).String() }))
		req := httptest.NewRequest("GET", "/", nil)
		req.RemoteAddr = "10.0.0.1:555"
		req.Header.Set("X-Real-IP", realIP)
		if cf != "" {
			req.Header.Set("CF-Connecting-IP", cf)
		}
		h.ServeHTTP(httptest.NewRecorder(), req)
		return got
	}
	if got := get(true, "172.70.1.2", "203.0.113.7"); got != "203.0.113.7" {
		t.Errorf("Cloudflare peer: %s", got)
	}
	if got := get(true, "2a06:98c0:3600::103", "2001:db8::1"); got != "2001:db8::1" {
		t.Errorf("Cloudflare IPv6 peer: %s", got)
	}
	if got := get(true, "198.51.100.4", "203.0.113.7"); got != "198.51.100.4" {
		t.Errorf("a peer outside Cloudflare forged its address: %s", got)
	}
	if got := get(false, "172.70.1.2", "203.0.113.7"); got != "172.70.1.2" {
		t.Errorf("flag off read the header: %s", got)
	}
	if got := get(true, "172.70.1.2", "nonsense"); got != "172.70.1.2" {
		t.Errorf("bad header: %s", got)
	}
}

func TestStatsWindow(t *testing.T) {
	s := &Stats{}
	t0 := time.Unix(1_800_000_000, 0)
	for i := 0; i < 50; i++ {
		s.Record(t0, 200)
	}
	s.Record(t0.Add(3*time.Minute), 503)
	if total, failed := s.Last10Min(t0.Add(9 * time.Minute)); total != 51 || failed != 1 {
		t.Fatalf("%d %d", total, failed)
	}
	if total, failed := s.Last10Min(t0.Add(11 * time.Minute)); total != 1 || failed != 1 {
		t.Fatalf("after the window: %d %d", total, failed)
	}
	if total, _ := s.Last10Min(t0.Add(30 * time.Minute)); total != 0 {
		t.Fatalf("stale buckets counted: %d", total)
	}
}

func TestStatsKeepsTenFullMinutes(t *testing.T) {
	s := &Stats{}
	at := time.Date(2026, 12, 4, 12, 0, 59, 0, time.UTC)
	for i := 0; i < 100; i++ {
		s.Record(at, 500)
	}
	// Nine minutes and one second later the failures are still in the window.
	if total, failed := s.Last10Min(time.Date(2026, 12, 4, 12, 10, 0, 0, time.UTC)); total != 100 || failed != 100 {
		t.Fatalf("dropped early: %d %d", total, failed)
	}
	if total, _ := s.Last10Min(time.Date(2026, 12, 4, 12, 11, 0, 0, time.UTC)); total != 0 {
		t.Fatalf("kept too long: %d", total)
	}
}

type unavailableErr struct{}

func (unavailableErr) Error() string     { return "retries exhausted" }
func (unavailableErr) Unavailable() bool { return true }

// An expected 5xx keeps its status and is neither counted, as a request or
// as a failure, nor logged as an error; any other 5xx is both.
func TestExpected5xxIsNoFailure(t *testing.T) {
	for _, expected := range []bool{true, false} {
		var buf bytes.Buffer
		mw := &Middleware{Log: slog.New(slog.NewJSONHandler(&buf, nil)), Now: time.Now, Stats: &Stats{}}
		h := mw.Wrap(Handler(func(http.ResponseWriter, *http.Request) error {
			return &Error{Status: 503, Code: "x", Message: "x", RetryAfter: 7, Expected: expected}
		}))
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", "/x", nil))
		total, failed := mw.Stats.Last10Min(time.Now())
		if w.Code != 503 || w.Header().Get("Retry-After") != "7" || (total == 0) != expected || (failed == 0) != expected ||
			strings.Contains(buf.String(), `"level":"ERROR"`) == expected {
			t.Fatalf("expected %v: %d %v, %d of %d failed, %s", expected, w.Code, w.Header(), failed, total, buf.String())
		}
	}
}

func TestUnavailableErrorsAre503(t *testing.T) {
	rec := httptest.NewRecorder()
	WriteError(rec, httptest.NewRequest("GET", "/", nil), fmt.Errorf("wrapped: %w", unavailableErr{}))
	if rec.Code != 503 || !strings.Contains(rec.Body.String(), `"error":"unavailable"`) {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
}

// A panic after the headers went out cannot become a 500 body: the stream
// is aborted, and the request counts as failed.
func TestPanicAfterHeadersAborts(t *testing.T) {
	var buf lockedBuffer
	stats := &Stats{}
	mw := &Middleware{Log: slog.New(slog.NewJSONHandler(&buf, nil)), Now: time.Now, Stats: stats}
	srv := httptest.NewServer(mw.Wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "100")
		w.WriteHeader(200)
		_, _ = w.Write([]byte("partial"))
		panic("late")
	})))
	defer srv.Close()
	resp, err := http.Get(srv.URL)
	if err == nil {
		_, err = io.ReadAll(resp.Body)
		resp.Body.Close()
	}
	if err == nil {
		t.Fatal("the cut-off body read as a whole answer")
	}
	// The client sees the cut before the server's goroutine has logged.
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline) && !strings.Contains(buf.String(), `"status":500`); {
		time.Sleep(5 * time.Millisecond)
	}
	if total, failed := stats.Last10Min(time.Now()); total != 1 || failed != 1 {
		t.Fatalf("stats %d %d", total, failed)
	}
	if !strings.Contains(buf.String(), `"status":500`) {
		t.Fatalf("log: %s", buf.String())
	}
}

// lockedBuffer is a log sink a test may read while the server's goroutine
// still writes its last line.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// A quiet route's success is counted and not logged; a refusal, a fault and
// a panic, one after its answer included, are logged as ever.
func TestQuietLogsOnlyWhatFails(t *testing.T) {
	ok := func(w http.ResponseWriter) { WriteJSON(w, http.StatusOK, map[string]any{}) }
	for name, c := range map[string]struct {
		run    func(http.ResponseWriter, *http.Request) error
		logged bool
	}{
		"success":            {func(w http.ResponseWriter, _ *http.Request) error { ok(w); return nil }, false},
		"refusal":            {func(http.ResponseWriter, *http.Request) error { return ErrNotFound }, true},
		"fault":              {func(http.ResponseWriter, *http.Request) error { return ErrInternal }, true},
		"panic after answer": {func(w http.ResponseWriter, _ *http.Request) error { ok(w); panic("x") }, true},
	} {
		var buf bytes.Buffer
		mw := &Middleware{Log: slog.New(slog.NewJSONHandler(&buf, nil)), Now: time.Now, Stats: &Stats{}}
		h := mw.Wrap(Handler(func(w http.ResponseWriter, r *http.Request) error {
			Quiet(r)
			return c.run(w, r)
		}))
		func() {
			defer func() { _ = recover() }() // the middleware ends the connection by a panic
			h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("PUT", "/x", nil))
		}()
		if total, _ := mw.Stats.Last10Min(time.Now()); total != 1 || (buf.Len() > 0) != c.logged {
			t.Errorf("%s: %d counted, log %q", name, total, buf.String())
		}
	}
}
