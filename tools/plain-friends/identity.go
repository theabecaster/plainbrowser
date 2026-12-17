package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Prekey constants (protocol §7, §16).
const (
	prekeyWindowsAhead = 5
	prekeyHardDelete   = 30*24*time.Hour + time.Hour
)

var errWaitHandle = errors.New("waiting for the handle: run plain-server testers on the dev server (review mode: plain-server review setup)")

// signIn gets a session from the dev sign-in when the friend has none.
func (f *Friend) signIn(ctx context.Context) error {
	if f.st.Session != "" {
		return nil
	}
	var out *api.SignedIn
	bound := false
	if f.signInFn != nil {
		var err error
		if out, bound, err = f.signInFn(ctx); err != nil {
			return fmt.Errorf("sign-in: %w", err)
		}
	} else if f.team != nil {
		var err error
		if out, err = f.c.TeamSignIn(ctx, f.team.cfg.AccountID, f.keys.deviceID, f.team.cfg.Secret); err != nil {
			return fmt.Errorf("team sign-in: %w", err)
		}
	} else if f.cfg.Review != nil {
		var err error
		if out, err = f.reviewSignIn(ctx); err != nil {
			return fmt.Errorf("review sign-in: %w", err)
		}
	} else {
		secret, err := f.cfg.Secret()
		if err != nil {
			return err
		}
		// The testers command made the account under this name
		// (server/internal/ops/testers.go DevName).
		if out, err = f.c.DevSignIn(ctx, secret, f.devName()); err != nil {
			return fmt.Errorf("dev sign-in: %w", err)
		}
	}
	f.st.Session, f.st.Bound = out.SessionToken, bound
	f.c.Token = out.SessionToken
	if !f.st.AccountID.IsZero() && f.st.AccountID != out.Account.ID {
		return errors.New("the dev sign-in reached another account than the stored one")
	}
	f.st.AccountID = out.Account.ID
	f.logf("signed in (account %s)", out.Account.ID)
	return f.st.save()
}

// devName is the dev sign-in name: the testers command's for a friend,
// the phone smoke's own for its sender (smoke.go).
func (f *Friend) devName() string {
	if f.devSignIn != "" {
		return f.devSignIn
	}
	return "friend_" + f.st.Name
}

// ready runs every step the friend needs before it reads its queue:
// a session, a handle, a published identity or enrolled device, prekeys.
func (f *Friend) ready(ctx context.Context) error {
	if err := f.signIn(ctx); err != nil {
		return err
	}
	f.c.Token = f.st.Session
	if f.st.Bound {
		return f.topUp(ctx)
	}
	me, err := f.c.Me(ctx)
	if err != nil {
		return err
	}
	if me.State != "active" || me.Handle == nil {
		return errWaitHandle
	}
	f.handle = *me.Handle
	devs, err := f.c.Devices(ctx, f.st.AccountID)
	if err != nil {
		return err
	}
	if devs.List == nil {
		return f.publishIdentity(ctx)
	}
	if f.st.AccountKeySeed == nil {
		return errors.New("the account has keys this friend does not hold (state lost): use another name, or delete the account")
	}
	if f.keys != nil {
		// Team mode: the device comes from a sealed seed, so a lost volume
		// signs in as the same device, with the same prekeys (§7.3).
		if bound, err := f.bindOwnDevice(ctx, *devs.List); err != nil || bound {
			return err
		}
	}
	return f.enroll(ctx, *devs.List)
}

// publishIdentity is the first device of a new account (protocol §5,
// messages-api §4 POST /v1/account/identity).
func (f *Friend) publishIdentity(ctx context.Context) error {
	if f.st.AccountKeySeed == nil {
		f.st.AccountKeySeed = seed()
	}
	f.newDevice()
	list := &proto.DeviceList{AccountID: f.st.AccountID, AccountKey: f.st.accountKey().Public().(ed25519.PublicKey), Version: 1,
		IssuedAt: uint64(time.Now().UnixMilli()),
		Devices:  []proto.ListDevice{{ID: f.st.DeviceID, Key: f.st.deviceKey().Public().(ed25519.PublicKey), AddedIn: 1}}}
	signed := proto.SignList(list, f.st.accountKey())
	f.st.ListVersion = 1
	pks, err := f.makePrekeys(prekeyWindowsAhead)
	if err != nil {
		return err
	}
	if err := f.st.save(); err != nil { // keys first: an answer can be lost
		return err
	}
	if err := f.c.Identity(ctx, f.st.DeviceID, list.AccountKey, signed, pks); err != nil {
		return fmt.Errorf("publish identity: %w", err)
	}
	pin, _ := proto.NewPin(signed)
	f.st.Pins[f.st.AccountID] = pin
	f.st.touchPin(f.st.AccountID)
	f.st.Bound = true
	f.markUploaded()
	f.logf("published identity, device %s", f.st.DeviceID)
	return f.st.save()
}

