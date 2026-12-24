package main

import (
	"context"
	"os"
	"testing"
)

// The pinned posts' cards as they read today (network; set
// PLAIN_FRIENDS_LIVE_CARDS=1). Every post keeps its author; the log shows
// which ones bring a picture.
func TestLiveCards(t *testing.T) {
	if os.Getenv("PLAIN_FRIENDS_LIVE_CARDS") == "" {
		t.Skip("network")
	}
	for _, p := range posts {
		c := buildCard(context.Background(), p, t.Logf)
		if c.Members["author"] == nil {
			t.Errorf("%s: no author", p.URL)
		}
		t.Logf("%s: picture %dx%d (%d B), thumb %d B, %v", p.URL, c.W, c.H, len(c.JPEG), len(thumbOf(c.JPEG)), c.Members)
	}
}

func TestPutCleansAndCuts(t *testing.T) {
	m := map[string]any{}
	put(m, "a", "  one‮  two\n\tthree ", 100)
	if m["a"] != "one two three" {
		t.Fatalf("%q", m["a"])
	}
	put(m, "b", "abcdef", 4)
	if m["b"] != "abc…" {
		t.Fatalf("%q", m["b"])
	}
	put(m, "c", "   ", 4)
	if _, ok := m["c"]; ok {
		t.Fatal("empty kept")
	}
}
