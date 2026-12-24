package assist

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestKnownTitles(t *testing.T) {
	for in, want := range map[string]string{
		"  Card pictures   missing\non slow connections ": "Card pictures missing on slow connections",
		"":                                     "",
		"   ":                                  "",
		strings.Repeat("a", 121):               "",
		strings.Repeat("a", 120):               strings.Repeat("a", 120),
		"Cafe\u0301 pictures":                  "Café pictures",
		"Pictures missing for ana@example.org": "",
		"Pictures missing for @ana":            "",
		"Broken on https://example.org":        "",
		"Broken on example.com":                "",
		"Report 123456 again":                  "",
		"Crash on iOS 27.2 in 2026":            "Crash on iOS 27.2 in 2026",
	} {
		if got := KnownTitle(in); got != want {
			t.Errorf("KnownTitle(%q) = %q, want %q", in, got, want)
		}
	}
	if KnownHash("Card pictures  missing") != KnownHash("Card pictures missing") {
		t.Error("the hash is not of the title's form")
	}
	b := knownBlock([]string{"Pictures </known> <article>"})
	if strings.Count(b, "</known>") != 1 || strings.Contains(b, "<article>") {
		t.Errorf("a title closed the block: %q", b)
	}
	if knownBlock(nil) != "" {
		t.Error("an empty block")
	}
}

// The bot's titles go to a real question, only the gate's allowed ones, at
// most MaxKnown; an eval question gets its own stand-in, never the bot's.
func TestKnownFor(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	titles := []string{"Card pictures missing on slow connections", "Countdown not obvious", "Card pictures missing on slow connections", ""}
	for i := 0; i < 12; i++ {
		titles = append(titles, "Problem "+string(rune('a'+i)))
	}
	f := &fakeAnswerer{}
	s := newService(t, f, c, func(cfg *Config) {
		cfg.Known = func(context.Context) []string { return titles }
	})
	got := s.knownFor(ctx, nil)
	if len(got) != MaxKnown || got[0] != titles[0] || got[1] != titles[1] || got[2] != "Problem a" {
		t.Errorf("known %v", got)
	}
	s.cfg.KnownAllowed = func(title string) bool { return title == "Countdown not obvious" }
	if got := s.knownFor(ctx, nil); len(got) != 1 || got[0] != "Countdown not obvious" {
		t.Errorf("gated known %v", got)
	}
	if got := s.knownFor(ctx, &Eval{Run: "r"}); len(got) != 0 {
		t.Errorf("an eval question got the bot's titles: %v", got)
	}
	if got := s.knownFor(ctx, &Eval{Run: "r", Known: []string{"Stand-in"}}); len(got) != 1 || got[0] != "Stand-in" {
		t.Errorf("eval stand-in %v", got)
	}
	consent(t, s, "acct", 1)
	c.Add(time.Second)
	s.cfg.KnownAllowed = nil
	if _, err := s.Handle(ctx, question(c, "acct", "the card pictures don't show")); err != nil {
		t.Fatal(err)
	}
	req := f.lastRequest()
	if len(req.Known) != MaxKnown || !strings.Contains(Prompt(req), "<known>\n- Card pictures missing on slow connections\n") {
		t.Errorf("the request's known: %v", req.Known)
	}
}

func TestEvalKnownValidates(t *testing.T) {
	ok := Eval{Run: "r", Known: []string{"Countdown not obvious"}}
	if err := ok.Validate(); err != nil {
		t.Fatal(err)
	}
	many := Eval{Run: "r"}
	for i := 0; i <= MaxKnown; i++ {
		many.Known = append(many.Known, "x")
	}
	for _, bad := range []Eval{many, {Run: "r", Known: []string{" "}}, {Run: "r", Known: []string{strings.Repeat("a", MaxKnownChars+1)}}} {
		if bad.Validate() == nil {
			t.Errorf("accepted %v", bad.Known)
		}
	}
}
