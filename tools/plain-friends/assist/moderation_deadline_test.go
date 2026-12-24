package assist

import (
	"context"
	"strings"
	"testing"
	"time"
)

// countNames are the counts kept so far, by name.
func countNames(t *testing.T, s *Service) map[string]int {
	t.Helper()
	rows, err := s.db.Query(`SELECT name, n FROM assist_counts`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var name string
		var n int
		rows.Scan(&name, &n)
		out[name] += n
	}
	return out
}

// A question is moderated whenever a moderator exists and ModerationBudget is
// left, however short the deadline; the model is called only when the answer
// and the reply's moderation still fit after it. Before, a question with less
// than 4.1 s left skipped its moderation and went to the model: a threat
// asked late in a second (the app's expiry is whole seconds) got a model
// answer instead of the safety line.
func TestQuestionModerationOnAShortDeadline(t *testing.T) {
	cases := []struct {
		name     string
		left     time.Duration // before the moderation
		took     time.Duration // the moderation's own time
		flagged  []string
		wantLine string // "" for no fixed line
		wantCall bool
	}{
		{"threat, 1 s left", time.Second, 0, []string{"harassment", "harassment/threatening"}, "safety", false},
		{"harassment, 1 s left", time.Second, 0, []string{"harassment"}, "reportBlock", false},
		{"clean, 1 s left", time.Second, 0, nil, "", false},
		{"clean, 4 s left, slow moderation", 4 * time.Second, ModerationBudget, nil, "", false},
		{"clean, 3.8 s left", 3800 * time.Millisecond, 200 * time.Millisecond, nil, "", true},
		{"threat, 3.9 s left", 3900 * time.Millisecond, 100 * time.Millisecond, []string{"violence"}, "safety", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			questionSeen := false
			m := &fakeModerator{flag: func(text string) (Moderation, error) {
				if strings.Contains(text, "favorites") {
					questionSeen = true
					c.Add(tc.took)
					if tc.flagged != nil {
						return moderationResult(t, tc.flagged...), nil
					}
				}
				return Moderation{}, nil
			}}
			s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
			consent(t, s, evalAcct, 1)
			q := evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"})
			q.Expires = c.Now().Add(tc.left)
			out, err := s.Handle(context.Background(), q)
			if err != nil {
				t.Fatal(err)
			}
			if !questionSeen {
				t.Fatalf("the question was never moderated (%s left)", tc.left)
			}
			if got := f.calls.Load() == 1; got != tc.wantCall {
				t.Fatalf("model called %v, want %v (stage %s %s)", got, tc.wantCall, out.Trace.Stage, out.Trace.Reason)
			}
			counts := countNames(t, s)
			switch {
			case tc.wantLine != "":
				if line := seedHelp(t).Line(tc.wantLine, "en"); !out.Send || out.Text != line || out.AI {
					t.Fatalf("got %q (sent %v), want the %s line", out.Text, out.Send, tc.wantLine)
				}
				if out.Trace.Stage != StageLocal || out.Trace.Reason != "moderation" || counts[CountModerationQuestion] != 1 {
					t.Fatalf("stage %s %s, counts %v", out.Trace.Stage, out.Trace.Reason, counts)
				}
			case !tc.wantCall:
				// The no-time fallback: nothing sent, so the app shows its own
				// answer (articles or "not sure"), as at the deadline.
				if out.Send || out.Trace.Stage != StageDeadline || counts[CountDeadline] != 1 || out.Flag != "" {
					t.Fatalf("sent %v stage %s %s flag %q, counts %v", out.Send, out.Trace.Stage, out.Trace.Reason, out.Flag, counts)
				}
			default:
				if !out.Send || !out.AI || out.Trace.Stage != StageSent {
					t.Fatalf("sent %v stage %s %s", out.Send, out.Trace.Stage, out.Trace.Reason)
				}
			}
		})
	}
}

// Less than ModerationBudget left: no moderation can run, and the model is
// never called unmoderated.
func TestNoModerationTimeNeverReachesTheModel(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	m := &fakeModerator{}
	s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
	consent(t, s, evalAcct, 1)
	q := evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"})
	q.Expires = c.Now().Add(ModerationBudget - time.Millisecond)
	out, err := s.Handle(context.Background(), q)
	if err != nil {
		t.Fatal(err)
	}
	if out.Send || f.calls.Load() != 0 || out.Trace.Stage != StageDeadline || countNames(t, s)[CountDeadline] != 1 {
		t.Fatalf("sent %v calls %d stage %s", out.Send, f.calls.Load(), out.Trace.Stage)
	}
}
