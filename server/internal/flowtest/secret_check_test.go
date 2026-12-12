package flowtest_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"sort"
	"strings"
	"testing"
)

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

// lineHasTokenMatch reports whether secret appears on token boundaries in line.
// When line parses as a JSON object, boundaries are checked on every decoded
// key, string value, and number (including inside nested objects and arrays)
// so JSON escapes like \n or \t do not masquerade as token bytes. Lines that
// do not parse as a JSON object fall back to raw-line matching.
func lineHasTokenMatch(line, secret string) bool {
	trimmed := strings.TrimSpace(line)
	if !strings.HasPrefix(trimmed, "{") || !json.Valid([]byte(trimmed)) {
		return hasTokenMatch(line, secret)
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	dec.UseNumber()
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			return false
		}
		if err != nil {
			return hasTokenMatch(line, secret)
		}
		switch v := tok.(type) {
		case string:
			if hasTokenMatch(v, secret) {
				return true
			}
		case json.Number:
			if hasTokenMatch(v.String(), secret) {
				return true
			}
		}
	}
}

// maskSecrets replaces every nonempty secret in line with "[secret len=N]",
// longest first so a shorter secret never partially masks a longer one.
func maskSecrets(line string, secrets []string) string {
	seen := make(map[string]struct{}, len(secrets))
	uniq := make([]string, 0, len(secrets))
	for _, s := range secrets {
		if s == "" {
			continue
		}
		if _, dup := seen[s]; dup {
			continue
		}
		seen[s] = struct{}{}
		uniq = append(uniq, s)
	}
	if len(uniq) == 0 {
		return line
	}
	sort.Slice(uniq, func(i, j int) bool {
		if len(uniq[i]) != len(uniq[j]) {
			return len(uniq[i]) > len(uniq[j])
		}
		return uniq[i] < uniq[j]
	})
	oldnew := make([]string, 0, len(uniq)*2)
	for _, s := range uniq {
		oldnew = append(oldnew, s, fmt.Sprintf("[secret len=%d]", len(s)))
	}
	return strings.NewReplacer(oldnew...).Replace(line)
}

// findSecretInLogs scans newline-delimited logs for secret on token boundaries.
// It returns the first matching line with every nonempty secret in allSecrets
// (plus secret itself) replaced by "[secret len=N]" (longest first), and the
// total number of matching lines.
func findSecretInLogs(logs, secret string, allSecrets ...string) (firstMasked string, count int) {
	if secret == "" {
		return "", 0
	}
	for _, raw := range strings.Split(logs, "\n") {
		line := strings.TrimSuffix(raw, "\r")
		if !lineHasTokenMatch(line, secret) {
			continue
		}
		count++
		if count == 1 {
			toMask := make([]string, 0, len(allSecrets)+1)
			toMask = append(toMask, secret)
			toMask = append(toMask, allSecrets...)
			firstMasked = maskSecrets(line, toMask)
		}
	}
	return firstMasked, count
}

