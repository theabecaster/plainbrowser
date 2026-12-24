package assist

import (
	"context"
	"encoding/json"
	"os"
	"testing"
)

// consentCardFixture is docs/research/team-consent-card.json, shared with the
// phone's tests (FixedChoices.teamConsentCardVersion).
type consentCardFixture struct {
	Current int64 `json:"current"`
	Minimum int64 `json:"minimum"`
}

func readConsentCardFixture(t *testing.T) consentCardFixture {
	t.Helper()
	data, err := os.ReadFile("../../../docs/research/team-consent-card.json")
	if err != nil {
		t.Fatal(err)
	}
	var f consentCardFixture
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	return f
}

// The bot's minimum is the shared file's, and no newer than the card the
// phone shows.
func TestConsentCardMinimumMatchesTheSharedFile(t *testing.T) {
	f := readConsentCardFixture(t)
	if MinConsentCardV != f.Minimum || f.Minimum > f.Current {
		t.Fatalf("MinConsentCardV %d, file minimum %d current %d", MinConsentCardV, f.Minimum, f.Current)
	}
}

// Lead's ruling on Codex r22: a yes on a card older than the minimum never
// reaches the provider, even from a build that still shows that card; a yes
// on the current card does.
func TestAYesOnAnOlderCardNeverReachesTheProvider(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	old := Consent{Provider: ProviderOpenAI, State: ConsentYes, CardV: MinConsentCardV - 1, Epoch: 1}
	if err := s.SetConsent(ctx, "acct", old); err != nil {
		t.Fatal(err)
	}
	if ok, err := ConsentCurrent(ctx, s.db, "acct", ProviderOpenAI, 1); ok || err != nil {
		t.Fatalf("an older card's yes is current: %v %v", ok, err)
	}
	q := question(c, "acct", "where are my favorites")
	if ok, err := ChatCurrent(ctx, s.db, q); ok || err != nil {
		t.Fatalf("an older card's yes lets the chat go on: %v %v", ok, err)
	}
	if out, _ := s.Handle(ctx, q); out.AI || f.calls.Load() != 0 {
		t.Fatalf("an older card's yes reached the provider: %+v, %d calls", out, f.calls.Load())
	}
	consent(t, s, "acct", 2)
	c.Add(1)
	q2 := question(c, "acct", "where are my favorites")
	q2.ID, q2.Epoch = "q-2", 2
	if out, _ := s.Handle(ctx, q2); !out.AI || f.calls.Load() != 1 {
		t.Fatalf("the current card's yes did not reach the provider: %+v, %d calls", out, f.calls.Load())
	}
}
