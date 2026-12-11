// Package protocol holds the byte layouts of docs/messages-protocol.md
// that the server checks: device lists (§5), prekeys (§7), and the ids of
// §4. It is pure: no database, no clock.
package protocol

import (
	"encoding/binary"
	"errors"

	"plainbrowser.com/server/internal/ids"
)

// ErrMalformed is returned for bytes that do not parse under §3's rules:
// a wrong label, a count out of range, unsorted or duplicate items,
// trailing bytes.
var ErrMalformed = errors.New("protocol: malformed bytes")

// reader consumes the encoding primitives of protocol §3.
type reader struct {
	b   []byte
	err error
}

func (r *reader) take(n int) []byte {
	if r.err != nil || len(r.b) < n {
		r.err = ErrMalformed
		return nil
	}
	out := r.b[:n]
	r.b = r.b[n:]
	return out
}

func (r *reader) label(s string) {
	got := r.take(1 + len(s))
	if r.err == nil && (int(got[0]) != len(s) || string(got[1:]) != s) {
		r.err = ErrMalformed
	}
}

func (r *reader) u8() uint8 {
	if b := r.take(1); b != nil {
		return b[0]
	}
	return 0
}

func (r *reader) u64() uint64 {
	if b := r.take(8); b != nil {
		return binary.BigEndian.Uint64(b)
	}
	return 0
}

func (r *reader) id() (id ids.ID) {
	copy(id[:], r.take(16))
	return id
}

func (r *reader) key() (k [32]byte) {
	copy(k[:], r.take(32))
	return k
}

// done reports ErrMalformed for any earlier failure or trailing bytes.
func (r *reader) done() error {
	if r.err != nil {
		return r.err
	}
	if len(r.b) != 0 {
		return ErrMalformed
	}
	return nil
}

// writer builds canonical bytes.
type writer struct{ b []byte }

func (w *writer) label(s string) { w.b = append(append(w.b, byte(len(s))), s...) }
func (w *writer) u8(v uint8)     { w.b = append(w.b, v) }
func (w *writer) u64(v uint64)   { w.b = binary.BigEndian.AppendUint64(w.b, v) }
func (w *writer) raw(v []byte)   { w.b = append(w.b, v...) }

// MaxTime bounds every time in signed bytes: times are Unix milliseconds
// that must also fit the wire's integers (below 2^53).
const MaxTime = 1<<53 - 1
