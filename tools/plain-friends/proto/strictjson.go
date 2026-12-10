package proto

import (
	"strconv"
	"strings"
	"unicode/utf8"
)

// The body JSON rules of protocol §9, read the way the app reads them
// (MessagesCore StrictJSON and JSONObjectReader), so the bot and the app
// never read one signed body two ways. Go's encoding/json is not used for
// bodies: it takes `null` for an absent member, matches member names
// case-insensitively, and reads large integers.

// jv is one JSON value. Numbers are only integers in 0 to 2^53 − 1: §9
// makes any other number anywhere in a body `malformed`.
type jv struct {
	kind byte // 'o' object, 'a' array, 's' string, 'i' integer, 'b' bool, 'z' null
	obj  map[string]*jv
	arr  []*jv
	str  string
	num  uint64
	b    bool
}

const (
	maxSafeInt = 1<<53 - 1
	maxDepth   = 32 // StrictJSON.maxDepth
)

// malformed is what the parse and the readers panic with; ParseBody
// recovers it as ErrMalformed.
type malformed struct{}

func bad() { panic(malformed{}) }

// parseStrict reads b as one JSON value under §9's rules: valid UTF-8, no
// lone surrogates or noncharacters, no duplicate member names, integers
// only, nothing after the value.
func parseStrict(b []byte) *jv {
	if !utf8.Valid(b) {
		bad()
	}
	p := &jsonParser{b: b}
	p.space()
	v := p.value(0)
	p.space()
	if p.i != len(b) {
		bad()
	}
	return v
}

type jsonParser struct {
	b []byte
	i int
}

func (p *jsonParser) space() {
	for p.i < len(p.b) && (p.b[p.i] == ' ' || p.b[p.i] == '\t' || p.b[p.i] == '\n' || p.b[p.i] == '\r') {
		p.i++
	}
}

func (p *jsonParser) peek() byte {
	if p.i >= len(p.b) {
		bad()
	}
	return p.b[p.i]
}

func (p *jsonParser) literal(s string) {
	if !strings.HasPrefix(string(p.b[p.i:]), s) {
		bad()
	}
	p.i += len(s)
}

func (p *jsonParser) value(depth int) *jv {
	if depth >= maxDepth {
		bad()
	}
	switch p.peek() {
	case '{':
		p.i++
		v := &jv{kind: 'o', obj: map[string]*jv{}}
		p.space()
		if p.peek() == '}' {
			p.i++
			return v
		}
		for {
			p.space()
			if p.peek() != '"' {
				bad()
			}
			name := p.string()
			// Names compare as exact scalar sequences, as in the app.
			if _, dup := v.obj[name]; dup {
				bad()
			}
			p.space()
			if p.peek() != ':' {
				bad()
			}
			p.i++
			p.space()
			v.obj[name] = p.value(depth + 1)
			p.space()
			c := p.peek()
			p.i++
			if c == '}' {
				return v
			}
			if c != ',' {
				bad()
			}
		}
	case '[':
		p.i++
		v := &jv{kind: 'a'}
		p.space()
		if p.peek() == ']' {
			p.i++
			return v
		}
		for {
			p.space()
			v.arr = append(v.arr, p.value(depth+1))
			p.space()
			c := p.peek()
			p.i++
			if c == ']' {
				return v
			}
			if c != ',' {
				bad()
			}
		}
	case '"':
		return &jv{kind: 's', str: p.string()}
	case 't':
		p.literal("true")
		return &jv{kind: 'b', b: true}
	case 'f':
		p.literal("false")
		return &jv{kind: 'b'}
	case 'n':
		p.literal("null")
		return &jv{kind: 'z'}
	}
	return p.number()
}

// number reads an integer in 0 to 2^53 − 1. A minus sign, a fraction, an
// exponent or a larger value is `malformed` (§9), as is a leading zero
// (JSON syntax).
func (p *jsonParser) number() *jv {
	start := p.i
	for p.i < len(p.b) && p.b[p.i] >= '0' && p.b[p.i] <= '9' {
		p.i++
	}
	digits := string(p.b[start:p.i])
	if digits == "" || len(digits) > 1 && digits[0] == '0' || len(digits) > 16 {
		bad()
	}
	if p.i < len(p.b) && (p.b[p.i] == '.' || p.b[p.i] == 'e' || p.b[p.i] == 'E') {
		bad()
	}
	n, err := strconv.ParseUint(digits, 10, 64)
	if err != nil || n > maxSafeInt {
		bad()
	}
	return &jv{kind: 'i', num: n}
}

