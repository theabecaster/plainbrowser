package protocol

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"sort"

	"plainbrowser.com/server/internal/ids"
)

// Envelope classes and notify values (protocol §8).
const (
	ClassMessage   = 1
	ClassControl   = 2
	ClassSelf      = 3
	ClassEphemeral = 4

	NotifyNone    = 0
	NotifyNormal  = 1
	NotifyQuiet   = 2
	NotifyPing    = 3
	NotifyRetract = 4

	MaxEnvelopes = 160
	// ResendCT is the one ct length legal only in a single-envelope
	// control bundle.
	ResendCT = 32784
	// EphemeralCT is the only ct length of an ephemeral envelope.
	EphemeralCT = 528
)

// ClassNames and NotifyNames are the wire's names.
var (
	ClassNames  = map[string]uint8{"message": ClassMessage, "control": ClassControl, "self": ClassSelf, "ephemeral": ClassEphemeral}
	NotifyNames = map[string]uint8{"none": NotifyNone, "normal": NotifyNormal, "quiet": NotifyQuiet, "ping": NotifyPing, "retract": NotifyRetract}
)

// NotifyAllowed reports whether the server accepts the pair: the union of
// the matrix's rows for the class (the server sees no kind).
func NotifyAllowed(class, notify uint8) bool {
	switch class {
	case ClassMessage:
		return notify <= NotifyPing
	case ClassControl:
		return notify == NotifyNone || notify == NotifyRetract
	case ClassSelf, ClassEphemeral:
		return notify == NotifyNone
	}
	return false
}

// LegalCT reports whether n is a legal ct length for a queued envelope:
// bucket + 16. 32784 is legal only where resend is true.
func LegalCT(n int, resend bool) bool {
	switch n {
	case 272, 528, 1040, 2064, 4112, 8208, 16400:
		return true
	case ResendCT:
		return resend
	}
	return false
}

// Envelope is one envelope of a bundle, as the bundle hash covers it.
type Envelope struct {
	Device ids.ID
	Prekey ids.ID
	Class  uint8
	Notify uint8
	Enc    [32]byte
	CT     []byte
}

// Bundle is what the bundle hash covers.
type Bundle struct {
	ClientID          ids.ID
	Conversation      ids.ID
	MembershipVersion uint64
	MembershipHash    [32]byte
	RetractSeq        uint64 // 0 when null
	Excluded          []ids.ID
	Envelopes         []Envelope
}

// Canonical sorts excluded and the envelopes the way the hash needs them
// and reports whether they are unique: excluded ids, and one envelope per
// device.
func (b *Bundle) Canonical() bool {
	sort.Slice(b.Excluded, func(i, j int) bool { return bytes.Compare(b.Excluded[i][:], b.Excluded[j][:]) < 0 })
	sort.SliceStable(b.Envelopes, func(i, j int) bool {
		return bytes.Compare(b.Envelopes[i].Device[:], b.Envelopes[j].Device[:]) < 0
	})
	for i := 1; i < len(b.Excluded); i++ {
		if b.Excluded[i] == b.Excluded[i-1] {
			return false
		}
	}
	for i := 1; i < len(b.Envelopes); i++ {
		if b.Envelopes[i].Device == b.Envelopes[i-1].Device {
			return false
		}
	}
	return true
}

// Hash is the bundle hash of wire §5. The bundle must be Canonical.
func (b *Bundle) Hash() [32]byte {
	h := sha256.New()
	var w writer
	w.label("plain.bundle.v1")
	w.raw(b.ClientID[:])
	w.raw(b.Conversation[:])
	w.u64(b.MembershipVersion)
	w.raw(b.MembershipHash[:])
	w.u64(b.RetractSeq)
	w.u8(uint8(len(b.Excluded)))
	for _, e := range b.Excluded {
		w.raw(e[:])
	}
	w.b = binary.BigEndian.AppendUint16(w.b, uint16(len(b.Envelopes)))
	h.Write(w.b)
	for _, e := range b.Envelopes {
		w.b = w.b[:0]
		w.raw(e.Device[:])
		w.raw(e.Prekey[:])
		w.u8(e.Class)
		w.u8(e.Notify)
		w.raw(e.Enc[:])
		w.b = binary.BigEndian.AppendUint32(w.b, uint32(len(e.CT)))
		h.Write(w.b)
		h.Write(e.CT)
	}
	var out [32]byte
	h.Sum(out[:0])
	return out
}
