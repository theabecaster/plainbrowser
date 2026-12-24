package main

import (
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf16"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func mustParseID(t *testing.T, s string) proto.ID {
	t.Helper()
	id, err := proto.ParseID(s)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

// The server's vector (server/internal/countdowns TestKeyVector), itself an
// independent computation of MessagesCore's CountdownBody.key.
func TestSmokeCountdownKey(t *testing.T) {
	k := countdownKey(mustParseID(t, "11111111-2222-4333-8444-555555555555"), mustParseID(t, "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"),
		mustParseID(t, "019af000-0000-7000-8000-000000000001"))
	if k != "2IjN394M6ZDurAcUIrF4gA" {
		t.Fatalf("key %s", k)
	}
}

func TestSmokeCountdownText(t *testing.T) {
	text, line := countdownText("Phone smoke B", 2)
	if text != "Phone smoke B\n⏱ 2 min" {
		t.Fatalf("text %q", text)
	}
	suffix := text[len("Phone smoke B"):]
	if !strings.HasPrefix(suffix, "\n⏱") || line != len(utf16.Encode([]rune(suffix))) || line != 8 {
		t.Fatalf("line %d for %q", line, suffix)
	}
}

func TestSmokeCountdownAnswer(t *testing.T) {
	for _, c := range []struct{ body, want string }{
		{`{"t":"reaction","target":"x","emoji":"👍","remove":false,"answer":"in"}`, "in"},
		{`{"t":"reaction","emoji":"⏳","remove":false,"answer":"late"}`, "late"},
		{`{"t":"reaction","emoji":"👎","remove":false,"answer":"out"}`, "out"},
		{`{"t":"reaction","emoji":"👍","remove":true,"answer":"in"}`, ""},     // a removal is no answer
		{`{"t":"reaction","emoji":"❤️","remove":false}`, ""},                 // a plain reaction
		{`{"t":"reaction","emoji":"👍","remove":false,"answer":"maybe"}`, ""}, // unknown
		{`{"t":"text","text":"in","answer":"in"}`, ""},
		{`not json`, ""},
	} {
		if got := countdownAnswer([]byte(c.body)); got != c.want {
			t.Errorf("%s: %q, want %q", c.body, got, c.want)
		}
	}
}

func TestSmokeCountdownOf(t *testing.T) {
	for _, c := range []struct {
		body string
		want int
	}{
		{`{"t":"text","text":"go\n⏱ 2 min","countdown":{"duration_s":120,"line":8}}`, 120},
		{`{"t":"card","url":"https://example.com","countdown":{"duration_s":600}}`, 600},
		{`{"t":"text","text":"hi"}`, 0},
		{`{"t":"reaction","countdown":{"duration_s":120}}`, 0},
	} {
		if got := countdownOf([]byte(c.body)); got != c.want {
			t.Errorf("%s: %d, want %d", c.body, got, c.want)
		}
	}
}

// The countdown members ride beside the envelopes, and are absent from
// every other bundle (the friends' bundles are unchanged).
func TestSmokeBundleMembers(t *testing.T) {
	plain, _ := json.Marshal(api.Bundle{})
	if strings.Contains(string(plain), "countdown") {
		t.Fatalf("a bundle without countdown members has one: %s", plain)
	}
	b, _ := json.Marshal(api.Bundle{Countdown: map[string]any{"key": "k", "duration_s": 120}})
	var m map[string]json.RawMessage
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	if string(m["countdown"]) != `{"duration_s":120,"key":"k"}` || m["countdown_change"] != nil {
		t.Fatalf("members: %s", b)
	}
}

func TestSmokeServerAllowed(t *testing.T) {
	for s, want := range map[string]bool{
		"https://api.dev.plainbrowser.com":      true,
		"https://api.dev.plainbrowser.com/":     true,
		"http://127.0.0.1:8080":                 true,
		"https://api.plainbrowser.com":          false,
		"https://API.plainbrowser.com":          false,
		"https://api.dev.plainbrowser.com.evil": false,
		"http://api.dev.plainbrowser.com":       false,
		"https://example.com":                   false,
	} {
		if got := smokeServerAllowed(s); got != want {
			t.Errorf("%s: %v", s, got)
		}
	}
}
