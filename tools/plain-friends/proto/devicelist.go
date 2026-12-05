package proto

import (
	"bytes"
	"crypto/ed25519"
	"errors"
)

// MaxDevices is maxDevicesPerAccount (protocol §16).
const MaxDevices = 5

// ListDevice is one entry of a device list.
type ListDevice struct {
	ID      ID
	Key     []byte // Ed25519 public key
	AddedIn uint64
}

// DeviceList is `DL` (protocol §5).
type DeviceList struct {
	AccountID  ID
	AccountKey []byte
	Version    uint64
	PrevHash   []byte // 32 bytes; zero for version 1
	IssuedAt   uint64
	Devices    []ListDevice // sorted by id, unique, 1..5
}

// Encode is the canonical DL bytes. Devices must already be sorted.
func (l *DeviceList) Encode() []byte {
	w := Writer{}
	w.Label(LabelDeviceList)
	w.ID(l.AccountID)
	w.Raw(l.AccountKey)
	w.U64(l.Version)
	prev := l.PrevHash
	if prev == nil {
		prev = make([]byte, 32)
	}
	w.Raw(prev)
	w.U64(l.IssuedAt)
	w.U8(uint8(len(l.Devices)))
	for _, d := range l.Devices {
		w.ID(d.ID)
		w.Raw(d.Key)
		w.U64(d.AddedIn)
	}
	return w.B
}

// ParseDeviceList parses DL strictly.
func ParseDeviceList(b []byte) (*DeviceList, error) {
	r := NewReader(b)
	r.Label(LabelDeviceList)
	l := &DeviceList{AccountID: r.ID(), AccountKey: r.Key(), Version: r.U64(), PrevHash: r.Hash(), IssuedAt: r.U64()}
	n := int(r.U8())
	if n < 1 || n > MaxDevices || l.Version < 1 {
		r.Fail()
	}
	for i := 0; i < n && !r.bad; i++ {
		d := ListDevice{ID: r.ID(), Key: r.Key(), AddedIn: r.U64()}
		if i > 0 && !l.Devices[i-1].ID.Less(d.ID) {
			r.Fail()
		}
		if d.AddedIn < 1 || d.AddedIn > l.Version {
			r.Fail()
		}
		l.Devices = append(l.Devices, d)
	}
	if l.Version == 1 && !bytes.Equal(l.PrevHash, make([]byte, 32)) {
		r.Fail()
	}
	if err := r.Done(); err != nil {
		return nil, err
	}
	return l, nil
}

// ListHash is SHA-256(DL || sig).
func ListHash(dl, sig []byte) []byte { return Sha256(dl, sig) }

// SignedList is a DL and its signature, as the wire carries them.
type SignedList struct {
	DL  B64 `json:"dl"`
	Sig B64 `json:"sig"`
}

// Open parses a signed list and verifies its signature with the list's
// own account key (protocol §5 "First contact").
func (s SignedList) Open() (*DeviceList, error) {
	l, err := ParseDeviceList(s.DL)
	if err != nil {
		return nil, err
	}
	if len(s.Sig) != ed25519.SignatureSize || !ed25519.Verify(ed25519.PublicKey(l.AccountKey), s.DL, s.Sig) {
		return nil, errors.New("device list signature does not verify")
	}
	return l, nil
}

// Hash is the list's list_hash.
func (s SignedList) Hash() []byte { return ListHash(s.DL, s.Sig) }

// Device returns the entry for id.
func (l *DeviceList) Device(id ID) (ListDevice, bool) {
	for _, d := range l.Devices {
		if d.ID == id {
			return d, true
		}
	}
	return ListDevice{}, false
}

// Extends checks that next follows l in one chain (protocol §5 "A newer
// list"): version + 1, prev_hash, same account and key, kept devices
// unchanged, new devices added in next's version. lHash is l's list_hash.
func (l *DeviceList) Extends(lHash []byte, next *DeviceList) error {
	switch {
	case next.Version != l.Version+1:
		return errors.New("not the next version")
	case !bytes.Equal(next.PrevHash, lHash):
		return errors.New("prev_hash does not link")
	case next.AccountID != l.AccountID:
		return errors.New("another account")
	case !bytes.Equal(next.AccountKey, l.AccountKey):
		return errors.New("another account key")
	}
	for _, d := range next.Devices {
		if old, ok := l.Device(d.ID); ok {
			if !bytes.Equal(old.Key, d.Key) || old.AddedIn != d.AddedIn {
				return errors.New("a kept device changed")
			}
		} else if d.AddedIn != next.Version {
			return errors.New("a new device with the wrong added_in")
		}
	}
	return nil
}

// SignList signs a list with the account key.
func SignList(l *DeviceList, accountKey ed25519.PrivateKey) SignedList {
	dl := l.Encode()
	return SignedList{DL: dl, Sig: ed25519.Sign(accountKey, dl)}
}
