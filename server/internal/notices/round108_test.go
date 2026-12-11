package notices_test

import (
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// Review 108 (Codex, 2026-12-11).

// Retention deletes decisions one target at a time: while it waits for one
// target's stamp (another writer holds it), it holds no other target's
// stamp, so it never waits in a cycle with a path that stamps several
// (comment expiry, Delete Account) in another order (108-3). The second
// comment's decision is written first, so one statement over both would
// reach it first.
func TestRetentionHoldsOneTargetsStampAtATime(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	first, second := e.post(ana, "first"), e.post(ana, "second")
	for _, c := range []ids.ID{second, first} {
		e.mustOps("comments", "hold", c.String(), "--account", "@ana")
		e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", e.commentRev(c), "--mistake")
	}
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = ANY($1) AND state = 'retracted'`, []ids.ID{first, second}) != 2 {
		t.Fatal("no retracted decisions to delete")
	}
	e.clock.Advance(91 * day)
	ctx := context.Background()
	writer, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Rollback(ctx) //nolint:errcheck
	if _, err := writer.Exec(ctx, `SELECT 1 FROM target_stamps WHERE target = $1 FOR UPDATE`, "c:"+first.String()); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- modevents.Expire(ctx, e.app.Pool, e.clock.Now()) }()
	waited := false
	for i := 0; i < 200 && !waited; i++ {
		waited = e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND cardinality(pg_blocking_pids(pid)) > 0`) > 0
		if !waited {
			select {
			case err := <-done:
				t.Fatalf("retention ran without waiting for the first comment's stamp (%v)", err)
			case <-time.After(50 * time.Millisecond):
			}
		}
	}
	if !waited {
		t.Fatal("retention never waited for the first comment's stamp")
	}
	probe, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	_, stampErr := probe.Exec(ctx, `SELECT 1 FROM target_stamps WHERE target = $1 FOR UPDATE NOWAIT`, "c:"+second.String())
	_ = probe.Rollback(ctx)
	if err := writer.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if stampErr != nil {
		t.Fatalf("retention held the second comment's stamp while it waited for the first's: %v", stampErr)
	}
	if n := e.count(`SELECT count(*) FROM mod_events WHERE comment_id = ANY($1)`, []ids.ID{first, second}); n != 0 {
		t.Fatalf("retention left %d of the retracted decisions", n)
	}
}
