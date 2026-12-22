package assist

import (
	"context"
	"os"
	"strings"
	"testing"
)

// Every refusal of the model's reply carries its flag and the answer's
// metadata (never words); a flagged question carries its line; an answer sent
// carries the metadata only.
func TestOutcomeFlags(t *testing.T) {
	cases := []struct {
		name  string
		reply func(Request) (Reply, error)
		mod   func(string) (Moderation, error)
		flag  string
		cats  string
		sent  bool
	}{
		{"refusal", func(Request) (Reply, error) { return Reply{}, ErrRefused }, nil, FlagRefusal, "", false},
		{"malformed", func(Request) (Reply, error) { return Reply{}, &malformedError{why: "x"} }, nil, FlagMalformed, "", false},
		{"checks", func(Request) (Reply, error) {
			return Reply{Kind: KindAnswer, Text: "Go to https://evil.example.com now."}, nil
		}, nil, FlagChecks, "", false},
		{"moderation reply", nil, func(text string) (Moderation, error) {
			if strings.Contains(text, "Favorites") {
				return Moderation{Flagged: true, Categories: []string{"hate"}}, nil
			}
			return Moderation{}, nil
		}, FlagModerationReply, "hate", false},
		{"moderation question", nil, func(text string) (Moderation, error) {
			if strings.Contains(text, "favorites") {
				return Moderation{Flagged: true, Categories: []string{"harassment"}}, nil
			}
			return Moderation{}, nil
		}, FlagModerationQuestion + LineReportBlock, "harassment", true},
		{"sent", nil, nil, "", "", true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{reply: tc.reply}
			if f.reply == nil {
				f.reply = func(Request) (Reply, error) { return Reply{Kind: KindAnswer, Text: "They're in Favorites."}, nil }
			}
			s := newService(t, f, c, func(cfg *Config) {
				if tc.mod != nil {
					cfg.Moderator = &fakeModerator{flag: tc.mod}
				}
			})
			consent(t, s, "acct-1", 1)
			out, err := s.Handle(context.Background(), question(c, "acct-1", "where are my favorites"))
			if err != nil {
				t.Fatal(err)
			}
			if out.Send != tc.sent || !strings.HasPrefix(out.Flag, tc.flag) || (tc.flag == "") != (out.Flag == "") {
				t.Fatalf("sent %v flag %q, want %v %q", out.Send, out.Flag, tc.sent, tc.flag)
			}
			m := out.Meta
			if m == nil || m.Lang != "en" || m.Build != 2612091530 || m.Prompt != PromptHash() || len(m.Articles) == 0 ||
				strings.Join(m.Categories, ",") != tc.cats {
				t.Fatalf("meta %+v", m)
			}
		})
	}
}

// The "wrong" phrases: the shipped bundle's, English and Spanish, and the
// defaults for a bundle without them.
func TestSaysWrong(t *testing.T) {
	data, err := os.ReadFile("../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	h, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	if len(h.Phrases[PhraseWrong]["en"]) == 0 || len(h.Phrases[PhraseWrong]["es"]) == 0 {
		t.Fatal("the bundle has no wrong phrases")
	}
	for _, src := range []struct {
		name string
		h    *Help
	}{{"bundle", h}, {"defaults", seedHelp(t)}} {
		s := &Service{cfg: Config{Help: SeedSource{H: src.h}}}
		for text, want := range map[string]bool{
			"That's wrong, there's no such button": true,
			"thats WRONG":                          true,
			"not what I asked":                     true,
			"Eso no es":                            true,
			"no funciona así":                      true,
			"where are my favorites":               false,
			"thanks!":                              false,
			"the wrong tab opened":                 false,
			"no funciona":                          false,
		} {
			if got := s.SaysWrong(2612091530, text); got != want {
				t.Errorf("%s: SaysWrong(%q) = %v", src.name, text, got)
			}
		}
	}
}
