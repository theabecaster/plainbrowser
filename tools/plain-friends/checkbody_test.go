package main

import (
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/proto"
)

func TestCheckBody(t *testing.T) {
	cases := []struct {
		body          string
		class, notify uint8
		ok            bool
	}{
		{`{"t":"text","text":"hi"}`, proto.ClassMessage, proto.NotifyNormal, true},
		{`{"t":"text","text":"hi"}`, proto.ClassSelf, proto.NotifyNone, true},
		{`{"t":"text","text":"hi"}`, proto.ClassControl, proto.NotifyNone, false}, // a text as control
		{`{"t":"text"}`, proto.ClassMessage, proto.NotifyNormal, false},           // no text
		{`{"t":"text","text":""}`, proto.ClassMessage, proto.NotifyNormal, false},
		{`{"t":"reaction","target":"01a23e59-d788-77ed-85e7-19a7d552df44","target_author":"01a23e59-d788-77ed-85e7-19a7d552df44","emoji":"x","remove":false}`, proto.ClassMessage, proto.NotifyQuiet, true},
		{`{"t":"reaction","target":"01a23e59-d788-77ed-85e7-19a7d552df44","emoji":"x","remove":false}`, proto.ClassMessage, proto.NotifyQuiet, false},
		{`{"t":"unsend","target":"01a23e59-d788-77ed-85e7-19a7d552df44","target_seq":3}`, proto.ClassControl, proto.NotifyRetract, true},
		{`{"t":"unsend","target":"01a23e59-d788-77ed-85e7-19a7d552df44","target_seq":3}`, proto.ClassMessage, proto.NotifyNormal, false},
		{`{"t":"card","url":"http://x.com/a"}`, proto.ClassMessage, proto.NotifyNormal, false},
		{`{"t":"met","n":"x"}`, proto.ClassMessage, proto.NotifyNone, true}, // unknown kind
		{`{"t":"sync","op":"prefs","read_receipts":true}`, proto.ClassControl, proto.NotifyNone, false},
		{`{"t":"sync","op":"prefs","read_receipts":true}`, proto.ClassSelf, proto.NotifyNone, true},
	}
	for _, c := range cases {
		// A body that breaks its kind's members fails the parse itself.
		b, err := proto.ParseBody([]byte(c.body))
		if got := err == nil && checkBody(c.class, c.notify, b) == nil; got != c.ok {
			t.Errorf("%s class %d notify %d: ok %v, want %v (parse: %v)", c.body, c.class, c.notify, got, c.ok, err)
		}
	}
	for _, bad := range []string{`{"t":"text","text":"a","text":"b"}`, `{"t":"text","n":1.5}`, `[1]`, `{"t":1}`, `{"t":"text"} {}`} {
		if _, err := proto.ParseBody([]byte(bad)); err == nil {
			t.Errorf("%s parses", bad)
		}
	}
}

// A plaintext that declares a huge body is refused without allocating it.
func TestHugeBodyLen(t *testing.T) {
	h := (&proto.Header{MembershipHash: make([]byte, 32), BodyHash: make([]byte, 32), BodyLen: 0xffffffff, Class: 1, Notify: 1}).Encode()
	p := append(h, make([]byte, 512-len(h))...)
	if _, err := proto.ParsePlaintext(p); err == nil {
		t.Fatal("parsed")
	}
}

// A file body (protocol §9): a valid file ref and an optional caption of at
// most 4,000 scalars; anything else is malformed and never answered.
func TestCheckFileBody(t *testing.T) {
	ref := func(edit func(m map[string]any)) map[string]any {
		m := map[string]any{
			"id":         "01a23e59-d788-77ed-85e7-19a7d552df44",
			"key":        "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
			"sha256":     "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
			"size":       1234,
			"expires_at": 1765000000000,
			"type":       "application/pdf",
			"name":       "Plan.pdf",
		}
		if edit != nil {
			edit(m)
		}
		return m
	}
	file := func(f any, text *string) string {
		m := map[string]any{"t": "file", "file": f}
		if text != nil {
			m["text"] = *text
		}
		return string(mustJSON(m))
	}
	caption := "here it is"
	long := strings.Repeat("a", 4001)
	full := strings.Repeat("é", 4000)
	cases := []struct {
		name   string
		body   string
		notify uint8
		ok     bool
	}{
		{"file", file(ref(nil), nil), proto.NotifyNormal, true},
		{"file sent as a reply pings", file(ref(nil), &caption), proto.NotifyPing, true},
		{"caption of 4,000 scalars", file(ref(nil), &full), proto.NotifyNormal, true},
		{"notify none", file(ref(nil), nil), proto.NotifyNone, false},
		{"no file member", `{"t":"file"}`, proto.NotifyPing, false},
		{"file null", `{"t":"file","file":null}`, proto.NotifyPing, false},
		{"caption over 4,000", file(ref(nil), &long), proto.NotifyPing, false},
		{"no id", file(ref(func(m map[string]any) { delete(m, "id") }), nil), proto.NotifyPing, false},
		{"short key", file(ref(func(m map[string]any) { m["key"] = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHg" }), nil), proto.NotifyPing, false},
		{"no sha256", file(ref(func(m map[string]any) { delete(m, "sha256") }), nil), proto.NotifyPing, false},
		{"no size", file(ref(func(m map[string]any) { delete(m, "size") }), nil), proto.NotifyPing, false},
		{"no expires_at", file(ref(func(m map[string]any) { delete(m, "expires_at") }), nil), proto.NotifyPing, false},
		{"uppercase type", file(ref(func(m map[string]any) { m["type"] = "Application/PDF" }), nil), proto.NotifyPing, false},
		{"type without subtype", file(ref(func(m map[string]any) { m["type"] = "application/" }), nil), proto.NotifyPing, false},
		{"empty name", file(ref(func(m map[string]any) { m["name"] = "" }), nil), proto.NotifyPing, false},
		{"name with a slash", file(ref(func(m map[string]any) { m["name"] = "a/b.pdf" }), nil), proto.NotifyPing, false},
		{"name with a leading dot", file(ref(func(m map[string]any) { m["name"] = ".hidden" }), nil), proto.NotifyPing, false},
		{"name over 255", file(ref(func(m map[string]any) { m["name"] = strings.Repeat("a", 256) }), nil), proto.NotifyPing, false},
	}
	for _, c := range cases {
		b, err := proto.ParseBody([]byte(c.body))
		if err != nil {
			if c.ok {
				t.Errorf("%s: %v", c.name, err)
			}
			continue
		}
		if got := checkBody(proto.ClassMessage, c.notify, b) == nil; got != c.ok {
			t.Errorf("%s: ok %v, want %v", c.name, got, c.ok)
		}
	}
	// Malformed members fail the parse itself.
	for _, bad := range []string{
		file(ref(func(m map[string]any) { m["id"] = "not-an-id" }), nil),
		file(ref(func(m map[string]any) { m["key"] = "!!" }), nil),
		file(ref(func(m map[string]any) { m["size"] = "12" }), nil),
		`{"t":"file","file":"x"}`,
	} {
		if _, err := proto.ParseBody([]byte(bad)); err == nil {
			t.Errorf("%s parses", bad)
		}
	}
	// Another kind may carry a member named file.
	if _, err := proto.ParseBody([]byte(`{"t":"met","file":"x"}`)); err != nil {
		t.Errorf("an unknown kind with a file member: %v", err)
	}
}
