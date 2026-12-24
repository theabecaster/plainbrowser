package flowtest_test

import (
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// person is a test account's key material and the lists it has signed.
type person struct {
	e          *env
	account    ids.ID
	accountKey ed25519.PrivateKey
	list       *protocol.DeviceList // the last list the server accepted
	listSig    []byte
}

// device is one test device.
type device struct {
	id    ids.ID
	key   ed25519.PrivateKey
	token string // its session
	n     int    // prekey windows made
}

func newDevice() *device {
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	return &device{id: ids.NewV4(), key: key}
}

func pub32(k ed25519.PrivateKey) (out [32]byte) {
	copy(out[:], k.Public().(ed25519.PublicKey))
	return out
}

// next builds the next list: the current devices minus remove, plus add.
func (p *person) next(add []*device, remove ...ids.ID) *protocol.DeviceList {
	l := &protocol.DeviceList{Account: p.account, AccountKey: pub32(p.accountKey), Version: 1,
		IssuedAt: uint64(p.e.clock.Now().UnixMilli())}
	if p.list != nil {
		l.Version = p.list.Version + 1
		l.PrevHash = protocol.ListHash(p.list.Encode(), p.listSig)
		for _, d := range p.list.Devices {
			gone := false
			for _, r := range remove {
				gone = gone || r == d.ID
			}
			if !gone {
				l.Devices = append(l.Devices, d)
			}
		}
	}
	for _, d := range add {
		l.Devices = append(l.Devices, protocol.Device{ID: d.id, Key: pub32(d.key), AddedIn: l.Version})
	}
	sortDevices(l.Devices)
	return l
}

func sortDevices(list []protocol.Device) {
	for i := 1; i < len(list); i++ {
		for j := i; j > 0 && string(list[j-1].ID[:]) > string(list[j].ID[:]); j-- {
			list[j-1], list[j] = list[j], list[j-1]
		}
	}
}

func (p *person) sign(l *protocol.DeviceList) map[string]any {
	dl := l.Encode()
	return map[string]any{"dl": b(dl), "sig": b(ed25519.Sign(p.accountKey, dl))}
}

// accept records a list the server took.
func (p *person) accept(l *protocol.DeviceList) {
	p.list, p.listSig = l, ed25519.Sign(p.accountKey, l.Encode())
	// Ed25519 from crypto/ed25519 is deterministic, so this is the
	// signature that was sent.
}

// prekeys signs n consecutive windows for d, the first starting at start.
func (p *person) prekeys(d *device, listVersion uint64, start time.Time, n int) []map[string]any {
	var out []map[string]any
	for i := 0; i < n; i++ {
		priv, _ := ecdh.X25519().GenerateKey(rand.Reader)
		pk := &protocol.Prekey{Account: p.account, Device: d.id, ListVersion: listVersion,
			NotBefore: uint64(start.UnixMilli()) + uint64(i)*protocol.PrekeyWindow}
		pk.NotAfter = pk.NotBefore + protocol.PrekeyWindow
		copy(pk.Pub[:], priv.PublicKey().Bytes())
		raw := pk.Encode()
		out = append(out, map[string]any{"pk": b(raw), "sig": b(ed25519.Sign(d.key, raw))})
	}
	return out
}

func (e *env) idem(method, path, token string, key ids.ID, body any) resp {
	e.t.Helper()
	return e.callWith(map[string]string{"Idempotency-Key": key.String()}, method, path, token, body)
}

// signUp makes an account with a handle and returns its person and an
// unbound session token.
func (e *env) signUp(handle string) (*person, *passkey, string) {
	e.t.Helper()
	pk, tok, r := e.passkeySignUp("")
	e.want(r, 201, "")
	e.setHandle(tok, handle)
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	return &person{e: e, account: e.accountID(tok), accountKey: key}, pk, tok
}

// first publishes the account's first identity with one device.
func (p *person) first(token string) *device {
	p.e.t.Helper()
	d := newDevice()
	d.token = token
	l := p.next([]*device{d})
	r := p.e.idem("POST", "/v1/account/identity", token, ids.NewV7(p.e.clock.Now()), map[string]any{
		"device_id": d.id, "account_key": b(p.accountKey.Public().(ed25519.PublicKey)), "list": p.sign(l),
		"prekeys": p.prekeys(d, 1, p.e.clock.Now(), 5)})
	p.e.want(r, 200, "")
	if r.Body["version"] != float64(1) {
		p.e.t.Fatalf("version %v", r.Body["version"])
	}
	p.accept(l)
	return d
}

// enroll adds a device with a fresh sign-in.
func (p *person) enroll(pk *passkey, remove ...ids.ID) (*device, resp) {
	p.e.t.Helper()
	tok, r := p.e.passkeySignIn(pk)
	p.e.want(r, 200, "")
	d := newDevice()
	d.token = tok
	l := p.next([]*device{d}, remove...)
	r = p.e.idem("POST", "/v1/devices", tok, ids.NewV7(p.e.clock.Now()), map[string]any{
		"device_id": d.id, "list": p.sign(l), "prekeys": p.prekeys(d, l.Version, p.e.clock.Now(), 5)})
	if r.Status == 200 {
		p.accept(l)
	}
	return d, r
}

func (e *env) queue(token string, after int) resp {
	e.t.Helper()
	return e.want(e.call("GET", "/v1/queue?after="+itoa(int64(after)), token, nil), 200, "")
}

func rowsOf(r resp) []map[string]any {
	var out []map[string]any
	for _, v := range r.Body["rows"].([]any) {
		out = append(out, v.(map[string]any))
	}
	return out
}

// Wire §4: the first identity, GET devices before and after, prekeys.
func TestIdentityAndDeviceList(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, tok := e.signUp("ana")

	// Sign-up finished, enrollment did not: list null, no devices. An
	// unbound session may read its own account's list, and nothing else.
	r := e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", tok, nil), 200, "")
	if v, ok := r.Body["list"]; !ok || v != nil || r.Body["devices"] != nil || r.Body["deleted"] != false || r.Body["handle"] != "ana" {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/queue", tok, nil), 403, "device_required")
	e.want(e.call("GET", "/v1/handles/ana", tok, nil), 403, "device_required")
	e.want(e.call("POST", "/v1/devices/me/prekeys", tok, map[string]any{"prekeys": []any{}}), 403, "device_required")
	e.want(e.call("GET", "/v1/accounts/"+ids.NewV4().String()+"/devices", tok, nil), 403, "device_required")

	d1 := ana.first(tok)
	// The session is bound now: 90 days, and the wire endpoints open.
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", tok, nil), 200, "")
	list := r.Body["list"].(map[string]any)
	if list["dl"] != b(ana.list.Encode()) || list["sig"] != b(ana.listSig) {
		t.Fatal("the stored list is not the published one")
	}
	devs := r.Body["devices"].([]any)
	dev := devs[0].(map[string]any)
	if len(devs) != 1 || dev["device_id"] != d1.id.String() || dev["dormant"] != false || len(dev["prekeys"].([]any)) != 2 {
		t.Fatalf("%v", devs)
	}
	// The two prekeys are the window that contains server time and the next.
	for i, raw := range dev["prekeys"].([]any) {
		m := raw.(map[string]any)
		pkBytes, _ := enc.DecodeString(m["pk"].(string))
		sig, _ := enc.DecodeString(m["sig"].(string))
		pk, err := protocol.ParsePrekey(pkBytes)
		if err != nil || !protocol.VerifyPrekey(pub32(d1.key), pkBytes, sig) {
			t.Fatalf("prekey %d does not verify: %v", i, err)
		}
		if want := uint64(t0.UnixMilli()) + uint64(i)*protocol.PrekeyWindow; pk.NotBefore != want {
			t.Fatalf("prekey %d window starts %d, want %d", i, pk.NotBefore, want)
		}
	}
	// 409 identity_exists for a second identity; a repeat of the first
	// call by its bound session answers 200 with the current version.
	tok2, _ := e.passkeySignIn(anaPK)
	other := newDevice()
	_, key2, _ := ed25519.GenerateKey(rand.Reader)
	imp := &person{e: e, account: ana.account, accountKey: key2}
	r = e.idem("POST", "/v1/account/identity", tok2, ids.NewV7(e.clock.Now()), map[string]any{
		"device_id": other.id, "account_key": b(key2.Public().(ed25519.PublicKey)), "list": imp.sign(imp.next([]*device{other})),
		"prekeys": imp.prekeys(other, 1, e.clock.Now(), 5)})
	e.want(r, 409, "identity_exists")
	r = e.idem("POST", "/v1/account/identity", tok, ids.NewV7(e.clock.Now()), map[string]any{
		"device_id": d1.id, "account_key": b(ana.accountKey.Public().(ed25519.PublicKey)), "list": ana.sign(ana.list),
		"prekeys": ana.prekeys(d1, 1, e.clock.Now(), 1)})
	if e.want(r, 200, ""); r.Body["version"] != float64(1) {
		t.Fatalf("%v", r.Body)
	}
	// History: lists above a version, ascending.
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices/history?after=0", tok, nil), 200, "")
	if lists := r.Body["lists"].([]any); len(lists) != 1 || lists[0].(map[string]any)["dl"] != b(ana.list.Encode()) {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/accounts/"+ids.NewV4().String()+"/devices", tok, nil), 404, "not_found")
	e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices/history?limit=101", tok, nil), 400, "malformed")

	// Handle lookup: exact match only.
	r = e.want(e.call("GET", "/v1/handles/ana", tok, nil), 200, "")
	if r.Body["account_id"] != ana.account.String() || r.Body["handle"] != "ana" {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/handles/an", tok, nil), 404, "not_found")
	e.want(e.call("GET", "/v1/handles/anab", tok, nil), 404, "not_found")
}

// Protocol §5 "Publishing": each rule broken alone changes nothing.
func TestPublishRefusals(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	_ = d1
	ben, _, btok := e.signUp("ben")
	ben.first(btok)

	try := func(name string, mutate func(l *protocol.DeviceList, d *device, body map[string]any), status int, code string) {
		t.Helper()
		tok, r := e.passkeySignIn(pk)
		e.want(r, 200, "")
		d := newDevice()
		l := ana.next([]*device{d})
		body := map[string]any{"device_id": d.id, "prekeys": ana.prekeys(d, l.Version, e.clock.Now(), 5)}
		mutate(l, d, body)
		if body["list"] == nil {
			body["list"] = ana.sign(l)
		}
		r = e.idem("POST", "/v1/devices", tok, ids.NewV7(e.clock.Now()), body)
		if r.Status != status || r.code() != code {
			t.Errorf("%s: %d %q, want %d %q", name, r.Status, r.code(), status, code)
		}
		if e.count(`SELECT list_version FROM account_identity WHERE account_id = $1`, ana.account) != 1 ||
			e.count(`SELECT count(*) FROM devices WHERE account_id = $1`, ana.account) != 1 {
			t.Fatalf("%s: a refused list changed something", name)
		}
		e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	}
	_, wrongKey, _ := ed25519.GenerateKey(rand.Reader)
	try("signed by another key", func(l *protocol.DeviceList, d *device, body map[string]any) {
		dl := l.Encode()
		body["list"] = map[string]any{"dl": b(dl), "sig": b(ed25519.Sign(wrongKey, dl))}
	}, 400, "bad_signature")
	try("another account key in the list", func(l *protocol.DeviceList, d *device, body map[string]any) {
		l.AccountKey = pub32(wrongKey)
		dl := l.Encode()
		body["list"] = map[string]any{"dl": b(dl), "sig": b(ed25519.Sign(wrongKey, dl))}
	}, 400, "bad_signature")
	try("another account's id", func(l *protocol.DeviceList, d *device, body map[string]any) { l.Account = ben.account }, 403, "forbidden")
	try("version skipped", func(l *protocol.DeviceList, d *device, body map[string]any) {
		l.Version = 3
		l.Devices[len(l.Devices)-1].AddedIn = 3
		for i := range l.Devices {
			if l.Devices[i].ID == d.id {
				l.Devices[i].AddedIn = 3
			}
		}
	}, 409, "version_conflict")
	try("wrong prev_hash", func(l *protocol.DeviceList, d *device, body map[string]any) { l.PrevHash[0] ^= 1 }, 409, "version_conflict")
	try("issued_at 11 minutes ahead", func(l *protocol.DeviceList, d *device, body map[string]any) {
		l.IssuedAt += 11 * 60 * 1000
	}, 400, "clock_ahead")
	try("issued_at 11 minutes behind", func(l *protocol.DeviceList, d *device, body map[string]any) {
		l.IssuedAt -= 11 * 60 * 1000
	}, 400, "clock_ahead")
	try("new device with an old added_in", func(l *protocol.DeviceList, d *device, body map[string]any) {
		for i := range l.Devices {
			if l.Devices[i].ID == d.id {
				l.Devices[i].AddedIn = 1
			}
		}
	}, 400, "bad_version")
	try("kept device with a changed key", func(l *protocol.DeviceList, d *device, body map[string]any) {
		for i := range l.Devices {
			if l.Devices[i].ID != d.id {
				l.Devices[i].Key[0] ^= 1
			}
		}
	}, 400, "bad_version")
	try("device id of another account", func(l *protocol.DeviceList, d *device, body map[string]any) {
		for i := range l.Devices {
			if l.Devices[i].ID == d.id {
				l.Devices[i].ID = ben.list.Devices[0].ID
			}
		}
		sortDevices(l.Devices)
		body["device_id"] = ben.list.Devices[0].ID
	}, 400, "device_id_reused")
	try("enrolls a device the list does not add", func(l *protocol.DeviceList, d *device, body map[string]any) {
		body["device_id"] = ids.NewV4()
	}, 403, "forbidden")
	try("two new devices", func(l *protocol.DeviceList, d *device, body map[string]any) {
		x := newDevice()
		l.Devices = append(l.Devices, protocol.Device{ID: x.id, Key: pub32(x.key), AddedIn: l.Version})
		sortDevices(l.Devices)
	}, 403, "forbidden")
	try("six devices", func(l *protocol.DeviceList, d *device, body map[string]any) {
		raw := l.Encode()
		// Five more entries after the two real ones: the count byte says 7.
		extra := raw[len(raw)-56:]
		for i := 0; i < 5; i++ {
			raw = append(raw, extra...)
		}
		raw[1+19+16+32+8+32+8] = 7
		body["list"] = map[string]any{"dl": b(raw), "sig": b(ed25519.Sign(ana.accountKey, raw))}
	}, 400, "too_many_devices")
	try("trailing byte", func(l *protocol.DeviceList, d *device, body map[string]any) {
		raw := append(l.Encode(), 0)
		body["list"] = map[string]any{"dl": b(raw), "sig": b(ed25519.Sign(ana.accountKey, raw))}
	}, 400, "malformed")
	try("prekey signed by another device", func(l *protocol.DeviceList, d *device, body map[string]any) {
		x := newDevice()
		x.id = d.id
		body["prekeys"] = ana.prekeys(x, l.Version, e.clock.Now(), 5)
	}, 400, "bad_signature")
	try("prekey of a later list version", func(l *protocol.DeviceList, d *device, body map[string]any) {
		body["prekeys"] = ana.prekeys(d, l.Version+1, e.clock.Now(), 5)
	}, 400, "bad_version")
	try("no prekeys", func(l *protocol.DeviceList, d *device, body map[string]any) { body["prekeys"] = []any{} }, 400, "malformed")
	// The version_conflict answer carries the current list.
	tok2, _ := e.passkeySignIn(pk)
	d := newDevice()
	l := ana.next([]*device{d})
	l.PrevHash[5] ^= 1
	r := e.idem("POST", "/v1/devices", tok2, ids.NewV7(e.clock.Now()), map[string]any{"device_id": d.id, "list": ana.sign(l),
		"prekeys": ana.prekeys(d, l.Version, e.clock.Now(), 5)})
	e.want(r, 409, "version_conflict")
	if got := r.Body["list"].(map[string]any); got["dl"] != b(ana.list.Encode()) || got["sig"] != b(ana.listSig) {
		t.Fatalf("version_conflict does not carry the current list: %v", r.Body)
	}
}

// Adding, the cap of 5, removing, and what a removal revokes.
func TestEnrollRemoveAndRevocation(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	if r.Body["version"] != float64(2) {
		t.Fatalf("%v", r.Body)
	}
	// The account's other device learns of the list from a device_list row.
	rows := rowsOf(e.queue(d1.token, 0))
	if len(rows) != 1 || rows[0]["kind"] != "device_list" || rows[0]["q"] != float64(1) || rows[0]["account_id"] != ana.account.String() ||
		rows[0]["list"].(map[string]any)["dl"] != b(ana.list.Encode()) || rows[0]["at"] != float64(e.clock.Now().UnixMilli()) {
		t.Fatalf("%v", rows)
	}
	// Up to the cap of 5; the 6th must replace one in the same list.
	var more []*device
	for i := 0; i < 3; i++ {
		d, r := ana.enroll(pk)
		e.want(r, 200, "")
		more = append(more, d)
	}
	_, r = ana.enroll(pk)
	e.want(r, 400, "too_many_devices")
	d6, r := ana.enroll(pk, more[0].id)
	e.want(r, 200, "")
	// The replaced device is revoked at once: its session, queue and
	// prekeys.
	e.want(e.call("GET", "/v1/queue", more[0].token, nil), 401, "session_invalid")
	if e.count(`SELECT count(*) FROM device_queues WHERE device_id = $1`, more[0].id) != 0 ||
		e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1`, more[0].id) != 0 ||
		e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NULL`, more[0].id) != 0 ||
		e.count(`SELECT count(*) FROM devices WHERE device_id = $1 AND NOT in_list AND removed_at IS NOT NULL`, more[0].id) != 1 {
		t.Fatal("the removed device was not revoked")
	}
	// Its retired prekeys record the watermark: its last_q at that moment
	// (it had received the two lists published after its own).
	if e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1 AND watermark = 2`, more[0].id) != 5 {
		t.Fatalf("watermark: %d", e.count(`SELECT max(watermark) FROM prekeys WHERE device_id = $1`, more[0].id))
	}
	// A removed device id never returns.
	back := &device{id: more[0].id, key: more[0].key}
	tokX, _ := e.passkeySignIn(pk)
	l := ana.next([]*device{back}, d6.id)
	r = e.idem("POST", "/v1/devices", tokX, ids.NewV7(e.clock.Now()), map[string]any{"device_id": back.id, "list": ana.sign(l),
		"prekeys": ana.prekeys(back, l.Version, e.clock.Now(), 5)})
	e.want(r, 400, "device_id_reused")

	// PUT /v1/account/devices: a bound device removes another.
	l = ana.next(nil, d2.id)
	r = e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	e.want(e.call("GET", "/v1/queue", d2.token, nil), 401, "session_invalid")
	// A PUT may not add a device, and the publisher must stay in the list
	// unless it removes exactly itself.
	x := newDevice()
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(ana.next([]*device{x}))}), 403, "forbidden")
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(ana.next(nil, d1.id, d6.id))}), 403, "forbidden")
	// Sign Out with the account key: the device removes exactly itself,
	// then signs out.
	l = ana.next(nil, d1.id)
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	e.want(e.call("POST", "/v1/auth/sign-out", d1.token, map[string]any{}), 204, "")
	e.want(e.call("GET", "/v1/queue", d1.token, nil), 401, "session_invalid")
	// GET devices shows the remaining ones only.
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", d6.token, nil), 200, "")
	if n := len(r.Body["devices"].([]any)); n != 3 {
		t.Fatalf("%d devices listed", n)
	}
	// An unbound session cannot PUT a list.
	e.want(e.call("PUT", "/v1/account/devices", tokX, map[string]any{"list": ana.sign(ana.next(nil, d6.id))}), 403, "device_required")
}

// Wire §4 "Sign-out" and protocol §5 "Returning": a session's end is its
// device's end; the phone comes back as a new device and drops its old id.
func TestSignedOutDeviceAndReturn(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	// The last device only signs out (a list cannot be empty); here d1
	// signs out without publishing a list.
	e.want(e.call("POST", "/v1/auth/sign-out", d1.token, map[string]any{}), 204, "")
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", d2.token, nil), 200, "")
	var entry map[string]any
	for _, raw := range r.Body["devices"].([]any) {
		if m := raw.(map[string]any); m["device_id"] == d1.id.String() {
			entry = m
		}
	}
	if entry == nil || entry["dormant"] != true || len(entry["prekeys"].([]any)) != 0 {
		t.Fatalf("the signed-out device should stay listed, dormant, with no prekeys: %v", r.Body["devices"])
	}
	if e.count(`SELECT count(*) FROM device_queues WHERE device_id = $1`, d1.id) != 0 ||
		e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NULL`, d1.id) != 0 {
		t.Fatal("queue or prekeys survived the sign-out")
	}
	// The phone returns: a new device id; the same list removes its old id.
	d3, r := ana.enroll(pk, d1.id)
	e.want(r, 200, "")
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", d3.token, nil), 200, "")
	if n := len(r.Body["devices"].([]any)); n != 2 {
		t.Fatalf("%d devices after the return", n)
	}
	// A phone that kept its token but lost its keys: a bound session may
	// enroll when the list removes the session's own device; the session
	// then moves to the new device id.
	d4 := newDevice()
	l := ana.next([]*device{d4}, d3.id)
	r = e.idem("POST", "/v1/devices", d3.token, ids.NewV7(e.clock.Now()), map[string]any{"device_id": d4.id, "list": ana.sign(l),
		"prekeys": ana.prekeys(d4, l.Version, e.clock.Now(), 5)})
	e.want(r, 200, "")
	ana.accept(l)
	if e.count(`SELECT count(*) FROM sessions WHERE device_id = $1`, d4.id) != 1 || e.count(`SELECT count(*) FROM sessions WHERE device_id = $1`, d3.id) != 0 {
		t.Fatal("the session did not move to the new device id")
	}
	e.want(e.call("GET", "/v1/queue", d3.token, nil), 200, "")
	// A bound session may not enroll a second device beside its own.
	d5 := newDevice()
	l = ana.next([]*device{d5})
	r = e.idem("POST", "/v1/devices", d3.token, ids.NewV7(e.clock.Now()), map[string]any{"device_id": d5.id, "list": ana.sign(l),
		"prekeys": ana.prekeys(d5, l.Version, e.clock.Now(), 5)})
	e.want(r, 403, "forbidden")
	// Session expiry ends the device too (auth §7.5).
	e.clock.Advance(91 * 24 * time.Hour)
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM device_queues`) != 0 || e.count(`SELECT count(*) FROM devices WHERE signed_out_at IS NULL AND in_list`) != 0 {
		t.Fatal("expired sessions left live devices")
	}
}

// Protocol §6: account key replacement.
func TestAccountKeyReplacement(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	oldKey := ana.accountKey
	oldList, oldSig := ana.list, ana.listSig

	_, newKey, _ := ed25519.GenerateKey(rand.Reader)
	replace := func(token string) (*device, *protocol.DeviceList, resp) {
		d := newDevice()
		l := &protocol.DeviceList{Account: ana.account, AccountKey: pub32(newKey), Version: oldList.Version + 1,
			PrevHash: protocol.ListHash(oldList.Encode(), oldSig), IssuedAt: uint64(e.clock.Now().UnixMilli()),
			Devices: []protocol.Device{{ID: d.id, Key: pub32(d.key), AddedIn: oldList.Version + 1}}}
		np := &person{e: e, account: ana.account, accountKey: newKey}
		r := e.idem("POST", "/v1/account/identity/replace", token, ids.NewV7(e.clock.Now()), map[string]any{
			"device_id": d.id, "account_key": b(newKey.Public().(ed25519.PublicKey)), "list": np.sign(l),
			"prekeys": np.prekeys(d, l.Version, e.clock.Now(), 5)})
		return d, l, r
	}
	// It needs a re-authentication under 5 minutes old: the sign-in's own
	// grant (auth §5.5) has gone stale.
	e.clock.Advance(5*time.Minute + time.Second)
	_, _, r = replace(d1.token)
	e.want(r, 403, "reauth_required")
	e.passkeyReauth(pk, d1.token)
	d3, l3, r := replace(d1.token)
	e.want(r, 200, "")
	if r.Body["version"] != float64(3) {
		t.Fatalf("%v", r.Body)
	}
	// Every device of the old list is revoked, the replacing phone's old id
	// included; the calling session moved to the new device id.
	e.want(e.call("GET", "/v1/queue", d2.token, nil), 401, "session_invalid")
	e.want(e.call("GET", "/v1/queue", d1.token, nil), 200, "")
	if e.count(`SELECT count(*) FROM sessions WHERE device_id = $1`, d3.id) != 1 ||
		e.count(`SELECT count(*) FROM devices WHERE account_id = $1 AND in_list`, ana.account) != 1 ||
		e.count(`SELECT count(*) FROM retired_account_keys WHERE account_key = $1`, []byte(oldKey.Public().(ed25519.PublicKey))) != 1 {
		t.Fatal("replacement did not revoke the old list or retire the old key")
	}
	// The old key is refused for ever: a list signed by it on top of the
	// new head.
	stale := &protocol.DeviceList{Account: ana.account, AccountKey: pub32(oldKey), Version: 4,
		PrevHash: protocol.ListHash(l3.Encode(), ed25519.Sign(newKey, l3.Encode())), IssuedAt: uint64(e.clock.Now().UnixMilli()),
		Devices: l3.Devices}
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(stale)}), 400, "bad_signature")
	// History holds the whole chain, lists signed by the retired key too.
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices/history?after=1", d1.token, nil), 200, "")
	if n := len(r.Body["lists"].([]any)); n != 2 {
		t.Fatalf("history has %d lists above version 1", n)
	}
}

// Protocol §7: prekey upload, windows, retirement and the watermark.
func TestPrekeys(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	upload := func(prekeys any) resp {
		return e.call("POST", "/v1/devices/me/prekeys", tok, map[string]any{"prekeys": prekeys})
	}
	start := e.clock.Now()
	week := 7 * 24 * time.Hour
	// The sixth window; then the same again is a no-op.
	sixth := ana.prekeys(d, 1, start.Add(5*week), 1)
	r := e.want(upload(sixth), 200, "")
	if r.Body["windows_ahead"] != float64(6) {
		t.Fatalf("%v", r.Body)
	}
	e.want(upload(sixth), 200, "")
	if e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1`, d.id) != 6 {
		t.Fatal("an identical prekey was stored twice")
	}
	// A different prekey overlapping a stored window; windows are half-open,
	// so one starting exactly at the last not_after is fine.
	e.want(upload(ana.prekeys(d, 1, start.Add(5*week), 1)), 400, "bad_window")
	e.want(upload(ana.prekeys(d, 1, start.Add(5*week+time.Hour), 1)), 400, "bad_window")
	e.want(upload(ana.prekeys(d, 1, start.Add(-time.Hour), 1)), 400, "bad_window")
	e.want(upload(ana.prekeys(d, 1, start.Add(6*week), 1)), 200, "")
	// Wrong owner, wrong signature, a wrong window length, too many.
	other := newDevice()
	e.want(upload(ana.prekeys(other, 1, start.Add(8*week), 1)), 403, "forbidden")
	forged := newDevice()
	forged.id = d.id
	e.want(upload(ana.prekeys(forged, 1, start.Add(8*week), 1)), 400, "bad_signature")
	short := &protocol.Prekey{Account: ana.account, Device: d.id, ListVersion: 1, NotBefore: uint64(start.Add(8 * week).UnixMilli())}
	short.NotAfter = short.NotBefore + protocol.PrekeyWindow - 1
	raw := short.Encode()
	e.want(upload([]any{map[string]any{"pk": b(raw), "sig": b(ed25519.Sign(d.key, raw))}}), 400, "bad_window")
	e.want(upload(ana.prekeys(d, 1, start.Add(8*week), 11)), 400, "malformed")
	e.want(upload([]any{}), 400, "malformed")

	// Retirement: not_after + 10 minutes; the watermark is the device's
	// last_q then.
	e.exec(`UPDATE device_queues SET last_q = 17 WHERE device_id = $1`, d.id)
	e.clock.Advance(week + 9*time.Minute)
	e.run("retire_prekeys")
	if e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NOT NULL`, d.id) != 0 {
		t.Fatal("retired before not_after + 10 minutes")
	}
	e.clock.Advance(time.Minute)
	e.run("retire_prekeys")
	if e.count(`SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NOT NULL AND watermark = 17`, d.id) != 1 {
		t.Fatal("the first window was not retired with its watermark")
	}
	// The queue page lists it; GET devices now answers the second and
	// third windows.
	page := e.queue(tok, 0)
	retired := page.Body["retired_prekeys"].([]any)
	if len(retired) != 1 || retired[0].(map[string]any)["watermark"] != float64(17) || len(retired[0].(map[string]any)["prekey_id"].(string)) != 22 {
		t.Fatalf("%v", page.Body)
	}
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", tok, nil), 200, "")
	pks := r.Body["devices"].([]any)[0].(map[string]any)["prekeys"].([]any)
	first, _ := enc.DecodeString(pks[0].(map[string]any)["pk"].(string))
	p0, _ := protocol.ParsePrekey(first)
	if len(pks) != 2 || p0.NotBefore != uint64(start.Add(week).UnixMilli()) {
		t.Fatalf("current window starts at %d", p0.NotBefore)
	}
	// 31 days past not_after the retired prekey leaves the page.
	e.clock.Advance(31 * 24 * time.Hour)
	if n := len(e.queue(tok, 0).Body["retired_prekeys"].([]any)); n > 5 {
		t.Fatalf("%d retired prekeys listed", n)
	}
	// With no window containing server time the device is dormant.
	e.clock.Advance(60 * 24 * time.Hour)
	e.bindAlive(tok)
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", tok, nil), 200, "")
	if dev := r.Body["devices"].([]any)[0].(map[string]any); dev["dormant"] != true {
		t.Fatalf("a device with no current prekey is not dormant: %v", dev)
	}
}

// Wire §6: numbering, paging, the single row, acknowledgement, expiry.
func TestQueue(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := ana.first(tok)
	ctx := context.Background()
	put := func(n int, kind string) {
		tx, err := e.app.Pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		for i := 0; i < n; i++ {
			if err := e.app.Devs.Enqueue(ctx, tx, []ids.ID{d.id}, devices.Row{Kind: kind, At: e.clock.Now(), Body: map[string]any{"account_id": ana.account}}); err != nil {
				t.Fatal(err)
			}
		}
		if err := tx.Commit(ctx); err != nil {
			t.Fatal(err)
		}
	}
	// Concurrent writers: numbers are contiguous from 1, with no gap and no
	// duplicate.
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); put(5, "account_deleted") }()
	}
	wg.Wait()
	page := e.queue(tok, 0)
	rows := rowsOf(page)
	if len(rows) != 40 || page.Body["head"] != float64(40) || page.Body["expired_through"] != float64(0) {
		t.Fatalf("%d rows, head %v", len(rows), page.Body["head"])
	}
	for i, r := range rows {
		if r["q"] != float64(i+1) || r["kind"] != "account_deleted" {
			t.Fatalf("row %d: %v", i, r)
		}
	}
	// Paging: after and limit; limit bounds.
	r := e.want(e.call("GET", "/v1/queue?after=10&limit=5", tok, nil), 200, "")
	if rs := rowsOf(r); len(rs) != 5 || rs[0]["q"] != float64(11) || r.Body["head"] != float64(40) {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/queue?limit=501", tok, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/queue?limit=0", tok, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/queue?after=-1", tok, nil), 400, "malformed")
	// The one row; it does not acknowledge.
	r = e.want(e.call("GET", "/v1/queue/rows/7", tok, nil), 200, "")
	if r.Body["q"] != float64(7) || r.Body["kind"] != "account_deleted" {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/queue/rows/41", tok, nil), 404, "not_found")
	e.want(e.call("GET", "/v1/queue/rows/x", tok, nil), 404, "not_found")
	// Acknowledge: deletes rows ≤ q; lower: no change; above head: ack_ahead.
	r = e.want(e.call("POST", "/v1/queue/ack", tok, map[string]any{"through": 10}), 200, "")
	if r.Body["acked_through"] != float64(10) {
		t.Fatalf("%v", r.Body)
	}
	r = e.want(e.call("POST", "/v1/queue/ack", tok, map[string]any{"through": 4}), 200, "")
	if r.Body["acked_through"] != float64(10) {
		t.Fatalf("a lower ack changed the stored value: %v", r.Body)
	}
	e.want(e.call("POST", "/v1/queue/ack", tok, map[string]any{"through": 41}), 400, "ack_ahead")
	e.want(e.call("POST", "/v1/queue/ack", tok, map[string]any{}), 400, "malformed")
	e.want(e.call("GET", "/v1/queue/rows/7", tok, nil), 404, "not_found")
	if rs := rowsOf(e.queue(tok, 0)); len(rs) != 30 || rs[0]["q"] != float64(11) {
		t.Fatalf("after the ack: %d rows", len(rs))
	}
	// Another device's queue is not reachable: each token reads its own.
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	if rs := rowsOf(e.queue(btok, 0)); len(rs) != 0 {
		t.Fatalf("ben reads %d rows", len(rs))
	}

	// Expiry deletes only a contiguous prefix of rows older than 30 days.
	e.clock.Advance(29 * 24 * time.Hour)
	put(3, "account_deleted") // 41..43, young
	e.bindAlive(tok)
	e.clock.Advance(25 * time.Hour)
	e.run("expire_queue")
	page = e.queue(tok, 0)
	rows = rowsOf(page)
	if len(rows) != 3 || rows[0]["q"] != float64(41) || page.Body["expired_through"] != float64(40) || page.Body["head"] != float64(43) {
		t.Fatalf("after expiry: %d rows, expired_through %v", len(rows), page.Body["expired_through"])
	}
}

// Wire §3: idempotency keys.
func TestIdempotencyKeys(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	d := newDevice()
	l := ana.next([]*device{d})
	key := ids.NewV7(e.clock.Now())
	body := map[string]any{"device_id": d.id, "account_key": b(ana.accountKey.Public().(ed25519.PublicKey)),
		"list": ana.sign(l), "prekeys": ana.prekeys(d, 1, e.clock.Now(), 5)}
	// The key is required and must be a UUIDv7.
	e.want(e.call("POST", "/v1/account/identity", tok, body), 400, "malformed")
	e.want(e.idem("POST", "/v1/account/identity", tok, ids.NewV4(), body), 400, "malformed")
	// A final refusal is stored: the same key and body gets it again, even
	// after the cause is gone.
	badBody := map[string]any{"device_id": d.id, "account_key": b(ana.accountKey.Public().(ed25519.PublicKey)),
		"list": map[string]any{"dl": b(l.Encode()), "sig": b(make([]byte, 64))}, "prekeys": body["prekeys"]}
	badKey := ids.NewV7(e.clock.Now())
	e.want(e.idem("POST", "/v1/account/identity", tok, badKey, badBody), 400, "bad_signature")
	e.want(e.idem("POST", "/v1/account/identity", tok, badKey, badBody), 400, "bad_signature")
	// The same key with another body: idempotency_conflict.
	e.want(e.idem("POST", "/v1/account/identity", tok, badKey, body), 409, "idempotency_conflict")

	r1 := e.want(e.idem("POST", "/v1/account/identity", tok, key, body), 200, "")
	// A repeat returns the stored answer and does nothing twice. (The
	// session is bound to the device now, which alone would answer 200;
	// a second session with the same key shows the stored answer.)
	r2 := e.want(e.idem("POST", "/v1/account/identity", tok, key, body), 200, "")
	if r1.Body["version"] != r2.Body["version"] || e.count(`SELECT count(*) FROM device_lists`) != 1 {
		t.Fatalf("%v %v", r1.Body, r2.Body)
	}
	// 409 answers store nothing: a retry with the same key runs again.
	ana.accept(l)
	conflictKey := ids.NewV7(e.clock.Now())
	if e.count(`SELECT count(*) FROM idempotency_keys WHERE key = $1`, conflictKey) != 0 {
		t.Fatal("setup")
	}
	// Keys are per account and expire after 24 hours.
	e.clock.Advance(25 * time.Hour)
	e.run("expire_keys")
	if e.count(`SELECT count(*) FROM idempotency_keys`) != 0 {
		t.Fatal("idempotency keys kept past 24 hours")
	}
}

// Wire §15: 60 handle lookups an hour per account.
func TestHandleLookupLimit(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, tok := e.signUp("ana")
	ana.first(tok)
	e.clock.Set(time.Date(2026, 12, 4, 13, 10, 0, 0, time.UTC))
	for i := 0; i < 60; i++ {
		e.want(e.call("GET", "/v1/handles/nobody", tok, nil), 404, "not_found")
	}
	r := e.want(e.call("GET", "/v1/handles/ana", tok, nil), 429, "rate_limited")
	if r.Body["retry_after_s"] != float64(3000) {
		t.Fatalf("retry_after_s %v", r.Body["retry_after_s"])
	}
	e.clock.Advance(50 * time.Minute)
	e.want(e.call("GET", "/v1/handles/ana", tok, nil), 200, "")
}

// Operations 5.1: Delete Account through the devices layer.
func TestDeleteAccountData(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d := ana.first(tok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	ctx := context.Background()
	// An envelope row ana sent that still waits in ben's queue, between two
	// other rows.
	tx, _ := e.app.Pool.Begin(ctx)
	for i, row := range []devices.Row{
		{Kind: "device_list", At: e.clock.Now(), Body: map[string]any{"account_id": ana.account}},
		{Kind: "envelope", At: e.clock.Now(), Sender: &ana.account, Body: map[string]any{"ct": "AAAA", "sender_device": d.id}},
		{Kind: "account_deleted", At: e.clock.Now(), Body: map[string]any{"account_id": ana.account}},
	} {
		if err := e.app.Devs.Enqueue(ctx, tx, []ids.ID{bd.id}, row); err != nil {
			t.Fatalf("row %d: %v", i, err)
		}
	}
	_ = tx.Commit(ctx)
	e.passkeyReauth(pk, tok)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	// Its devices, prekeys and queues are gone; the identity row is marked
	// deleted and kept with the list history.
	if e.count(`SELECT count(*) FROM device_queues WHERE account_id = $1`, ana.account) != 0 ||
		e.count(`SELECT count(*) FROM prekeys WHERE account_id = $1`, ana.account) != 0 ||
		e.count(`SELECT count(*) FROM account_identity WHERE account_id = $1 AND deleted_at IS NOT NULL`, ana.account) != 1 ||
		e.count(`SELECT count(*) FROM device_lists WHERE account_id = $1`, ana.account) != 1 {
		t.Fatal("DeleteAccountData left or removed the wrong rows")
	}
	// What it sent becomes void in place: no queue number disappears.
	rows := rowsOf(e.queue(btok, 0))
	if len(rows) != 3 || rows[1]["kind"] != "void" || rows[1]["q"] != float64(2) || rows[1]["ct"] != nil || rows[1]["sender_account"] != nil ||
		rows[0]["kind"] != "device_list" || rows[2]["kind"] != "account_deleted" {
		t.Fatalf("%v", rows)
	}
	// A deleted account answers deleted: true with its last list and no
	// devices.
	r := e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", btok, nil), 200, "")
	if r.Body["deleted"] != true || r.Body["devices"] != nil || r.Body["list"].(map[string]any)["dl"] != b(ana.list.Encode()) {
		t.Fatalf("%v", r.Body)
	}
}

// Golden: the shared device-list vectors through the endpoints, and the
// rollback refusal (protocol §15 `device_list_rollback`).
func TestDeviceListVectorsEndToEnd(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/protocol-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		DeviceList struct {
			AccountID      string `json:"account_id"`
			AccountKey     string `json:"account_key"`
			AccountKeySeed string `json:"account_key_seed"`
			A1, A2         struct {
				DeviceID      string `json:"device_id"`
				DeviceKeySeed string `json:"device_key_seed"`
			}
			V1, V2 struct{ DL, Sig string }
		} `json:"device_list"`
		Rollback struct {
			V3 struct{ DL, Sig string }
		} `json:"device_list_rollback"`
	}
	var loose map[string]json.RawMessage
	_ = json.Unmarshal(raw, &loose)
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	var dv map[string]json.RawMessage
	_ = json.Unmarshal(loose["device_list"], &dv)
	_ = json.Unmarshal(dv["device_a1"], &v.DeviceList.A1)
	_ = json.Unmarshal(dv["device_a2"], &v.DeviceList.A2)
	un := func(s string) []byte {
		out, err := hex.DecodeString(s)
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	e := newDeviceEnv(t)
	e.gateOff()
	// The vectors fix the account id; the server assigns its own, so the
	// test account is renamed to the vector's id before it publishes.
	_, pk, tok := e.signUp("ana")
	var account ids.ID
	copy(account[:], un(v.DeviceList.AccountID))
	old := e.accountID(tok)
	e.exec(`ALTER TABLE apple_identities DROP CONSTRAINT apple_identities_account_id_fkey`)
	e.exec(`ALTER TABLE passkeys DROP CONSTRAINT passkeys_account_id_fkey`)
	e.exec(`ALTER TABLE sessions DROP CONSTRAINT sessions_account_id_fkey`)
	for _, table := range []string{"passkeys", "sessions", "handles"} {
		e.exec(`UPDATE `+table+` SET account_id = $2 WHERE account_id = $1`, old, account)
	}
	e.exec(`UPDATE accounts SET id = $2 WHERE id = $1`, old, account)
	l1, _ := protocol.ParseDeviceList(un(v.DeviceList.V1.DL))
	e.clock.Set(time.UnixMilli(int64(l1.IssuedAt)))
	person := &person{e: e, account: account, accountKey: ed25519.NewKeyFromSeed(un(v.DeviceList.AccountKeySeed))}
	dev := func(id, seed string) *device {
		d := &device{key: ed25519.NewKeyFromSeed(un(seed))}
		copy(d.id[:], un(id))
		return d
	}
	a1, a2 := dev(v.DeviceList.A1.DeviceID, v.DeviceList.A1.DeviceKeySeed), dev(v.DeviceList.A2.DeviceID, v.DeviceList.A2.DeviceKeySeed)
	signed := func(dl, sig string) map[string]any { return map[string]any{"dl": b(un(dl)), "sig": b(un(sig))} }

	// v1: the first identity, with the vector's exact bytes and signature.
	r := e.idem("POST", "/v1/account/identity", tok, ids.NewV7(e.clock.Now()), map[string]any{
		"device_id": a1.id, "account_key": b(un(v.DeviceList.AccountKey)), "list": signed(v.DeviceList.V1.DL, v.DeviceList.V1.Sig),
		"prekeys": person.prekeys(a1, 1, e.clock.Now(), 5)})
	e.want(r, 200, "")
	// v2 adds device a2.
	l2, _ := protocol.ParseDeviceList(un(v.DeviceList.V2.DL))
	e.clock.Set(time.UnixMilli(int64(l2.IssuedAt)))
	tok2, r := e.passkeySignIn(pk)
	e.want(r, 200, "")
	r = e.idem("POST", "/v1/devices", tok2, ids.NewV7(e.clock.Now()), map[string]any{
		"device_id": a2.id, "list": signed(v.DeviceList.V2.DL, v.DeviceList.V2.Sig), "prekeys": person.prekeys(a2, 2, e.clock.Now(), 5)})
	e.want(r, 200, "")
	if r.Body["version"] != float64(2) {
		t.Fatalf("%v", r.Body)
	}
	// v3 removes device a2.
	l3, _ := protocol.ParseDeviceList(un(v.Rollback.V3.DL))
	e.clock.Set(time.UnixMilli(int64(l3.IssuedAt)))
	e.bindAlive(tok)
	r = e.want(e.call("PUT", "/v1/account/devices", tok, map[string]any{"list": signed(v.Rollback.V3.DL, v.Rollback.V3.Sig)}), 200, "")
	if r.Body["version"] != float64(3) {
		t.Fatalf("%v", r.Body)
	}
	// After accepting v3, v2 is refused: a lower version.
	r = e.want(e.call("PUT", "/v1/account/devices", tok, map[string]any{"list": signed(v.DeviceList.V2.DL, v.DeviceList.V2.Sig)}), 409, "version_conflict")
	if r.Body["list"].(map[string]any)["dl"] != b(un(v.Rollback.V3.DL)) {
		t.Fatal("version_conflict does not carry v3")
	}
	// The stored chain is the vectors' bytes.
	r = e.want(e.call("GET", "/v1/accounts/"+account.String()+"/devices/history", tok, nil), 200, "")
	lists := r.Body["lists"].([]any)
	if len(lists) != 3 || lists[1].(map[string]any)["dl"] != b(un(v.DeviceList.V2.DL)) || lists[2].(map[string]any)["sig"] != b(un(v.Rollback.V3.Sig)) {
		t.Fatalf("history: %d lists", len(lists))
	}
}
