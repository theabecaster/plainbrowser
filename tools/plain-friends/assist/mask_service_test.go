package assist

import (
	"context"
	"strings"
	"testing"
)

// Personal data never leaves for a provider: the email address and phone
// number in the question, the earlier turns and Abe's words reach the model,
// the moderation and the stored thread as "[email]" and "[phone]", and the
// versions stay as typed (OWASP LLM02; docs/decisions.md, "Personal data is
// masked").
func TestPersonalDataIsMaskedBeforeTheProvider(t *testing.T) {
	const (
		email = "ana.lopez@example.com"
		phone = "+1 (555) 123-4567"
	)
	c := newClock()
	f := &fakeAnswerer{}
	m := &fakeModerator{}
	s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
	consent(t, s, evalAcct, 1)
	ctx := context.Background()

	// A stored turn first, through the production path.
	out, err := s.Handle(ctx, question(c, evalAcct, "my email is "+email+", how do i sign out on Plain 1.3"))
	if err != nil || !out.Send {
		t.Fatalf("%+v %v", out, err)
	}
	// Then a question with a phone number, an earlier turn with an address,
	// and Abe's words with both (an eval's scripted thread).
	ev := &Eval{Run: "r", History: [][2]string{{"write to me at " + email, "Sure."}},
		Abe: []string{"I wrote to " + email + " and " + phone + "."}}
	q := evalQ(c, evalAcct, "call me at "+phone+" about iOS 27.2 and build 2612101200", ev)
	if _, err := s.Handle(ctx, q); err != nil {
		t.Fatal(err)
	}
	f.mu.Lock()
	reqs := append([]Request{}, f.reqs...)
	f.mu.Unlock()
	if len(reqs) != 2 {
		t.Fatalf("%d calls", len(reqs))
	}
	var sent []string
	for _, r := range reqs {
		sent = append(sent, Prompt(r))
	}
	m.mu.Lock()
	sent = append(sent, m.texts...)
	m.mu.Unlock()
	rows, err := s.db.Query(`SELECT text FROM assist_turns`)
	if err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
		var text string
		rows.Scan(&text)
		sent = append(sent, text)
	}
	rows.Close()
	all := strings.Join(sent, "\n---\n")
	for _, bad := range []string{email, "ana.lopez", "555", "123-4567"} {
		if strings.Contains(all, bad) {
			t.Fatalf("%q left for the provider or the thread:\n%s", bad, all)
		}
	}
	first, second := Prompt(reqs[0]), Prompt(reqs[1])
	for _, want := range []string{"my email is [email], how do i sign out on Plain 1.3"} {
		if !strings.Contains(first, want) {
			t.Fatalf("first prompt lacks %q:\n%s", want, first)
		}
	}
	for _, want := range []string{"call me at [phone] about iOS 27.2 and build 2612101200", "write to me at [email]", "I wrote to [email] and [phone]."} {
		if !strings.Contains(second, want) {
			t.Fatalf("second prompt lacks %q:\n%s", want, second)
		}
	}
}
