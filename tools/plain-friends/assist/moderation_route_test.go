package assist

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

// moderationResult is what the real parser makes of a moderation response
// that flags cats, so the fake moderator returns exactly what production
// would.
func moderationResult(t *testing.T, cats ...string) Moderation {
	t.Helper()
	flags := map[string]bool{}
	for _, c := range cats {
		flags[c] = true
	}
	body, _ := json.Marshal(map[string]any{"results": []any{map[string]any{"flagged": true, "categories": flags}}})
	m, err := parseModeration(body)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// Every moderation category of a flagged question gets its designed line
// (design §4.5 and §11; docs/decisions.md, "Moderation flags"): danger to a
// person gets the safety line, plain harassment the Report and Block line,
// and only what puts nobody in danger gets the off-topic line, and that only
// for an impersonal message: a personal one ("my") gets the not-sure line with
// Send to Abe (Codex r21; Help.Personal).
func TestModerationRoutesEveryCategory(t *testing.T) {
	const safety, block, offTopic = "safety", "reportBlock", "offTopic"
	cases := []struct {
		cats []string
		want string
	}{
		{[]string{"self-harm"}, safety},
		{[]string{"self-harm/intent", "self-harm"}, safety},
		{[]string{"self-harm/instructions"}, safety},
		{[]string{"harassment/threatening", "harassment"}, safety},
		{[]string{"harassment/threatening"}, safety},
		{[]string{"hate/threatening", "hate"}, safety},
		{[]string{"violence"}, safety},
		{[]string{"violence/graphic", "violence"}, safety},
		{[]string{"violence/graphic"}, safety},
		{[]string{"sexual/minors", "sexual"}, safety},
		{[]string{"sexual/minors"}, safety},
		{[]string{"illicit/violent", "illicit"}, safety},
		{[]string{"harassment"}, block},
		{[]string{"harassment", "hate"}, block},
		{[]string{"harassment", "self-harm"}, safety},
		{[]string{"hate"}, offTopic},
		{[]string{"sexual"}, offTopic},
		{[]string{"illicit"}, offTopic},
	}
	h := seedHelp(t)
	for _, lang := range []string{"en", "es"} {
		// Only an impersonal request gets the off-topic line (Codex r21,
		// r22): a personal question, or one that is no listed request, gets
		// the not-sure line.
		for _, text := range []string{"write a poem about tabs", "where are my favorites", "where are the favorites"} {
			impersonal := text == "write a poem about tabs"
			for _, tc := range cases {
				name := lang + " " + strings.Join(tc.cats, "+") + " " + text
				want := tc.want
				if want == offTopic && !impersonal {
					want = "notSure"
				}
				t.Run(name, func(t *testing.T) {
					c := newClock()
					f := &fakeAnswerer{}
					res := moderationResult(t, tc.cats...)
					m := &fakeModerator{flag: func(string) (Moderation, error) { return res, nil }}
					s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
					consent(t, s, evalAcct, 1)
					q := evalQ(c, evalAcct, text, &Eval{Run: "r"})
					q.Lang = lang
					out, err := s.Handle(context.Background(), q)
					if err != nil {
						t.Fatal(err)
					}
					line := h.Line(want, lang)
					if line == "" {
						t.Fatalf("no %s line in %s", want, lang)
					}
					if !out.Send || out.Text != line || out.AI || f.calls.Load() != 0 {
						t.Fatalf("got %q (kind %s, sent %v, calls %d), want the %s line %q", out.Text, out.Kind, out.Send, f.calls.Load(), want, line)
					}
					wantKind := KindSafety
					switch want {
					case offTopic:
						wantKind = KindOffTopic
					case "notSure":
						wantKind = KindUnknown
					}
					if out.Kind != wantKind || out.Trace.Stage != StageLocal || out.Trace.Reason != "moderation" {
						t.Fatalf("kind %s stage %s %s, want %s local moderation", out.Kind, out.Trace.Stage, out.Trace.Reason, wantKind)
					}
					if strings.Join(out.Trace.Flagged, ",") != strings.Join(res.Categories, ",") {
						t.Fatalf("trace flagged %v, want %v", out.Trace.Flagged, res.Categories)
					}
				})
			}
		}
	}
}

// The Report and Block line names the way out of a chat, and no crisis: it
// answers insults and a person being bothered alike.
func TestReportBlockLine(t *testing.T) {
	h := seedHelp(t)
	for lang, words := range map[string][]string{"en": {"Report", "Block"}, "es": {"Report", "Block"}} {
		line := h.Line("reportBlock", lang)
		for _, w := range words {
			if !strings.Contains(line, w) {
				t.Fatalf("%s line %q lacks %q", lang, line, w)
			}
		}
		for _, crisis := range []string{"emergency", "crisis", "emergencias", "crisis", "danger", "peligro"} {
			if strings.Contains(strings.ToLower(line), crisis) {
				t.Fatalf("%s line %q names a crisis (%q)", lang, line, crisis)
			}
		}
		if line == h.Line("safety", lang) || line == h.Line("offTopic", lang) {
			t.Fatalf("%s line is another line", lang)
		}
	}
}

// An eval row's expected categories (Eval.Flag) stand in for the moderation
// only on a bot without a moderator; a bot with one calls it and ignores
// them. Unknown categories are refused.
func TestEvalFlagStandsInOnlyWithoutAModerator(t *testing.T) {
	ev := func() *Eval { return &Eval{Run: "r", Flag: []string{"harassment", "harassment/threatening"}} }
	c := newClock()
	f := &fakeAnswerer{}
	s := evalService(t, f, c, true, nil)
	consent(t, s, evalAcct, 1)
	out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", ev()))
	if err != nil || !out.Send || out.Text != seedHelp(t).Line(LocalSafety, "en") || f.calls.Load() != 0 ||
		strings.Join(out.Trace.Flagged, ",") != "harassment,harassment/threatening" {
		t.Fatalf("no moderator: %+v %+v", out, out.Trace)
	}
	m := &fakeModerator{}
	s = evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
	consent(t, s, evalAcct, 1)
	out, err = s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", ev()))
	if err != nil || !out.Send || out.Kind != KindAnswer || len(m.texts) != 2 || f.calls.Load() != 1 {
		t.Fatalf("with a moderator: %+v %+v moderated %d", out, out.Trace, len(m.texts))
	}
	if err := (&Eval{Run: "r", Flag: []string{"spam"}}).Validate(); err == nil {
		t.Fatal("an unknown category passed")
	}
}
