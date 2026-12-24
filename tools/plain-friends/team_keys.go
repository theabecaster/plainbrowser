package main

// Plain Team's keys (docs/research/team-friend-design.md §7.3): the
// account key, the device key and the prekeys come from three 32-byte
// seeds in sealed host variables, so a lost volume brings the bot back as
// the same device with the same keys. The device id is derived from the
// device seed; each prekey from the prekey seed and its 7-day window on a
// fixed grid (window w covers [w·7 days, (w+1)·7 days) since the epoch).
// Rows sealed to a prekey the state no longer lists still open: the key
// is derived again, but never past protocol §7 rule 6's hard limit.

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"sync"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

type teamKeys struct {
	accountSeed, deviceSeed, prekeySeed []byte
	deviceID                            proto.ID

	mu    sync.Mutex
	cache map[uint64]*ecdh.PrivateKey
}

func newTeamKeys(account, device, prekey []byte) (*teamKeys, error) {
	for n, s := range map[string][]byte{"account": account, "device": device, "prekey": prekey} {
		if len(s) != 32 {
			return nil, fmt.Errorf("the %s key seed must be 32 bytes", n)
		}
	}
	if bytes.Equal(account, device) || bytes.Equal(account, prekey) || bytes.Equal(device, prekey) {
		return nil, errors.New("the three key seeds must differ")
	}
	idb, err := hkdf.Key(sha256.New, device, nil, "plain.team.device-id.v1", 16)
	if err != nil {
		return nil, err
	}
	var id proto.ID
	copy(id[:], idb)
	id[6] = id[6]&0x0f | 0x40 // a version 4 UUID, as any device id
	id[8] = id[8]&0x3f | 0x80
	return &teamKeys{accountSeed: account, deviceSeed: device, prekeySeed: prekey, deviceID: id, cache: map[uint64]*ecdh.PrivateKey{}}, nil
}

// parseSeed reads a seed variable: 32 bytes, base64url (padding optional)
// or standard base64.
func parseSeed(name, v string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{base64.RawURLEncoding, base64.URLEncoding, base64.RawStdEncoding, base64.StdEncoding} {
		if b, err := enc.DecodeString(v); err == nil && len(b) == 32 {
			return b, nil
		}
	}
	return nil, fmt.Errorf("%s must be 32 bytes, base64url (openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')", name)
}

// prekey is window w's key pair.
func (k *teamKeys) prekey(w uint64) (*ecdh.PrivateKey, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if p := k.cache[w]; p != nil {
		return p, nil
	}
	b, err := hkdf.Key(sha256.New, k.prekeySeed, nil, "plain.team.prekey.v1/"+strconv.FormatUint(w, 10), 32)
	if err != nil {
		return nil, err
	}
	p, err := ecdh.X25519().NewPrivateKey(b)
	if err != nil {
		return nil, err
	}
	k.cache[w] = p
	return p, nil
}

// find derives the private prekey with this id among the windows a row
// may still be sealed to now: from the oldest whose hard limit (not_after
// + 30 days 1 hour) has not passed to 6 windows ahead.
func (k *teamKeys) find(id proto.ID, now time.Time) []byte {
	ms := uint64(now.UnixMilli())
	cur := ms / proto.PrekeyWindow
	hard := uint64(prekeyHardDelete.Milliseconds())
	for w := cur + 6; ; w-- {
		if (w+1)*proto.PrekeyWindow+hard < ms {
			break
		}
		p, err := k.prekey(w)
		if err == nil && proto.PrekeyID(p.PublicKey().Bytes()) == id {
			return p.Bytes()
		}
		if w == 0 {
			break
		}
	}
	return nil
}

// bindOwnDevice binds the session to the derived device when the
// server's list already holds it under the seeds' keys (a restart after a
// lost session or a lost volume). It reports false when the list does not
// hold it, so the caller enrolls it.
func (f *Friend) bindOwnDevice(ctx context.Context, cur proto.SignedList) (bool, error) {
	l, err := cur.Open()
	if err != nil {
		return false, err
	}
	if !bytes.Equal(l.AccountKey, f.st.accountKey().Public().(ed25519.PublicKey)) {
		return false, errors.New("the server's list is under another account key than PLAIN_TEAM_ACCOUNT_KEY_SEED's")
	}
	dev, ok := l.Device(f.keys.deviceID)
	if !ok {
		return false, nil
	}
	if !bytes.Equal(dev.Key, ed25519.NewKeyFromSeed(f.keys.deviceSeed).Public().(ed25519.PublicKey)) {
		return false, errors.New("the server's list holds this device under another key: set a new PLAIN_TEAM_DEVICE_KEY_SEED")
	}
	if f.st.DeviceID != f.keys.deviceID {
		f.st.DeviceID, f.st.DeviceKeySeed = f.keys.deviceID, f.keys.deviceSeed
		f.st.LastQ, f.rx.acked, f.saved = 0, 0, nil
	}
	f.st.ListVersion = l.Version
	pin, err := proto.NewPin(cur)
	if err != nil {
		return false, err
	}
	f.st.Pins[f.st.AccountID] = pin
	f.st.touchPin(f.st.AccountID)
	f.remember(f.st.AccountID, l)
	f.st.Bound = true
	if err := f.st.save(); err != nil {
		return false, err
	}
	f.logf("bound to device %s (list v%d)", f.st.DeviceID, l.Version)
	return true, f.topUp(ctx)
}
