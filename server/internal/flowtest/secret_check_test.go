package flowtest_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"testing"
)

const (
	msgWithheld = "[msg withheld]"
	keyWithheld = "[key withheld]"
)

var errStopScan = errors.New("stop scan")

// secretHit describes a registered secret found in captured logs without
// carrying any log line text that could reveal a secret.
type secretHit struct {
	Line      int    // 1-based log line number of the first match
	Path      string // JSON key path (e.g. "attrs.url", "msg") or "raw" for non-JSON lines
	Msg       string // decoded slog "msg" if safe, "[msg withheld]" if it holds a secret, or "" if absent
	SecretLen int    // byte length of the matched secret
	Count     int    // total number of matching log lines
}

// Report formats the hit without including any raw log text.
func (h secretHit) Report() string {
	switch h.Msg {
	case "":
		return fmt.Sprintf("X1: log holds a secret (len=%d, %d matching line(s), first at line %d, path=%s)",
			h.SecretLen, h.Count, h.Line, h.Path)
	case msgWithheld:
		return fmt.Sprintf("X1: log holds a secret (len=%d, %d matching line(s), first at line %d, path=%s, msg=%s)",
			h.SecretLen, h.Count, h.Line, h.Path, msgWithheld)
	default:
		return fmt.Sprintf("X1: log holds a secret (len=%d, %d matching line(s), first at line %d, path=%s, msg=%q)",
			h.SecretLen, h.Count, h.Line, h.Path, h.Msg)
	}
}

// isTokenByte reports whether b belongs to the alphabet of tokens collected by
// env.secret (base64url, hex, decimal codes, UUIDs). Characters outside this
// set (quotes, spaces, '=', '&', '/', '.', etc.) act as token boundaries.
func isTokenByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

// hasTokenMatch reports whether secret appears in s bounded on both sides
// by start/end of s or a non-token byte. Every occurrence is checked.
func hasTokenMatch(s, secret string) bool {
	if secret == "" {
		return false
	}
	for offset := 0; offset <= len(s)-len(secret); {
		i := strings.Index(s[offset:], secret)
		if i < 0 {
			return false
		}
		start := offset + i
		end := start + len(secret)
		leftOK := start == 0 || !isTokenByte(s[start-1])
		rightOK := end == len(s) || !isTokenByte(s[end])
		if leftOK && rightOK {
			return true
		}
		offset = start + 1
	}
	return false
}

func unhexByte(b byte) (byte, bool) {
	switch {
	case b >= '0' && b <= '9':
		return b - '0', true
	case b >= 'a' && b <= 'f':
		return b - 'a' + 10, true
	case b >= 'A' && b <= 'F':
		return b - 'A' + 10, true
	default:
		return 0, false
	}
}

