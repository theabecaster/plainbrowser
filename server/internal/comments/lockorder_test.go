package comments_test

import (
	"context"
	"fmt"
	"testing"
	"time"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// blockers counts the backends of this test's database that wait on a
// lock held by pid (0: by anyone).
func (e *env) blockers(pid int) int {
	return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()
		AND CASE WHEN $1 = 0 THEN cardinality(pg_blocking_pids(pid)) > 0 ELSE $1 = ANY(pg_blocking_pids(pid)) END`, pid)
}

// await waits, at most 10 seconds, until n backends wait on pid.
func (e *env) await(pid, n int, what string) {
	e.t.Helper()
	for i := 0; i < 1000; i++ {
		if e.blockers(pid) >= n {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	e.t.Fatalf("never waited: %s", what)
}

// holding opens a transaction that takes one lock and returns its
// backend's pid and the function that ends it.
func (e *env) holding(sql string, args ...any) (int, func()) {
	e.t.Helper()
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	var pid int
	if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		e.t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, sql, args...); err != nil {
		e.t.Fatal(err)
	}
	return pid, func() { _ = tx.Commit(ctx) }
}

// replyBy seeds a visible reply straight into the database, past the
// posting limits.
func (e *env) replyBy(u *user, root ids.ID, body string) ids.ID {
	e.t.Helper()
	e.clock.Advance(time.Second)
	now := e.clock.Now()
	id := ids.NewV7(now)
	e.exec(`INSERT INTO comments (id, host, account_id, parent_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		SELECT $1, r.host, $2, r.id, $3, '\x00', 'visible', r.author_tag, $4, $4, r.expires_at FROM comments r WHERE r.id = $5`, id, u.id, body, now, root)
	e.exec(`UPDATE comments SET reply_count = reply_count + 1 WHERE id = $1`, root)
	return id
}

// reportBy files a comment report straight into the database, as a
// report that committed a moment ago.
func (e *env) reportBy(u *user, comment ids.ID) {
	e.t.Helper()
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		SELECT $1, c.id, $2, 4, c.host, c.account_id, c.body, $3 FROM comments c WHERE c.id = $4`,
		ids.NewV7(e.clock.Now()), u.id, e.clock.Now(), comment)
}

// The lock order of package modevents, on the two paths that broke it
// (review round 3): an operator's removal closes a comment's reports and
// writes each reporter's quiet entry under the reporter's account row;
// the reporter's Delete Account holds that row and then locks the roots
// of the comments it liked. A reporter who reported after the removal read
// the reporters, and deletes the account while the removal holds the
// root, made a cycle that Postgres broke by aborting one of them. Forced
// into that exact interleaving each round, and then raced freely, neither
// path may ever deadlock.
func TestReporterDeletionNeverDeadlocks(t *testing.T) {
	e := newEnv(t)
	ana := e.old("ana")
	root := e.post(ana, "example.com", "the root")
	before := db.Deadlocks()
	ctx := context.Background()
	for i := 0; i < 10; i++ {
		c := e.replyBy(ana, root, fmt.Sprintf("reply %d", i))
		rep := e.old(fmt.Sprintf("rep%d", i))
		e.want(e.call("PUT", "/v1/comments/"+root.String()+"/like", rep.token, nil), 200, "")
		e.exec(`INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, ana.id)
		// The removal has read the comment's reporters (none yet) and waits
		// for the author's guard.
		guardPID, releaseGuard := e.holding(`SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, ana.id)
		removed := make(chan error, 1)
		go func() {
			_, err := e.ops("comments", "remove", c.String(), "--rule", "2")
			removed <- err
		}()
		e.await(guardPID, 1, "the removal at the guard")
		// The new reporter's report commits, and the removal then takes the
		// guard and the root and waits at the comment.
		e.reportBy(rep, c)
		commentPID, releaseComment := e.holding(`SELECT 1 FROM comments WHERE id = $1 FOR SHARE`, c)
		releaseGuard()
		e.await(commentPID, 1, "the removal at the comment")
		// The reporter deletes the account: its row first, then the liked
		// root, which the removal holds.
		deleted := make(chan resp, 1)
		go func() { deleted <- e.call("POST", "/v1/account/delete", rep.token, map[string]any{}) }()
		e.await(0, 2, "Delete Account at the root")
		releaseComment()
		select {
		case err := <-removed:
			if err != nil {
				t.Fatalf("round %d: the removal: %v", i, err)
			}
		case <-time.After(30 * time.Second):
			t.Fatalf("round %d: the removal never ended", i)
		}
		select {
		case r := <-deleted:
			if r.Status != 200 {
				t.Fatalf("round %d: Delete Account: %d %s", i, r.Status, r.Raw)
			}
		case <-time.After(30 * time.Second):
			t.Fatalf("round %d: Delete Account never ended", i)
		}
		if got := db.Deadlocks() - before; got != 0 {
			t.Fatalf("round %d: %d deadlocks broken by Postgres", i, got)
		}
		if e.text(`SELECT state FROM comments WHERE id = $1`, c) != "removed" || e.count(`SELECT count(*) FROM accounts WHERE id = $1`, rep.id) != 0 {
			t.Fatalf("round %d: the removal or the deletion did not land", i)
		}
	}
	// Then raced freely: each round a new reporter reports and likes, and
	// its deletion and the removal start together.
	for i := 0; i < 40; i++ {
		c := e.replyBy(ana, root, fmt.Sprintf("raced %d", i))
		rep := e.old(fmt.Sprintf("race%d", i))
		e.want(e.call("PUT", "/v1/comments/"+root.String()+"/like", rep.token, nil), 200, "")
		e.reportBy(rep, c)
		start := make(chan struct{})
		removed, deleted := make(chan error, 1), make(chan int, 1)
		go func() {
			<-start
			_, err := e.ops("comments", "remove", c.String(), "--rule", "2")
			removed <- err
		}()
		go func() {
			<-start
			deleted <- e.call("POST", "/v1/account/delete", rep.token, map[string]any{}).Status
		}()
		close(start)
		if err := <-removed; err != nil {
			t.Fatalf("race %d: the removal: %v", i, err)
		}
		if st := <-deleted; st != 200 {
			t.Fatalf("race %d: Delete Account: %d", i, st)
		}
	}
	if got := db.Deadlocks() - before; got != 0 {
		t.Fatalf("%d deadlocks broken by Postgres", got)
	}
	var open int
	if err := e.app.Pool.QueryRow(ctx, `SELECT count(*) FROM comment_reports WHERE state = 'open'`).Scan(&open); err != nil || open != 0 {
		t.Fatalf("%d reports left open: %v", open, err)
	}
}
