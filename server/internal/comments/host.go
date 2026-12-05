// Package comments is Site Comments (docs/research/site-comments.md): one
// public comment thread per host, on the Messages server. Reads carry no
// account; posting, replying, liking and reporting need a bound session.
package comments

import (
	"net/netip"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/server/internal/handles"
)

// The host key (§4). The phone computes the key from the page's URL and
// sends only the key; the server accepts a key only when the same steps
// leave it unchanged (ValidKey), so one site has one thread however its
// name was typed. KeyOfURL runs the whole table from a URL: the link
// parser needs it, and the shared fixture tests it.

// maxHostBytes is the longest host name DNS allows.
const maxHostBytes = 253

// privateSuffixes name a private machine or network. Most are not
// delegated top-level domains and the TLD check would refuse them anyway;
// they are listed so the rule does not rest on the list's contents.
var privateSuffixes = []string{".localhost", ".local", ".internal", ".lan", ".home.arpa", ".arpa",
	".onion", ".test", ".example", ".invalid", ".ts.net"}

// KeyOfURL returns the thread key of a page URL, or false when the page
// has no Site Comments (steps 1 to 5).
func KeyOfURL(raw string) (string, bool) {
	host, ok := hostOfURL(raw)
	if !ok {
		return "", false
	}
	return keyOfHost(host)
}

// ValidKey reports whether host is a key as a device sends it: the fixed
// point of steps 3 to 5. Anything those steps would change or refuse is
// 400 bad_host.
func ValidKey(host string) bool {
	key, ok := keyOfHost(host)
	return ok && key == host
}

// hostOfURL is steps 1 and 2: the host of an http or https URL that has no
// user name or password and no port other than its scheme's default. It
// reads the URL by hand, not with net/url, so the app can run the same
// few rules: the authority ends at the first '/', '?' or '#'.
func hostOfURL(raw string) (string, bool) {
	rest, defaultPort := "", ""
	switch {
	case hasPrefixFold(raw, "https://"):
		rest, defaultPort = raw[len("https://"):], "443"
	case hasPrefixFold(raw, "http://"):
		rest, defaultPort = raw[len("http://"):], "80"
	default:
		return "", false
	}
	authority := rest
	if i := strings.IndexAny(rest, "/?#"); i >= 0 {
		authority = rest[:i]
	}
	// An '@' means a user name; a '[' an IPv6 literal; a backslash is a
	// path separator to browsers and never part of a host.
	if authority == "" || strings.ContainsAny(authority, "@[]\\") {
		return "", false
	}
	host := authority
	if i := strings.LastIndexByte(authority, ':'); i >= 0 {
		if authority[i+1:] != defaultPort {
			return "", false
		}
		host = authority[:i]
	}
	if host == "" {
		return "", false
	}
	return host, true
}

// hasPrefixFold is strings.HasPrefix without regard to ASCII case.
func hasPrefixFold(s, prefix string) bool {
	return len(s) >= len(prefix) && strings.EqualFold(s[:len(prefix)], prefix)
}

// keyOfHost is steps 3 to 5 for a host name.
func keyOfHost(host string) (string, bool) {
	// 3. ToASCII, lowercase, one trailing dot removed.
	ascii, ok := toASCII(host)
	if !ok {
		return "", false
	}
	ascii = strings.TrimSuffix(ascii, ".")
	if ascii == "" || len(ascii) > maxHostBytes {
		return "", false
	}
	labels := strings.Split(ascii, ".")
	for _, l := range labels {
		if l == "" {
			return "", false
		}
	}
	// 4. No IP literal, single label, private name or unknown top-level
	// domain. (An IPv4 address also fails the top-level domain check.)
	if _, err := netip.ParseAddr(ascii); err == nil || len(labels) < 2 {
		return "", false
	}
	for _, s := range privateSuffixes {
		if strings.HasSuffix(ascii, s) {
			return "", false
		}
	}
	if !handles.IsTLD(labels[len(labels)-1]) {
		return "", false
	}
	// 5. Leading www labels go while at least two labels remain.
	for len(labels) > 2 && labels[0] == "www" {
		labels = labels[1:]
	}
	return strings.Join(labels, "."), true
}

// toASCII is IDNA ToASCII in the manner of UTS 46 (nontransitional): the
// name is mapped (compatibility forms and case), split into labels, and
// each label with a character outside ASCII becomes its xn-- form. It is
// written here because the server takes no IDNA dependency. It is stricter
// than UTS 46 on ASCII labels (letters, digits and inner hyphens only) and
// looser on which non-ASCII characters a label may hold; a real site's
// name passes both, and the top-level domain check follows.
func toASCII(host string) (string, bool) {
	if !utf8.ValidString(host) {
		return "", false
	}
	ascii := true
	for i := 0; i < len(host); i++ {
		if host[i] >= utf8.RuneSelf {
			ascii = false
			break
		}
	}
	if !ascii {
		// The ideographic full stops are label separators (UTS 46 §4).
		host = strings.NewReplacer("。", ".", "｡", ".").Replace(host)
		host = norm.NFKC.String(strings.ToLower(norm.NFKC.String(host)))
	} else {
		host = strings.ToLower(host)
	}
	labels := strings.Split(host, ".")
	for i, l := range labels {
		if l == "" {
			continue // an empty label is refused by the caller, bar one trailing dot
		}
		a, ok := labelToASCII(l)
		if !ok {
			return "", false
		}
		labels[i] = a
	}
	return strings.Join(labels, "."), true
}

