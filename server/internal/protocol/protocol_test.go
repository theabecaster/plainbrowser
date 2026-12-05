package protocol

import (
	"bytes"
	"crypto/ed25519"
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
