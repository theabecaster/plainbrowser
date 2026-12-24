// Package handles implements the handle rules of auth §6.4. Uniqueness
// (rule 8) is the database's; this package decides rules 1 to 7.
package handles

import (
	_ "embed"
	"strings"
)

// The IANA list, embedded and refreshed by hand with each server release.
// A top-level domain added later does not affect existing handles.
//
//go:embed tlds-alpha-by-domain.txt
var tldFile string

var tlds = func() map[string]struct{} {
	m := make(map[string]struct{}, 1600)
	for _, line := range strings.Split(tldFile, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		m[strings.ToLower(line)] = struct{}{}
	}
	return m
}()

// IsTLD reports whether label (lowercase, ASCII) is a delegated top-level
// domain of the bundled IANA list. Site Comments' host key uses it.
func IsTLD(label string) bool {
	_, ok := tlds[label]
	return ok
}

var reserved = func() map[string]struct{} {
	m := map[string]struct{}{}
	for _, w := range strings.Fields(`about abuse account accounts add admin administrator api app
		apple apps blog contact dev everyone help here icloud info invite join legal login mail me
		messages mod moderator news null official passport postmaster privacy root security
		settings signin signup staff status support system team terms test undefined www you`) {
		m[w] = struct{}{}
	}
	return m
}()

// Reason codes of auth §6.4. Taken is the database's answer for rule 8.
const (
	Length     = "length"
	Characters = "characters"
	Dots       = "dots"
	Digits     = "digits"
	Reserved   = "reserved"
	Taken      = "taken"
)

// MaxInput is the longest handle a request may carry (auth §9.2): 64 bytes.
const MaxInput = 64

// Normalize lowercases ASCII letters and applies rules 1 to 7. It returns
// the handle to store and "", or the first failing rule's reason code.
func Normalize(input string) (handle, reason string) {
	b := []byte(input)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + 'a' - 'A'
		}
	}
	h := string(b)
	if len(h) < 3 || len(h) > 20 {
		return "", Length
	}
	allDigits := true
	for i := 0; i < len(h); i++ {
		c := h[i]
		switch {
		case c >= 'a' && c <= 'z', c == '.', c == '_':
			allDigits = false
		case c >= '0' && c <= '9':
		default:
			return "", Characters // any byte outside ASCII lands here too
		}
	}
	first := h[0]
	if first == '.' || first == '_' || h[len(h)-1] == '.' || strings.Contains(h, "..") {
		return "", Dots
	}
	if allDigits {
		return "", Digits
	}
	if i := strings.LastIndexByte(h, '.'); i >= 0 {
		if _, ok := tlds[h[i+1:]]; ok {
			return "", Reserved
		}
	}
	mapped := plainMap(h)
	if strings.HasPrefix(mapped, "plain") || strings.Contains(mapped, "plainbrowser") ||
		strings.HasSuffix(h, ".plain") || strings.HasSuffix(h, "_plain") {
		return "", Reserved
	}
	if _, ok := reserved[h]; ok {
		return "", Reserved
	}
	if _, ok := reserved[mapped]; ok {
		return "", Reserved
	}
	return h, ""
}

// plainMap removes '.' and '_' and maps look-alike digits to letters
// (rule 6): 0→o 1→l 3→e 4→a 5→s 7→t.
func plainMap(h string) string {
	var sb strings.Builder
	for i := 0; i < len(h); i++ {
		c := h[i]
		switch c {
		case '.', '_':
			continue
		case '0':
			c = 'o'
		case '1':
			c = 'l'
		case '3':
			c = 'e'
		case '4':
			c = 'a'
		case '5':
			c = 's'
		case '7':
			c = 't'
		}
		sb.WriteByte(c)
	}
	return sb.String()
}

// Shape lowercases ASCII letters and applies rules 1 to 3 only (length,
// characters, dots). The web's /@handle page uses it: the page never looks
// a handle up, so it must not say which handles are reserved or taken.
func Shape(input string) (string, bool) {
	b := []byte(input)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + 'a' - 'A'
		}
	}
	h := string(b)
	if len(h) < 3 || len(h) > 20 {
		return "", false
	}
	for i := 0; i < len(h); i++ {
		c := h[i]
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '.' || c == '_') {
			return "", false
		}
	}
	if h[0] == '.' || h[0] == '_' || h[len(h)-1] == '.' || strings.Contains(h, "..") {
		return "", false
	}
	return h, true
}
