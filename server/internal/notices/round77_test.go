package notices_test

import (
	"context"
	"testing"
	"time"
)

// The fixes after code reviews 77 and 78: each test failed before its fix.

// Review 77-1: the previous build's log row of a comment's removal waits
// for the comment's lock, which a backfill holds from its read of the log to
// its decision (comments.BackfillDecisions, FOR UPDATE). So the row's count
// lands before the read or after the decision, never between: a decision
// made from the earlier row is then not its target's, and the next backfill
// decides again.
func TestAPreviousBuildsLogRowWaitsForTheCommentsLock(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed twice")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3")
	ctx := context.Background()
	backfill, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer backfill.Rollback(ctx)
	if _, err := backfill.Exec(ctx, `SELECT 1 FROM comments WHERE id = $1 FOR UPDATE`, c); err != nil {
		t.Fatal(err)
	}
	old, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer old.Rollback(ctx)
	if _, err := old.Exec(ctx, `SET LOCAL lock_timeout = '1s'`); err != nil {
		t.Fatal(err)
	}
	if _, err := old.Exec(ctx, `INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 6, $2)`, e.clock.Now(), c.String()); err == nil {
		t.Fatal("the previous build's log row did not wait for the comment's lock")
	}
}

// Review 78-1: an acknowledgment that waits for a decision's lock (a send
// holds it) past its session's end is refused when it gets the lock, and
// records nothing.
func TestAnAcknowledgmentWhoseSessionEndsWhileItWaitsRecordsNothing(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3")
	ev := e.commentEvent(c)
	ctx := context.Background()
	send, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer send.Rollback(ctx)
	if _, err := send.Exec(ctx, `SELECT 1 FROM mod_events WHERE id::text = $1 FOR UPDATE`, ev.ID); err != nil {
		t.Fatal(err)
	}
	done := make(chan resp, 1)
	go func() {
		done <- e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": ev.Rev}}})
	}()
	e.waitBlocked(1, "the acknowledgment behind the send")
	e.clock.Advance(4000 * 24 * time.Hour) // past the session's end (the harness gives 3650 days)
	if err := send.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	var r resp
	select {
	case r = <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the acknowledgment never answered")
	}
	e.want(r, 401, "session_invalid")
	if n := e.count(`SELECT count(*) FROM mod_events WHERE id::text = $1 AND (seen_rev > 0 OR shown_at IS NOT NULL)`, ev.ID); n != 0 {
		t.Fatal("an acknowledgment from an ended session was recorded")
	}
}
