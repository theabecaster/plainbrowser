package proto

// Conformance against the shared vectors and wire fixtures
// (docs/messages-protocol.md §15, docs/messages-api.md §16). Signatures
// and HPKE outputs are randomized, so they are verify and open vectors:
// this implementation must produce identical canonical bytes, verify every
// signature and open every ct to the expected plaintext.

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const fixtures = "../../../docs/messages-fixtures"

func load(t *testing.T, name string) map[string]any {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(fixtures, name))
	if err != nil {
		t.Fatal(err)
	}
	var v map[string]any
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func obj(v map[string]any, path ...string) map[string]any {
	for _, p := range path {
		v = v[p].(map[string]any)
	}
	return v
}

func hx(t *testing.T, v map[string]any, k string) []byte {
	t.Helper()
	s, ok := v[k].(string)
	if !ok {
		t.Fatalf("missing %s", k)
	}
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("%s: %v", k, err)
	}
	return b
}

func hid(t *testing.T, v map[string]any, k string) ID {
	var id ID
	copy(id[:], hx(t, v, k))
	return id
}

func num(v map[string]any, k string) uint64 { return uint64(v[k].(float64)) }

func eq(t *testing.T, what string, got, want []byte) {
	t.Helper()
	if !bytes.Equal(got, want) {
		t.Fatalf("%s:\n got %x\nwant %x", what, got, want)
	}
}

func seedKey(seed []byte) ed25519.PrivateKey { return ed25519.NewKeyFromSeed(seed) }

func TestVectorIDs(t *testing.T) {
	v := obj(load(t, "protocol-vectors.json"), "ids")
	a, b := hid(t, v, "account_a"), hid(t, v, "account_b")
	dm := DMConversationID(a, b)
	eq(t, "dm id", dm[:], hx(t, v, "dm_conversation_id"))
	if DMConversationID(b, a) != dm {
		t.Fatal("dm id depends on order")
	}
	c := hid(t, v, "client_id")
	if !IsV7(c) || V7Millis(c) != num(v, "sender_ts") {
		t.Fatalf("client id timestamp %d, want %d", V7Millis(c), num(v, "sender_ts"))
	}
	n := NewV7(time.UnixMilli(int64(num(v, "sender_ts"))))
	if !IsV7(n) || V7Millis(n) != num(v, "sender_ts") {
		t.Fatal("NewV7 does not carry its time")
	}
}

