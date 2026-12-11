package proto

import (
	"crypto/ed25519"
	"errors"
)

// PrekeyWindow is prekeyWindow (protocol §16): 7 days in ms.
const PrekeyWindow = 604_800_000

// Prekey is `PK` (protocol §7).
type Prekey struct {
	AccountID   ID
	DeviceID    ID
	ListVersion uint64
	Pub         []byte // X25519
	NotBefore   uint64
	NotAfter    uint64
}

func (p *Prekey) Encode() []byte {
	w := Writer{}
	w.Label(LabelPrekey)
	w.ID(p.AccountID)
	w.ID(p.DeviceID)
	w.U64(p.ListVersion)
	w.Raw(p.Pub)
	w.U64(p.NotBefore)
	w.U64(p.NotAfter)
	return w.B
}

func ParsePrekey(b []byte) (*Prekey, error) {
	r := NewReader(b)
	r.Label(LabelPrekey)
	p := &Prekey{AccountID: r.ID(), DeviceID: r.ID(), ListVersion: r.U64(), Pub: r.Key(), NotBefore: r.U64(), NotAfter: r.U64()}
	if p.NotAfter != p.NotBefore+PrekeyWindow {
		r.Fail()
	}
	if err := r.Done(); err != nil {
		return nil, err
	}
	return p, nil
}

// PrekeyID is SHA-256(label("plain.prekeyid.v1") || prekey_pub)[0:16].
func PrekeyID(pub []byte) ID {
	var v ID
	copy(v[:], Sha256(labelBytes(LabelPrekeyID), pub)[:16])
	return v
}

// SignedPrekey is a PK and the device key's signature over it.
type SignedPrekey struct {
	PK  B64 `json:"pk"`
	Sig B64 `json:"sig"`
}

// Open parses and verifies a signed prekey against a device key, and
// checks its owner (protocol §7 rule 3).
func (s SignedPrekey) Open(account, device ID, deviceKey []byte, maxListVersion uint64) (*Prekey, error) {
	p, err := ParsePrekey(s.PK)
	if err != nil {
		return nil, err
	}
	if len(s.Sig) != ed25519.SignatureSize || !ed25519.Verify(ed25519.PublicKey(deviceKey), s.PK, s.Sig) {
		return nil, errors.New("prekey signature does not verify")
	}
	if p.AccountID != account || p.DeviceID != device {
		return nil, errors.New("prekey owner differs")
	}
	if p.ListVersion > maxListVersion {
		return nil, errors.New("prekey names a newer list")
	}
	return p, nil
}
