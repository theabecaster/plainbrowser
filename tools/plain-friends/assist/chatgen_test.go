package assist

import (
	"context"
	"testing"
)

// A delete of the chat (ForgetChatTx) moves the generation on: a question
// taken before it is no longer current for the core's check or for a
// reservation, one taken after it is; consent stays; the value is never the
// one before.
func TestChatGenerationFencesADeletedChat(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	consent(t, s, "acct", 1)
	before, err := ChatGen(ctx, s.db, "acct")
	if err != nil || before != 0 {
		t.Fatalf("a new chat's generation %d (%v)", before, err)
	}
	old := question(c, "acct", "q")
	old.Epoch, old.Gen = 1, before
	seen := map[int64]bool{before: true}
	for range 5 {
		if err := s.ForgetChat(ctx, "acct"); err != nil {
			t.Fatal(err)
		}
		g, err := ChatGen(ctx, s.db, "acct")
		if err != nil || seen[g] {
			t.Fatalf("generation %d repeats (%v)", g, err)
		}
		seen[g] = true
	}
	if ok, err := ChatCurrent(ctx, s.db, old); ok || err != nil {
		t.Fatalf("a question from before the delete is current (%v)", err)
	}
	req := BuildRequest(seedHelp(t), "where are my favorites", "en", nil)
	if id, _, capped, err := s.reserve(ctx, old, nil, req, c.Now()); err != nil || id != 0 || capped != capConsent {
		t.Fatalf("reserved %d for a question from before the delete (%s, %v)", id, capped, err)
	}
	now := old
	now.Gen, _ = ChatGen(ctx, s.db, "acct")
	if ok, err := ChatCurrent(ctx, s.db, now); !ok || err != nil {
		t.Fatalf("a question after the delete is not current (%v)", err)
	}
	if id, _, _, err := s.reserve(ctx, now, nil, req, c.Now()); err != nil || id == 0 {
		t.Fatalf("a question after the delete was not reserved (%v)", err)
	}
	// No consent row: generation 0, nothing to fence, nothing current.
	if g, err := ChatGen(ctx, s.db, "nobody"); g != 0 || err != nil {
		t.Fatalf("no consent: %d %v", g, err)
	}
	if err := s.ForgetChat(ctx, "nobody"); err != nil {
		t.Fatal(err)
	}
}

// A table made before the generation gets the column, rows kept, at 0.
func TestChatGenerationColumnAddedToAnOldTable(t *testing.T) {
	db := openDB(t)
	if _, err := db.Exec(`CREATE TABLE assist_consent (account TEXT PRIMARY KEY, provider TEXT NOT NULL, state TEXT NOT NULL,
		card_v INTEGER NOT NULL, epoch INTEGER NOT NULL, at INTEGER NOT NULL, withdrawn_epoch INTEGER NOT NULL DEFAULT 0)`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO assist_consent VALUES ('acct', 'openai', 'yes', 1, 1, 0, 0)`); err != nil {
		t.Fatal(err)
	}
	c := newClock()
	if _, err := New(db, Config{Answerer: &fakeAnswerer{}, Logf: func(string, ...any) {}}, c.Now); err != nil {
		t.Fatal(err)
	}
	if g, err := ChatGen(context.Background(), db, "acct"); g != 0 || err != nil {
		t.Fatalf("%d %v", g, err)
	}
}
