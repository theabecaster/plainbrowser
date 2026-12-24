package flowtest_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"testing"
)

// secretHit describes a registered secret found in captured logs without
// carrying any log text.
type secretHit struct {
	Line      int // 1-based log line number of the first match
	SecretLen int // byte length of the matched secret
	Count     int // total number of matching log lines
}

// Report formats the hit with no log text.
func (h secretHit) Report() string {
	return fmt.Sprintf("X1: log line %d holds a registered secret (length %d, %d matching line(s))",
		h.Line, h.SecretLen, h.Count)
}

func isTokenByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

// hasTokenMatch reports whether secret occurs in s with no token byte
// ([A-Za-z0-9_-]) immediately before or after it. Every occurrence is checked.
func hasTokenMatch(s, secret string) bool {
	if secret == "" {
		return false
	}
	for offset := 0; offset <= len(s)-len(secret); {
		i := strings.Index(s[offset:], secret)
		if i < 0 {
			return false
		}
		start, end := offset+i, offset+i+len(secret)
		if (start == 0 || !isTokenByte(s[start-1])) && (end == len(s) || !isTokenByte(s[end])) {
			return true
		}
		offset = start + 1
	}
	return false
}

var jsonEscapes = [256]byte{'b': '\b', 'f': '\f', 'n': '\n', 't': '\t', 'r': '\r', '"': '"', '\\': '\\', '/': '/'}

func parseHex(s string) (rune, bool) {
	var v rune
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= '0' && c <= '9':
			v = v<<4 | rune(c-'0')
		case c >= 'a' && c <= 'f':
			v = v<<4 | rune(c-'a'+10)
		case c >= 'A' && c <= 'F':
			v = v<<4 | rune(c-'A'+10)
		default:
			return 0, false
		}
	}
	return v, true
}

