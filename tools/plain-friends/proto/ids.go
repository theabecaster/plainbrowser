package proto

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"strings"
	"time"
)

// ID is a 16-byte id: account, device, conversation, client message,
// prekey (protocol §3 `id`). On the wire it is a lowercase UUID string,
// except prekey ids (base64url, messages-api §3).
type ID [16]byte

func (v ID) String() string {
	h := hex.EncodeToString(v[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

func (v ID) IsZero() bool { return v == ID{} }

// Less orders ids bytewise.
func (v ID) Less(o ID) bool { return bytes.Compare(v[:], o[:]) < 0 }

// ParseID reads a lowercase UUID string.
func ParseID(s string) (ID, error) {
	var v ID
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' || strings.ToLower(s) != s {
		return v, errors.New("not a lowercase uuid")
	}
	b, err := hex.DecodeString(strings.ReplaceAll(s, "-", ""))
	if err != nil {
		return v, err
	}
	copy(v[:], b)
	// Hyphens only at the four places: 32 hex digits, nothing else.
	if v.String() != s {
		return ID{}, errors.New("not a lowercase uuid")
	}
	return v, nil
}

func (v ID) MarshalText() ([]byte, error) { return []byte(v.String()), nil }
func (v *ID) UnmarshalText(b []byte) error {
	p, err := ParseID(string(b))
	*v = p
	return err
}

// NewV4 is a random UUIDv4 (group conversation ids, device ids).
func NewV4() ID {
	var v ID
	rand.Read(v[:])
	v[6] = v[6]&0x0f | 0x40
	v[8] = v[8]&0x3f | 0x80
	return v
}

// NewV7 is a UUIDv7 (RFC 9562) for t: the client id of a bundle
// (protocol §4). Its 48-bit timestamp is the header's sender_ts.
func NewV7(t time.Time) ID {
	var v ID
	rand.Read(v[6:])
	ms := uint64(t.UnixMilli())
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], ms)
	copy(v[0:6], b[2:8])
	v[6] = v[6]&0x0f | 0x70
	v[8] = v[8]&0x3f | 0x80
	return v
}

// V7Millis is a UUIDv7's 48-bit timestamp.
func V7Millis(v ID) uint64 {
	var b [8]byte
	copy(b[2:], v[0:6])
	return binary.BigEndian.Uint64(b[:])
}

// IsV7 reports whether v carries the UUIDv7 version and variant.
func IsV7(v ID) bool { return v[6]>>4 == 7 && v[8]>>6 == 2 }

// DMConversationID is the DM id of two accounts (protocol §4):
// SHA-256(label("plain.dm.v1") || min || max)[0:16] as a UUIDv8.
func DMConversationID(a, b ID) ID {
	lo, hi := a, b
	if hi.Less(lo) {
		lo, hi = hi, lo
	}
	sum := Sha256(labelBytes(LabelDM), lo[:], hi[:])
	var v ID
	copy(v[:], sum[:16])
	v[6] = v[6]&0x0f | 0x80
	v[8] = v[8]&0x3f | 0x80
	return v
}
