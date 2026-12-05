package protocol

import (
	"crypto/ed25519"
	"crypto/sha256"
	"errors"

	"plainbrowser.com/server/internal/ids"
)

// PrekeyWindow is a prekey's life: 7 days in milliseconds.
const PrekeyWindow = 604_800_000

// Prekey is a parsed PK (protocol §7).
type Prekey struct {
	Account     ids.ID
	Device      ids.ID
	ListVersion uint64
	Pub         [32]byte // X25519
	NotBefore   uint64
	NotAfter    uint64
}

const prekeyLabel = "plain.prekey.v1"

// ErrBadWindow is a well-formed prekey whose window is not exactly 7 days.
var ErrBadWindow = errors.New("protocol: prekey window is not 7 days")

// ParsePrekey parses PK strictly; the window must be exactly 7 days
// (ErrBadWindow otherwise).
func ParsePrekey(pk []byte) (*Prekey, error) {
	r := &reader{b: pk}
	r.label(prekeyLabel)
	p := &Prekey{}
	p.Account = r.id()
	p.Device = r.id()
	p.ListVersion = r.u64()
	p.Pub = r.key()
	p.NotBefore = r.u64()
	p.NotAfter = r.u64()
	if err := r.done(); err != nil {
		return nil, err
	}
	if p.ListVersion < 1 || p.NotBefore > MaxTime || p.NotAfter > MaxTime {
		return nil, ErrMalformed
	}
	if p.NotAfter != p.NotBefore+PrekeyWindow {
		return nil, ErrBadWindow
	}
	return p, nil
}

// Encode returns the canonical PK bytes.
func (p *Prekey) Encode() []byte {
	w := &writer{}
	w.label(prekeyLabel)
	w.raw(p.Account[:])
	w.raw(p.Device[:])
	w.u64(p.ListVersion)
	w.raw(p.Pub[:])
	w.u64(p.NotBefore)
	w.u64(p.NotAfter)
	return w.b
}

// ID is prekey_id = SHA-256(label("plain.prekeyid.v1") || prekey_pub)[0:16].
func (p *Prekey) ID() ids.ID {
	w := &writer{}
	w.label("plain.prekeyid.v1")
	w.raw(p.Pub[:])
	sum := sha256.Sum256(w.b)
	var id ids.ID
	copy(id[:], sum[:16])
	return id
}

// VerifyPrekey checks sig over pk with the device key.
func VerifyPrekey(deviceKey [32]byte, pk, sig []byte) bool {
	return len(sig) == ed25519.SignatureSize && ed25519.Verify(ed25519.PublicKey(deviceKey[:]), pk, sig)
}