// labelToASCII checks one mapped label and returns its ASCII form.
func labelToASCII(l string) (string, bool) {
	isASCII := true
	for _, r := range l {
		if r >= utf8.RuneSelf {
			isASCII = false
			continue
		}
		if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-') {
			return "", false
		}
	}
	if l[0] == '-' || l[len(l)-1] == '-' {
		return "", false
	}
	if isASCII {
		if len(l) > 63 {
			return "", false
		}
		if strings.HasPrefix(l, "xn--") {
			// An xn-- label must be the encoding of a mapped non-ASCII
			// label, or it would be a second name for the same host.
			u, ok := punyDecode(l[len("xn--"):])
			if !ok || !unicodeLabelOK(u) || norm.NFKC.String(strings.ToLower(u)) != u {
				return "", false
			}
			back, ok := punyEncode(u)
			return l, ok && "xn--"+back == l
		}
		// Hyphens in the third and fourth places are kept for xn--.
		if len(l) >= 4 && l[2] == '-' && l[3] == '-' {
			return "", false
		}
		return l, true
	}
	if !unicodeLabelOK(l) {
		return "", false
	}
	p, ok := punyEncode(l)
	if !ok || len(p)+len("xn--") > 63 {
		return "", false
	}
	return "xn--" + p, true
}

// unicodeLabelOK: the label holds a character outside ASCII, and none that
// is a control, a format character, a space, a private-use or unassigned
// code point.
func unicodeLabelOK(l string) bool {
	nonASCII := false
	for _, r := range l {
		if r < utf8.RuneSelf {
			continue
		}
		nonASCII = true
		if r == utf8.RuneError || !unicode.IsOneOf([]*unicode.RangeTable{unicode.L, unicode.M, unicode.N, unicode.S, unicode.P}, r) {
			return false
		}
	}
	return nonASCII
}

// Punycode (RFC 3492) with the IDNA parameters.
const (
	punyBase        = 36
	punyTMin        = 1
	punyTMax        = 26
	punySkew        = 38
	punyDamp        = 700
	punyInitialBias = 72
	punyInitialN    = 128
)

func punyAdapt(delta, numPoints int, first bool) int {
	if first {
		delta /= punyDamp
	} else {
		delta /= 2
	}
	delta += delta / numPoints
	k := 0
	for delta > ((punyBase-punyTMin)*punyTMax)/2 {
		delta /= punyBase - punyTMin
		k += punyBase
	}
	return k + (punyBase-punyTMin+1)*delta/(delta+punySkew)
}

func punyDigit(d int) byte {
	if d < 26 {
		return byte('a' + d)
	}
	return byte('0' + d - 26)
}

func punyThreshold(k, bias int) int {
	switch {
	case k <= bias:
		return punyTMin
	case k >= bias+punyTMax:
		return punyTMax
	}
	return k - bias
}

// punyEncode returns the Punycode of s, without the xn-- prefix.
func punyEncode(s string) (string, bool) {
	runes := []rune(s)
	var out []byte
	for _, r := range runes {
		if r < utf8.RuneSelf {
			out = append(out, byte(r))
		}
	}
	basic := len(out)
	handled := basic
	if basic > 0 {
		out = append(out, '-')
	}
	n, delta, bias := punyInitialN, 0, punyInitialBias
	for handled < len(runes) {
		m := rune(unicode.MaxRune + 1)
		for _, r := range runes {
			if int(r) >= n && r < m {
				m = r
			}
		}
		delta += (int(m) - n) * (handled + 1)
		if delta < 0 || delta > 1<<26 {
			return "", false // overflow: no real label gets here
		}
		n = int(m)
		for _, r := range runes {
			if int(r) < n {
				delta++
			}
			if int(r) != n {
				continue
			}
			q := delta
			for k := punyBase; ; k += punyBase {
				t := punyThreshold(k, bias)
				if q < t {
					break
				}
				out = append(out, punyDigit(t+(q-t)%(punyBase-t)))
				q = (q - t) / (punyBase - t)
			}
			out = append(out, punyDigit(q))
			bias = punyAdapt(delta, handled+1, handled == basic)
			delta = 0
			handled++
		}
		delta++
		n++
	}
	return string(out), true
}

// punyDecode reverses punyEncode. The input is lowercase ASCII.
func punyDecode(s string) (string, bool) {
	var out []rune
	rest := s
	if i := strings.LastIndexByte(s, '-'); i >= 0 {
		for _, c := range []byte(s[:i]) {
			out = append(out, rune(c))
		}
		rest = s[i+1:]
	}
	n, i, bias := punyInitialN, 0, punyInitialBias
	for pos := 0; pos < len(rest); {
		oldi, w := i, 1
		for k := punyBase; ; k += punyBase {
			if pos >= len(rest) {
				return "", false
			}
			c := rest[pos]
			pos++
			var d int
			switch {
			case c >= 'a' && c <= 'z':
				d = int(c - 'a')
			case c >= '0' && c <= '9':
				d = int(c-'0') + 26
			default:
				return "", false
			}
			i += d * w
			if i < 0 || i > 1<<30 {
				return "", false
			}
			t := punyThreshold(k, bias)
			if d < t {
				break
			}
			w *= punyBase - t
			if w > 1<<30 {
				return "", false
			}
		}
		bias = punyAdapt(i-oldi, len(out)+1, oldi == 0)
		n += i / (len(out) + 1)
		i %= len(out) + 1
		if n > unicode.MaxRune || n >= 0xD800 && n <= 0xDFFF {
			return "", false
		}
		out = append(out, 0)
		copy(out[i+1:], out[i:])
		out[i] = rune(n)
		i++
	}
	return string(out), true
}
