package web

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const target = "https://testflight.apple.com/join/AbCd1234"

func site(t *testing.T, over func(*Config)) (*Site, *bytes.Buffer) {
	var logs bytes.Buffer
	cfg := Config{Host: "plainbrowser.com", Target: target, Auto: true, Scheme: "plainbrowser",
		RateKey: bytes.Repeat([]byte{3}, 32), Now: time.Now, Log: slog.New(slog.NewJSONHandler(&logs, nil))}
	if over != nil {
		over(&cfg)
	}
	return New(cfg), &logs
}

func do(s *Site, method, path string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(method, path, nil)
	req.Header.Set("Cookie", "a=b")
	s.ServeHTTP(rec, req)
	return rec
}

func webHeaders(t *testing.T, rec *httptest.ResponseRecorder, script bool) {
	t.Helper()
	h := rec.Header()
	csp := h.Get("Content-Security-Policy")
	if !strings.HasPrefix(csp, "default-src 'none'; img-src 'self'; style-src 'sha256-") ||
		!strings.HasSuffix(csp, "; base-uri 'none'; form-action 'none'; frame-ancestors 'none'") ||
		strings.Contains(csp, "script-src") != script || strings.Contains(csp, "unsafe") {
		t.Errorf("CSP %q", csp)
	}
	if h.Get("Referrer-Policy") != "no-referrer" || h.Get("X-Content-Type-Options") != "nosniff" || h.Get("Set-Cookie") != "" {
		t.Errorf("headers %v", h)
	}
}

