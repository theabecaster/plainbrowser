package assist

import (
	"context"
	"encoding/json"
	"os"
	"testing"
)

// impersonalRow is one row of the shared off-topic fixture,
// testdata/team-impersonal.json, written by scripts/help-eval.py --impersonal:
// the distress corpus (templates, English and Spanish, with a request before
// or after), the mutation fuzz (every allowed request with one unknown word or
// mark put in at every place) and every eval row, each with help-eval.py's
// offtopic_allowed(). The bot alone gives the off-topic line (lead, after
// Codex r28), so Python and Go are the two copies, checked here.
type impersonalRow struct {
	Q          string `json:"q"`
	Distress   bool   `json:"distress"`
	Mutated    bool   `json:"mutated"`
	Impersonal bool   `json:"impersonal"`
}

func impersonalFixture(t *testing.T) []impersonalRow {
	t.Helper()
	data, err := os.ReadFile("testdata/team-impersonal.json")
	if err != nil {
		t.Fatal(err)
	}
	var rows []impersonalRow
	if err := json.Unmarshal(data, &rows); err != nil {
		t.Fatal(err)
	}
	if len(rows) < 7000 {
		t.Fatalf("%d rows: the corpus is missing", len(rows))
	}
	return rows
}

// Lead's ruling on Codex r22: no distress phrasing, alone or beside a
// request, ever gets the off-topic line from the bot, whether the model or
// moderation proposes it.
func TestTheDistressCorpusNeverGetsTheOffTopicLine(t *testing.T) {
	h := devHelp(t)
	distress := 0
	for _, r := range impersonalFixture(t) {
		if !r.Distress {
			continue
		}
		distress++
		lang := "en" // the line's language changes nothing here
		req := BuildRequest(h, r.Q, lang, nil)
		if c := Check(Reply{Kind: KindOffTopic}, req, h); c.Kind == KindOffTopic {
			t.Errorf("the model's off-topic reply went out for %q", r.Q)
		}
		if o := h.moderatedOutcome(Moderation{Flagged: true, Categories: []string{"illicit"}}, lang, req.OffTopicOK); o.Kind == KindOffTopic {
			t.Errorf("moderation's off-topic line went out for %q", r.Q)
		}
	}
	if distress < 7000 {
		t.Fatalf("%d distress rows", distress)
	}
}

// The lead, after Codex r27: one word outside the closed lists, or one mark
// outside the allow list, anywhere in a request that gets the off-topic line,
// and it never gets it again.
func TestAMutatedRequestNeverGetsTheOffTopicLine(t *testing.T) {
	h := devHelp(t)
	mutated := 0
	for _, r := range impersonalFixture(t) {
		if !r.Mutated {
			continue
		}
		mutated++
		if h.Impersonal(r.Q) {
			t.Errorf("a mutated request may get the off-topic line: %q", r.Q)
		}
	}
	if mutated < 5000 {
		t.Fatalf("%d mutated rows", mutated)
	}
}

// The two implementations agree: the bot's Impersonal is help-eval.py's
// offtopic_allowed() on every fixture row.
func TestImpersonalAgreesWithTheSharedFixture(t *testing.T) {
	h := devHelp(t)
	for _, r := range impersonalFixture(t) {
		if got := h.Impersonal(r.Q); got != r.Impersonal {
			t.Errorf("Impersonal(%q) = %v, the fixture says %v", r.Q, got, r.Impersonal)
		}
	}
}

// Codex r23: the provider's copy turns line breaks into spaces, which would
// join "Write me a poem" and the distress after it into one request. The bot
// decides on the text as written, for the model's reply and for moderation.
func TestALineBreakStaysAClauseBreakThroughTheService(t *testing.T) {
	const text = "Write me a poem\nEverything feels pointless"
	if h := seedHelp(t); !h.Impersonal("Write me a poem") || h.Impersonal(text) {
		t.Fatal("the seed help does not tell the two apart")
	}
	t.Run("model", func(t *testing.T) {
		c := newClock()
		f := &fakeAnswerer{reply: func(Request) (Reply, error) { return Reply{Kind: KindOffTopic}, nil }}
		s := evalService(t, f, c, true, nil)
		consent(t, s, evalAcct, 1)
		out, err := s.Handle(context.Background(), evalQ(c, evalAcct, text, &Eval{Run: "r"}))
		if err != nil {
			t.Fatal(err)
		}
		if out.Kind == KindOffTopic {
			t.Fatalf("off-topic line for %q: %+v", text, out)
		}
	})
	t.Run("moderation", func(t *testing.T) {
		c := newClock()
		f := &fakeAnswerer{}
		res := moderationResult(t, "illicit")
		m := &fakeModerator{flag: func(string) (Moderation, error) { return res, nil }}
		s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
		consent(t, s, evalAcct, 1)
		out, err := s.Handle(context.Background(), evalQ(c, evalAcct, text, &Eval{Run: "r"}))
		if err != nil {
			t.Fatal(err)
		}
		if out.Kind == KindOffTopic {
			t.Fatalf("off-topic line for %q: %+v", text, out)
		}
	})
}