func TestVectorDeviceList(t *testing.T) {
	all := load(t, "protocol-vectors.json")
	v := obj(all, "device_list")
	ak := seedKey(hx(t, v, "account_key_seed"))
	eq(t, "account key from seed", ak.Public().(ed25519.PublicKey), hx(t, v, "account_key"))
	a1, a2 := obj(v, "device_a1"), obj(v, "device_a2")
	eq(t, "device a1 key", seedKey(hx(t, a1, "device_key_seed")).Public().(ed25519.PublicKey), hx(t, a1, "device_key"))
	eq(t, "device a2 key", seedKey(hx(t, a2, "device_key_seed")).Public().(ed25519.PublicKey), hx(t, a2, "device_key"))

	signed := func(m map[string]any) SignedList { return SignedList{DL: hx(t, m, "dl"), Sig: hx(t, m, "sig")} }
	v1, v2 := signed(obj(v, "v1")), signed(obj(v, "v2"))
	l1, err := v1.Open()
	if err != nil {
		t.Fatal(err)
	}
	// Rebuild version 1 from its fields: identical canonical bytes.
	want1 := &DeviceList{AccountID: hid(t, v, "account_id"), AccountKey: hx(t, v, "account_key"), Version: 1, IssuedAt: l1.IssuedAt,
		Devices: []ListDevice{{ID: hid(t, a1, "device_id"), Key: hx(t, a1, "device_key"), AddedIn: 1}}}
	eq(t, "v1 DL", want1.Encode(), v1.DL)
	eq(t, "v1 list_hash", v1.Hash(), hx(t, obj(v, "v1"), "list_hash"))
	l2, err := v2.Open()
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "v2 re-encoded", l2.Encode(), v2.DL)
	eq(t, "v2 prev_hash", l2.PrevHash, v1.Hash())
	eq(t, "v2 list_hash", v2.Hash(), hx(t, obj(v, "v2"), "list_hash"))
	if len(l2.Devices) != 2 {
		t.Fatal("v2 has two devices")
	}
	// Our own signature over the same bytes verifies too (randomized or not).
	if _, err := SignList(want1, ak).Open(); err != nil {
		t.Fatal(err)
	}

	// Pinning: v1, then v2, then v3 (removes a2); v2 again is a rollback.
	pin, err := NewPin(v1)
	if err != nil {
		t.Fatal(err)
	}
	if err := pin.Accept(v2); err != nil {
		t.Fatal("v2 after v1:", err)
	}
	rb := obj(all, "device_list_rollback")
	v3 := signed(obj(rb, "v3"))
	eq(t, "v3 list_hash", v3.Hash(), hx(t, obj(rb, "v3"), "list_hash"))
	if err := pin.Accept(v3); err != nil {
		t.Fatal("v3 after v2:", err)
	}
	if len(pin.Removed) != 1 || pin.Removed[0] != hid(t, a2, "device_id") {
		t.Fatal("v3 removes device a2")
	}
	if err := pin.Accept(v2); err != ErrRollback {
		t.Fatalf("v2 after v3: %v, want rollback", err)
	}
	if err := pin.Accept(v3); err != nil {
		t.Fatal("the same list again is a no-op:", err)
	}
	// A gap and a tampered list.
	pin1, _ := NewPin(v1)
	if err := pin1.Accept(v3); err != ErrGap {
		t.Fatalf("v3 after v1: %v, want gap", err)
	}
	bad := SignedList{DL: append([]byte(nil), v2.DL...), Sig: v2.Sig}
	bad.DL[len(bad.DL)-1] ^= 1
	if _, err := bad.Open(); err == nil {
		t.Fatal("a changed list verifies")
	}
	if _, err := ParseDeviceList(append(append([]byte(nil), v1.DL...), 0)); err == nil {
		t.Fatal("trailing bytes parse")
	}
}

func TestVectorPrekey(t *testing.T) {
	v := obj(load(t, "protocol-vectors.json"), "prekey")
	dk := seedKey(hx(t, v, "device_key_seed"))
	eq(t, "device key", dk.Public().(ed25519.PublicKey), hx(t, v, "device_key"))
	priv, err := ecdh.X25519().NewPrivateKey(hx(t, v, "prekey_private"))
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "prekey pub", priv.PublicKey().Bytes(), hx(t, v, "prekey_pub"))
	p := &Prekey{AccountID: hid(t, v, "account_id"), DeviceID: hid(t, v, "device_id"), ListVersion: num(v, "list_version"),
		Pub: hx(t, v, "prekey_pub"), NotBefore: num(v, "not_before"), NotAfter: num(v, "not_after")}
	eq(t, "PK", p.Encode(), hx(t, v, "pk"))
	id := PrekeyID(p.Pub)
	eq(t, "prekey_id", id[:], hx(t, v, "prekey_id"))
	sp := SignedPrekey{PK: hx(t, v, "pk"), Sig: hx(t, v, "sig")}
	if _, err := sp.Open(p.AccountID, p.DeviceID, hx(t, v, "device_key"), 1); err != nil {
		t.Fatal(err)
	}
	if _, err := sp.Open(p.AccountID, p.DeviceID, hx(t, v, "device_key"), 0); err == nil {
		t.Fatal("a prekey naming a newer list than the accepted one is refused")
	}
	if _, err := sp.Open(p.DeviceID, p.DeviceID, hx(t, v, "device_key"), 1); err == nil {
		t.Fatal("a prekey of another account is refused")
	}
}

