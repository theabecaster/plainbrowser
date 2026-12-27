package assist

import (
	"context"
	"errors"
	"testing"
)

// A provider "auto" question passes only under the account's own current
// yes (team-ai-consent, 2026-12-20): ImplyConsent never writes one. A yes
// implied in the AI-only days (card 2) still counts (owner: people who
// already talked to it are allowed), and a no or an off stops it.
func TestImplyConsentNeedsARealYes(t *testing.T) {
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	ctx := context.Background()
	p := s.ans.Provider()
	state := func(want string) {
		t.Helper()
		if got, _, err := s.ConsentState(ctx, "a1"); err != nil || got != want {
			t.Fatalf("state %q, want %q (%v)", got, want, err)
		}
	}
	if _, _, err := s.ImplyConsent(ctx, "a1"); !errors.Is(err, ErrNoConsent) {
		t.Fatalf("no record: %v", err)
	}
	var n int
	s.db.QueryRowContext(ctx, `SELECT count(*) FROM assist_consent`).Scan(&n)
	if n != 0 {
		t.Fatal("ImplyConsent wrote a record")
	}
	state("none")
	// The implied yes the AI-only days wrote (card 2).
	if _, err := s.db.ExecContext(ctx, `INSERT INTO assist_consent (account, provider, state, card_v, epoch, at, withdrawn_epoch) VALUES ('a1', ?, 'yes', 2, 5, 0, 0)`, p); err != nil {
		t.Fatal(err)
	}
	if got, e, err := s.ImplyConsent(ctx, "a1"); err != nil || got != p || e != 5 {
		t.Fatalf("an implied yes no longer counts: %q %d %v", got, e, err)
	}
	state("yes")
	if err := s.SetConsent(ctx, "a1", Consent{Provider: p, State: ConsentYes, CardV: MinConsentCardV, Epoch: 10}); err != nil {
		t.Fatal(err)
	}
	if got, e, err := s.ImplyConsent(ctx, "a1"); err != nil || got != p || e != 10 {
		t.Fatalf("a real yes: %q %d %v", got, e, err)
	}
	state("yes")
	if ok, err := ChatCurrent(ctx, s.db, Question{Account: "a1", Provider: p, Epoch: 10}); err != nil || !ok {
		t.Fatalf("the yes does not authorize: %v %v", ok, err)
	}
	if err := s.SetConsent(ctx, "a1", Consent{Provider: p, State: ConsentOff, CardV: MinConsentCardV, Epoch: 11}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.ImplyConsent(ctx, "a1"); !errors.Is(err, ErrNoConsent) {
		t.Fatalf("after an off: %v", err)
	}
	state("off")
	if s.OwnProvider() != p {
		t.Fatal("OwnProvider")
	}
}
