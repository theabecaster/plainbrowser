package httpx

import (
	"bytes"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"errors"
	"io"
	"math"
	"net/http"
	"slices"
	"strings"
	"unicode/utf8"
)

// MaxSafeInt is the largest integer I-JSON carries exactly: 2^53 - 1.
const MaxSafeInt = 1<<53 - 1

// maxDepth bounds nesting so a hostile body cannot build a deep stack.
const maxDepth = 32

var errJSON = errors.New("json: not acceptable I-JSON")

type jsonFrame struct {
	object bool
	keys   map[string]struct{}
	key    string // the member whose value comes next
	want   bool   // in an object: the next token is a value, not a name
}

// CheckJSON reports whether data is one JSON value under wire §3's rules
// (I-JSON, RFC 7493): valid UTF-8, no lone surrogate escapes, no duplicate
// member names, nesting at most 32 deep, and every number an integer from 0
// to 2^53 - 1. A member named in allowFraction may hold any finite number.
// Nothing follows the value.
func CheckJSON(data []byte, allowFraction ...string) error {
	if !utf8.Valid(data) || !surrogatesOK(data) {
		return errJSON
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var stack []jsonFrame
	seen := false
	valueDone := func() {
		if n := len(stack); n > 0 {
			stack[n-1].want = false
		}
	}
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return errJSON
		}
		var top *jsonFrame
		if len(stack) > 0 {
			top = &stack[len(stack)-1]
		}
		if top == nil && seen {
			return errJSON // a second top-level value
		}
		if top != nil && top.object && !top.want {
			// A member name, or the end of the object.
			if d, ok := tok.(json.Delim); ok {
				if d != '}' {
					return errJSON
				}
				stack = stack[:len(stack)-1]
				valueDone()
				continue
			}
			name, ok := tok.(string)
			if !ok || hasNoncharacter(name) {
				return errJSON
			}
			if _, dup := top.keys[name]; dup {
				return errJSON
			}
			top.keys[name] = struct{}{}
			top.key, top.want = name, true
			continue
		}
		seen = true
		switch v := tok.(type) {
		case json.Delim:
			switch v {
			case '{', '[':
				if len(stack) >= maxDepth {
					return errJSON
				}
				f := jsonFrame{object: v == '{'}
				if f.object {
					f.keys = map[string]struct{}{}
				}
				stack = append(stack, f)
				continue
			case ']':
				if top == nil || top.object {
					return errJSON
				}
				stack = stack[:len(stack)-1]
			default:
				return errJSON
			}
		case string:
			if hasNoncharacter(v) {
				return errJSON
			}
		case json.Number:
			name := ""
			if top != nil && top.object {
				name = top.key
			}
			// A name "/member" in allowFraction lets any finite number stand anywhere
			// under that top-level member (a countdown's metadata, which is skipped,
			// never refused, when it is wrong).
			if len(stack) > 0 && stack[0].object && slices.Contains(allowFraction, "/"+stack[0].key) {
				f, err := v.Float64()
				if err != nil || math.IsInf(f, 0) || math.IsNaN(f) {
					return errJSON
				}
			} else if !numberOK(string(v), name, allowFraction) {
				return errJSON
			}
		}
		valueDone()
	}
	if !seen || len(stack) != 0 {
		return errJSON
	}
	return nil
}

// hasNoncharacter reports a Unicode noncharacter, which I-JSON forbids in
// names and string values (RFC 7493 §2.1): U+FDD0 to U+FDEF and every code
// point ending in FFFE or FFFF.
func hasNoncharacter(s string) bool {
	for _, r := range s {
		if (r >= 0xFDD0 && r <= 0xFDEF) || r&0xFFFE == 0xFFFE {
			return true
		}
	}
	return false
}

// surrogatesOK reports that every \uD800..\uDFFF escape is part of a
// well-formed pair. A backslash occurs only inside strings in valid JSON,
// so the scan needs no string tracking.
func surrogatesOK(data []byte) bool {
	hex4 := func(b []byte) (uint16, bool) {
		if len(b) < 4 {
			return 0, false
		}
		var v uint16
		for _, c := range b[:4] {
			switch {
			case c >= '0' && c <= '9':
				v = v<<4 | uint16(c-'0')
			case c >= 'a' && c <= 'f':
				v = v<<4 | uint16(c-'a'+10)
			case c >= 'A' && c <= 'F':
				v = v<<4 | uint16(c-'A'+10)
			default:
				return 0, false
			}
		}
		return v, true
	}
	for i := 0; i < len(data); i++ {
		if data[i] != '\\' || i+1 >= len(data) {
			continue
		}
		i++
		if data[i] != 'u' {
			continue
		}
		v, ok := hex4(data[i+1:])
		if !ok {
			return false
		}
		i += 4
		switch {
		case v >= 0xD800 && v <= 0xDBFF:
			if i+6 >= len(data) || data[i+1] != '\\' || data[i+2] != 'u' {
				return false
			}
			lo, ok := hex4(data[i+3:])
			if !ok || lo < 0xDC00 || lo > 0xDFFF {
				return false
			}
			i += 6
		case v >= 0xDC00 && v <= 0xDFFF:
			return false
		}
	}
	return true
}

func numberOK(s, member string, allowFraction []string) bool {
	for _, a := range allowFraction {
		if a == member && member != "" {
			f, err := json.Number(s).Float64()
			return err == nil && !math.IsInf(f, 0) && !math.IsNaN(f)
		}
	}
	if s == "" || len(s) > 16 {
		return false
	}
	var n uint64
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < '0' || c > '9' {
			return false // a sign, fraction or exponent
		}
		n = n*10 + uint64(c-'0')
	}
	return n <= MaxSafeInt
}

// DecodeJSON checks data with CheckJSON, then decodes it into v. Member
// names match struct fields exactly (case-sensitive), so an unknown member
// that differs only by case is ignored like any other unknown member (wire
// §3). Any failure is ErrMalformed.
func DecodeJSON(data []byte, v any, allowFraction ...string) error {
	if err := CheckJSON(data, allowFraction...); err != nil {
		return ErrMalformed
	}
	if err := jsonv2.Unmarshal(data, v); err != nil {
		return ErrMalformed
	}
	return nil
}

// ReadBody reads the whole request body, at most limit bytes. A longer body
// is ErrTooLarge. The Content-Type must be application/json when a body is
// present.
func ReadBody(w http.ResponseWriter, r *http.Request, limit int64) ([]byte, error) {
	if r.ContentLength > limit {
		return nil, ErrTooLarge
	}
	b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	if err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			return nil, ErrTooLarge
		}
		return nil, ErrMalformed
	}
	if len(b) > 0 {
		ct := r.Header.Get("Content-Type")
		if i := strings.IndexByte(ct, ';'); i >= 0 {
			ct = ct[:i]
		}
		if !strings.EqualFold(strings.TrimSpace(ct), "application/json") {
			return nil, ErrMalformed
		}
	}
	return b, nil
}

// Body reads and decodes a JSON request body into v.
func Body(w http.ResponseWriter, r *http.Request, limit int64, v any) error {
	b, err := ReadBody(w, r, limit)
	if err != nil {
		return err
	}
	return DecodeJSON(b, v)
}
