package main

import (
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
		{`{"t":"file"}`, proto.ClassMessage, proto.NotifyPing, true},        // a file sent as a reply pings
		{`{"t":"file"}`, proto.ClassMessage, proto.NotifyNone, false},       // §8: a file is normal or ping
		{`{"t":"met","n":"x"}`, proto.ClassMessage, proto.NotifyNone, true}, // unknown kind
		{`{"t":"sync","op":"prefs"}`, proto.ClassControl, proto.NotifyNone, false},
	}
	for _, c := range cases {
		b, err := proto.ParseBody([]byte(c.body))
		if err != nil {
			t.Fatalf("%s: %v", c.body, err)
		}
		if got := checkBody(c.class, c.notify, b) == nil; got != c.ok {
			t.Errorf("%s class %d notify %d: ok %v, want %v", c.body, c.class, c.notify, got, c.ok)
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
