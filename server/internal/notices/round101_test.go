package notices_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// Review 101 (Codex, 2026-12-11).

// Retention deletes a gone target's count before its stamp, each in its own
// statement: while it waits for a count row another writer holds, it holds
// no stamp row (every write takes the count, then the stamp, 0031's
// target_stamped), so the two never wait in a cycle (101-1).
func TestRetentionTakesACountBeforeItsStamp(t *testing.T) {
	for _, kind := range []string{"c:", "b:"} {
		t.Run(kind, func(t *testing.T) {
			e := newEnv(t)
			ctx := context.Background()
			// A target nothing names any more: no comment, no account, no decision.
			target := kind + ids.NewV7(e.clock.Now()).String()
			e.exec(`INSERT INTO target_changes (target, n, last) VALUES ($1, 1, 'update')`, target)
			if e.count(`SELECT count(*) FROM target_stamps WHERE target = $1`, target) != 1 {
				t.Fatal("the count's write left no stamp")
			}
			// Another writer holds the count row.
			writer, err := e.app.Pool.Begin(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer writer.Rollback(ctx) //nolint:errcheck
			if _, err := writer.Exec(ctx, `SELECT 1 FROM target_changes WHERE target = $1 FOR UPDATE`, target); err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- modevents.Expire(ctx, e.app.Pool, e.clock.Now()) }()
			// Retention is seen waiting for the count (a state, not a sleep).
			waited := false
			for i := 0; i < 200 && !waited; i++ {
				waited = e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
					AND cardinality(pg_blocking_pids(pid)) > 0`) > 0
				if !waited {
					select {
					case err := <-done:
						t.Fatalf("retention ran without waiting for the count (%v)", err)
					case <-time.After(50 * time.Millisecond):
					}
				}
			}
			if !waited {
				t.Fatal("retention never waited for the count")
			}
			_, stampErr := writer.Exec(ctx, `SELECT 1 FROM target_stamps WHERE target = $1 FOR UPDATE NOWAIT`, target)
			if err := writer.Rollback(ctx); err != nil {
				t.Fatal(err)
			}
			if err := <-done; err != nil {
				t.Fatal(err)
			}
			if stampErr != nil {
				t.Fatalf("retention held the stamp while it waited for the count: %v", stampErr)
			}
			if e.count(`SELECT count(*) FROM target_changes WHERE target = $1`, target)+
				e.count(`SELECT count(*) FROM target_stamps WHERE target = $1`, target) != 0 {
				t.Fatal("retention left the gone target's count or stamp")
			}
		})
	}
}

// A repeated close with a stale --rev (read before a previous build closed
// the report the same way) writes nothing; with the report's revision as it
// is now it gives the reporter the entry that close left out (101-2).
func TestAStaleRepeatedCloseWritesNothing(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	entries := func(r ids.ID) int {
		return e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id)
	}
	c := e.post(ana, "x")
	r := e.report(ben, c)
	stale := e.crev(r)
	// The previous build closes it, with no entry for the reporter.
	e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE id = $1`, r, e.clock.Now())
	if e.crev(r) == stale {
		t.Fatal("the previous build's close did not move the report's revision")
	}
	before := e.snapshot()
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(stale)); !strings.Contains(out, "already") {
		t.Fatalf("stale repeat: %s", out)
	}
	if e.snapshot() != before || entries(r) != 0 {
		t.Fatal("a repeated close with a stale --rev wrote something")
	}
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))); !strings.Contains(out, "already") || entries(r) != 1 {
		t.Fatalf("repeat with the current --rev: %s (entries %d)", out, entries(r))
	}
}
