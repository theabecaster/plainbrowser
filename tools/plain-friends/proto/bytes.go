// Package proto is the client side of Plain's Messages protocol v1
// (docs/messages-protocol.md): the canonical byte layouts, signatures,
// HPKE sealing and hashes, written from the spec alone. Only the Go
// standard library is used.
package proto

import (
	"crypto/sha256"
	"encoding/binary"
	"errors"
)

// ErrMalformed is any parse failure: trailing bytes, a bad length, an
// out-of-range value, unsorted or duplicate list items (protocol §3).
var ErrMalformed = errors.New("malformed")

// Labels (protocol §3: every signed or hashed structure starts with its own).
const (
	LabelDeviceList = "plain.devicelist.v1"
	LabelPrekey     = "plain.prekey.v1"
	LabelPrekeyID   = "plain.prekeyid.v1"
	LabelEnvelope   = "plain.envelope.v1"
	LabelHPKE       = "plain.hpke.v1"
	LabelCommit     = "plain.commit.v1"
	LabelDM         = "plain.dm.v1"
	LabelBundle     = "plain.bundle.v1"
)

// Writer builds canonical bytes.
type Writer struct{ B []byte }

func (w *Writer) Label(s string) { w.B = append(w.B, byte(len(s))); w.B = append(w.B, s...) }
func (w *Writer) U8(v uint8)     { w.B = append(w.B, v) }
func (w *Writer) U16(v uint16)   { w.B = binary.BigEndian.AppendUint16(w.B, v) }
func (w *Writer) U32(v uint32)   { w.B = binary.BigEndian.AppendUint32(w.B, v) }
func (w *Writer) U64(v uint64)   { w.B = binary.BigEndian.AppendUint64(w.B, v) }
func (w *Writer) ID(v ID)        { w.B = append(w.B, v[:]...) }
func (w *Writer) Raw(b []byte)   { w.B = append(w.B, b...) }

// Reader parses canonical bytes. The first failure sticks.
type Reader struct {
	b   []byte
	bad bool
}

func NewReader(b []byte) *Reader { return &Reader{b: b} }

func (r *Reader) take(n int) []byte {
	if r.bad || n < 0 || len(r.b) < n {
		r.bad = true
		// Never allocate what the input does not hold: callers read at
		// most 32 bytes of a failed field.
		return make([]byte, min(max(n, 0), 64))
	}
	out := r.b[:n]
	r.b = r.b[n:]
	return out
}

func (r *Reader) Label(s string) {
	if r.U8() != uint8(len(s)) || string(r.take(len(s))) != s {
		r.bad = true
	}
}
func (r *Reader) U8() uint8    { return r.take(1)[0] }
func (r *Reader) U16() uint16  { return binary.BigEndian.Uint16(r.take(2)) }
func (r *Reader) U32() uint32  { return binary.BigEndian.Uint32(r.take(4)) }
func (r *Reader) U64() uint64  { return binary.BigEndian.Uint64(r.take(8)) }
func (r *Reader) ID() (v ID)   { copy(v[:], r.take(16)); return }
func (r *Reader) Key() []byte  { return append([]byte(nil), r.take(32)...) }
func (r *Reader) Hash() []byte { return append([]byte(nil), r.take(32)...) }
func (r *Reader) Bytes(n int) []byte {
	b := r.take(n)
	if r.bad {
		return nil
	}
	return append([]byte(nil), b...)
}
func (r *Reader) Fail() { r.bad = true }

// Done reports ErrMalformed for any earlier failure or trailing bytes.
func (r *Reader) Done() error {
	if r.bad || len(r.b) != 0 {
		return ErrMalformed
	}
	return nil
}

// Rest returns the unread bytes.
func (r *Reader) Rest() []byte { return r.b }

// Sha256 is SHA-256 of the concatenation of parts.
func Sha256(parts ...[]byte) []byte {
	h := sha256.New()
	for _, p := range parts {
		h.Write(p)
	}
	return h.Sum(nil)
}

func labelBytes(s string) []byte { w := Writer{}; w.Label(s); return w.B }
