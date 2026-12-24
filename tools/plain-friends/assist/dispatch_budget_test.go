package assist

import (
	"context"
	"strings"
	"testing"
	"time"
)

// The answer's budget is checked again right before the model call: a
// question that had 3.4 s after its moderation but waited 0.9 s for a call
// slot has 2.5 s, under AnswerMinimum plus the reply's moderation slot. The
// model is not called, the reservation is taken back, and nothing is sent.
// With enough time after the wait, the call goes.
func TestAnswerBudgetIsCheckedAtDispatch(t *testing.T) {
	for _, tc := range []struct {
		name     string
		wait     time.Duration
		wantCall bool
	}{
		{"0.9 s slot wait", 900 * time.Millisecond, false},
		{"0.05 s slot wait", 50 * time.Millisecond, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			moderated := make(chan struct{}, 4)
			m := &fakeModerator{flag: func(text string) (Moderation, error) {
				if strings.Contains(text, "favorites") {
					moderated <- struct{}{}
				}
				return Moderation{}, nil
			}}
			s := newService(t, f, c, func(cfg *Config) { cfg.Moderator = m; cfg.MaxConcurrent = 1 })
			consent(t, s, "acct-1", 1)
			s.slots <- struct{}{} // another call holds the only slot
			q := question(c, "acct-1", "where are my favorites")
			q.Expires = c.Now().Add(3400 * time.Millisecond)
			type result struct {
				out Outcome
				err error
			}
			done := make(chan result, 1)
			go func() {
				out, err := s.Handle(context.Background(), q)
				done <- result{out, err}
			}()
			<-moderated
			// Past the check after moderation, waiting for the slot (well
			// inside SlotWait): the wait takes tc.wait on the question's clock.
			time.Sleep(200 * time.Millisecond)
			c.Add(tc.wait)
			<-s.slots
			r := <-done
			if r.err != nil {
				t.Fatal(r.err)
			}
			if got := f.calls.Load() == 1; got != tc.wantCall {
				t.Fatalf("model called %v, want %v", got, tc.wantCall)
			}
			var calls int
			s.db.QueryRow(`SELECT count(*) FROM assist_calls`).Scan(&calls)
			if tc.wantCall {
				if !r.out.Send || calls != 1 {
					t.Fatalf("sent %v, %d calls kept", r.out.Send, calls)
				}
				return
			}
			if r.out.Send || calls != 0 || countNames(t, s)[CountDeadline] != 1 {
				t.Fatalf("sent %v, %d reservations kept, counts %v", r.out.Send, calls, countNames(t, s))
			}
		})
	}
}
