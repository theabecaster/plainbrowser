package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Recipient is one device a bundle seals to.
type Recipient struct {
	Account proto.ID
	Device  proto.ID
	Prekey  proto.ID
	Pub     []byte
}

// pinList brings a contact's pin up to a list the server showed
// (protocol §5): first contact pins it (TOFU); a newer list must extend
// the chain, fetching the versions in between. A test friend accepts an
// identity change or a fork by itself, as a person would tap Accept
// (protocol §6), and logs it.
func (f *Friend) pinList(ctx context.Context, account proto.ID, list proto.SignedList) (*proto.Pin, error) {
	defer f.st.touchPin(account)
	pin := f.st.Pins[account]
	if pin == nil {
		p, err := proto.NewPin(list)
		if err != nil {
			return nil, err
		}
		if p.Parsed.AccountID != account {
			return nil, errors.New("list of another account")
		}
		f.st.Pins[account] = p
		f.remember(account, p.Parsed)
		return p, nil
	}
	err := pin.Accept(list)
	if errors.Is(err, proto.ErrGap) {
		hist, herr := f.c.History(ctx, account, pin.Parsed.Version)
		if herr != nil {
			return nil, herr
		}
		for _, l := range hist {
			if err = pin.Accept(l); err != nil {
				break
			}
			f.remember(account, pin.Parsed)
		}
		if err == nil {
			err = pin.Accept(list)
		}
	}
	switch {
	case err == nil:
	case errors.Is(err, proto.ErrRollback):
		return pin, nil // the server is behind: keep the pin
	case errors.Is(err, proto.ErrKey), errors.Is(err, proto.ErrFork):
		// The plain-dev CLI takes no new key by itself (agent.go).
		if f.keyChange != nil {
			if kerr := f.keyChange(account, err); kerr != nil {
				return nil, kerr
			}
		}
		// Review mode takes a new key by itself for the review account
		// only (a reviewer started fresh on another phone); it talks to
		// no one else, and accepts no one else's.
		if f.cfg.Review != nil && !f.isReviewer(ctx, account) {
			return nil, err
		}
		f.logf("%s: %v; accepted, as a tap on Accept would", account, err)
		if err := pin.Replace(list); err != nil {
			return nil, err
		}
	default:
		return nil, err
	}
	f.remember(account, pin.Parsed)
	return pin, nil
}

// remember keeps every device key an account's accepted lists ever held,
// so envelopes a device sent before its removal still verify.
func (f *Friend) remember(account proto.ID, l *proto.DeviceList) {
	if f.st.Keys == nil {
		f.st.Keys = map[string][]byte{}
	}
	for _, d := range l.Devices {
		k := account.String() + "/" + d.ID.String()
		if old, ok := f.st.Keys[k]; !ok || !bytes.Equal(old, d.Key) {
			f.st.Keys[k] = d.Key
			f.st.touchKey(k)
		}
	}
}

// deviceKey is the key of a sender's device, fetching its list once when
// the device is unknown (protocol §8 opening step 5).
func (f *Friend) deviceKey(ctx context.Context, account, device proto.ID) ([]byte, error) {
	if k, ok := f.st.Keys[account.String()+"/"+device.String()]; ok {
		return k, nil
	}
	d, err := f.c.Devices(ctx, account)
	if err != nil {
		return nil, err
	}
	if d.List == nil {
		return nil, errors.New("unverified: no list")
	}
	if _, err := f.pinList(ctx, account, *d.List); err != nil {
		return nil, err
	}
	if k, ok := f.st.Keys[account.String()+"/"+device.String()]; ok {
		return k, nil
	}
	// A device of an earlier list (a commit's actor that has since left,
	// protocol §10 rule 1): walk the account's chain from version 1.
	if err := f.learnHistory(ctx, account); err != nil {
		return nil, err
	}
	if k, ok := f.st.Keys[account.String()+"/"+device.String()]; ok {
		return k, nil
	}
	return nil, errors.New("unverified: device not in the list")
}