// enroll is a returning device (protocol §5 "Returning"): a new device id
// and key, on top of the server's current list, dropping every earlier
// device of this friend (the bot is the account's only user).
func (f *Friend) enroll(ctx context.Context, cur proto.SignedList) error {
	l, err := cur.Open()
	if err != nil {
		return err
	}
	if string(l.AccountKey) != string(f.st.accountKey().Public().(ed25519.PublicKey)) {
		return errors.New("the server's list is under another account key")
	}
	f.newDevice()
	next := &proto.DeviceList{AccountID: f.st.AccountID, AccountKey: l.AccountKey, Version: l.Version + 1, PrevHash: cur.Hash(),
		IssuedAt: uint64(time.Now().UnixMilli()),
		Devices:  []proto.ListDevice{{ID: f.st.DeviceID, Key: f.st.deviceKey().Public().(ed25519.PublicKey), AddedIn: l.Version + 1}}}
	signed := proto.SignList(next, f.st.accountKey())
	f.st.ListVersion = next.Version
	f.st.Prekeys = nil
	pks, err := f.makePrekeys(prekeyWindowsAhead)
	if err != nil {
		return err
	}
	if err := f.st.save(); err != nil {
		return err
	}
	if err := f.c.Enroll(ctx, f.st.DeviceID, signed, pks); err != nil {
		if api.Code(err) == "version_conflict" {
			f.st.DeviceID = proto.ID{} // sign afresh next time
		}
		return fmt.Errorf("enroll: %w", err)
	}
	pin, err := proto.NewPin(cur)
	if err != nil {
		return err
	}
	if err := pin.Accept(signed); err != nil {
		return err
	}
	f.st.Pins[f.st.AccountID] = pin
	f.st.touchPin(f.st.AccountID)
	f.st.Bound = true
	f.markUploaded()
	f.logf("enrolled device %s (list v%d)", f.st.DeviceID, next.Version)
	return f.st.save()
}

func (f *Friend) newDevice() {
	f.st.DeviceID = proto.NewV4()
	f.st.DeviceKeySeed = seed()
	if f.keys != nil {
		f.st.DeviceID, f.st.DeviceKeySeed = f.keys.deviceID, f.keys.deviceSeed
	}
	f.st.Prekeys = nil
	f.st.LastQ = 0 // a new device has a new queue, numbered from 1
	f.rx.acked = 0
	f.saved = nil
}

// makePrekeys signs n more consecutive 7-day windows after the last one
// held (the first starts now) and keeps their private keys.
func (f *Friend) makePrekeys(n int) ([]proto.SignedPrekey, error) {
	start := uint64(time.Now().UnixMilli())
	if f.keys != nil {
		start -= start % proto.PrekeyWindow // derived windows lie on a fixed grid
	}
	if k := len(f.st.Prekeys); k > 0 && f.st.Prekeys[k-1].NotAfter > start {
		start = f.st.Prekeys[k-1].NotAfter
	}
	var out []proto.SignedPrekey
	for i := 0; i < n; i++ {
		priv, err := newX25519()
		if f.keys != nil {
			priv, err = f.keys.prekey(start / proto.PrekeyWindow)
		}
		if err != nil {
			return nil, err
		}
		pub := priv.PublicKey().Bytes()
		p := &proto.Prekey{AccountID: f.st.AccountID, DeviceID: f.st.DeviceID, ListVersion: f.st.ListVersion, Pub: pub,
			NotBefore: start, NotAfter: start + proto.PrekeyWindow}
		pk := p.Encode()
		out = append(out, proto.SignedPrekey{PK: pk, Sig: ed25519.Sign(f.st.deviceKey(), pk)})
		f.st.Prekeys = append(f.st.Prekeys, Prekey{ID: proto.PrekeyID(pub), Priv: priv.Bytes(), NotBefore: p.NotBefore, NotAfter: p.NotAfter,
			Signed: out[len(out)-1]})
		start = p.NotAfter
	}
	return out, nil
}

