package protocol

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"

	"plainbrowser.com/server/internal/ids"
)

// MaxDevices is the cap of protocol §5: 5 devices per list.
const MaxDevices = 5

// Device is one entry of a device list.
type Device struct {
	ID      ids.ID
	Key     [32]byte // Ed25519 public key
	AddedIn uint64   // the list version in which the device first appeared
}

// DeviceList is a parsed DL (protocol §5).
type DeviceList struct {
	Account    ids.ID
	AccountKey [32]byte
	Version    uint64
	PrevHash   [32]byte
	IssuedAt   uint64
	Devices    []Device // sorted by device id, unique
}

const deviceListLabel = "plain.devicelist.v1"

// ParseDeviceList parses DL strictly: the label, version ≥ 1, 1 to 5
// devices sorted by id and unique, each added_in in 1..version, no
// trailing bytes.
func ParseDeviceList(dl []byte) (*DeviceList, error) {
	r := &reader{b: dl}
	r.label(deviceListLabel)
	l := &DeviceList{}
	l.Account = r.id()
	l.AccountKey = r.key()
	l.Version = r.u64()
	l.PrevHash = r.key()
	l.IssuedAt = r.u64()
	n := int(r.u8())
	if r.err != nil || n < 1 || n > MaxDevices || l.Version < 1 || l.Version > MaxTime || l.IssuedAt > MaxTime {
		return nil, ErrMalformed
	}
	for i := 0; i < n; i++ {
		d := Device{ID: r.id(), Key: r.key(), AddedIn: r.u64()}
		if r.err != nil || d.AddedIn < 1 || d.AddedIn > l.Version {
			return nil, ErrMalformed
		}
		if i > 0 && bytes.Compare(l.Devices[i-1].ID[:], d.ID[:]) >= 0 {
			return nil, ErrMalformed
		}
		l.Devices = append(l.Devices, d)
	}
	if err := r.done(); err != nil {
		return nil, err
	}
	// Version 1 has no predecessor: its prev_hash is 32 zero bytes.
	if l.Version == 1 && l.PrevHash != ([32]byte{}) {
		return nil, ErrMalformed
	}
	return l, nil
}

// Encode returns the canonical DL bytes.
func (l *DeviceList) Encode() []byte {
	w := &writer{}
	w.label(deviceListLabel)
	w.raw(l.Account[:])
	w.raw(l.AccountKey[:])
	w.u64(l.Version)
	w.raw(l.PrevHash[:])
	w.u64(l.IssuedAt)
	w.u8(uint8(len(l.Devices)))
	for _, d := range l.Devices {
		w.raw(d.ID[:])
		w.raw(d.Key[:])
		w.u64(d.AddedIn)
	}
	return w.b
}

// Device returns the entry with the given id.
func (l *DeviceList) Device(id ids.ID) (Device, bool) {
	for _, d := range l.Devices {
		if d.ID == id {
			return d, true
		}
	}
	return Device{}, false
}

// VerifyDeviceList checks sig over dl with the list's own account key.
// The caller compares that key with the registered one.
func VerifyDeviceList(l *DeviceList, dl, sig []byte) bool {
	return len(sig) == ed25519.SignatureSize && ed25519.Verify(ed25519.PublicKey(l.AccountKey[:]), dl, sig)
}

// ListHash is list_hash = SHA-256(DL || sig).
func ListHash(dl, sig []byte) [32]byte {
	h := sha256.New()
	h.Write(dl)
	h.Write(sig)
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

// DMConversationID derives a DM's id (protocol §4):
// SHA-256(label("plain.dm.v1") || min(a, b) || max(a, b))[0:16] with the
// UUID version nibble set to 8 and the variant bits to 10.
func DMConversationID(a, b ids.ID) ids.ID {
	if bytes.Compare(a[:], b[:]) > 0 {
		a, b = b, a
	}
	w := &writer{}
	w.label("plain.dm.v1")
	w.raw(a[:])
	w.raw(b[:])
	sum := sha256.Sum256(w.b)
	var id ids.ID
	copy(id[:], sum[:16])
	id[6] = id[6]&0x0f | 0x80
	id[8] = id[8]&0x3f | 0x80
	return id
}