func TestFindSecretInLogs(t *testing.T) {
	const secret = "482910"
	const mask = "[secret len=6]"

	cases := []struct {
		name      string
		logs      string
		secret    string
		wantCount int
		wantLine  string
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
			wantLine:  `{"level":"INFO","code":"` + mask + `"}`,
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
			wantLine:  mask + " leaked at start",
		},
		{
			name:      "at line end",
			logs:      "leaked at end 482910",
			secret:    secret,
			wantCount: 1,
			wantLine:  "leaked at end " + mask,
		},
		{
			name:      "adjacent to url query delimiters",
			logs:      `{"path":"/v1/verify?code=482910&next=home"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"path":"/v1/verify?code=` + mask + `&next=home"}`,
		},
		{
			name:      "adjacent to spaces",
			logs:      `{"msg":"got 482910 from client"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"msg":"got ` + mask + ` from client"}`,
		},
		{
			name:      "embedded and alone on same line",
			logs:      `{"req":"req-482910-ok","code":"482910"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"req":"req-` + mask + `-ok","code":"` + mask + `"}`,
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
			wantLine:  `{"msg":"first hit","code":"` + mask + `"}`,
		},
		{
			name:      "base64url secret embedded vs standalone",
			logs:      "{\"other\":\"prefix_Ab-9_zX\"}\n{\"token\":\"Ab-9_zX\"}\n",
			secret:    "Ab-9_zX",
			wantCount: 1,
			wantLine:  `{"token":"[secret len=7]"}`,
		},
		{
			name:      "nested json array",
			logs:      `{"items":["safe",["Bearer 482910"]]}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"items":["safe",["Bearer ` + mask + `"]]}`,
		},
		{
			name:      "nested json key",
			logs:      `{"outer":{"482910":"v"}}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"outer":{"` + mask + `":"v"}}`,
		},
		{
			name:      "duplicate json keys",
			logs:      `{"k":"482910","k":"safe"}`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"k":"` + mask + `","k":"safe"}`,
		},
		{
			name:      "malformed json falls back to raw line",
			logs:      `{"broken":"482910`,
			secret:    secret,
			wantCount: 1,
			wantLine:  `{"broken":"` + mask,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			line, n := findSecretInLogs(tc.logs, tc.secret)
			if n != tc.wantCount {
				t.Fatalf("count = %d, want %d (line=%q)", n, tc.wantCount, line)
			}
			if line != tc.wantLine {
				t.Fatalf("line = %q, want %q", line, tc.wantLine)
			}
			if tc.secret != "" && strings.Contains(line, tc.secret) {
				t.Fatalf("reported line still contains secret: %q", line)
			}
		})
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

	wantSessionMask := fmt.Sprintf("[secret len=%d]", len(session))
	wantCodeMask := fmt.Sprintf("[secret len=%d]", len(code))

	for _, target := range []string{session, code} {
		line, n := findSecretInLogs(logs, target, all...)
		if n != 1 {
			t.Fatalf("target len=%d: count = %d, want 1 (line=%q)", len(target), n, line)
		}
		if strings.Contains(line, session) || strings.Contains(line, code) {
			t.Fatalf("target len=%d: masked line leaked a secret: %q", len(target), line)
		}
		if !strings.Contains(line, wantSessionMask) || !strings.Contains(line, wantCodeMask) {
			t.Fatalf("target len=%d: missing expected masks in %q", len(target), line)
		}
	}
}

func TestFindSecretInLogsSlogJSON(t *testing.T) {
	const secret = "tok482910xYz"
	wantMask := fmt.Sprintf("[secret len=%d]", len(secret))

	cases := []struct {
		name      string
		emit      func(*slog.Logger)
		wantCount int
		wantRaw   string
	}{
		{
			name:      "after newline",
			emit:      func(l *slog.Logger) { l.Info("err", "detail", "\n"+secret) },
			wantCount: 1,
			wantRaw:   `\n` + secret,
		},
		{
			name:      "after tab",
			emit:      func(l *slog.Logger) { l.Info("err", "detail", "\t"+secret) },
			wantCount: 1,
			wantRaw:   `\t` + secret,
		},
		{
			name:      "inside url",
			emit:      func(l *slog.Logger) { l.Info("req", "url", "https://plainbrowser.com/cb?code="+secret+"&next=home") },
			wantCount: 1,
		},
		{
			name:      "bearer header",
			emit:      func(l *slog.Logger) { l.Info("req", "auth", "Bearer "+secret) },
			wantCount: 1,
		},
		{
			name: "nested group",
			emit: func(l *slog.Logger) {
				l.Info("req", slog.Group("outer", slog.Group("inner", slog.String("v", "\n"+secret))))
			},
			wantCount: 1,
			wantRaw:   `\n` + secret,
		},
		{
			name:      "secret as attribute key",
			emit:      func(l *slog.Logger) { l.Info("req", secret, "ok") },
			wantCount: 1,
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
			line, n := findSecretInLogs(logs, secret, secret)
			if n != tc.wantCount {
				t.Fatalf("count = %d, want %d (logs=%q, line=%q)", n, tc.wantCount, logs, line)
			}
			if tc.wantCount > 0 {
				if !strings.Contains(line, wantMask) {
					t.Fatalf("masked line %q missing %q", line, wantMask)
				}
				if strings.Contains(line, secret) {
					t.Fatalf("masked line still contains secret: %q", line)
				}
			}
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
	if line, n := findSecretInLogs(logs, code, all...); n != 0 {
		t.Fatalf("code matched inside refresh token: count=%d line=%q", n, line)
	}

	// Registering the refresh token itself makes it a hit, masked longest-first
	// as the full refresh token with neither secret present in the output.
	line, n := findSecretInLogs(logs, refresh, all...)
	if n != 1 {
		t.Fatalf("refresh token count = %d, want 1 (line=%q)", n, line)
	}
	wantMask := fmt.Sprintf("[secret len=%d]", len(refresh))
	if !strings.Contains(line, `"refresh_token":"`+wantMask+`"`) {
		t.Fatalf("expected full refresh token mask %q in %q", wantMask, line)
	}
	if strings.Contains(line, refresh) || strings.Contains(line, code) {
		t.Fatalf("masked line leaked secret: %q", line)
	}
}
