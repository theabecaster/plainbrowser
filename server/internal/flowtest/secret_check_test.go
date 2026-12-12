package flowtest_test

import (
	"fmt"
	"strings"
	"testing"
)

// isTokenByte reports whether b belongs to the alphabet of tokens collected by
// env.secret (base64url, hex, decimal codes, UUIDs). Characters outside this
// set (quotes, spaces, '=', '&', '/', '.', etc.) act as token boundaries.
func isTokenByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

// hasTokenMatch reports whether secret appears in line bounded on both sides
// by start/end of line or a non-token byte. Every occurrence is checked.
func hasTokenMatch(line, secret string) bool {
	if secret == "" {
		return false
	}
	for offset := 0; offset <= len(line)-len(secret); {
		i := strings.Index(line[offset:], secret)
		if i < 0 {
			return false
		}
		start := offset + i
		end := start + len(secret)
		leftOK := start == 0 || !isTokenByte(line[start-1])
		rightOK := end == len(line) || !isTokenByte(line[end])
		if leftOK && rightOK {
			return true
		}
		offset = start + 1
	}
	return false
}

// findSecretInLogs scans newline-delimited logs for secret on token boundaries.
// It returns the first matching line with every occurrence of secret replaced
// by "[secret len=N]" and the total number of matching lines.
func findSecretInLogs(logs, secret string) (firstMasked string, count int) {
	if secret == "" {
		return "", 0
	}
	mask := fmt.Sprintf("[secret len=%d]", len(secret))
	for _, raw := range strings.Split(logs, "\n") {
		line := strings.TrimSuffix(raw, "\r")
		if !hasTokenMatch(line, secret) {
			continue
		}
		count++
		if count == 1 {
			firstMasked = strings.ReplaceAll(line, secret, mask)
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