func checkEnvelope(t *testing.T, v map[string]any, recipient ID, prekey ID) {
	t.Helper()
	body := []byte(v["body_utf8"].(string))
	h := hx(t, v, "h")
	if len(h) != int(num(v, "h_len")) {
		t.Fatal("h_len")
	}
	hdr, err := ParseHeader(h)
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "H re-encoded", hdr.Encode(), h)
	eq(t, "body_hash", hdr.BodyHash, Sha256(body))
	if int(hdr.BodyLen) != len(body) {
		t.Fatal("body_len")
	}
	eq(t, "S", SignedBytes(h), hx(t, v, "s"))
	p, err := Plaintext(h, body, hx(t, v, "sig"), false)
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "P", p, hx(t, v, "p"))
	if len(p) != int(num(v, "bucket")) {
		t.Fatal("bucket")
	}
	info := HPKEInfo(hdr.RecipientAccount, hdr.RecipientDevice, hdr.PrekeyID)
	eq(t, "info", info, hx(t, v, "info"))
	if hdr.RecipientAccount != recipient || hdr.PrekeyID != prekey {
		t.Fatal("recipient or prekey id differ from the prekey vector")
	}
	opened, err := OpenHPKE(hx(t, v, "recipient_prekey_private"), info, hx(t, v, "enc"), hx(t, v, "ct"))
	if err != nil {
		t.Fatal("open:", err)
	}
	eq(t, "opened P", opened, p)
	o, err := ParsePlaintext(opened)
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "body", o.Body, body)
	if err := o.Verify(hx(t, v, "sender_device_key")); err != nil {
		t.Fatal(err)
	}
	if _, err := ParseBody(o.Body); err != nil {
		t.Fatal("body:", err)
	}
}

func TestVectorEnvelopes(t *testing.T) {
	all := load(t, "protocol-vectors.json")
	pk := obj(all, "prekey")
	recipient, prekey := hid(t, pk, "account_id"), hid(t, pk, "prekey_id")
	checkEnvelope(t, obj(all, "envelope_text"), recipient, prekey)
	checkEnvelope(t, obj(all, "envelope_reply"), recipient, prekey)
	hr, _ := ParseHeader(hx(t, obj(all, "envelope_reply"), "h"))
	if hr.Reply == nil {
		t.Fatal("the reply vector carries a reply target")
	}
	// The DM vector's header names the DM commit as its membership.
	ht, _ := ParseHeader(hx(t, obj(all, "envelope_text"), "h"))
	eq(t, "membership_hash", ht.MembershipHash, hx(t, obj(all, "commit_dm_create"), "commit_hash"))

	text, bad := obj(all, "envelope_text"), obj(all, "envelope_tampered")
	priv := hx(t, text, "recipient_prekey_private")
	if _, err := OpenHPKE(priv, hx(t, text, "info"), hx(t, text, "enc"), hx(t, bad, "ct_flipped")); err == nil {
		t.Fatal("a flipped ct opens")
	}
	if _, err := OpenHPKE(priv, hx(t, bad, "info_wrong_recipient_device"), hx(t, text, "enc"), hx(t, text, "ct")); err == nil {
		t.Fatal("ct opens under another recipient device")
	}
	if _, err := OpenHPKE(priv, hx(t, text, "info"), hx(t, bad, "enc_zero"), hx(t, text, "ct")); err == nil {
		t.Fatal("an all-zero enc opens")
	}
	// A forged signature fails.
	o, _ := ParsePlaintext(hx(t, text, "p"))
	o.Sig[0] ^= 1
	if o.Verify(hx(t, text, "sender_device_key")) == nil {
		t.Fatal("a changed signature verifies")
	}
	// Padding with a nonzero byte is malformed.
	p := hx(t, text, "p")
	p[len(p)-1] = 1
	if _, err := ParsePlaintext(p); err == nil {
		t.Fatal("nonzero padding parses")
	}
}

// Seal and open round trip with this implementation, to the vector prekey.
func TestSealRoundTrip(t *testing.T) {
	all := load(t, "protocol-vectors.json")
	pk, dl := obj(all, "prekey"), obj(all, "device_list")
	sender := seedKey(hx(t, obj(dl, "device_a1"), "device_key_seed"))
	now := time.Now()
	h := &Header{Class: ClassMessage, Notify: NotifyNormal, ConversationID: hid(t, obj(all, "ids"), "dm_conversation_id"),
		MembershipVersion: 1, MembershipHash: hx(t, obj(all, "commit_dm_create"), "commit_hash"),
		SenderAccount: hid(t, dl, "account_id"), SenderDevice: hid(t, obj(dl, "device_a1"), "device_id"),
		RecipientAccount: hid(t, pk, "account_id"), RecipientDevice: hid(t, pk, "device_id"), PrekeyID: hid(t, pk, "prekey_id"),
		ClientID: NewV7(now), SenderTS: uint64(now.UnixMilli())}
	body := []byte(`{"t":"text","text":"hey"}`)
	enc, ct, err := Seal(h, body, sender, hx(t, pk, "prekey_pub"))
	if err != nil {
		t.Fatal(err)
	}
	if len(enc) != 32 || len(ct) != 256+16 {
		t.Fatalf("enc %d ct %d", len(enc), len(ct))
	}
	p, err := OpenHPKE(hx(t, pk, "prekey_private"), HPKEInfo(h.RecipientAccount, h.RecipientDevice, h.PrekeyID), enc, ct)
	if err != nil {
		t.Fatal(err)
	}
	o, err := ParsePlaintext(p)
	if err != nil {
		t.Fatal(err)
	}
	if err := o.Verify(sender.Public().(ed25519.PublicKey)); err != nil {
		t.Fatal(err)
	}
	eq(t, "body", o.Body, body)
}

