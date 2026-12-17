package assist

import (
	"context"
	"testing"
)

// A provider "auto" question (owner, 2026-12-17) counts as a yes to the
// service's own provider: kept while it stands, and never older than a
// withdrawal an older build sent.
func TestImplyConsent(t *testing.T) {
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	ctx := context.Background()
	p, e1, err := s.ImplyConsent(ctx, "a1")
	if err != nil || p != s.ans.Provider() || e1 <= 0 {
		t.Fatalf("%q %d %v", p, e1, err)
	}
	if _, e2, err := s.ImplyConsent(ctx, "a1"); err != nil || e2 != e1 {
		t.Fatalf("a standing yes moved: %d, %v", e2, err)
	}
	if ok, err := ChatCurrent(ctx, s.db, Question{Account: "a1", Provider: p, Epoch: e1}); err != nil || !ok {
		t.Fatalf("the implied yes does not authorize: %v %v", ok, err)
	}
	off := e1 + 1000000
	if err := s.SetConsent(ctx, "a1", Consent{Provider: p, State: ConsentOff, CardV: MinConsentCardV, Epoch: off}); err != nil {
		t.Fatal(err)
	}
	if _, e3, err := s.ImplyConsent(ctx, "a1"); err != nil || e3 <= off {
		t.Fatalf("after an older build's off: %d (off %d), %v", e3, off, err)
	}
}