func unescapeOnce(s string) string {
	if strings.IndexByte(s, '\\') < 0 && strings.IndexByte(s, '%') < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			if c := jsonEscapes[s[i+1]]; c != 0 {
				b.WriteByte(c)
				i++
				continue
			}
			if s[i+1] == 'u' && i+5 < len(s) {
				if r, ok := parseHex(s[i+2 : i+6]); ok {
					b.WriteRune(r)
					i += 5
					continue
				}
			}
		} else if s[i] == '%' && i+2 < len(s) {
			if v, ok := parseHex(s[i+1 : i+3]); ok {
				b.WriteByte(byte(v))
				i += 2
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func normalizeLine(line string) string {
	for range 4 {
		next := unescapeOnce(line)
		if next == line {
			break
		}
		line = next
	}
	return line
}

// findSecretInLogs scans newline-delimited logs for secret on token boundaries,
// checking the raw line, the normalized (JSON- and percent-unescaped) line, and
// the normalized line with '+' replaced by ' ' for query-encoded spaces.
func findSecretInLogs(logs, secret string) (secretHit, bool) {
	if secret == "" {
		return secretHit{}, false
	}
	normSecret := normalizeLine(secret)
	var first secretHit
	lineNum := 0
	for rest := logs; len(rest) > 0; {
		lineNum++
		line := rest
		if i := strings.IndexByte(rest, '\n'); i >= 0 {
			line, rest = rest[:i], rest[i+1:]
		} else {
			rest = ""
		}
		line = strings.TrimSuffix(line, "\r")
		matched := hasTokenMatch(line, secret)
		if !matched {
			norm := normalizeLine(line)
			matched = (norm != line && hasTokenMatch(norm, secret)) ||
				(normSecret != secret && hasTokenMatch(norm, normSecret))
			if !matched && strings.IndexByte(norm, '+') >= 0 {
				spaced := strings.ReplaceAll(norm, "+", " ")
				matched = hasTokenMatch(spaced, secret) ||
					(normSecret != secret && hasTokenMatch(spaced, normSecret))
			}
		}
		if matched {
			first.Count++
			if first.Count == 1 {
				first.Line = lineNum
				first.SecretLen = len(secret)
			}
		}
	}
	return first, first.Count > 0
}

func TestFindSecretInLogs(t *testing.T) {
	const (
		code   = "482910"
		urlTok = "tok/482910&x"
	)

	cases := []struct {
		name      string
		logs      string
		secret    string
		wantCount int
		wantLine  int
	}{
		{
			name:      "empty secret",
			logs:      `{"msg":"hello"}`,
			secret:    "",
			wantCount: 0,
		},
		{
			name:      "standalone in json value",
			logs:      `{"level":"INFO","code":"482910"}`,
			secret:    code,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "embedded in longer token",
			logs:      `{"id":"abc482910def","uuid":"550e8400-482910-41d4","key":"tok_482910","ts":"2026-12-04T12:00:00.482910Z"}`,
			secret:    code,
			wantCount: 0,
		},
		{
			name: "embedded then standalone across lines",
			logs: strings.Join([]string{
				`{"req":"req-482910-ok"}`,
				`{"req":"req-482910-ok","code":"482910"}`,
				`{"url":"/v1/verify?code=482910&next=home"}`,
			}, "\n"),
			secret:    code,
			wantCount: 2,
			wantLine:  2,
		},
		{
			name:      "percent-encoded secret in url",
			logs:      `{"url":"https://plainbrowser.com/cb?s=` + url.QueryEscape(urlTok) + `"}`,
			secret:    urlTok,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "percent-encoded digit in url",
			logs:      `{"url":"https://plainbrowser.com/?c=%3482910"}`,
			secret:    code,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "raw line match",
			logs:      "leaked 482910 here",
			secret:    code,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "json form feed escape",
			logs:      `{"detail":"\f482910"}`,
			secret:    code,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "json backspace escape",
			logs:      `{"detail":"\b482910"}`,
			secret:    code,
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "spaced secret query-escaped",
			logs:      `{"url":"https://plainbrowser.com/invite?invite_code=` + url.QueryEscape("abcd-efgh jkmn") + `"}`,
			secret:    "abcd-efgh jkmn",
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "secret with literal plus raw",
			logs:      `{"tok":"tok+482910"}`,
			secret:    "tok+482910",
			wantCount: 1,
			wantLine:  1,
		},
		{
			name:      "secret with literal plus query-escaped",
			logs:      `{"url":"https://plainbrowser.com/?t=` + url.QueryEscape("tok+482910") + `"}`,
			secret:    "tok+482910",
			wantCount: 1,
			wantLine:  1,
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
			if !ok || hit.Line != tc.wantLine || hit.Count != tc.wantCount || hit.SecretLen != len(tc.secret) {
				t.Fatalf("hit = %+v (ok=%v), want line=%d count=%d len=%d",
					hit, ok, tc.wantLine, tc.wantCount, len(tc.secret))
			}
			wantReport := fmt.Sprintf("X1: log line %d holds a registered secret (length %d, %d matching line(s))",
				tc.wantLine, len(tc.secret), tc.wantCount)
			if got := hit.Report(); got != wantReport {
				t.Fatalf("Report() = %q, want %q", got, wantReport)
			}
		})
	}
}

func TestFindSecretInLogsSlogEscapes(t *testing.T) {
	const secret = "tok482910xYz"

	t.Run("after newline and tab", func(t *testing.T) {
		for _, tc := range []struct {
			name    string
			val     string
			wantRaw string
		}{
			{"newline", "\n" + secret, `\n` + secret},
			{"tab", "\t" + secret, `\t` + secret},
		} {
			var buf bytes.Buffer
			slog.New(slog.NewJSONHandler(&buf, nil)).Info("err", "detail", tc.val)
			logs := buf.String()
			if !strings.Contains(logs, tc.wantRaw) {
				t.Fatalf("%s: raw slog JSON %q missing %q", tc.name, logs, tc.wantRaw)
			}
			hit, ok := findSecretInLogs(logs, secret)
			if !ok || hit.Line != 1 || hit.Count != 1 || hit.SecretLen != len(secret) {
				t.Fatalf("%s: hit = %+v (ok=%v)", tc.name, hit, ok)
			}
		}

		var buf bytes.Buffer
		slog.New(slog.NewJSONHandler(&buf, nil)).Info("safe", "a", "n"+secret, "b", "t"+secret, "c", "f"+secret, "d", "b"+secret)
		if hit, ok := findSecretInLogs(buf.String(), secret); ok {
			t.Fatalf("literal escape-letter prefix matched: %+v", hit)
		}
	})

	t.Run("form feed and backspace marshaled through slog", func(t *testing.T) {
		for _, tc := range []struct {
			name string
			val  string
		}{
			{"form feed", "\f" + secret},
			{"backspace", "\b" + secret},
		} {
			marshaled, err := json.Marshal(tc.val)
			if err != nil {
				t.Fatal(err)
			}
			var buf bytes.Buffer
			slog.New(slog.NewJSONHandler(&buf, nil)).Info("err", "detail", string(marshaled))
			hit, ok := findSecretInLogs(buf.String(), secret)
			if !ok || hit.Line != 1 || hit.Count != 1 || hit.SecretLen != len(secret) {
				t.Fatalf("%s: hit = %+v (ok=%v)", tc.name, hit, ok)
			}
		}
	})

	t.Run("presigned url in json response logged as string", func(t *testing.T) {
		for _, presigned := range []string{
			"https://bucket.example/obj?X-Amz-Signature=sig482910&X-Amz-Expires=60",
			"https://bucket.example/obj?X-Amz-Credential=ak%2F20261204&X-Amz-Signature=sig482910",
		} {
			respJSON, err := json.Marshal(map[string]string{"url": presigned})
			if err != nil {
				t.Fatal(err)
			}
			var buf bytes.Buffer
			slog.New(slog.NewJSONHandler(&buf, nil)).Info("upstream", "body", string(respJSON))
			logs := buf.String()
			if !strings.Contains(logs, `\\u0026`) {
				t.Fatalf("expected double-escaped ampersand in %q", logs)
			}
			hit, ok := findSecretInLogs(logs, presigned)
			if !ok || hit.Line != 1 || hit.Count != 1 || hit.SecretLen != len(presigned) {
				t.Fatalf("hit = %+v (ok=%v) for %q", hit, ok, presigned)
			}
		}
	})
}

func TestFindSecretInLogsLongLine(t *testing.T) {
	const secret = "482910"
	pad := strings.Repeat("x", 80*1024)
	line1 := `{"msg":"big_ok","pad":"` + pad + `"}`
	line2 := `{"msg":"big_leak","pad":"` + pad + `","code":"` + secret + `"}`
	if len(line1) <= 64*1024 || len(line2) <= 64*1024 {
		t.Fatalf("test lines must exceed 64 KiB: %d, %d", len(line1), len(line2))
	}

	hit, ok := findSecretInLogs(line1+"\n"+line2+"\n", secret)
	if !ok || hit.Line != 2 || hit.Count != 1 || hit.SecretLen != len(secret) {
		t.Fatalf("hit = %+v (ok=%v)", hit, ok)
	}
	if strings.Contains(hit.Report(), "xxxx") {
		t.Fatalf("report included log text: %q", hit.Report())
	}
}

func TestFindSecretInLogsReportNeverContainsSecret(t *testing.T) {
	secrets := []string{
		"482910",
		"001234.aaaa1111bbbb.0001",
		"sess_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
		"https://bucket.example/obj?sig=abc&exp=60",
	}
	logs := `{"msg":"got 482910","001234":{"aaaa1111bbbb":{"0001":"sess_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"}},"url":"https://bucket.example/obj?sig=abc\u0026exp=60"}`

	for _, target := range []string{secrets[0], secrets[2], secrets[3]} {
		hit, ok := findSecretInLogs(logs, target)
		if !ok {
			t.Fatalf("expected hit for secret of len %d", len(target))
		}
		report := hit.Report()
		for _, s := range secrets {
			marshaled, _ := json.Marshal(s)
			for _, form := range []string{s, string(marshaled[1 : len(marshaled)-1]), url.QueryEscape(s), url.PathEscape(s)} {
				if strings.Contains(report, form) {
					t.Fatalf("report %q contains secret form (len=%d)", report, len(form))
				}
			}
		}
		for _, part := range []string{"001234", "aaaa1111bbbb", "0001", "got"} {
			if strings.Contains(report, part) {
				t.Fatalf("report %q contains log-derived text %q", report, part)
			}
		}
	}
}
