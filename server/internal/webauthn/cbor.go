// Package webauthn holds the byte checks of auth §5: the CBOR subset, the
// authenticator data layout, COSE ES256 keys, strict DER signatures and the
// clientDataJSON rules. It is pure: no database, no clock.
package webauthn

import (
	"encoding/binary"
	"errors"
	"unicode/utf8"
)

// Kind is a decoded CBOR value's type.
type Kind uint8

// The kinds of the accepted subset (auth §5.7).
const (
	KindUint Kind = iota
	KindNegint
	KindBytes
	KindText
	KindArray
	KindMap
	KindBool
	KindNull
)

// Value is one decoded CBOR value.
type Value struct {
	Kind Kind
	// N holds a KindUint's value; for KindNegint the value is -1 - N.
	N     uint64
	Bytes []byte // KindBytes (a sub-slice of the input)
	Text  string // KindText
	Bool  bool   // KindBool
	Array []Value
	Map   []Entry // in input order
}

// Entry is one map member. Keys are integers or text.
type Entry struct {
	Key   Value
	Value Value
}

// Int returns an integer value as int64 and whether it fits.
func (v Value) Int() (int64, bool) {
	switch v.Kind {
	case KindUint:
		if v.N <= 1<<63-1 {
			return int64(v.N), true
		}
	case KindNegint:
		if v.N <= 1<<63-1 {
			return -1 - int64(v.N), true
		}
	}
	return 0, false
}

// Limits of auth §5.7.
const (
	cborMaxDepth   = 4
	cborMaxEntries = 16
)

var errCBOR = errors.New("cbor: outside the accepted subset")

// DecodeCBOR decodes one value from the start of data and returns how many
// bytes it read. It accepts only the subset of auth §5.7: major types 0 to
// 5 and false, true, null; definite lengths; no tags, floats or undefined;
// nesting at most 4 deep; at most 16 entries per map; no duplicate map
// keys; map keys integer or text; text valid UTF-8. A declared length past
// the end of the input is refused before anything is allocated.
func DecodeCBOR(data []byte) (Value, int, error) {
	d := cborDecoder{data: data}
	v, err := d.value(0)
	if err != nil {
		return Value{}, 0, errCBOR
	}
	return v, d.pos, nil
}

// DecodeCBORExact decodes one value that must span data exactly.
func DecodeCBORExact(data []byte) (Value, error) {
	v, n, err := DecodeCBOR(data)
	if err != nil || n != len(data) {
		return Value{}, errCBOR
	}
	return v, nil
}

type cborDecoder struct {
	data []byte
	pos  int
}

func (d *cborDecoder) head() (major byte, arg uint64, err error) {
	if d.pos >= len(d.data) {
		return 0, 0, errCBOR
	}
	b := d.data[d.pos]
	d.pos++
	major, info := b>>5, b&0x1f
	switch {
	case info < 24:
		return major, uint64(info), nil
	case info == 24:
		if len(d.data)-d.pos < 1 {
			return 0, 0, errCBOR
		}
		arg = uint64(d.data[d.pos])
		d.pos++
	case info == 25:
		if len(d.data)-d.pos < 2 {
			return 0, 0, errCBOR
		}
		arg = uint64(binary.BigEndian.Uint16(d.data[d.pos:]))
		d.pos += 2
	case info == 26:
		if len(d.data)-d.pos < 4 {
			return 0, 0, errCBOR
		}
		arg = uint64(binary.BigEndian.Uint32(d.data[d.pos:]))
		d.pos += 4
	case info == 27:
		if len(d.data)-d.pos < 8 {
			return 0, 0, errCBOR
		}
		arg = binary.BigEndian.Uint64(d.data[d.pos:])
		d.pos += 8
	default: // 28 to 30 reserved, 31 indefinite
		return 0, 0, errCBOR
	}
	return major, arg, nil
}

func (d *cborDecoder) value(depth int) (Value, error) {
	if d.pos >= len(d.data) {
		return Value{}, errCBOR
	}
	first := d.data[d.pos]
	if first>>5 == 7 {
		// Only the three simple values, in their one-byte form. This
		// refuses floats, undefined, break and two-byte simple values.
		d.pos++
		switch first {
		case 0xf4:
			return Value{Kind: KindBool}, nil
		case 0xf5:
			return Value{Kind: KindBool, Bool: true}, nil
		case 0xf6:
			return Value{Kind: KindNull}, nil
		}
		return Value{}, errCBOR
	}
	major, arg, err := d.head()
	if err != nil {
		return Value{}, err
	}
	remaining := uint64(len(d.data) - d.pos)
	switch major {
	case 0:
		return Value{Kind: KindUint, N: arg}, nil
	case 1:
		return Value{Kind: KindNegint, N: arg}, nil
	case 2, 3:
		if arg > remaining {
			return Value{}, errCBOR
		}
		b := d.data[d.pos : d.pos+int(arg)]
		d.pos += int(arg)
		if major == 2 {
			return Value{Kind: KindBytes, Bytes: b}, nil
		}
		if !utf8.Valid(b) {
			return Value{}, errCBOR
		}
		return Value{Kind: KindText, Text: string(b)}, nil
	case 4:
		// Every element takes at least one byte.
		if depth >= cborMaxDepth || arg > remaining {
			return Value{}, errCBOR
		}
		v := Value{Kind: KindArray}
		for i := uint64(0); i < arg; i++ {
			e, err := d.value(depth + 1)
			if err != nil {
				return Value{}, err
			}
			v.Array = append(v.Array, e)
		}
		return v, nil
	case 5:
		if depth >= cborMaxDepth || arg > cborMaxEntries || 2*arg > remaining {
			return Value{}, errCBOR
		}
		v := Value{Kind: KindMap, Map: make([]Entry, 0, arg)}
		for i := uint64(0); i < arg; i++ {
			k, err := d.value(depth + 1)
			if err != nil {
				return Value{}, err
			}
			if k.Kind != KindUint && k.Kind != KindNegint && k.Kind != KindText {
				return Value{}, errCBOR
			}
			for _, e := range v.Map {
				if sameKey(e.Key, k) {
					return Value{}, errCBOR
				}
			}
			val, err := d.value(depth + 1)
			if err != nil {
				return Value{}, err
			}
			v.Map = append(v.Map, Entry{Key: k, Value: val})
		}
		return v, nil
	}
	return Value{}, errCBOR // tags (major type 6)
}

func sameKey(a, b Value) bool {
	if a.Kind != b.Kind {
		return false
	}
	if a.Kind == KindText {
		return a.Text == b.Text
	}
	return a.N == b.N
}

// hasArray reports whether v holds an array anywhere.
func hasArray(v Value) bool {
	switch v.Kind {
	case KindArray:
		return true
	case KindMap:
		for _, e := range v.Map {
			if hasArray(e.Value) {
				return true
			}
		}
	}
	return false
}

// text returns the value of a map's text key.
func (v Value) text(key string) (Value, bool) {
	for _, e := range v.Map {
		if e.Key.Kind == KindText && e.Key.Text == key {
			return e.Value, true
		}
	}
	return Value{}, false
}

// label returns the value of a map's integer key.
func (v Value) label(key int64) (Value, bool) {
	for _, e := range v.Map {
		if n, ok := e.Key.Int(); ok && e.Key.Kind != KindText && n == key {
			return e.Value, true
		}
	}
	return Value{}, false
}
