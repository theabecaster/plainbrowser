package assist

import (
	"context"
	"testing"
	"time"
)

// Status reports the day's answer calls' p50 and p95 (provider latency
// spikes, 2026-12-17); embedding calls and calls with no time don't count.
func TestStatusReportsTheDaysCallLatency(t *testing.T) {
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	ctx := context.Background()
	at := c.Now().Unix()
	day, month := c.Now().UTC().Format("2006-01-02"), c.Now().UTC().Format("2006-01")
	for i := 1; i <= 20; i++ {
		if _, err := s.db.ExecContext(ctx, `INSERT INTO assist_calls (account, at, day, month, reserved_nusd, actual_nusd, model, ms) VALUES ('a', ?, ?, ?, 1, 1, 'm', ?)`, at, day, month, i*100); err != nil {
			t.Fatal(err)
		}
	}
	for _, row := range []struct {
		model string
		ms    int
	}{{EmbedModel, 99999}, {"m", 0}} {
		if _, err := s.db.ExecContext(ctx, `INSERT INTO assist_calls (account, at, day, month, reserved_nusd, actual_nusd, model, ms) VALUES ('a', ?, ?, ?, 1, 1, ?, ?)`, at, day, month, row.model, row.ms); err != nil {
			t.Fatal(err)
		}
	}
	st, err := s.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if st.ModelMsP50Today != 1000 || st.ModelMsP95Today != 1900 {
		t.Fatalf("p50 %d p95 %d, want 1000 1900", st.ModelMsP50Today, st.ModelMsP95Today)
	}
}

// An answer call's time lands in the day's latency.
func TestAnswerCallTimeIsKept(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{delay: 20 * time.Millisecond, reply: func(Request) (Reply, error) {
		return Reply{}, &RefusalError{Usage: Usage{In: 10}, Reason: "refusal"}
	}}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	if _, err := s.Handle(context.Background(), question(c, "acct", "an adult is sending messages to my child")); err != nil {
		t.Fatal(err)
	}
	st, err := s.Status(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.CallsToday != 1 || st.ModelMsP50Today < 20 || st.ModelMsP95Today < 20 {
		t.Fatalf("calls %d p50 %d p95 %d, want one call of at least 20 ms", st.CallsToday, st.ModelMsP50Today, st.ModelMsP95Today)
	}
}
