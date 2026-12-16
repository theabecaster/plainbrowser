package assist

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// replyModerator answers the reply's calls in turn from outs (the question's
// call always passes), and runs before on each reply call.
type replyModerator struct {
	mu     sync.Mutex
	outs   []func() (Moderation, error)
	before func()
	calls  int
}

func (m *replyModerator) Moderate(_ context.Context, text string) (Moderation, error) {
	if strings.Contains(text, "favorites") && !strings.Contains(text, "Favorites") {
		return Moderation{}, nil // the question
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.before != nil {
		m.before()
	}
	i := m.calls
	m.calls++
	if i < len(m.outs) {
		return m.outs[i]()
	}
	return Moderation{}, nil
}

// The reply's moderation (lead, batch 5): up to ReplyModerationTry a try, one
// second try when the first failed and time is left, never after a flag; the
// rule "stop when moderation fails" stays; every call that did not pass is in
// the trace by kind.
func TestReplyModerationTriesOnceMore(t *testing.T) {
	timeout := func() (Moderation, error) { return Moderation{}, context.DeadlineExceeded }
	down := func() (Moderation, error) { return Moderation{}, errors.New("503") }
	pass := func() (Moderation, error) { return Moderation{}, nil }
	illicit := func() (Moderation, error) { return Moderation{Flagged: true, Categories: []string{"illicit"}}, nil }
	for _, x := range []struct {
		name  string
		outs  []func() (Moderation, error)
		late  bool // each reply call takes the rest of the deadline
		send  bool
		calls int
		trace string
	}{
		{"a timeout, then a pass: sent", []func() (Moderation, error){timeout, pass}, false, true, 2, "out:timeout"},
		{"an error, then a flag: stopped", []func() (Moderation, error){down, illicit}, false, false, 2, "out:error,out:flagged:illicit"},
		{"two failures: stopped", []func() (Moderation, error){down, timeout}, false, false, 2, "out:error,out:timeout"},
		{"a flag is never tried again", []func() (Moderation, error){illicit, pass}, false, false, 1, "out:flagged:illicit"},
		{"no time left for a second try: stopped", []func() (Moderation, error){timeout, pass}, true, false, 1, "out:timeout"},
	} {
		t.Run(x.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			m := &replyModerator{outs: x.outs}
			if x.late {
				m.before = func() { c.Add(10 * time.Second) }
			}
			s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
			consent(t, s, evalAcct, 1)
			out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"}))
			if err != nil {
				t.Fatal(err)
			}
			if out.Send != x.send || m.calls != x.calls {
				t.Fatalf("sent %v after %d reply calls, want %v after %d (trace %+v)", out.Send, m.calls, x.send, x.calls, out.Trace)
			}
			if got := strings.Join(out.Trace.ModerationFailed, ","); got != x.trace {
				t.Fatalf("moderation_failed %q, want %q", got, x.trace)
			}
			if !x.send && out.Trace.Stage != StageChecks && out.Trace.Stage != StageDeadline {
				t.Fatalf("stage %q", out.Trace.Stage)
			}
		})
	}
}

// The model call leaves the reply's moderation what AnswerMinimum does not
// need: at least ModerationBudget, at most ReplyModerationTry.
func TestReplySlot(t *testing.T) {
	for left, want := range map[time.Duration]time.Duration{
		2 * time.Second:         ModerationBudget,
		4 * time.Second:         1500 * time.Millisecond,
		4500 * time.Millisecond: 2 * time.Second,
		9 * time.Second:         ReplyModerationTry,
	} {
		if got := replySlot(left); got != want {
			t.Errorf("replySlot(%v) = %v, want %v", left, got, want)
		}
	}
}
