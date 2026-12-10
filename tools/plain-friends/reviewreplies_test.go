package main

import (
	"testing"

	"plainbrowser.com/plain-friends/proto"
)

func body(t, text string) *proto.Body {
	b := &proto.Body{T: t}
	if text != "" {
		b.Text = &text
	}
	return b
}

func TestReviewKinds(t *testing.T) {
	edit := &proto.Body{T: "edit", Mode: "text"}
	cardFill := &proto.Body{T: "edit", Mode: "card_data"}
	cases := []struct {
		name   string
		b      *proto.Body
		class  uint8
		quoted bool
		want   string
	}{
		{"text", body("text", "hello there"), proto.ClassMessage, false, reviewWords.Tips[0]},
		{"link in text", body("text", "see https://example.com"), proto.ClassMessage, false, reviewWords.Link},
		{"card", body("card", ""), proto.ClassMessage, false, reviewWords.Card},
		{"photo", body("media", ""), proto.ClassMessage, false, reviewWords.Photo},
		{"file", body("file", ""), proto.ClassMessage, false, reviewWords.File},
		{"reply", body("text", "yes"), proto.ClassMessage, true, reviewWords.Reply},
		{"reply with a link", body("text", "https://example.com"), proto.ClassMessage, true, reviewWords.Reply},
		{"edit", edit, proto.ClassControl, false, reviewWords.Edit},
		{"card fill is not an edit", cardFill, proto.ClassControl, false, ""},
		{"unsend", &proto.Body{T: "unsend"}, proto.ClassControl, false, reviewWords.Unsend},
		{"unknown message kind", body("countdown", ""), proto.ClassMessage, false, reviewWords.Other},
		{"unknown control kind", body("future", ""), proto.ClassControl, false, ""},
		{"receipt", body("receipt", ""), proto.ClassControl, false, ""},
		{"typing", body("typing", ""), proto.ClassEphemeral, false, ""},
		{"group_meta", body("group_meta", ""), proto.ClassControl, false, ""},
	}
	for _, c := range cases {
		if got := reviewReplyLine(reviewKindOf(c.b, c.class, c.quoted), 0); got != c.want {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
	}
	if reviewKindOf(body("reaction", ""), proto.ClassMessage, false) != kindReaction {
		t.Error("a reaction is not its own kind")
	}
}

func TestReviewTipRotation(t *testing.T) {
	n := len(reviewWords.Tips)
	if n < 2 {
		t.Fatal("tips do not rotate")
	}
	seen := map[string]bool{}
	for i := 0; i < n; i++ {
		seen[reviewReplyLine(kindText, i)] = true
	}
	if len(seen) != n {
		t.Fatalf("%d different tips in %d answers", len(seen), n)
	}
	for i := 0; i < 3*n; i++ {
		if reviewReplyLine(kindText, i) != reviewReplyLine(kindText, i+n) {
			t.Fatalf("the order does not repeat at %d", i)
		}
	}
}

// Only plain English, no emoji, in every line a reviewer reads.
func TestReviewWordsAreWords(t *testing.T) {
	all := append([]string{reviewWords.Hello, reviewWords.Link, reviewWords.Card, reviewWords.Photo, reviewWords.File,
		reviewWords.Reply, reviewWords.Edit, reviewWords.Unsend, reviewWords.Other}, reviewWords.Tips...)
	for _, s := range all {
		if s == "" {
			t.Error("an empty line")
		}
		for _, r := range s {
			if r > 126 {
				t.Errorf("%q has a non-ASCII character", s)
				break
			}
		}
	}
	if len(reviewHello) != 1 {
		t.Errorf("the hello is %d lines, want 1", len(reviewHello))
	}
}

// The test friends keep their own words.
func TestTestFriendsKeepTheirWords(t *testing.T) {
	for _, n := range []string{"ana", "robin", "kai"} {
		p := persona(n)
		if len(p.Plain) == 0 || len(p.Link) == 0 || len(p.Group) == 0 {
			t.Errorf("%s lost its words", n)
		}
	}
	if persona("team").Display != "Plain Team" {
		t.Error("Plain Team's profile name changed")
	}
}
