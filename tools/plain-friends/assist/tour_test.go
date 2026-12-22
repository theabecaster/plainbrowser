package assist

import (
	"strings"
	"testing"
	"unicode/utf8"
)

// The owner's own turns (2026-12-17) are broad; a question about one thing,
// or about what is new, is not.
func TestBroadQuestion(t *testing.T) {
	for _, c := range []struct {
		q, prev string
		want    bool
	}{
		{"Nice what can you do?", "", true},
		{"How do I use it?", "", true},
		{"Idk what can it be used for", "", true},
		{"What features are there?", "", true},
		{"what is plain", "", true},
		{"¿Qué puedes hacer?", "", true},
		{"ni idea, ¿para qué sirve?", "", true},
		{"¿Qué funciones tiene?", "", true},
		{"How do I use it?", "how do i turn on reader", false},
		{"How do I use it?", "Nice what can you do?", true},
		{"What can you do for me?", "", true},
		{"What are the features?", "", true},
		{"What does this app do?", "", true},
		{"¿Qué puedo hacer con Plain?", "", true},
		{"what is it for", "how do i turn on reader", false},
		{"¿para qué sirve?", "como activo reader", false},
		{"what can it do", "where is listen to page", false},
		{"what are the new features", "", false},
		{"what features does reader have", "", false},
		{"what can i do with the page im on", "", false},
		{"what can you do about the ads on this site", "", false},
		{"¿para qué sirve Listen to Page?", "", false},
	} {
		if got := BroadQuestion(c.q, c.prev); got != c.want {
			t.Errorf("%q after %q: %v, want %v", c.q, c.prev, got, c.want)
		}
	}
}

// A broad question gets the tour article alone.
func TestBroadQuestionGetsTheTour(t *testing.T) {
	h := devHelp(t)
	for _, q := range []string{"Nice what can you do?", "What features are there?", "¿Qué puedes hacer?"} {
		arts := h.Retrieve(q, "")
		if len(arts) != 1 || arts[0].ID != TourArticle {
			t.Errorf("%q: %v", q, ids(arts))
		}
	}
	if arts := h.Retrieve("how do i turn on reader", ""); len(arts) > 0 && arts[0].ID == TourArticle {
		t.Errorf("a specific question got the tour: %v", ids(arts))
	}
}

func ids(arts []HelpArticle) []string {
	var out []string
	for _, a := range arts {
		out = append(out, a.ID)
	}
	return out
}

// Never two questions back in a row, and never one on a broad question: the
// fixed not-sure line goes instead. A fixed line that ends in "?" (hello) is
// not a question back.
func TestNoSecondQuestionBack(t *testing.T) {
	h := devHelp(t)
	clarify := Reply{Kind: KindClarify, Text: "Do you mean Reader or Listen to Page?", Place: ""}
	notSure := h.Line("notSure", "en")
	broad := BuildRequest(h, "Nice what can you do?", "en", nil)
	if c := Check(clarify, broad, h); !c.Send || c.Text != notSure {
		t.Errorf("broad: %+v", c)
	}
	twice := BuildRequest(h, "the reading one", "en", []Turn{{Role: "user", Text: "how do i read articles"}, {Role: "assistant", Text: "Do you mean Reader or Reading List?"}})
	if c := Check(clarify, twice, h); !c.Send || c.Text != notSure {
		t.Errorf("twice: %+v", c)
	}
	afterHello := BuildRequest(h, "how do i read articles", "en", []Turn{{Role: "user", Text: "hi"}, {Role: "assistant", Text: h.Line("hello", "en")}})
	if c := Check(clarify, afterHello, h); !c.Send || c.Text != clarify.Text {
		t.Errorf("after hello: %+v", c)
	}
}

// GEN-254 (smoke-34, 2026-12-17): a tour that opens with a question back
// loses that question; the tour itself is sent.
func TestATourNeverOpensWithAQuestion(t *testing.T) {
	h := devHelp(t)
	text := "What would you like to use? I can help with tabs, Reader or Listen to Page, Messages and Site Comments, Favorites, Read Later, and privacy. Ask me about any of them."
	req := BuildRequest(h, "How do I use it?", "en", []Turn{{Role: "user", Text: "Nice what can you do?"}, {Role: "assistant", Text: "Plain's a fast, simple browser."}})
	c := Check(Reply{Kind: KindAnswer, Text: text}, req, h)
	want := "I can help with tabs, Reader or Listen to Page, Messages and Site Comments, Favorites, Read Later, and privacy. Ask me about any of them."
	if !c.Send || c.Text != want {
		t.Fatalf("%+v", c)
	}
	// Not a broad question: the reply stays as written.
	other := BuildRequest(h, "how do i turn on reader", "en", nil)
	if c := Check(Reply{Kind: KindAnswer, Text: "Want it now? Open More and tap Reader."}, other, h); c.Text != "Want it now? Open More and tap Reader." {
		t.Fatalf("a specific question's reply changed: %+v", c)
	}
}

// GEN-254 again (smoke-34, 2026-12-17): a tour without its invitation gets it.
func TestATourEndsWithItsInvitation(t *testing.T) {
	h := devHelp(t)
	req := BuildRequest(h, "How do I use it?", "en", []Turn{{Role: "user", Text: "Nice what can you do?"}, {Role: "assistant", Text: "Plain's a fast, simple browser."}})
	text := "Swipe the address bar sideways to switch tabs, or open More › All Tabs to see them. On an article, open More and tap Reader or Listen to Page; tap Messages in the bar to chat with friends."
	if c := Check(Reply{Kind: KindAnswer, Text: text}, req, h); !c.Send || c.Text != text+" Ask me about any of them." {
		t.Fatalf("%+v", c)
	}
	es := BuildRequest(h, "¿Qué puedes hacer?", "es", nil)
	if c := Check(Reply{Kind: KindAnswer, Text: "Abre More y toca Reader. Pregúntame por cualquiera de ellas."}, es, h); c.Text != "Abre More y toca Reader. Pregúntame por cualquiera de ellas." {
		t.Fatalf("an invitation already there was added again: %+v", c)
	}
}

// GEN-259-es (smoke-38, 2026-12-17): a Spanish tour may run to
// MaxSpanishTourChars; an English one keeps MaxReplyChars.
func TestASpanishTourMayRunLonger(t *testing.T) {
	h := devHelp(t)
	es := BuildRequest(h, "¿Qué funciones tiene?", "es", nil)
	text := strings.Repeat("Pestañas, Reader y Listen to Page, Messages y Site Comments. ", 6) + "Pregúntame por cualquiera de ellas."
	if n := utf8.RuneCountInString(text); n <= MaxReplyChars || n > MaxSpanishTourChars {
		t.Fatalf("test text is %d characters", n)
	}
	if c := Check(Reply{Kind: KindAnswer, Text: text}, es, h); !c.Send {
		t.Fatalf("a Spanish tour within %d went: %+v", MaxSpanishTourChars, c)
	}
	en := BuildRequest(h, "what features are there?", "en", nil)
	if c := Check(Reply{Kind: KindAnswer, Text: text}, en, h); c.Send {
		t.Fatalf("an English reply over %d was sent", MaxReplyChars)
	}
}