func (p *jsonParser) hex4() rune {
	if p.i+4 > len(p.b) {
		bad()
	}
	n, err := strconv.ParseUint(string(p.b[p.i:p.i+4]), 16, 32)
	if err != nil {
		bad()
	}
	p.i += 4
	return rune(n)
}

func (p *jsonParser) string() string {
	p.i++ // the opening quote
	var out strings.Builder
	for {
		if p.i >= len(p.b) {
			bad()
		}
		c := p.b[p.i]
		p.i++
		switch {
		case c == '"':
			s := out.String()
			// I-JSON (RFC 7493 §2.1): no noncharacters, escaped or literal.
			for _, r := range s {
				if r&0xfffe == 0xfffe || r >= 0xfdd0 && r <= 0xfdef {
					bad()
				}
			}
			return s
		case c < 0x20:
			bad()
		case c == '\\':
			if p.i >= len(p.b) {
				bad()
			}
			e := p.b[p.i]
			p.i++
			switch e {
			case '"', '\\', '/':
				out.WriteByte(e)
			case 'b':
				out.WriteByte('\b')
			case 'f':
				out.WriteByte('\f')
			case 'n':
				out.WriteByte('\n')
			case 'r':
				out.WriteByte('\r')
			case 't':
				out.WriteByte('\t')
			case 'u':
				r := p.hex4()
				switch {
				case r >= 0xd800 && r <= 0xdbff:
					// A high surrogate must be followed by an escaped low one.
					if p.i+2 > len(p.b) || p.b[p.i] != '\\' || p.b[p.i+1] != 'u' {
						bad()
					}
					p.i += 2
					lo := p.hex4()
					if lo < 0xdc00 || lo > 0xdfff {
						bad()
					}
					r = 0x10000 + (r-0xd800)<<10 + (lo - 0xdc00)
				case r >= 0xdc00 && r <= 0xdfff:
					bad()
				}
				out.WriteRune(r)
			default:
				bad()
			}
		default:
			out.WriteByte(c)
		}
	}
}

// jsonObj reads an object's members by exact name, as JSONObjectReader does:
// a required member that is absent, or of the wrong type or length, is
// `malformed`; `null` is never a value of any member the bot reads.
type jsonObj map[string]*jv

func asObject(v *jv) jsonObj {
	if v == nil || v.kind != 'o' {
		bad()
	}
	return v.obj
}

// has is whether the member is present, null included: an optional member
// that is present is read, so a null one is `malformed` (§9).
func (o jsonObj) has(name string) bool { _, ok := o[name]; return ok }

func (o jsonObj) get(name string, kind byte) *jv {
	v, ok := o[name]
	if !ok || v.kind != kind {
		bad()
	}
	return v
}

func (o jsonObj) str(name string) string     { return o.get(name, 's').str }
func (o jsonObj) integer(name string) uint64 { return o.get(name, 'i').num }
func (o jsonObj) boolean(name string) bool   { return o.get(name, 'b').b }
func (o jsonObj) array(name string) []*jv    { return o.get(name, 'a').arr }
func (o jsonObj) object(name string) jsonObj { return asObject(o.get(name, 'o')) }

func (o jsonObj) id(name string) ID {
	v, err := ParseID(o.str(name))
	if err != nil {
		bad()
	}
	return v
}

// data is base64url without padding in its one canonical spelling, as the
// app's Base64URL.decode (Go's decoder skips line breaks; the app does not).
func (o jsonObj) data(name string) []byte {
	s := o.str(name)
	b, err := B64url.DecodeString(s)
	if err != nil || B64url.EncodeToString(b) != s {
		bad()
	}
	return b
}

func (o jsonObj) bytes32(name string) []byte {
	b := o.data(name)
	if len(b) != 32 {
		bad()
	}
	return b
}

// ids is a list of distinct ids, n in lo to hi.
func (o jsonObj) ids(name string, lo, hi int) []ID {
	a := o.array(name)
	if len(a) < lo || len(a) > hi {
		bad()
	}
	out := make([]ID, 0, len(a))
	seen := map[ID]bool{}
	for _, v := range a {
		if v.kind != 's' {
			bad()
		}
		id, err := ParseID(v.str)
		if err != nil || seen[id] {
			bad()
		}
		seen[id] = true
		out = append(out, id)
	}
	return out
}

// text is a string member after the text rules, lo to hi scalars long.
func (o jsonObj) text(name string, lo, hi int) string {
	s := Sanitize(o.str(name))
	if n := utf8.RuneCountInString(s); n < lo || n > hi {
		bad()
	}
	return s
}
