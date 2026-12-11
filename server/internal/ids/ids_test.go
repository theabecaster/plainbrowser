package ids

import (
	"encoding/json"
	"testing"
	"time"
)

func TestRoundTripAndStrictParse(t *testing.T) {
	id := NewV4()
	if id[6]>>4 != 4 || id[8]>>6 != 2 {
		t.Fatalf("not a v4: %s", id)
	}
	got, err := Parse(id.String())
	if err != nil || got != id {
		t.Fatalf("%v %s", err, got)
	}
	for _, bad := range []string{"", "0B7C1E4E-8A53-4F0E-9A8E-3F1C2D4B5A69", "0b7c1e4e8a534f0e9a8e3f1c2d4b5a69",
		"0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a6", "0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a6g", "{0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a69}",
		"0b7c1e4e-8a53-4f0e-9a8e+3f1c2d4b5a69", "0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a69 "} {
		if _, err := Parse(bad); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	b, _ := json.Marshal(struct{ ID ID }{id})
	var back struct{ ID ID }
	if err := json.Unmarshal(b, &back); err != nil || back.ID != id {
		t.Fatalf("json: %v", err)
	}
}

func TestV7(t *testing.T) {
	at := time.UnixMilli(1796342400123).UTC()
	id := NewV7(at)
	got, ok := id.V7Time()
	if !ok || !got.Equal(at) {
		t.Fatalf("%v %v", got, ok)
	}
	if _, ok := NewV4().V7Time(); ok {
		t.Fatal("a v4 id passed as v7")
	}
}

func FuzzParse(f *testing.F) {
	f.Add("0b7c1e4e-8a53-4f0e-9a8e-3f1c2d4b5a69")
	f.Fuzz(func(t *testing.T, s string) {
		id, err := Parse(s)
		if err == nil && id.String() != s {
			t.Fatalf("%q parsed to %s", s, id)
		}
	})
}
