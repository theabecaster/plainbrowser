package proto

import (
	"bytes"
	"errors"
)

// Errors from Pin.Accept.
var (
	ErrRollback = errors.New("device list rollback: lower version")
	ErrFork     = errors.New("device list fork")
	ErrGap      = errors.New("device list gap: fetch the missing versions")
	ErrKey      = errors.New("device list signed by another account key")
)

// Pin is one contact's accepted device list chain (protocol §5
// "Pinning"): the pinned account key, the accepted list, and every device
// id ever removed.
type Pin struct {
	AccountKey []byte
	List       SignedList
	Parsed     *DeviceList `json:"-"`
	Removed    []ID
}

// NewPin pins a first list (TOFU, protocol §5 "First contact").
func NewPin(s SignedList) (*Pin, error) {
	l, err := s.Open()
	if err != nil {
		return nil, err
	}
	return &Pin{AccountKey: l.AccountKey, List: s, Parsed: l}, nil
}

// Load re-parses a pin read from storage.
func (p *Pin) Load() error {
	l, err := p.List.Open()
	if err != nil {
		return err
	}
	p.Parsed = l
	return nil
}

func (p *Pin) removed(id ID) bool {
	for _, r := range p.Removed {
		if r == id {
			return true
		}
	}
	return false
}

// Accept takes a list that extends the accepted chain by exactly one
// version (protocol §5 "A newer list"). The same list again is a no-op;
// a lower version is a rollback; another list at the same version or one
// that does not link is a fork; a list further ahead needs the versions
// in between (ErrGap). A list under another account key is ErrKey
// (protocol §6): the caller decides.
func (p *Pin) Accept(s SignedList) error {
	l, err := s.Open()
	if err != nil {
		return err
	}
	cur := p.Parsed
	switch {
	case l.Version < cur.Version:
		return ErrRollback
	case l.Version == cur.Version:
		if bytes.Equal(s.DL, p.List.DL) && bytes.Equal(s.Sig, p.List.Sig) {
			return nil
		}
		return ErrFork
	case l.Version > cur.Version+1:
		return ErrGap
	}
	if !bytes.Equal(l.AccountKey, p.AccountKey) {
		return ErrKey
	}
	if err := cur.Extends(p.List.Hash(), l); err != nil {
		return ErrFork
	}
	if len(l.Devices) > MaxDevices {
		return ErrMalformed
	}
	for _, d := range l.Devices {
		if p.removed(d.ID) {
			return errors.New("device list brings back a removed device")
		}
	}
	for _, d := range cur.Devices {
		if _, ok := l.Device(d.ID); !ok {
			p.Removed = append(p.Removed, d.ID)
		}
	}
	p.List, p.Parsed = s, l
	return nil
}

// Replace accepts a list under a new account key (protocol §6 Accept):
// every device of the old list counts as removed.
func (p *Pin) Replace(s SignedList) error {
	l, err := s.Open()
	if err != nil {
		return err
	}
	for _, d := range p.Parsed.Devices {
		if _, ok := l.Device(d.ID); !ok {
			p.Removed = append(p.Removed, d.ID)
		}
	}
	p.AccountKey, p.List, p.Parsed = l.AccountKey, s, l
	return nil
}