// learnHistory verifies an account's list chain from version 1, link by
// link (each list under its own key; a key change is a replacement), and
// remembers every device it held. It does not move the pin.
func (f *Friend) learnHistory(ctx context.Context, account proto.ID) error {
	var lists []proto.SignedList
	for after := uint64(0); ; {
		page, err := f.c.History(ctx, account, after)
		if err != nil {
			return err
		}
		if len(page) == 0 {
			break
		}
		lists = append(lists, page...)
		l, err := page[len(page)-1].Open()
		if err != nil {
			return err
		}
		after = l.Version
		if len(page) < 100 {
			break
		}
	}
	if len(lists) == 0 {
		return errors.New("unverified: no list history")
	}
	walk, err := proto.NewPin(lists[0])
	if err != nil {
		return err
	}
	if walk.Parsed.Version != 1 || walk.Parsed.AccountID != account {
		return errors.New("unverified: history does not start at version 1")
	}
	seen := []*proto.DeviceList{walk.Parsed}
	pin := f.st.Pins[account]
	anchored := pin == nil // first contact: the history is the TOFU
	match := func() {
		if pin != nil && bytes.Equal(walk.List.DL, pin.List.DL) && bytes.Equal(walk.List.Sig, pin.List.Sig) {
			anchored = true
		}
	}
	match()
	for _, l := range lists[1:] {
		err := walk.Accept(l)
		if errors.Is(err, proto.ErrKey) {
			// A replacement links by prev_hash under the new key (§6).
			next, oerr := l.Open()
			if oerr != nil || next.Version != walk.Parsed.Version+1 || !bytes.Equal(next.PrevHash, walk.List.Hash()) {
				return errors.New("unverified: history does not link")
			}
			err = walk.Replace(l)
		}
		if err != nil {
			return err
		}
		seen = append(seen, walk.Parsed)
		match()
	}
	// Only a chain that reaches the pinned list may vouch for old devices;
	// anything else is another chain the server made up.
	if !anchored {
		return errors.New("unverified: history does not reach the pinned list")
	}
	for _, l := range seen {
		f.remember(account, l)
	}
	return nil
}

// recipients are the current, non-dormant devices of an account, each
// with the verified prekey whose window holds now (protocol §7 rule 3).
func (f *Friend) recipients(ctx context.Context, account proto.ID) ([]Recipient, error) {
	return f.recipientsWith(ctx, account, nil)
}

// recipientsWith is recipients from a devices read already made (nil:
// read it now), so team mode reads it without holding the state lock.
func (f *Friend) recipientsWith(ctx context.Context, account proto.ID, d *api.Devices) ([]Recipient, error) {
	if d == nil {
		var err error
		if d, err = f.c.Devices(ctx, account); err != nil {
			return nil, err
		}
	}
	if d.Deleted || d.List == nil {
		return nil, nil
	}
	pin, err := f.pinList(ctx, account, *d.List)
	if err != nil {
		return nil, err
	}
	now := uint64(time.Now().UnixMilli())
	var out []Recipient
	for _, dev := range d.Devices {
		if dev.Dormant {
			continue
		}
		entry, ok := pin.Parsed.Device(dev.DeviceID)
		if !ok {
			return nil, fmt.Errorf("device %s is not in the accepted list", dev.DeviceID)
		}
		var pick *proto.Prekey
		for _, sp := range dev.Prekeys {
			p, err := sp.Open(account, dev.DeviceID, entry.Key, pin.Parsed.Version)
			if err != nil {
				return nil, err
			}
			if p.NotBefore <= now && now < p.NotAfter {
				pick = p
			}
		}
		if pick == nil && len(dev.Prekeys) > 0 {
			// The server's clock and ours disagree at a window edge:
			// take the first, which the server holds active.
			pick, _ = dev.Prekeys[0].Open(account, dev.DeviceID, entry.Key, pin.Parsed.Version)
		}
		if pick == nil {
			continue
		}
		out = append(out, Recipient{Account: account, Device: dev.DeviceID, Prekey: proto.PrekeyID(pick.Pub), Pub: pick.Pub})
	}
	return out, nil
}

// lookup resolves a handle once and caches it.
func (f *Friend) lookup(ctx context.Context, handle string) (proto.ID, error) {
	if id, ok := f.handles[handle]; ok {
		return id, nil
	}
	id, err := f.c.LookupHandle(ctx, handle)
	if err != nil {
		return id, err
	}
	f.handles[handle] = id
	return id, nil
}

var _ = api.Code