// topUp keeps 5 windows ahead (protocol §7 rule 1) and deletes private
// prekeys past the hard limit (rule 6). A window whose upload had no
// answer is sent again with the same bytes (identical prekeys are a no-op
// on the server).
func (f *Friend) topUp(ctx context.Context) error {
	now := uint64(time.Now().UnixMilli())
	keep := f.st.Prekeys[:0]
	ahead := 0
	for _, p := range f.st.Prekeys {
		if now > p.NotAfter+uint64(prekeyHardDelete.Milliseconds()) {
			continue
		}
		keep = append(keep, p)
		if p.NotAfter > now {
			ahead++
		}
	}
	f.st.Prekeys = keep
	if ahead < prekeyWindowsAhead {
		if _, err := f.makePrekeys(prekeyWindowsAhead - ahead); err != nil {
			return err
		}
		if err := f.st.save(); err != nil {
			return err
		}
	}
	var pending []proto.SignedPrekey
	var idx []int
	for i, p := range f.st.Prekeys {
		if !p.Uploaded && p.Signed.PK != nil && p.NotAfter > now {
			pending = append(pending, p.Signed)
			idx = append(idx, i)
		}
	}
	if f.keys != nil {
		if err := f.uploadEach(ctx, idx); err != nil {
			return err
		}
		return f.st.save()
	}
	for len(pending) > 0 {
		n := min(len(pending), 10)
		if err := f.c.UploadPrekeys(ctx, pending[:n]); err != nil {
			return fmt.Errorf("upload prekeys: %w", err)
		}
		for _, i := range idx[:n] {
			f.st.Prekeys[i].Uploaded = true
		}
		f.logf("uploaded %d prekeys", n)
		pending, idx = pending[n:], idx[n:]
	}
	return f.st.save()
}

// uploadEach is team mode's upload: one window at a time, so one refusal
// never hides another window's result. A window is marked uploaded only
// when the server took it, or refused it as overlapping a window it holds
// (400 bad_window: after a lost volume, the same derived key signed under
// an earlier list version) and the server's own copy, which the devices
// read shows for the current and next windows, is that same key. Any
// other answer, an auth error above all, is returned.
func (f *Friend) uploadEach(ctx context.Context, idx []int) error {
	var held map[uint64][]byte // not_before -> the server's prekey key
	for _, i := range idx {
		p := &f.st.Prekeys[i]
		err := f.c.UploadPrekeys(ctx, []proto.SignedPrekey{p.Signed})
		switch {
		case err == nil:
			p.Uploaded = true
			continue
		case api.Code(err) != "bad_window":
			return fmt.Errorf("upload prekey %d: %w", p.NotBefore, err)
		}
		if held == nil {
			if held, err = f.serverPrekeys(ctx); err != nil {
				return fmt.Errorf("upload prekey %d: refused as overlapping, and the server's copy can't be read: %w", p.NotBefore, err)
			}
		}
		pub, shown := held[p.NotBefore]
		mine, kerr := f.keys.prekey(p.NotBefore / proto.PrekeyWindow)
		if kerr != nil {
			return kerr
		}
		switch {
		case !shown:
			// A later window the devices read does not show: left unconfirmed,
			// and tried again at the next upkeep, until it is current or next.
			f.logf("prekey window %d: refused as overlapping; confirmed once the server shows it", p.NotBefore)
		case !bytes.Equal(pub, mine.PublicKey().Bytes()):
			return fmt.Errorf("upload prekey %d: the server holds another key for this window; rows sealed to it can't be opened", p.NotBefore)
		default:
			p.Uploaded = true
			f.logf("prekey window %d: the server holds it already (the same derived key)", p.NotBefore)
		}
	}
	return nil
}

// serverPrekeys are the prekeys the server shows for this device (the
// current and the next window), by not_before.
func (f *Friend) serverPrekeys(ctx context.Context) (map[uint64][]byte, error) {
	d, err := f.c.Devices(ctx, f.st.AccountID)
	if err != nil {
		return nil, err
	}
	out := map[uint64][]byte{}
	for _, dev := range d.Devices {
		if dev.DeviceID != f.st.DeviceID {
			continue
		}
		for _, sp := range dev.Prekeys {
			p, err := proto.ParsePrekey(sp.PK)
			if err != nil {
				return nil, err
			}
			out[p.NotBefore] = p.Pub
		}
	}
	return out, nil
}

// markUploaded records that enrollment published every held prekey.
func (f *Friend) markUploaded() {
	for i := range f.st.Prekeys {
		f.st.Prekeys[i].Uploaded = true
	}
}

func (f *Friend) prekeyPriv(id proto.ID) []byte {
	for _, p := range f.st.Prekeys {
		if p.ID == id {
			return p.Priv
		}
	}
	if f.keys != nil {
		return f.keys.find(id, time.Now())
	}
	return nil
}