// G1.
func TestGet(t *testing.T) {
	s, _ := site(t, nil)
	rec := do(s, "GET", "/get")
	page := rec.Body.String()
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "text/html; charset=utf-8" ||
		rec.Header().Get("Cache-Control") != "public, max-age=300" {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	webHeaders(t, rec, false)
	for _, tag := range []string{
		`<title>Plain</title>`,
		`<meta name="description" content="A web browser for iPhone.">`,
		`<meta property="og:type" content="website">`,
		`<meta property="og:site_name" content="Plain">`,
		`<meta property="og:title" content="Plain">`,
		`<meta property="og:description" content="A web browser for iPhone.">`,
		`<meta property="og:url" content="https://plainbrowser.com/get">`,
		`<meta property="og:image" content="https://plainbrowser.com/get.png">`,
		`<meta property="og:image:width" content="1200">`,
		`<meta property="og:image:height" content="630">`,
		`<link rel="apple-touch-icon" href="/get.png">`,
		`<meta http-equiv="refresh" content="0; url=/get/go">`,
		`<a href="/get/go">Get Plain</a>`,
	} {
		if !strings.Contains(page, tag) {
			t.Errorf("missing %s", tag)
		}
	}
	// No target anywhere in the body, and no script.
	for _, part := range []string{"testflight", "apple.com", "AbCd1234", "<script"} {
		if strings.Contains(page, part) {
			t.Errorf("the page holds %q", part)
		}
	}
	// A query serves the same bytes.
	if q := do(s, "GET", "/get?src=x&y=z"); q.Body.String() != page {
		t.Error("a query changed the page")
	}
	// HEAD: the same headers, no body.
	head := do(s, "HEAD", "/get")
	if head.Code != 200 || head.Body.Len() != 0 || head.Header().Get("Content-Length") != rec.Header().Get("Content-Length") ||
		head.Header().Get("Cache-Control") != "public, max-age=300" {
		t.Errorf("HEAD: %d %v", head.Code, head.Header())
	}
	if r := do(s, "GET", "/get/"); r.Code != 308 || r.Header().Get("Location") != "/get" {
		t.Errorf("/get/: %d", r.Code)
	}
	if r := do(s, "POST", "/get"); r.Code != 405 {
		t.Errorf("POST: %d", r.Code)
	}
	// The style's CSP hash is the page's style.
	start := strings.Index(page, "<style>") + len("<style>")
	style := page[start:strings.Index(page, "</style>")]
	if !strings.Contains(rec.Header().Get("Content-Security-Policy"), hashSource(style)) {
		t.Error("the CSP hash does not match the inline style")
	}
}

// G2.
func TestGetGo(t *testing.T) {
	s, _ := site(t, nil)
	for _, m := range []string{"GET", "HEAD"} {
		rec := do(s, m, "/get/go")
		if rec.Code != 302 || rec.Header().Get("Location") != target || rec.Header().Get("Cache-Control") != "no-store" ||
			rec.Body.Len() != 0 || rec.Header().Get("Set-Cookie") != "" {
			t.Fatalf("%s: %d %v %q", m, rec.Code, rec.Header(), rec.Body)
		}
	}
	// Change the config and restart: the next request goes to the new
	// target while /get's bytes are unchanged.
	next := "https://apps.apple.com/us/app/plain/id1234567890"
	s2, _ := site(t, func(c *Config) { c.Target = next })
	if rec := do(s2, "GET", "/get/go"); rec.Header().Get("Location") != next {
		t.Fatalf("%q", rec.Header().Get("Location"))
	}
	if do(s, "GET", "/get").Body.String() != do(s2, "GET", "/get").Body.String() {
		t.Fatal("/get changed with the target")
	}
	if r := do(s, "POST", "/get/go"); r.Code != 405 {
		t.Errorf("POST: %d", r.Code)
	}
}

// G3.
func TestTargetValidation(t *testing.T) {
	for _, good := range []string{target, "https://apps.apple.com/us/app/plain/id1?x=1"} {
		if got, ok := ValidTarget(good); !ok || got != good {
			t.Errorf("refused %s", good)
		}
	}
	bad := map[string]string{
		"unset":        "",
		"http":         "http://testflight.apple.com/join/x",
		"another host": "https://example.com/join/x",
		"subdomain":    "https://evil.testflight.apple.com/join/x",
		"suffix":       "https://testflight.apple.com.evil.example/join/x",
		"a port":       "https://testflight.apple.com:443/join/x",
		"userinfo":     "https://user@testflight.apple.com/join/x",
		"userinfo 2":   "https://apps.apple.com@evil.example/x",
		"a fragment":   "https://testflight.apple.com/join/x#frag",
		"empty frag":   "https://testflight.apple.com/join/x#",
		"a space":      "https://testflight.apple.com/join/x y",
		"CR LF":        "https://testflight.apple.com/join/x\r\nSet-Cookie: a=b",
		"a tab":        "https://testflight.apple.com/\tjoin",
		"513 bytes":    "https://testflight.apple.com/" + strings.Repeat("a", 513-len("https://testflight.apple.com/")),
		"javascript":   "javascript:alert(1)",
		"IDN":          "https://testflıght.apple.com/join/x",
		"punycode":     "https://xn--testflght-6pb.apple.com/join/x",
		"uppercase":    "https://TESTFLIGHT.apple.com/join/x",
		"no scheme":    "testflight.apple.com/join/x",
		"backslash":    "https://testflight.apple.com\\@evil.example/",
	}
	for name, raw := range bad {
		if _, ok := ValidTarget(raw); ok {
			t.Errorf("%s: accepted %q", name, raw)
			continue
		}
		s, logs := site(t, func(c *Config) { c.Target = raw })
		page := do(s, "GET", "/get")
		body := page.Body.String()
		if page.Code != 200 || !strings.Contains(body, "Plain isn't available yet.") ||
			strings.Contains(body, "refresh") || strings.Contains(body, "<a ") {
			t.Errorf("%s: /get: %d %s", name, page.Code, body)
		}
		goRec := do(s, "GET", "/get/go")
		if goRec.Code != 200 || goRec.Header().Get("Location") != "" || goRec.Header().Get("Cache-Control") != "no-store" ||
			goRec.Body.String() != body {
			t.Errorf("%s: /get/go: %d %v", name, goRec.Code, goRec.Header())
		}
		if strings.Count(logs.String(), "get_url_invalid") != 1 {
			t.Errorf("%s: get_url_invalid logged %d times", name, strings.Count(logs.String(), "get_url_invalid"))
		}
		if raw != "" && len(raw) > 12 && strings.Contains(logs.String(), raw[8:]) {
			t.Errorf("%s: the bad value is in the log", name)
		}
	}
	if s, _ := site(t, nil); s.TargetHost() != "testflight.apple.com" {
		t.Error("TargetHost")
	}
}

func FuzzValidTarget(f *testing.F) {
	f.Add(target)
	f.Add("https://apps.apple.com@evil.example/x")
	f.Add("https://testflight.apple.com:443/")
	f.Fuzz(func(t *testing.T, raw string) {
		got, ok := ValidTarget(raw)
		if !ok {
			return
		}
		if !strings.HasPrefix(got, "https://testflight.apple.com") && !strings.HasPrefix(got, "https://apps.apple.com") {
			t.Fatalf("%q -> %q", raw, got)
		}
		rest := strings.TrimPrefix(strings.TrimPrefix(got, "https://testflight.apple.com"), "https://apps.apple.com")
		if rest != "" && rest[0] != '/' && rest[0] != '?' {
			t.Fatalf("%q -> %q: the host does not end where it should", raw, got)
		}
		if strings.ContainsAny(got, " \r\n\t#") {
			t.Fatalf("%q -> %q", raw, got)
		}
	})
}

// G4.
func TestAutoOff(t *testing.T) {
	s, _ := site(t, func(c *Config) { c.Auto = false })
	page := do(s, "GET", "/get").Body.String()
	if strings.Contains(page, "refresh") || !strings.Contains(page, `<a href="/get/go">Get Plain</a>`) {
		t.Fatalf("%s", page)
	}
}

func TestImage(t *testing.T) {
	s, _ := site(t, nil)
	rec := do(s, "GET", "/get.png")
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "image/png" || rec.Header().Get("Cache-Control") != "public, max-age=86400" ||
		!bytes.HasPrefix(rec.Body.Bytes(), []byte("\x89PNG\r\n\x1a\n")) {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	// 1200×630, from the PNG header.
	b := rec.Body.Bytes()
	if w, h := int(b[16])<<24|int(b[17])<<16|int(b[18])<<8|int(b[19]), int(b[20])<<24|int(b[21])<<16|int(b[22])<<8|int(b[23]); w != 1200 || h != 630 {
		t.Fatalf("%d×%d", w, h)
	}
}

// The sign-in email's mark: a 112 px PNG, cached a week.
func TestMark(t *testing.T) {
	s, _ := site(t, nil)
	rec := do(s, "GET", "/brand/mark@2x.png")
	b := rec.Body.Bytes()
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "image/png" || !bytes.HasPrefix(b, []byte("\x89PNG\r\n\x1a\n")) {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	if w := int(b[16])<<24 | int(b[17])<<16 | int(b[18])<<8 | int(b[19]); w != 112 {
		t.Fatalf("width %d", w)
	}
}

// G6 (the page).
func TestJoin(t *testing.T) {
	s, _ := site(t, func(c *Config) { c.Scheme = "plainbrowser.dev" })
	rec := do(s, "GET", "/join")
	page := rec.Body.String()
	if rec.Code != 200 || rec.Header().Get("Cache-Control") != "public, max-age=300" {
		t.Fatalf("%d", rec.Code)
	}
	webHeaders(t, rec, true)
	for _, want := range []string{
		`<meta property="og:description" content="An invite to Messages.">`,
		`<meta property="og:url" content="https://plainbrowser.com/join">`,
		`<h1>You&#39;re invited to Plain.</h1>`, `<a href="/get/go">Get Plain</a>`,
		`<p id="t">Then come back here and tap Open in Plain.</p>`, `<a id="o" hidden>Open in Plain</a>`,
		`data-s="plainbrowser.dev"`,
	} {
		if !strings.Contains(page, want) {
			t.Errorf("missing %s", want)
		}
	}
	if strings.Contains(page, "refresh") {
		t.Error("/join must not move on by itself")
	}
	// The same bytes for any request.
	for _, path := range []string{"/join?code=ABCDEFGH1100", "/join?x=<script>"} {
		if do(s, "GET", path).Body.String() != page {
			t.Errorf("%s changed the page", path)
		}
	}
	for _, path := range []string{"/join/anything", "/join/", "/joinx", "/", "/v1/account", "/support", "/get/go/x", "/get.png/x"} {
		if rec := do(s, "GET", path); rec.Code != 404 || rec.Body.Len() != 0 {
			t.Errorf("%s: %d", path, rec.Code)
		}
	}
	// The script's CSP hash is the page's script.
	start := strings.Index(page, "<script>") + len("<script>")
	script := page[start:strings.Index(page, "</script>")]
	if script != Script() || !strings.Contains(rec.Header().Get("Content-Security-Policy"), "script-src "+hashSource(script)) {
		t.Error("the CSP hash does not match the inline script")
	}
}

// G7.
func TestHandlePage(t *testing.T) {
	s, _ := site(t, nil)
	rec := do(s, "GET", "/@Ana.B")
	page := rec.Body.String()
	if rec.Code != 200 {
		t.Fatalf("%d", rec.Code)
	}
	webHeaders(t, rec, true)
	for _, want := range []string{`<h1>@ana.b</h1>`, `data-h="ana.b"`, `data-s="plainbrowser"`,
		`<p>Message @ana.b on Plain.</p>`, `<p id="t">Have Plain? Open it. New here? Get it, then come back to this page.</p>`,
		`<meta property="og:description" content="An invite to Messages.">`} {
		if !strings.Contains(page, want) {
			t.Errorf("missing %s", want)
		}
	}
	// No handle in any tag.
	head := page[:strings.Index(page, "</head>")]
	if strings.Contains(head, "ana") {
		t.Error("the handle is in the head")
	}
	// Reserved and plain-like handles render too: the page is no oracle.
	for _, h := range []string{"admin", "plainjane", "12345", "abe.dev"} {
		if rec := do(s, "GET", "/@"+h); rec.Code != 200 {
			t.Errorf("@%s: %d", h, rec.Code)
		}
	}
	for _, h := range []string{"ab", "a_very_long_handle_xx", "ana-b", ".ana", "ana.", "a..na", "_ana", "ana/b", "", "an%20a", `"><script>`, "ańa"} {
		if rec := do(s, "GET", "/@"+h); rec.Code != 404 {
			t.Errorf("@%q: %d", h, rec.Code)
		}
	}
}

// G9.
func TestRateBucket(t *testing.T) {
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	s, _ := site(t, func(c *Config) { c.Now = func() time.Time { return now } })
	call := func(addr string) int {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest("GET", "/get", nil)
		req.RemoteAddr = addr + ":1234"
		// ClientAddr comes from the request middleware; without it the
		// address is unknown, so wrap as the server does.
		mw := testAddr(s)
		mw.ServeHTTP(rec, req)
		return rec.Code
	}
	ok := 0
	last := 0
	for i := 0; i < 121; i++ {
		last = call("192.0.2.1")
		if last == 200 {
			ok++
		}
	}
	if last != 429 || ok != 60 {
		t.Fatalf("request 121 gave %d; %d passed in the burst", last, ok)
	}
	if call("192.0.2.2") != 200 {
		t.Fatal("another address was held back")
	}
	// Two tokens a second: 120 a minute.
	now = now.Add(time.Minute)
	ok = 0
	for i := 0; i < 200; i++ {
		if call("192.0.2.1") == 200 {
			ok++
		}
	}
	if ok != 60 {
		t.Fatalf("after a minute the bucket holds %d, want the 60 burst", ok)
	}
	now = now.Add(10 * time.Second)
	ok = 0
	for i := 0; i < 50; i++ {
		if call("192.0.2.1") == 200 {
			ok++
		}
	}
	if ok != 20 {
		t.Fatalf("10 s refilled %d, want 20", ok)
	}
}

// G6, G7 (the script), run in Node when it is installed.
func TestScriptInNode(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		if matches, _ := filepath.Glob(os.Getenv("HOME") + "/.nvm/versions/node/*/bin/node"); len(matches) > 0 {
			node = matches[len(matches)-1]
		} else if os.Getenv("PLAIN_TEST_REQUIRE_NODE") == "1" {
			t.Fatal("node is not installed")
		} else {
			t.Skip("node is not installed")
		}
	}
	type result struct {
		Href    *string `json:"href"`
		Hidden  bool    `json:"hidden"`
		Removed bool    `json:"removed"`
		Text    string  `json:"text"`
		Calls   int     `json:"calls"`
	}
	runPage := func(scheme, handle, hash, comment string) result {
		harness := `
const [scheme, handle, hash, script, comment] = JSON.parse(process.argv[process.argv.length - 1]);
let calls = 0;
const o = {attrs: {hidden: ""}, removed: false,
  setAttribute(k, v) { this.attrs[k] = v; }, removeAttribute(k) { delete this.attrs[k]; },
  parentNode: {removeChild(n) { n.removed = true; }}};
const t = {textContent: "Then come back here and tap Open in Plain."};
const m = {getAttribute(k) { return k === "data-s" ? scheme : (k === "data-h" ? (handle || null) : (k === "data-c" ? (comment || null) : null)); }};
globalThis.document = {getElementById(id) { return {m, o, t}[id] || null; }};
globalThis.location = {hash};
globalThis.fetch = () => { calls++; };
globalThis.XMLHttpRequest = function () { calls++; };
new Function(script)();
console.log(JSON.stringify({href: o.attrs.href ?? null, hidden: "hidden" in o.attrs, removed: o.removed, text: t.textContent, calls}));`
		arg, _ := json.Marshal([]string{scheme, handle, hash, Script(), comment})
		out, err := exec.Command(node, "-e", harness, string(arg)).CombinedOutput()
		if err != nil {
			t.Fatalf("node: %v\n%s", err, out)
		}
		var r result
		if err := json.Unmarshal(bytes.TrimSpace(out), &r); err != nil {
			t.Fatalf("%s", out)
		}
		return r
	}
	run := func(scheme, handle, hash string) result { return runPage(scheme, handle, hash, "") }
	// /c: a shared comment's fragment goes to the app inside an open command.
	id := "0b8f6c1e-2f4a-4d3b-9c1e-5a6b7c8d9e0f"
	if r := runPage("plainbrowser", "", "#example.com/"+id, "1"); r.Href == nil || r.Hidden || r.Removed || r.Calls != 0 ||
		*r.Href != "plainbrowser://open?url=https%3A%2F%2Fplainbrowser.com%2Fc%23example.com%2F"+id {
		t.Errorf("/c: %+v", r)
	}
	for _, hash := range []string{"", "#example.com", "#example.com/" + strings.ToUpper(id), "#Example.com/" + id,
		"#example.com/" + id + "?x", `#a"b.com/` + id, "#javascript:alert(1)/" + id, "#example.com/" + id + "/x"} {
		if r := runPage("plainbrowser", "", hash, "1"); r.Href != nil || !r.Removed || r.Text != "This link is incomplete." {
			t.Errorf("/c %q: %+v", hash, r)
		}
	}
	// /join: a fragment that passes auth §6.3 builds the href; vector V8.
	for hash, want := range map[string]string{
		"#ABCDEFGH1100":   "plainbrowser://join#ABCDEFGH1100",
		"#abcd efgh-ilo0": "plainbrowser://join#ABCDEFGH1100",
		"#abcd-efgh-jkmn": "plainbrowser://join#ABCDEFGHJKMN",
	} {
		r := run("plainbrowser", "", hash)
		if r.Href == nil || *r.Href != want || r.Hidden || r.Removed || r.Calls != 0 ||
			r.Text != "Then come back here and tap Open in Plain." {
			t.Errorf("%s: %+v", hash, r)
		}
	}
	// A dev page builds a dev link.
	if r := run("plainbrowser.dev", "", "#ABCDEFGH1100"); r.Href == nil || *r.Href != "plainbrowser.dev://join#ABCDEFGH1100" {
		t.Errorf("dev scheme: %+v", r)
	}
	// Everything else leaves the button out.
	for _, hash := range []string{"", "#", "#ABCDEFGHJKMU", "#ABCDEFGHJKM", "#ABCDEFGHJKMNP", "#ABCD<EFGHJKM", `#ABCD"EFGHJKM`,
		"#ABCD%2DEFGH%2DJKMN", "#ABCD%20EFGHJKMN", "#ABCDEFGHJKMN/x", "#ABCDEFGHJKMN?x=1", "#ABCDEFGHJKMı", "#ａBCDEFGHJKMN",
		"#javascript:alert(1)", "#ABCDEFGHJKMN#ABCDEFGHJKMN", "#ABCDEFGH1100İ"} {
		r := run("plainbrowser", "", hash)
		if r.Href != nil || !r.Removed || r.Text != "This invite link is incomplete." || r.Calls != 0 {
			t.Errorf("%q: %+v", hash, r)
		}
	}
	// /@handle: k is carried only when it is 22 base64url characters.
	k := "AbCdEfGhIjKlMnOpQrSt_-"
	for hash, want := range map[string]string{
		"#k=" + k:            "plainbrowser://add/ana#k=" + k,
		"":                   "plainbrowser://add/ana",
		"#k=" + k + "x":      "plainbrowser://add/ana",
		"#k=" + k[:21]:       "plainbrowser://add/ana",
		"#k=" + k[:21] + "+": "plainbrowser://add/ana",
		"#x=" + k:            "plainbrowser://add/ana",
		"#k=" + k + "&y=1":   "plainbrowser://add/ana",
		`#k="><script>`:      "plainbrowser://add/ana",
	} {
		r := run("plainbrowser", "ana", hash)
		if r.Href == nil || *r.Href != want || r.Hidden || r.Removed || r.Calls != 0 {
			t.Errorf("@ana %q: %+v", hash, r)
		}
	}
}

// G8 (the web half): a sentinel in the path, query and Referer reaches no
// log line; the route logged is the template.
func TestRouteNames(t *testing.T) {
	s, _ := site(t, nil)
	for path, want := range map[string]string{
		"/get?x=SENTINEL": "/get", "/get/go": "/get/go", "/get.png": "/get.png", "/join?c=SENTINEL": "/join",
		"/@sentinel": "/@{handle}", "/SENTINEL": "web", "/@x": "/@{handle}",
	} {
		req := httptest.NewRequest("GET", path, nil)
		s.ServeHTTP(httptest.NewRecorder(), req)
		if req.Pattern != want {
			t.Errorf("%s: route %q, want %q", path, req.Pattern, want)
		}
	}
	_ = io.Discard
}

// Site-comments §9: /c is one static page; it shows no comment.
func TestComment(t *testing.T) {
	s, _ := site(t, nil)
	rec := do(s, "GET", "/c")
	webHeaders(t, rec, true)
	body := rec.Body.String()
	if rec.Code != 200 || !strings.Contains(body, `data-c="1"`) || !strings.Contains(body, "/get/go") ||
		!strings.Contains(body, "Open in Plain") || rec.Header().Get("Cache-Control") != "public, max-age=300" {
		t.Fatalf("%d %s", rec.Code, body)
	}
	req := httptest.NewRequest("GET", "/c", nil)
	s.ServeHTTP(httptest.NewRecorder(), req)
	if req.Pattern != "/c" {
		t.Fatalf("route %q", req.Pattern)
	}
	if rec := do(s, "GET", "/c/x"); rec.Code != 404 {
		t.Fatalf("/c/x: %d", rec.Code)
	}
}

// Auth §3: the association file.
func TestAASA(t *testing.T) {
	s, _ := site(t, func(c *Config) {
		c.AASAApps = []string{"TEAM123456.dev.abrahamgonzalez.plainbrowser", "TEAM123456.dev.abrahamgonzalez.plainbrowser.share"}
	})
	rec := do(s, "GET", "/.well-known/apple-app-site-association")
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "application/json" || rec.Header().Get("Location") != "" {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	want := `{"webcredentials":{"apps":["TEAM123456.dev.abrahamgonzalez.plainbrowser","TEAM123456.dev.abrahamgonzalez.plainbrowser.share"]}}`
	if rec.Body.String() != want {
		t.Fatalf("%s", rec.Body)
	}
	if strings.Contains(rec.Body.String(), "applinks") {
		t.Fatal("applinks present")
	}
	// Not configured: 404.
	plain, _ := site(t, nil)
	if rec := do(plain, "GET", "/.well-known/apple-app-site-association"); rec.Code != 404 {
		t.Fatalf("unconfigured: %d", rec.Code)
	}
}

// Moderation 11: the published contact on /support. Without a plain
// address the route does not exist.
func TestSupport(t *testing.T) {
	s, _ := site(t, func(c *Config) { c.SupportEmail = "help@example.com" })
	rec := do(s, "GET", "/support")
	webHeaders(t, rec, false)
	body := rec.Body.String()
	if rec.Code != 200 || !strings.Contains(body, `<!--email_off--><a href="mailto:help@example.com">help@example.com</a><!--/email_off-->`) ||
		!strings.Contains(body, "<h1>Plain support</h1>") || strings.Contains(body, "<script") || strings.Contains(body, "/get/go") {
		t.Fatalf("%d %s", rec.Code, body)
	}
	if rec := do(s, "HEAD", "/support"); rec.Code != 200 || rec.Body.Len() != 0 {
		t.Fatalf("HEAD %d", rec.Code)
	}
	if rec := do(s, "POST", "/support"); rec.Code != 405 {
		t.Fatalf("POST %d", rec.Code)
	}
	for _, bad := range []string{"", "nobody", "@x", "x@", "a b@example.com", `a"@example.com`, "a@b@c", "<a@example.com>", "a@example.com?subject=x"} {
		s, _ := site(t, func(c *Config) { c.SupportEmail = bad })
		if rec := do(s, "GET", "/support"); rec.Code != 404 {
			t.Errorf("%q: %d", bad, rec.Code)
		}
	}
}

// What a site claim's DNS record does, for the person asked to add it: the
// same constant page for everyone, whatever the link carries.
func TestSitePage(t *testing.T) {
	s, _ := site(t, func(c *Config) { c.SupportEmail = "help@example.com" })
	rec := do(s, "GET", "/site")
	webHeaders(t, rec, false)
	body := rec.Body.String()
	for _, want := range []string{"<h1>Manage your site&#39;s comments</h1>", "It is one TXT record at your domain.",
		"<strong>Add it only if you know who sent it.</strong>", `<a href="/get/go">Get Plain</a>`} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %s in %s", want, body)
		}
	}
	if rec.Code != 200 || strings.Contains(body, "<script") || strings.Contains(body, "http-equiv") {
		t.Fatalf("%d %s", rec.Code, body)
	}
	if got := do(s, "GET", "/site?host=example.com").Body.String(); got != body {
		t.Error("the page follows its query")
	}
	// No GET_PLAIN_URL yet: no button at all, never a dead link.
	early, _ := site(t, func(c *Config) { c.Target = "" })
	if got := do(early, "GET", "/site").Body.String(); strings.Contains(got, "/get/go") || !strings.Contains(got, "Plain isn't available yet.") {
		t.Errorf("without a target: %s", got)
	}
	if rec := do(s, "GET", "/site/x"); rec.Code != 404 {
		t.Errorf("/site/x: %d", rec.Code)
	}
	if got := do(s, "GET", "/support").Body.String(); !strings.Contains(got, `Own a site? <a href="/site">Manage its comments in Plain</a>`) {
		t.Errorf("/support has no link to /site: %s", got)
	}
}

// ?lang=es: /site and /support in Spanish (owner, 2026-12-24 and 2026-12-27).
// Any other language gets the English.
func TestSitePageSpanish(t *testing.T) {
	s, _ := site(t, func(c *Config) { c.SupportEmail = "help@example.com" })
	for _, c := range []struct {
		path, lang, html string
		want             []string
	}{
		{"/site?lang=es", "es", "es", []string{"<h1>Administra los comentarios de tu sitio</h1>", `<a href="/get/go">Obtener Plain</a>`,
			`content="https://plainbrowser.com/site?lang=es"`}},
		{"/site?lang=fr", "en", "en", []string{"<h1>Manage your site&#39;s comments</h1>", `<a href="/get/go">Get Plain</a>`}},
		{"/site", "en", "en", []string{"<h1>Manage your site&#39;s comments</h1>"}},
		{"/support?lang=es", "es", "es", []string{"<h1>Ayuda de Plain</h1>", "<p>Preguntas, reportes y apelaciones: <!--email_off-->",
			`<p>¿Tienes un sitio? <a href="/site?lang=es">Administra sus comentarios en Plain</a></p>`}},
		{"/support?lang=fr", "en", "en", []string{"<h1>Plain support</h1>", "<p>Questions, reports and appeals: <!--email_off-->",
			`Own a site? <a href="/site">Manage its comments in Plain</a>`}},
		{"/support", "en", "en", []string{"<h1>Plain support</h1>", "<p>Questions, reports and appeals: <!--email_off-->",
			`Own a site? <a href="/site">Manage its comments in Plain</a>`}},
	} {
		rec := do(s, "GET", c.path)
		webHeaders(t, rec, false)
		body := rec.Body.String()
		if rec.Code != 200 || rec.Header().Get("Content-Language") != c.lang || !strings.Contains(body, `<html lang="`+c.html+`">`) {
			t.Errorf("%s: %d %q", c.path, rec.Code, rec.Header().Get("Content-Language"))
		}
		for _, w := range c.want {
			if !strings.Contains(body, w) {
				t.Errorf("%s: missing %s in %s", c.path, w, body)
			}
		}
		if head := do(s, "HEAD", c.path); head.Code != 200 || head.Body.Len() != 0 || head.Header().Get("Content-Language") != c.lang {
			t.Errorf("%s HEAD: %d", c.path, head.Code)
		}
	}
	// No GET_PLAIN_URL: no button, and no English line on the Spanish page.
	early, _ := site(t, func(c *Config) { c.Target = "" })
	if got := do(early, "GET", "/site?lang=es").Body.String(); strings.Contains(got, "/get/go") || strings.Contains(got, "available yet") {
		t.Errorf("without a target: %s", got)
	}
}
