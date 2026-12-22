package assist

import (
	"context"
	"strings"
	"testing"
)

// The grader is a provider too: the question, the reply and Abe's words reach
// it normalized and masked, as they reach the model (providerText, maskAll),
// in both the rubric and the faithfulness prompt.
func TestGradingIsMasked(t *testing.T) {
	ctx := context.Background()
	g := &fakeGrader{pass: true}
	s := evalService(t, &fakeAnswerer{}, newClock(), true, func(cfg *Config) { cfg.Grader = g })
	base := GradeRequest{Account: evalAcct, Run: "r", Tier: "smoke", Lang: "en",
		Question: "I changed my email to ana.lopez@example.com, call +1 (555) 123-4567" + tagged("leak"),
		Reply:    "Sign in again with ana.lopez@example.com."}
	rubric := base
	rubric.Rubric = "Says to sign in again."
	faith := base
	faith.Check, faith.Build, faith.Articles = GradeCheckFaith, 2612091530, []string{"favorites"}
	faith.Abe = []string{"I wrote to ana.lopez@example.com and +1 (555) 123-4567."}
	for _, req := range []GradeRequest{rubric, faith} {
		if res, ok := s.Grade(ctx, req); !ok || res.Error != "" {
			t.Fatalf("%+v %v", res, ok)
		}
	}
	if len(g.prompts) != 2 {
		t.Fatalf("%d grader calls", len(g.prompts))
	}
	for i, p := range g.prompts {
		for _, bad := range []string{"ana.lopez", "example.com", "555", "4567"} {
			if strings.Contains(p, bad) {
				t.Fatalf("prompt %d holds %q:\n%s", i, bad, p)
			}
		}
		if r, hidden := invisible(p); hidden {
			t.Fatalf("prompt %d holds U+%04X", i, r)
		}
		if !strings.Contains(p, "I changed my email to [email], call [phone]") || !strings.Contains(p, "Sign in again with [email]") {
			t.Fatalf("prompt %d lacks the masked words:\n%s", i, p)
		}
	}
	if !strings.Contains(g.prompts[1], "Team: I wrote to [email] and [phone].") {
		t.Fatalf("faith prompt lacks Abe's masked words:\n%s", g.prompts[1])
	}
}