// percentDecode decodes valid %HH sequences in s, leaving malformed % intact.
func percentDecode(s string) string {
	if strings.IndexByte(s, '%') < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '%' && i+2 < len(s) {
			hi, ok1 := unhexByte(s[i+1])
			lo, ok2 := unhexByte(s[i+2])
			if ok1 && ok2 {
				b.WriteByte(hi<<4 | lo)
				i += 2
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// decodeUnicodeEscapes decodes literal \uXXXX escapes in s.
func decodeUnicodeEscapes(s string) string {
	if !strings.Contains(s, `\u`) {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+5 < len(s) && s[i+1] == 'u' {
			d0, ok0 := unhexByte(s[i+2])
			d1, ok1 := unhexByte(s[i+3])
			d2, ok2 := unhexByte(s[i+4])
			d3, ok3 := unhexByte(s[i+5])
			if ok0 && ok1 && ok2 && ok3 {
				r := rune(d0)<<12 | rune(d1)<<8 | rune(d2)<<4 | rune(d3)
				b.WriteRune(r)
				i += 5
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func jsonStringBody(s string) string {
	b, err := json.Marshal(s)
	if err != nil || len(b) < 2 {
		return s
	}
	return string(b[1 : len(b)-1])
}

// stringHasTokenMatch checks whether secret appears on token boundaries in s,
// either directly or after URL percent/query decoding.
func stringHasTokenMatch(s, secret string) bool {
	if hasTokenMatch(s, secret) {
		return true
	}
	if strings.IndexByte(s, '%') >= 0 {
		if dec := percentDecode(s); dec != s && hasTokenMatch(dec, secret) {
			return true
		}
	}
	if strings.IndexByte(s, '+') >= 0 {
		rep := strings.ReplaceAll(s, "+", " ")
		if hasTokenMatch(rep, secret) {
			return true
		}
		if strings.IndexByte(rep, '%') >= 0 {
			if dec := percentDecode(rep); dec != rep && hasTokenMatch(dec, secret) {
				return true
			}
		}
	}
	return false
}

// containsAnySecret reports whether val contains any registered secret in raw,
// URL-escaped, or JSON-escaped form. Used to decide whether a slog "msg" or
// JSON key segment is safe to include in a failure report.
func containsAnySecret(val string, secrets []string) bool {
	if val == "" || len(secrets) == 0 {
		return false
	}
	candidates := []string{val}
	if strings.IndexByte(val, '%') >= 0 {
		if dec := percentDecode(val); dec != val {
			candidates = append(candidates, dec)
		}
	}
	if strings.IndexByte(val, '+') >= 0 {
		rep := strings.ReplaceAll(val, "+", " ")
		candidates = append(candidates, rep)
		if strings.IndexByte(rep, '%') >= 0 {
			if dec := percentDecode(rep); dec != rep {
				candidates = append(candidates, dec)
			}
		}
	}
	if strings.Contains(val, `\u`) {
		if dec := decodeUnicodeEscapes(val); dec != val {
			candidates = append(candidates, dec)
		}
	}
	for _, s := range secrets {
		if s == "" {
			continue
		}
		for _, c := range candidates {
			if strings.Contains(c, s) {
				return true
			}
		}
		if esc := jsonStringBody(s); esc != s && strings.Contains(val, esc) {
			return true
		}
	}
	return false
}

func collectSecrets(secret string, allSecrets []string) []string {
	seen := make(map[string]struct{}, len(allSecrets)+1)
	out := make([]string, 0, len(allSecrets)+1)
	add := func(s string) {
		if s == "" {
			return
		}
		if _, dup := seen[s]; dup {
			return
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	add(secret)
	for _, s := range allSecrets {
		add(s)
	}
	return out
}

type pathElem struct {
	key   string
	index int // >= 0 for array elements; < 0 for object keys
}

func formatPath(elems []pathElem, secrets []string) string {
	var b strings.Builder
	for _, e := range elems {
		if e.index >= 0 {
			fmt.Fprintf(&b, "[%d]", e.index)
			continue
		}
		seg := e.key
		if containsAnySecret(seg, secrets) {
			seg = keyWithheld
		}
		if b.Len() > 0 {
			b.WriteByte('.')
		}
		b.WriteString(seg)
	}
	if b.Len() == 0 {
		return "raw"
	}
	return b.String()
}

type jsonLineResult struct {
	matched     bool
	path        string
	msg         string
	msgWithheld bool
}

// scanJSONLine parses line as a JSON object and checks every decoded key,
// string value, and number (using json.Number so large integers keep full
// precision) for secret on token boundaries. When needDetails is true, the
// entire object is walked so the top-level slog "msg" is captured even if it
// follows the matching field or appears more than once.
func scanJSONLine(line, secret string, allSecrets []string, needDetails bool) (jsonLineResult, bool) {
	trimmed := strings.TrimSpace(line)
	if !strings.HasPrefix(trimmed, "{") || !json.Valid([]byte(trimmed)) {
		return jsonLineResult{}, false
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	dec.UseNumber()

	var res jsonLineResult
	var path []pathElem
	var walk func() error
	walk = func() error {
		tok, err := dec.Token()
		if err != nil {
			return err
		}
		switch v := tok.(type) {
		case json.Delim:
			switch v {
			case '{':
				if len(path) == 1 && path[0].index < 0 && path[0].key == "msg" {
					res.msgWithheld = true
				}
				for dec.More() {
					keyTok, err := dec.Token()
					if err != nil {
						return err
					}
					key, ok := keyTok.(string)
					if !ok {
						return fmt.Errorf("expected string key, got %T", keyTok)
					}
					path = append(path, pathElem{key: key, index: -1})
					if !res.matched && stringHasTokenMatch(key, secret) {
						res.matched = true
						if needDetails {
							res.path = formatPath(path, allSecrets)
						}
					}
					if res.matched && !needDetails {
						return errStopScan
					}
					if err := walk(); err != nil {
						return err
					}
					path = path[:len(path)-1]
					if res.matched && !needDetails {
						return errStopScan
					}
				}
				if _, err := dec.Token(); err != nil {
					return err
				}
			case '[':
				if len(path) == 1 && path[0].index < 0 && path[0].key == "msg" {
					res.msgWithheld = true
				}
				idx := 0
				for dec.More() {
					path = append(path, pathElem{index: idx})
					if err := walk(); err != nil {
						return err
					}
					path = path[:len(path)-1]
					idx++
					if res.matched && !needDetails {
						return errStopScan
					}
				}
				if _, err := dec.Token(); err != nil {
					return err
				}
			}
		case string:
			if len(path) == 1 && path[0].index < 0 && path[0].key == "msg" {
				if containsAnySecret(v, allSecrets) {
					res.msgWithheld = true
				} else if !res.msgWithheld {
					res.msg = v
				}
			}
			if !res.matched && stringHasTokenMatch(v, secret) {
				res.matched = true
				if needDetails {
					res.path = formatPath(path, allSecrets)
				}
			}
		case json.Number:
			if len(path) == 1 && path[0].index < 0 && path[0].key == "msg" {
				res.msgWithheld = true
			}
			if !res.matched && stringHasTokenMatch(v.String(), secret) {
				res.matched = true
				if needDetails {
					res.path = formatPath(path, allSecrets)
				}
			}
		default:
			if len(path) == 1 && path[0].index < 0 && path[0].key == "msg" {
				res.msgWithheld = true
			}
		}
		return nil
	}

	err := walk()
	if err != nil && !errors.Is(err, errStopScan) {
		return jsonLineResult{}, false
	}
	if res.msgWithheld {
		res.msg = msgWithheld
	}
	return res, true
}

// findSecretInLogs scans newline-delimited logs for secret on token boundaries.
// On a hit it returns metadata for the first matching line (without any log
// text that could reveal a registered secret) and the total matching line count.
func findSecretInLogs(logs, secret string, allSecrets ...string) (secretHit, bool) {
	if secret == "" {
		return secretHit{}, false
	}
	secrets := collectSecrets(secret, allSecrets)
	var first secretHit
	count := 0
	lineNum := 0
	for rest := logs; len(rest) > 0; {
		lineNum++
		var line string
		if i := strings.IndexByte(rest, '\n'); i >= 0 {
			line = rest[:i]
			rest = rest[i+1:]
		} else {
			line = rest
			rest = ""
		}
		line = strings.TrimSuffix(line, "\r")
		if res, isJSON := scanJSONLine(line, secret, secrets, count == 0); isJSON {
			if !res.matched {
				continue
			}
			count++
			if count == 1 {
				first = secretHit{
					Line:      lineNum,
					Path:      res.path,
					Msg:       res.msg,
					SecretLen: len(secret),
				}
			}
			continue
		}
		if !stringHasTokenMatch(line, secret) {
			continue
		}
		count++
		if count == 1 {
			first = secretHit{
				Line:      lineNum,
				Path:      "raw",
				SecretLen: len(secret),
			}
		}
	}
	if count == 0 {
		return secretHit{}, false
	}
	first.Count = count
	return first, true
}

func assertReportSafe(t *testing.T, report string, secrets ...string) {
	t.Helper()
	for _, s := range secrets {
		if s == "" {
			continue
		}
		if strings.Contains(report, s) {
			t.Fatalf("report contains raw secret (len=%d): %q", len(s), report)
		}
		marshaled, err := json.Marshal(s)
		if err != nil {
			t.Fatalf("json.Marshal: %v", err)
		}
		if strings.Contains(report, string(marshaled)) {
			t.Fatalf("report contains json.Marshal secret (len=%d): %q", len(s), report)
		}
		if body := string(marshaled[1 : len(marshaled)-1]); body != "" && strings.Contains(report, body) {
			t.Fatalf("report contains JSON-escaped secret (len=%d): %q", len(s), report)
		}
		if q := url.QueryEscape(s); q != "" && strings.Contains(report, q) {
			t.Fatalf("report contains URL-query-escaped secret (len=%d): %q", len(s), report)
		}
		if p := url.PathEscape(s); p != "" && strings.Contains(report, p) {
			t.Fatalf("report contains URL-path-escaped secret (len=%d): %q", len(s), report)
		}
	}
}

func TestFindSecretInLogs(t *testing.T) {
	const secret = "482910"

	cases := []struct {
		name      string
		logs      string
		secret    string
		wantCount int
		wantLine  int
		wantPath  string
		wantMsg   string
	}{
		{
			name:      "empty secret",
			logs:      `{"msg":"hello"}`,
			secret:    "",
			wantCount: 0,
		},
		{
			name:      "json string value",
			logs:      `{"level":"INFO","code":"482910"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "code",
		},
		{
			name:      "embedded in longer tokens",
			logs:      "{\"id\":\"abc482910def\",\"uuid\":\"550e8400-482910-41d4\",\"key\":\"tok_482910\",\"ts\":\"2026-12-04T12:00:00.482910Z\"}\n",
			secret:    secret,
			wantCount: 0,
		},
		{
			name:      "at line start",
			logs:      "482910 leaked at start\n",
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "raw",
		},
		{
			name:      "at line end",
			logs:      "leaked at end 482910",
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "raw",
		},
		{
			name:      "adjacent to url query delimiters",
			logs:      `{"path":"/v1/verify?code=482910&next=home"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "path",
		},
		{
			name:      "adjacent to spaces in msg withheld",
			logs:      `{"msg":"got 482910 from client"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "msg",
			wantMsg:   msgWithheld,
		},
		{
			name:      "embedded and alone on same line",
			logs:      `{"req":"req-482910-ok","code":"482910"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "code",
		},
		{
			name: "embedded on first line and alone on later lines",
			logs: strings.Join([]string{
				`{"req":"req_482910_1"}`,
				`{"msg":"first hit","code":"482910"}`,
				`{"msg":"second hit","url":"/x?c=482910"}`,
			}, "\n"),
			secret:    secret,
			wantCount: 2,
			wantLine:  2,
			wantPath:  "code",
			wantMsg:   "first hit",
		},
		{
			name:      "base64url secret embedded vs standalone",
			logs:      "{\"other\":\"prefix_Ab-9_zX\"}\n{\"token\":\"Ab-9_zX\"}\n",
			secret:    "Ab-9_zX",
			wantCount: 1,
			wantLine:  2,
			wantPath:  "token",
		},
		{
			name:      "nested json array",
			logs:      `{"msg":"batch","items":["safe",["Bearer 482910"]]}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "items[1][0]",
			wantMsg:   "batch",
		},
		{
			name:      "nested json key",
			logs:      `{"outer":{"482910":"v"}}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "outer." + keyWithheld,
		},
		{
			name:      "duplicate json keys",
			logs:      `{"k":"482910","k":"safe"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "k",
		},
		{
			name:      "malformed json falls back to raw line",
			logs:      `{"broken":"482910`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "raw",
		},
		{
			name:      "numeric json value",
			logs:      `{"msg":"verify","code":482910}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "code",
			wantMsg:   "verify",
		},
		{
			name:      "large integer json value hit",
			logs:      `{"msg":"id_log","id":9007199254740993}`,
			secret:    "9007199254740993",
			wantCount: 1,
			wantLine:  1,
			wantPath:  "id",
			wantMsg:   "id_log",
		},
		{
			name:      "large integer json value adjacent miss",
			logs:      `{"msg":"id_log","id":9007199254740992}`,
			secret:    "9007199254740993",
			wantCount: 0,
		},
		{
			name:      "safe msg after matching field",
			logs:      `{"attrs":{"url":"https://plainbrowser.com/?c=482910"},"msg":"request"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "attrs.url",
			wantMsg:   "request",
		},
		{
			name:      "duplicate msg keys where one holds secret",
			logs:      `{"msg":"got 482910","msg":"safe","code":"482910"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  1,
			wantPath:  "msg",
			wantMsg:   msgWithheld,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			hit, ok := findSecretInLogs(tc.logs, tc.secret)
			if tc.wantCount == 0 {
				if ok || hit.Count != 0 {
					t.Fatalf("got hit %+v (ok=%v), want no hit", hit, ok)
				}
				return
			}
			if !ok {
				t.Fatalf("got no hit, want count=%d line=%d path=%q", tc.wantCount, tc.wantLine, tc.wantPath)
			}
			if hit.Count != tc.wantCount || hit.Line != tc.wantLine || hit.Path != tc.wantPath ||
				hit.Msg != tc.wantMsg || hit.SecretLen != len(tc.secret) {
				t.Fatalf("hit = %+v, want count=%d line=%d path=%q msg=%q len=%d",
					hit, tc.wantCount, tc.wantLine, tc.wantPath, tc.wantMsg, len(tc.secret))
			}
			report := hit.Report()
			assertReportSafe(t, report, tc.secret)
			for _, want := range []string{
				fmt.Sprintf("len=%d", len(tc.secret)),
				fmt.Sprintf("%d matching line(s)", tc.wantCount),
				fmt.Sprintf("line %d", tc.wantLine),
				"path=" + tc.wantPath,
			} {
				if !strings.Contains(report, want) {
					t.Fatalf("report %q missing %q", report, want)
				}
			}
			if tc.wantMsg != "" && !strings.Contains(report, tc.wantMsg) {
				t.Fatalf("report %q missing msg %q", report, tc.wantMsg)
			}
		})
	}
}

func TestFindSecretInLogsReportNeverContainsSecret(t *testing.T) {
	const (
		code   = "482910"
		ampTok = "tok&482910"
		urlTok = "tok/482910&x"
		other  = "sess_OtherSecret987654"
		keyTok = "tok482910xYz"
	)

	ampJSON, err := json.Marshal(map[string]any{
		"msg": "req",
		"url": "https://plainbrowser.com/cb?s=" + ampTok + "&next=home",
	})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(ampJSON), jsonStringBody(ampTok)) {
		t.Fatalf("expected JSON-escaped & in %q", string(ampJSON))
	}

	cases := []struct {
		name     string
		logs     string
		secret   string
		all      []string
		wantPath string
		wantMsg  string
		extra    []string // additional escaped forms that must not appear in the report
	}{
		{
			name:     "raw in attr",
			logs:     `{"msg":"auth","code":"482910"}`,
			secret:   code,
			all:      []string{code},
			wantPath: "code",
			wantMsg:  "auth",
		},
		{
			name:     "raw in msg",
			logs:     `{"msg":"leaked 482910 here"}`,
			secret:   code,
			all:      []string{code},
			wantPath: "msg",
			wantMsg:  msgWithheld,
		},
		{
			name:     "json unicode escape in attr",
			logs:     `{"msg":"auth","code":"\u003482910"}`,
			secret:   code,
			all:      []string{code},
			wantPath: "code",
			wantMsg:  "auth",
			extra:    []string{`\u003482910`},
		},
		{
			name:     "json unicode escape in msg",
			logs:     `{"msg":"got \u003482910"}`,
			secret:   code,
			all:      []string{code},
			wantPath: "msg",
			wantMsg:  msgWithheld,
			extra:    []string{`\u003482910`},
		},
		{
			name:     "json html-escaped ampersand in url",
			logs:     string(ampJSON),
			secret:   ampTok,
			all:      []string{ampTok},
			wantPath: "url",
			wantMsg:  "req",
		},
		{
			name:     "url-escaped in attr",
			logs:     `{"msg":"req","url":"https://plainbrowser.com/cb?s=` + url.QueryEscape(urlTok) + `"}`,
			secret:   urlTok,
			all:      []string{urlTok},
			wantPath: "url",
			wantMsg:  "req",
		},
		{
			name:     "url-escaped in msg",
			logs:     `{"msg":"req ` + url.QueryEscape(urlTok) + `","code":"` + urlTok + `"}`,
			secret:   urlTok,
			all:      []string{urlTok},
			wantPath: "msg",
			wantMsg:  msgWithheld,
		},
		{
			name:     "percent-encoded digit in attr",
			logs:     `{"msg":"req","url":"https://plainbrowser.com/?c=%3482910"}`,
			secret:   code,
			all:      []string{code},
			wantPath: "url",
			wantMsg:  "req",
			extra:    []string{"%3482910"},
		},
		{
			name:     "other registered secret in msg is withheld",
			logs:     `{"msg":"for ` + other + `","code":"` + code + `"}`,
			secret:   code,
			all:      []string{code, other},
			wantPath: "code",
			wantMsg:  msgWithheld,
		},
		{
			name:     "secret in json key is withheld",
			logs:     `{"msg":"req","` + keyTok + `":"ok"}`,
			secret:   keyTok,
			all:      []string{keyTok},
			wantPath: keyWithheld,
			wantMsg:  "req",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			hit, ok := findSecretInLogs(tc.logs, tc.secret, tc.all...)
			if !ok {
				t.Fatalf("expected hit for %s", tc.name)
			}
			if hit.Path != tc.wantPath || hit.Msg != tc.wantMsg || hit.Count != 1 || hit.Line != 1 || hit.SecretLen != len(tc.secret) {
				t.Fatalf("hit = %+v, want path=%q msg=%q count=1 line=1 len=%d", hit, tc.wantPath, tc.wantMsg, len(tc.secret))
			}
			report := hit.Report()
			assertReportSafe(t, report, tc.all...)
			for _, form := range tc.extra {
				if strings.Contains(report, form) {
					t.Fatalf("report contains escaped form %q: %q", form, report)
				}
			}
		})
	}
}

func TestFindSecretInLogsLongLine(t *testing.T) {
	const secret = "482910"
	pad := strings.Repeat("x", 80*1024)
	line1 := `{"msg":"big_ok","pad":"` + pad + `"}`
	line2 := `{"msg":"big_leak","pad":"` + pad + `","attrs":{"code":"` + secret + `"}}`
	if len(line1) <= 64*1024 || len(line2) <= 64*1024 {
		t.Fatalf("test lines must exceed 64 KiB: %d, %d", len(line1), len(line2))
	}
	logs := line1 + "\n" + line2 + "\n"

	hit, ok := findSecretInLogs(logs, secret, secret)
	if !ok {
		t.Fatal("expected hit on line longer than 64 KiB")
	}
	if hit.Line != 2 || hit.Count != 1 || hit.Path != "attrs.code" || hit.Msg != "big_leak" || hit.SecretLen != len(secret) {
		t.Fatalf("hit = %+v", hit)
	}
	report := hit.Report()
	assertReportSafe(t, report, secret)
	if strings.Contains(report, "xxxx") {
		t.Fatalf("report included log text: %q", report)
	}
}

func TestFindSecretInLogsTwoSecretsInOneLine(t *testing.T) {
	const (
		session = "sess_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
		code    = "482910"
	)
	all := []string{"", code, session}
	var buf bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&buf, nil))
	log.Info("auth", "session", session, "code", code)
	logs := buf.String()

	cases := []struct {
		target   string
		wantPath string
	}{
		{session, "session"},
		{code, "code"},
	}
	for _, tc := range cases {
		hit, ok := findSecretInLogs(logs, tc.target, all...)
		if !ok || hit.Count != 1 || hit.Line != 1 || hit.Path != tc.wantPath || hit.Msg != "auth" || hit.SecretLen != len(tc.target) {
			t.Fatalf("target len=%d: hit=%+v ok=%v, want path=%q msg=%q", len(tc.target), hit, ok, tc.wantPath, "auth")
		}
		assertReportSafe(t, hit.Report(), session, code)
	}
}

func TestFindSecretInLogsSlogJSON(t *testing.T) {
	const secret = "tok482910xYz"

	cases := []struct {
		name      string
		emit      func(*slog.Logger)
		wantCount int
		wantPath  string
		wantMsg   string
		wantRaw   string
	}{
		{
			name:      "after newline",
			emit:      func(l *slog.Logger) { l.Info("err", "detail", "\n"+secret) },
			wantCount: 1,
			wantPath:  "detail",
			wantMsg:   "err",
			wantRaw:   `\n` + secret,
		},
		{
			name:      "after tab",
			emit:      func(l *slog.Logger) { l.Info("err", "detail", "\t"+secret) },
			wantCount: 1,
			wantPath:  "detail",
			wantMsg:   "err",
			wantRaw:   `\t` + secret,
		},
		{
			name:      "inside url",
			emit:      func(l *slog.Logger) { l.Info("req", "url", "https://plainbrowser.com/cb?code="+secret+"&next=home") },
			wantCount: 1,
			wantPath:  "url",
			wantMsg:   "req",
		},
		{
			name:      "bearer header",
			emit:      func(l *slog.Logger) { l.Info("req", "auth", "Bearer "+secret) },
			wantCount: 1,
			wantPath:  "auth",
			wantMsg:   "req",
		},
		{
			name: "nested group",
			emit: func(l *slog.Logger) {
				l.Info("req", slog.Group("outer", slog.Group("inner", slog.String("v", "\n"+secret))))
			},
			wantCount: 1,
			wantPath:  "outer.inner.v",
			wantMsg:   "req",
			wantRaw:   `\n` + secret,
		},
		{
			name:      "secret as attribute key",
			emit:      func(l *slog.Logger) { l.Info("req", secret, "ok") },
			wantCount: 1,
			wantPath:  keyWithheld,
			wantMsg:   "req",
		},
		{
			name:      "literal n or t prefix is not a boundary",
			emit:      func(l *slog.Logger) { l.Info("safe", "a", "n"+secret, "b", "t"+secret) },
			wantCount: 0,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var buf bytes.Buffer
			log := slog.New(slog.NewJSONHandler(&buf, nil))
			tc.emit(log)
			logs := buf.String()
			if tc.wantRaw != "" && !strings.Contains(logs, tc.wantRaw) {
				t.Fatalf("raw slog JSON %q missing expected escape %q", logs, tc.wantRaw)
			}
			hit, ok := findSecretInLogs(logs, secret, secret)
			if tc.wantCount == 0 {
				if ok || hit.Count != 0 {
					t.Fatalf("got hit %+v (ok=%v), want no hit", hit, ok)
				}
				return
			}
			if !ok || hit.Count != tc.wantCount || hit.Line != 1 || hit.Path != tc.wantPath ||
				hit.Msg != tc.wantMsg || hit.SecretLen != len(secret) {
				t.Fatalf("hit = %+v (ok=%v), want count=%d line=1 path=%q msg=%q len=%d",
					hit, ok, tc.wantCount, tc.wantPath, tc.wantMsg, len(secret))
			}
			assertReportSafe(t, hit.Report(), secret)
		})
	}
}

func TestFindSecretInLogsAppleRefreshToken(t *testing.T) {
	const (
		code    = "authcode-1-MDAxMjM0LmFhYWExMTExYmJiYi4wMDAx"
		refresh = "refresh-" + code
	)
	all := []string{code, refresh}
	var buf bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&buf, nil))
	log.Info("apple_exchange", "refresh_token", refresh)
	logs := buf.String()

	// The authorization code alone does not match inside "refresh-"+code
	// because '-' is a token byte.
	if hit, ok := findSecretInLogs(logs, code, all...); ok {
		t.Fatalf("code matched inside refresh token: %+v", hit)
	}

	// Registering the refresh token itself makes it a hit, reported without
	// leaking either secret.
	hit, ok := findSecretInLogs(logs, refresh, all...)
	if !ok || hit.Count != 1 || hit.Line != 1 || hit.Path != "refresh_token" ||
		hit.Msg != "apple_exchange" || hit.SecretLen != len(refresh) {
		t.Fatalf("hit = %+v (ok=%v)", hit, ok)
	}
	assertReportSafe(t, hit.Report(), refresh, code)
}
