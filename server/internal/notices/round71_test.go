package notices_test

import (
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/notices"
)

// The fixes after code review 71: each test failed before its fix.

// Review 71-1: a run lists a waiting push at the decision's revision; the
// backfill takes the decision as it stands before the run sends it, which
// moves the row to the new revision. The send reads the row under its lock
// and sends it, instead of dropping it as moved on.
func TestAPushMovedByAnAdoptionDuringItsRunGoes(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, appealed, answered, then gone")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev))
	answered := e.commentEvent(c)
	e.clock.Advance(10 * time.Minute)
	notices.SetBetweenSteps(e.app.Notes, func() {
		notices.SetBetweenSteps(e.app.Notes, nil)
		e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
		e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
		e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
		e.mustOps("notices", "backfill")
	})
	e.runJob("mod_notices")
	if cur := e.commentEvent(c); cur.Rev != answered.Rev+1 {
		t.Fatalf("the backfill did not take the decision as it stands: %+v", cur)
	}
	if len(e.push.Sent()) != 1 {
		t.Fatalf("the moved push did not go: %d pushes, outbox %s", len(e.push.Sent()), e.outbox(answered.ID))
	}
}

// Review 71-2, as the lead ruled on review 95-1: deleting two comments'
// decisions in two transactions at once (retention and Delete Account)
// takes turns on the floor's one lock, never in a cycle: the second waits
// for the first to commit, then lands, and the floor ends at the higher
// revision.
func TestCommentDecisionDeletionsDoNotWaitOnEachOther(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	ca, cb := e.post(ana, "held once"), e.post(ben, "held, restored, held")
	e.mustOps("comments", "hold", ca.String(), "--account", "@ana")
	e.mustOps("comments", "hold", cb.String(), "--account", "@ben")
	e.mustOps("comments", "restore", cb.String(), "--account", "@ben", "--rev", itoa(e.commentEvent(cb).Rev))
	e.mustOps("comments", "hold", cb.String(), "--account", "@ben", "--rev", e.commentRev(cb))
	high := e.commentEvent(cb).Rev
	ctx := context.Background()
	tx1, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx1.Rollback(ctx)
	if _, err := tx1.Exec(ctx, `DELETE FROM mod_events WHERE comment_id = $1`, ca); err != nil {
		t.Fatal(err)
	}
	second := make(chan error, 1)
	go func() {
		second <- func() error {
			tx2, err := e.app.Pool.Begin(ctx)
			if err != nil {
				return err
			}
			defer tx2.Rollback(ctx)
			if _, err := tx2.Exec(ctx, `SET LOCAL lock_timeout = '20s'`); err != nil {
				return err
			}
			if _, err := tx2.Exec(ctx, `DELETE FROM mod_events WHERE comment_id = $1`, cb); err != nil {
				return err
			}
			return tx2.Commit(ctx)
		}()
	}()
	// The second is seen waiting for the floor's lock (a state, not a sleep).
	waited := false
	for i := 0; i < 200 && !waited; i++ {
		waited = e.count(`SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND classid = 31032`) > 0
		if !waited {
			select {
			case err := <-second:
				t.Fatalf("the second deletion did not wait for the first (%v)", err)
			case <-time.After(50 * time.Millisecond):
			}
		}
	}
	if !waited {
		t.Fatal("the second deletion never waited for the floor's lock")
	}
	if err := tx1.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-second; err != nil {
		t.Fatalf("the second deletion, after the first: %v", err)
	}
	if n := e.count(`SELECT coalesce(max(rev), 0) FROM mod_floor`); n != high {
		t.Fatalf("the floor is %d, want %d", n, high)
	}
}
