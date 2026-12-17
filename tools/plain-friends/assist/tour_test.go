package assist

import "testing"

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

// A broad question gets the tour first; the rest of the dev help's search
// stays behind it, three articles in all.
func TestBroadQuestionGetsTheTour(t *testing.T) {
	h := devHelp(t)
	for _, q := range []string{"Nice what can you do?", "What features are there?", "¿Qué puedes hacer?"} {
		arts := h.Retrieve(q, "")
		if len(arts) == 0 || arts[0].ID != TourArticle || len(arts) > TopArticles {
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
