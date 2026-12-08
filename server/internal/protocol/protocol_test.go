package protocol

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"

	"plainbrowser.com/server/internal/ids"
)

// vectors loads docs/messages-fixtures/protocol-vectors.json.
func vectors(t testing.TB) map[string]map[string]any {
	t.Helper()
	raw, err := os.ReadFile("../../../docs/messages-fixtures/protocol-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var all map[string]json.RawMessage
	if err := json.Unmarshal(raw, &all); err != nil {
		t.Fatal(err)
	}
	out := map[string]map[string]any{}
	for k, v := range all {
		var m map[string]any
		if json.Unmarshal(v, &m) == nil {
			out[k] = m
		}
	}
	return out
}

func hx(t testing.TB, v any) []byte {
	t.Helper()
	s, ok := v.(string)
	if !ok {
		t.Fatalf("not a string: %v", v)
	}
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func id16(t testing.TB, v any) (id ids.ID) {
	copy(id[:], hx(t, v))
	return id
}

func TestDeviceListVectors(t *testing.T) {
	v := vectors(t)
	dv := v["device_list"]
	account := id16(t, dv["account_id"])
	key := hx(t, dv["account_key"])
	// The account key is the seed's public key.
	if pub := ed25519.NewKeyFromSeed(hx(t, dv["account_key_seed"])).Public().(ed25519.PublicKey); !bytes.Equal(pub, key) {
		t.Fatal("account key is not the seed's")
	}
	a1 := dv["device_a1"].(map[string]any)
	a2 := dv["device_a2"].(map[string]any)
	var prev [32]byte
	lists := []struct {
		name    string
		v       map[string]any
		version uint64
		devices []ids.ID
	}{
		{"v1", dv["v1"].(map[string]any), 1, []ids.ID{id16(t, a1["device_id"])}},
		{"v2", dv["v2"].(map[string]any), 2, []ids.ID{id16(t, a1["device_id"]), id16(t, a2["device_id"])}},
		{"v3", v["device_list_rollback"]["v3"].(map[string]any), 3, []ids.ID{id16(t, a1["device_id"])}},
	}
	for _, c := range lists {
		dl, sig := hx(t, c.v["dl"]), hx(t, c.v["sig"])
		l, err := ParseDeviceList(dl)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if l.Account != account || !bytes.Equal(l.AccountKey[:], key) || l.Version != c.version || l.PrevHash != prev || len(l.Devices) != len(c.devices) {
			t.Fatalf("%s: %+v", c.name, l)
		}
		for _, want := range c.devices {
			if _, ok := l.Device(want); !ok {
				t.Fatalf("%s: device %s missing", c.name, want)
			}
		}
		if !VerifyDeviceList(l, dl, sig) {
			t.Fatalf("%s: signature does not verify", c.name)
		}
		if !bytes.Equal(l.Encode(), dl) {
			t.Fatalf("%s: re-encoding differs", c.name)
		}
		prev = ListHash(dl, sig)
		if hex.EncodeToString(prev[:]) != c.v["list_hash"] {
			t.Fatalf("%s: list_hash %x", c.name, prev)
		}
		// A flipped byte fails the signature.
		bad := append([]byte(nil), dl...)
		bad[len(bad)-1] ^= 1
		if lb, err := ParseDeviceList(bad); err == nil && VerifyDeviceList(lb, bad, sig) {
			t.Fatalf("%s: a changed list verifies", c.name)
		}
	}
	// a1's key and added_in survive v2; a2 was added in version 2.
	l2, _ := ParseDeviceList(hx(t, dv["v2"].(map[string]any)["dl"]))
	d1, _ := l2.Device(id16(t, a1["device_id"]))
	d2, _ := l2.Device(id16(t, a2["device_id"]))
	if d1.AddedIn != 1 || d2.AddedIn != 2 || !bytes.Equal(d1.Key[:], hx(t, a1["device_key"])) || !bytes.Equal(d2.Key[:], hx(t, a2["device_key"])) {
		t.Fatalf("%+v %+v", d1, d2)
	}
}

func TestDeviceListParserRefusals(t *testing.T) {
	v := vectors(t)
	good := hx(t, v["device_list"]["v2"].(map[string]any)["dl"])
	l, _ := ParseDeviceList(good)
	mutate := func(f func(l *DeviceList)) []byte {
		c := *l
		c.Devices = append([]Device(nil), l.Devices...)
		f(&c)
		return c.Encode()
	}
	six := func(l *DeviceList) {
		for i := 0; len(l.Devices) < 6; i++ {
			d := l.Devices[len(l.Devices)-1]
			d.ID[15]++
			l.Devices = append(l.Devices, d)
		}
	}
	bad := map[string][]byte{
		"empty":              {},
		"trailing byte":      append(append([]byte(nil), good...), 0),
		"truncated":          good[:len(good)-1],
		"wrong label":        append([]byte{0x13}, append([]byte("plain.devicelist.v2"), good[20:]...)...),
		"version 0":          mutate(func(l *DeviceList) { l.Version = 0 }),
		"no devices":         mutate(func(l *DeviceList) { l.Devices = nil }),
		"six devices":        mutate(six),
		"unsorted":           mutate(func(l *DeviceList) { l.Devices[0], l.Devices[1] = l.Devices[1], l.Devices[0] }),
		"duplicate device":   mutate(func(l *DeviceList) { l.Devices[1] = l.Devices[0] }),
		"added_in 0":         mutate(func(l *DeviceList) { l.Devices[0].AddedIn = 0 }),
		"added_in ahead":     mutate(func(l *DeviceList) { l.Devices[0].AddedIn = 3 }),
		"v1 with prev_hash":  mutate(func(l *DeviceList) { l.Version = 1; l.Devices[1].AddedIn = 1 }),
		"issued_at too big":  mutate(func(l *DeviceList) { l.IssuedAt = 1 << 53 }),
		"count over devices": append(append([]byte(nil), good[:len(good)-56*2-1]...), append([]byte{3}, good[len(good)-56*2:]...)...),
	}
	for name, b := range bad {
		if _, err := ParseDeviceList(b); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestPrekeyVector(t *testing.T) {
	p := vectors(t)["prekey"]
	pk, sig := hx(t, p["pk"]), hx(t, p["sig"])
	k, err := ParsePrekey(pk)
	if err != nil {
		t.Fatal(err)
	}
	if k.Account != id16(t, p["account_id"]) || k.Device != id16(t, p["device_id"]) || k.ListVersion != 1 ||
		!bytes.Equal(k.Pub[:], hx(t, p["prekey_pub"])) || float64(k.NotBefore) != p["not_before"] || float64(k.NotAfter) != p["not_after"] {
		t.Fatalf("%+v", k)
	}
	if k.ID() != id16(t, p["prekey_id"]) {
		t.Fatalf("prekey_id %s", k.ID())
	}
	var deviceKey [32]byte
	copy(deviceKey[:], hx(t, p["device_key"]))
	if !VerifyPrekey(deviceKey, pk, sig) {
		t.Fatal("signature does not verify")
	}
	if !bytes.Equal(k.Encode(), pk) {
		t.Fatal("re-encoding differs")
	}
	var other [32]byte
	if VerifyPrekey(other, pk, sig) || VerifyPrekey(deviceKey, pk, sig[:63]) {
		t.Fatal("a wrong key or a short signature verifies")
	}
	// A window that is not exactly 7 days, trailing bytes, a wrong label.
	short := *k
	short.NotAfter--
	zero := *k
	zero.ListVersion = 0
	for name, b := range map[string][]byte{"window": short.Encode(), "list_version 0": zero.Encode(),
		"trailing": append(append([]byte(nil), pk...), 0), "truncated": pk[:len(pk)-1], "empty": {}} {
		if _, err := ParsePrekey(b); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestDMConversationIDVector(t *testing.T) {
	v := vectors(t)["ids"]
	a, b := id16(t, v["account_a"]), id16(t, v["account_b"])
	want := id16(t, v["dm_conversation_id"])
	if DMConversationID(a, b) != want || DMConversationID(b, a) != want {
		t.Fatalf("%s", DMConversationID(a, b))
	}
	if want[6]>>4 != 8 || want[8]>>6 != 2 {
		t.Fatal("not a UUIDv8")
	}
}

func FuzzParseDeviceList(f *testing.F) {
	v := vectors(f)
	f.Add(hx(f, v["device_list"]["v1"].(map[string]any)["dl"]))
	f.Add(hx(f, v["device_list"]["v2"].(map[string]any)["dl"]))
	f.Fuzz(func(t *testing.T, data []byte) {
		l, err := ParseDeviceList(data)
		if err != nil {
			return
		}
		// One encoding only: whatever parses re-encodes to the same bytes.
		if !bytes.Equal(l.Encode(), data) {
			t.Fatalf("accepted a non-canonical list: %x", data)
		}
	})
}

func FuzzParsePrekey(f *testing.F) {
	f.Add(hx(f, vectors(f)["prekey"]["pk"]))
	f.Fuzz(func(t *testing.T, data []byte) {
		p, err := ParsePrekey(data)
		if err != nil {
			return
		}
		if !bytes.Equal(p.Encode(), data) {
			t.Fatalf("accepted a non-canonical prekey: %x", data)
		}
	})
}

// Protocol §15: commit vectors, and the validity table.
func TestCommitVectors(t *testing.T) {
	v := vectors(t)
	for _, name := range []string{"commit_create", "commit_add", "commit_dm_create"} {
		c, sig := hx(t, v[name]["c"]), hx(t, v[name]["sig"])
		k, err := ParseCommit(c)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if !bytes.Equal(k.Encode(), c) {
			t.Fatalf("%s: re-encoding differs", name)
		}
		if h := CommitHash(c, sig); !bytes.Equal(h[:], hx(t, v[name]["commit_hash"])) {
			t.Fatalf("%s: commit hash", name)
		}
	}
	create, _ := ParseCommit(hx(t, v["commit_create"]["c"]))
	if err := CheckCommit(create, nil, 0); err != nil {
		t.Fatalf("create: %v", err)
	}
	add, _ := ParseCommit(hx(t, v["commit_add"]["c"]))
	if err := CheckCommit(add, create.Members, KindGroup); err != nil {
		t.Fatalf("add: %v", err)
	}
	if h := CommitHash(hx(t, v["commit_create"]["c"]), hx(t, v["commit_create"]["sig"])); add.PredHash != h {
		t.Fatal("add does not chain to create")
	}
	dm, _ := ParseCommit(hx(t, v["commit_dm_create"]["c"]))
	if err := CheckCommit(dm, nil, 0); err != nil {
		t.Fatalf("dm create: %v", err)
	}
	var key [32]byte
	copy(key[:], hx(t, v["commit_dm_create"]["actor_device_key"]))
	if !VerifyCommit(key, hx(t, v["commit_dm_create"]["c"]), hx(t, v["commit_dm_create"]["sig"])) {
		t.Fatal("dm create signature")
	}
	// A DM whose id is not the DM id of its two members.
	wrong := *dm
	wrong.Conversation[0] ^= 1
	if CheckCommit(&wrong, nil, 0) == nil {
		t.Fatal("a DM with another id passed")
	}
}

func TestCommitValidity(t *testing.T) {
	id := func(n byte) (out ids.ID) { out[0] = n; return out }
	a, b, c, d := id(1), id(2), id(3), id(4)
	base := []Member{{a, RoleAdmin}, {b, RoleMember}, {c, RoleMember}}
	mk := func(op uint8, actor ids.ID, targets []ids.ID, members []Member) *Commit {
		return &Commit{Kind: KindGroup, PredVersion: 1, NewVersion: 2, Op: op, ActorAccount: actor, Targets: targets, Members: members}
	}
	cases := []struct {
		name string
		k    *Commit
		ok   bool
	}{
		{"add", mk(OpAdd, a, []ids.ID{d}, []Member{{a, RoleAdmin}, {b, RoleMember}, {c, RoleMember}, {d, RoleMember}}), true},
		{"add by a member", mk(OpAdd, b, []ids.ID{d}, []Member{{a, RoleAdmin}, {b, RoleMember}, {c, RoleMember}, {d, RoleMember}}), false},
		{"add as admin", mk(OpAdd, a, []ids.ID{d}, []Member{{a, RoleAdmin}, {b, RoleMember}, {c, RoleMember}, {d, RoleAdmin}}), false},
		{"add one already in", mk(OpAdd, a, []ids.ID{b}, base), false},
		{"add with an extra promotion", mk(OpAdd, a, []ids.ID{d}, []Member{{a, RoleAdmin}, {b, RoleAdmin}, {c, RoleMember}, {d, RoleMember}}), false},
		{"add with no target", mk(OpAdd, a, nil, base), false},
		{"remove", mk(OpRemove, a, []ids.ID{c}, []Member{{a, RoleAdmin}, {b, RoleMember}}), true},
		{"remove self", mk(OpRemove, a, []ids.ID{a}, []Member{{b, RoleMember}, {c, RoleMember}}), false},
		{"remove by a member", mk(OpRemove, b, []ids.ID{c}, []Member{{a, RoleAdmin}, {b, RoleMember}}), false},
		{"remove one not in", mk(OpRemove, a, []ids.ID{d}, base), false},
		{"leave", mk(OpLeave, b, []ids.ID{b}, []Member{{a, RoleAdmin}, {c, RoleMember}}), true},
		{"leave, the only admin: lowest id becomes admin", mk(OpLeave, a, []ids.ID{a}, []Member{{b, RoleAdmin}, {c, RoleMember}}), true},
		{"leave, the only admin: nobody promoted", mk(OpLeave, a, []ids.ID{a}, []Member{{b, RoleMember}, {c, RoleMember}}), false},
		{"leave, the only admin: wrong one promoted", mk(OpLeave, a, []ids.ID{a}, []Member{{b, RoleMember}, {c, RoleAdmin}}), false},
		{"leave naming another", mk(OpLeave, b, []ids.ID{c}, []Member{{a, RoleAdmin}, {b, RoleMember}}), false},
		{"leave by a stranger", mk(OpLeave, d, []ids.ID{d}, base), false},
		{"promote", mk(OpPromote, a, []ids.ID{b}, []Member{{a, RoleAdmin}, {b, RoleAdmin}, {c, RoleMember}}), true},
		{"promote by a member", mk(OpPromote, b, []ids.ID{b}, []Member{{a, RoleAdmin}, {b, RoleAdmin}, {c, RoleMember}}), false},
		{"demote the last admin", mk(OpDemote, a, []ids.ID{a}, []Member{{a, RoleMember}, {b, RoleMember}, {c, RoleMember}}), false},
		{"demote changes another too", mk(OpDemote, a, []ids.ID{b}, []Member{{a, RoleAdmin}, {b, RoleMember}, {c, RoleAdmin}}), false},
		{"create after create", &Commit{Kind: KindGroup, PredVersion: 1, NewVersion: 2, Op: OpCreate, ActorAccount: a, Members: base}, false},
	}
	for _, tc := range cases {
		if err := CheckCommit(tc.k, base, KindGroup); (err == nil) != tc.ok {
			t.Errorf("%s: %v", tc.name, err)
		}
	}
	// The last member leaves: the list is empty.
	solo := []Member{{a, RoleAdmin}}
	if err := CheckCommit(mk(OpLeave, a, []ids.ID{a}, nil), solo, KindGroup); err != nil {
		t.Errorf("last member leaves: %v", err)
	}
	// DMs have no commit after create.
	dmAdd := mk(OpAdd, a, []ids.ID{d}, []Member{{a, RoleAdmin}, {b, RoleAdmin}, {d, RoleMember}})
	if CheckCommit(dmAdd, []Member{{a, RoleAdmin}, {b, RoleAdmin}}, KindDM) == nil {
		t.Error("a commit on a DM passed")
	}
	// Group create: the actor must be listed as admin.
	if CheckCommit(&Commit{Kind: KindGroup, NewVersion: 1, Op: OpCreate, ActorAccount: a, Members: []Member{{a, RoleMember}}}, nil, 0) == nil {
		t.Error("create by a non-admin passed")
	}
}

func FuzzParseCommit(f *testing.F) {
	v := vectors(f)
	for _, name := range []string{"commit_create", "commit_add", "commit_dm_create"} {
		f.Add(hx(f, v[name]["c"]))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		k, err := ParseCommit(data)
		if err != nil {
			return
		}
		if !bytes.Equal(k.Encode(), data) {
			t.Fatal("a parsed commit does not re-encode to its bytes")
		}
		_ = CheckCommit(k, nil, 0)
		_ = CheckCommit(k, k.Members, KindGroup)
	})
}

// The wire fixture's bundle hash is real: recompute it.
func TestBundleHashFixture(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/bundle-request.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		ClientID          string `json:"client_id"`
		ConversationID    string `json:"conversation_id"`
		MembershipVersion uint64 `json:"membership_version"`
		MembershipHash    string `json:"membership_hash"`
		Hash              string `json:"hash"`
		Envelopes         []struct {
			DeviceID string `json:"device_id"`
			PrekeyID string `json:"prekey_id"`
			Class    string `json:"class"`
			Notify   string `json:"notify"`
			Enc      string `json:"enc"`
			CT       string `json:"ct"`
		} `json:"envelopes"`
	}
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	un := func(s string) []byte {
		out, err := base64.RawURLEncoding.DecodeString(s)
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	b := &Bundle{MembershipVersion: f.MembershipVersion}
	b.ClientID, _ = ids.Parse(f.ClientID)
	b.Conversation, _ = ids.Parse(f.ConversationID)
	copy(b.MembershipHash[:], un(f.MembershipHash))
	for _, e := range f.Envelopes {
		env := Envelope{Class: ClassNames[e.Class], Notify: NotifyNames[e.Notify], CT: un(e.CT)}
		env.Device, _ = ids.Parse(e.DeviceID)
		copy(env.Prekey[:], un(e.PrekeyID))
		copy(env.Enc[:], un(e.Enc))
		if !LegalCT(len(env.CT), false) || !NotifyAllowed(env.Class, env.Notify) {
			t.Fatalf("fixture envelope refused: ct %d", len(env.CT))
		}
		b.Envelopes = append(b.Envelopes, env)
	}
	// Any order in, one hash out.
	b.Envelopes[0], b.Envelopes[1] = b.Envelopes[1], b.Envelopes[0]
	if !b.Canonical() {
		t.Fatal("not canonical")
	}
	if h := b.Hash(); !bytes.Equal(h[:], un(f.Hash)) {
		t.Fatalf("bundle hash %x", h)
	}
	b.Envelopes[0].CT[0] ^= 1
	if h := b.Hash(); bytes.Equal(h[:], un(f.Hash)) {
		t.Fatal("the hash does not cover ct")
	}
}

// Protocol §10A: the accept statement fixture, shared with the Swift tests.
func TestAcceptProofFixture(t *testing.T) {
	raw, err := os.ReadFile("../../../docs/messages-fixtures/accept-proof.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		NowMs  uint64            `json:"now_ms"`
		A      map[string]string `json:"acceptor"`
		Create map[string]any    `json:"create"`
		Accept map[string]any    `json:"accept"`
		Wire   struct {
			Proof struct{ AP, Sig string }
		} `json:"wire"`
		Refused []struct{ Why, AP, Sig string }
	}
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	c, csig := hx(t, f.Create["c"]), hx(t, f.Create["sig"])
	create, err := ParseCommit(c)
	if err != nil {
		t.Fatal(err)
	}
	hash := CommitHash(c, csig)
	var key [32]byte
	copy(key[:], hx(t, f.A["device_key"]))
	device, acceptor := id16(t, f.A["device"]), id16(t, f.A["account"])
	ok := func(ap, sig []byte) bool {
		a, err := ParseAccept(ap)
		return err == nil && bytes.Equal(a.Encode(), ap) && CheckAccept(a, create, hash) &&
			a.Acceptor == acceptor && a.Device == device && a.IssuedAt <= f.NowMs+600_000 && VerifyAccept(key, ap, sig)
	}
	ap, sig := hx(t, f.Accept["ap"]), hx(t, f.Accept["sig"])
	if len(ap) != 120 || !ok(ap, sig) {
		t.Fatal("the fixture's statement does not check")
	}
	wap, _ := base64.RawURLEncoding.DecodeString(f.Wire.Proof.AP)
	wsig, _ := base64.RawURLEncoding.DecodeString(f.Wire.Proof.Sig)
	if !bytes.Equal(wap, ap) || !bytes.Equal(wsig, sig) {
		t.Fatal("wire form differs")
	}
	if len(f.Refused) < 8 {
		t.Fatalf("%d refused cases", len(f.Refused))
	}
	for _, r := range f.Refused {
		if ok(hx(t, r.AP), hx(t, r.Sig)) {
			t.Fatalf("%s: passed", r.Why)
		}
	}
}
