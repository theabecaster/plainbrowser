package notices_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// Review 110 (Codex, 2026-12-11).

// retainedComment writes a retracted decision on a comment of ana's and
// moves the clock past its retention, so the daily job deletes it.
func retainedComment(t *testing.T, e *env) (account, comment ids.ID) {
	t.Helper()
	ana := e.user("ana")
	c := e.post(ana, "kept")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", e.commentRev(c), "--mistake")
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1 AND state = 'retracted'`, c) != 1 {
		t.Fatal("no retracted decision to delete")
	}
	e.clock.Advance(91 * day)
	return ana.id, c
}

// waitBlocked waits until a statement of another session waits for a lock,
// and returns that statement's text.
func waitBlocked(t *testing.T, e *env, done <-chan error) string {
	t.Helper()
	for i := 0; i < 200; i++ {
		var query string
		_ = e.app.Pool.QueryRow(context.Background(), `SELECT query FROM pg_stat_activity
			WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0 LIMIT 1`).Scan(&query)
		if query != "" {
			return query
		}
		select {
		case err := <-done:
			t.Fatalf("retention ran without waiting (%v)", err)
		case <-time.After(50 * time.Millisecond):
		}
	}
	t.Fatal("retention never waited")
	return ""
}

// Retention takes the author's account row before the floors' lock and the
// guard, the order Delete Account takes them in. While a deletion holds the
// row (and next the floor), retention waits for the row and holds no guard,
// so the deletion's wait for the guard never closes a cycle (110-1).
func TestRetentionTakesTheAccountBeforeTheGuard(t *testing.T) {
	e := newEnv(t)
	account, comment := retainedComment(t, e)
	ctx := context.Background()
	deletion, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer deletion.Rollback(ctx) //nolint:errcheck
	// Delete Account's first lock of the account (lockForDelete).
	if _, err := deletion.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, account); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- modevents.Expire(ctx, e.app.Pool, e.clock.Now()) }()
	query := waitBlocked(t, e, done)
	if !strings.Contains(query, "FROM accounts") {
		t.Fatalf("retention waited on %q, not on the account's row", query)
	}
	probe, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	_, guardErr := probe.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE NOWAIT`, account)
	_ = probe.Rollback(ctx)
	if err := deletion.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if guardErr != nil {
		t.Fatalf("retention held the guard while it waited for the account: %v", guardErr)
	}
	if n := e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, comment); n != 0 {
		t.Fatalf("retention left %d retracted decisions", n)
	}
}

// A deletion that finishes while retention waits for the account leaves no
// guard behind: retention reads the account under its lock and makes no
// guard for one that is gone (110, independent 2). The deletion here is the
// rows Delete Account removes, with the foreign keys' triggers off for this
// transaction only.
func TestRetentionMakesNoGuardForAnAccountDeletedMeanwhile(t *testing.T) {
	e := newEnv(t)
	account, _ := retainedComment(t, e)
	ctx := context.Background()
	deletion, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer deletion.Rollback(ctx) //nolint:errcheck
	for _, sql := range []string{
		`SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`,
		`SET LOCAL session_replication_role = replica`,
		`DELETE FROM account_guard WHERE account_id = $1`,
		`DELETE FROM accounts WHERE id = $1`,
	} {
		var args []any
		if strings.Contains(sql, "$1") {
			args = []any{account}
		}
		if _, err := deletion.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan error, 1)
	go func() { done <- modevents.Expire(ctx, e.app.Pool, e.clock.Now()) }()
	waitBlocked(t, e, done)
	if err := deletion.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM account_guard WHERE account_id = $1`, account); n != 0 {
		t.Fatal("retention made a guard for an account deleted meanwhile")
	}
}

// The unban of a deleted account takes the floors' lock: retention, which
// forgets a gone account's stamps and deletes its decisions under it, never
// moves the generation between the unban's check and its write (110-2).
func TestTheUnbanOfADeletedAccountTakesTheFloor(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	read := e.generation(ana)
	ctx := context.Background()
	job, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer job.Rollback(ctx) //nolint:errcheck
	// Retention under way: it holds the floor.
	if err := modevents.LockFloor(ctx, job); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := e.ops("unban", ana.id.String(), "--generation", read)
		done <- err
	}()
	waited := false
	for i := 0; i < 200 && !waited; i++ {
		waited = e.count(`SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND classid = 31032 AND objid = 0`) > 0
		if !waited {
			select {
			case err := <-done:
				t.Fatalf("the unban of a deleted account did not wait for the floor (%v)", err)
			case <-time.After(50 * time.Millisecond):
			}
		}
	}
	if !waited {
		t.Fatal("the unban of a deleted account never waited for the floor")
	}
	if err := job.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1 AND kind = 'unban'`, ana.id); n != 1 {
		t.Fatalf("%d unbans recorded, want 1", n)
	}
}