func TestVectorCommits(t *testing.T) {
	all := load(t, "protocol-vectors.json")
	actorKey := hx(t, obj(all, "commit_dm_create"), "actor_device_key")
	check := func(name string) (*Commit, []byte, []byte) {
		v := obj(all, name)
		cb, sig := hx(t, v, "c"), hx(t, v, "sig")
		c, err := ParseCommit(cb)
		if err != nil {
			t.Fatal(name, err)
		}
		eq(t, name+" re-encoded", c.Encode(), cb)
		eq(t, name+" commit_hash", CommitHash(cb, sig), hx(t, v, "commit_hash"))
		if !ed25519.Verify(actorKey, cb, sig) {
			t.Fatal(name, "signature")
		}
		return c, cb, sig
	}
	dm, dmb, dms := check("commit_dm_create")
	if _, err := Next(nil, dm, dmb, dms); err != nil {
		t.Fatal("dm create:", err)
	}
	ids := obj(all, "ids")
	if dm.ConversationID != DMConversationID(hid(t, ids, "account_a"), hid(t, ids, "account_b")) {
		t.Fatal("dm commit id")
	}
	cr, crb, crs := check("commit_create")
	s1, err := Next(nil, cr, crb, crs)
	if err != nil {
		t.Fatal("group create:", err)
	}
	if cr.ConversationID != hid(t, obj(all, "commit_create"), "conversation_id") || len(cr.Members) != 3 {
		t.Fatal("group of 3")
	}
	add, addb, adds := check("commit_add")
	s2, err := Next(s1, add, addb, adds)
	if err != nil {
		t.Fatal("add:", err)
	}
	if !s2.IsMember(hid(t, obj(all, "commit_add"), "added")) || len(s2.Members) != 4 {
		t.Fatal("add 1")
	}
	// The add does not apply on top of the add (wrong pred).
	if _, err := Next(s2, add, addb, adds); err == nil {
		t.Fatal("a commit applies twice")
	}
	// A commit that promotes on the side is invalid.
	bad := *add
	bad.Members = append([]Member(nil), add.Members...)
	for i := range bad.Members {
		bad.Members[i].Role = RoleAdmin
	}
	if _, err := Next(s1, &bad, bad.Encode(), adds); err == nil {
		t.Fatal("an add that also promotes is valid")
	}
}

func TestFixtureCommitCreate(t *testing.T) {
	v := load(t, "commit-create-request.json")
	cb, _ := B64url.DecodeString(v["commit"].(string))
	sig, _ := B64url.DecodeString(v["sig"].(string))
	c, err := ParseCommit(cb)
	if err != nil {
		t.Fatal(err)
	}
	eq(t, "re-encoded", c.Encode(), cb)
	eq(t, "commit hash", CommitHash(cb, sig), hx(t, v, "_commit_hash_hex"))
	if _, err := Next(nil, c, cb, sig); err != nil {
		t.Fatal(err)
	}
}

// The bundle fixture: the real bundle hash, and every ct opens to an
// envelope whose header binds the bundle's fields and verifies under Ana's
// phone key.
func TestFixtureBundle(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join(fixtures, "bundle-request.json"))
	if err != nil {
		t.Fatal(err)
	}
	var b struct {
		Keys              map[string]string `json:"_keys"`
		ClientID          ID                `json:"client_id"`
		ConversationID    ID                `json:"conversation_id"`
		MembershipVersion uint64            `json:"membership_version"`
		MembershipHash    B64               `json:"membership_hash"`
		Excluded          []ID              `json:"excluded"`
		RetractSeq        *uint64           `json:"retract_seq"`
		Hash              B64               `json:"hash"`
		Envelopes         []struct {
			DeviceID ID     `json:"device_id"`
			PrekeyID B64    `json:"prekey_id"`
			Class    string `json:"class"`
			Notify   string `json:"notify"`
			Enc      B64    `json:"enc"`
			CT       B64    `json:"ct"`
		} `json:"envelopes"`
	}
	if err := json.Unmarshal(raw, &b); err != nil {
		t.Fatal(err)
	}
	var envs []BundleEnvelope
	for _, e := range b.Envelopes {
		c, _ := ClassFromName(e.Class)
		n, _ := NotifyFromName(e.Notify)
		var pid ID
		copy(pid[:], e.PrekeyID)
		envs = append(envs, BundleEnvelope{DeviceID: e.DeviceID, PrekeyID: pid, Class: c, Notify: n, Enc: e.Enc, CT: e.CT})
	}
	rs := uint64(0)
	if b.RetractSeq != nil {
		rs = *b.RetractSeq
	}
	eq(t, "bundle hash", BundleHash(b.ClientID, b.ConversationID, b.MembershipVersion, b.MembershipHash, rs, b.Excluded, envs), b.Hash)

	key := func(k string) []byte { v, _ := hex.DecodeString(b.Keys[k]); return v }
	pid := func(k string) ID { v, _ := ParseID(b.Keys[k]); return v }
	sender := seedKey(key("ana_phone_device_key_seed")).Public().(ed25519.PublicKey)
	privs := map[ID][]byte{pid("ana_phone_device_id"): key("ana_phone_prekey_private"), pid("ben_phone_device_id"): key("ben_phone_prekey_private")}
	accounts := map[ID]ID{pid("ana_phone_device_id"): pid("ana_account"), pid("ben_phone_device_id"): pid("ben_account")}
	for _, e := range envs {
		p, err := OpenHPKE(privs[e.DeviceID], HPKEInfo(accounts[e.DeviceID], e.DeviceID, e.PrekeyID), e.Enc, e.CT)
		if err != nil {
			t.Fatal("open", e.DeviceID, err)
		}
		o, err := ParsePlaintext(p)
		if err != nil {
			t.Fatal(err)
		}
		if err := o.Verify(sender); err != nil {
			t.Fatal(err)
		}
		h := o.Header
		if h.ClientID != b.ClientID || h.ConversationID != b.ConversationID || h.MembershipVersion != b.MembershipVersion ||
			!bytes.Equal(h.MembershipHash, b.MembershipHash) || h.RecipientDevice != e.DeviceID || h.PrekeyID != e.PrekeyID ||
			h.Class != e.Class || h.Notify != e.Notify || h.SenderAccount != pid("ana_account") || h.SenderDevice != pid("ana_phone_device_id") {
			t.Fatal("header does not bind the bundle")
		}
		if V7Millis(h.ClientID) != h.SenderTS {
			t.Fatal("sender_ts is the client id's time")
		}
		if _, err := ParseBody(o.Body); err != nil {
			t.Fatal(err)
		}
	}
}

func TestFixtureDevicesGet(t *testing.T) {
	raw, _ := os.ReadFile(filepath.Join(fixtures, "devices-get.json"))
	var d struct {
		AccountID ID         `json:"account_id"`
		List      SignedList `json:"list"`
		Devices   []struct {
			DeviceID ID             `json:"device_id"`
			Prekeys  []SignedPrekey `json:"prekeys"`
		} `json:"devices"`
	}
	if err := json.Unmarshal(raw, &d); err != nil {
		t.Fatal(err)
	}
	l, err := d.List.Open()
	if err != nil {
		t.Fatal(err)
	}
	if l.AccountID != d.AccountID {
		t.Fatal("account")
	}
	for _, dev := range d.Devices {
		entry, ok := l.Device(dev.DeviceID)
		if !ok {
			t.Fatal("device not in list")
		}
		for _, sp := range dev.Prekeys {
			if _, err := sp.Open(d.AccountID, dev.DeviceID, entry.Key, l.Version); err != nil {
				t.Fatal(err)
			}
		}
	}
	_ = base64.RawURLEncoding
}
