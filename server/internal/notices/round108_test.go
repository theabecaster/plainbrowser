package notices_test

import (
	"bytes"
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/ops"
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

// Two unbans of a deleted account (no row to lock) run one at a time: the
// second waits for the first's lock, then reads the generation the first
// moved and is refused (review 109).
func TestUnbansOfADeletedAccountRunOneAtATime(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	read := e.generation(ana)
	ctx := context.Background()
	first, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Rollback(ctx) //nolint:errcheck
	// The first unban, under way: it holds the deleted account's lock.
	if _, err := first.Exec(ctx, `SELECT pg_advisory_xact_lock(31033, hashtext($1::text))`, ana.id.String()); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		var out bytes.Buffer
		env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Warn: &bytes.Buffer{}, Operator: "owner", Notices: e.mode, ServerEnv: "prod", Version: "test"}
		done <- env.Run(ctx, []string{"unban", ana.id.String(), "--generation", read})
	}()
	waited := false
	for i := 0; i < 200 && !waited; i++ {
		waited = e.count(`SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND classid = 31033`) > 0
		if !waited {
			select {
			case err := <-done:
				t.Fatalf("the unban of a deleted account took no lock (%v)", err)
			case <-time.After(50 * time.Millisecond):
			}
		}
	}
	if !waited {
		t.Fatal("the unban of a deleted account never waited for its lock")
	}
	// The first one's unban lands, as an unban does: a sanction row.
	if _, err := first.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, ana.id); err != nil {
		t.Fatal(err)
	}
	if _, err := first.Exec(ctx, `INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, ana.id, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if err := first.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err == nil {
		t.Fatal("the second unban of a deleted account ran on the generation the first one moved")
	}
	if n := e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1 AND kind = 'unban'`, ana.id); n != 1 {
		t.Fatalf("%d unbans recorded, want 1", n)
	}
}

// Unsilence and an appeal's answer name the decision they act on by its
// --rev, not the comment's token (docs/moderation-cli.md, the lead's ruling
// on 108-4): retention deleting an older decision of the same comment
// leaves that --rev good, and the command acts on that decision.
func TestDeletingAnOlderDecisionLeavesTheActedDecisionsRev(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c, d := e.post(ana, "first"), e.post(ana, "second")
	var old []string
	for _, x := range []ids.ID{c, d} {
		e.mustOps("comments", "hold", x.String(), "--account", "@ana")
		e.mustOps("comments", "restore", x.String(), "--account", "@ana", "--rev", e.commentRev(x), "--mistake")
		old = append(old, e.commentEvent(x).ID)
	}
	e.clock.Advance(85 * day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", e.commentRev(c), "--silent", "--reason", "a wave of spam")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "3", "--rev", e.commentRev(d))
	silent, removed := e.commentEvent(c), e.commentEvent(d)
	e.seen(ana, removed.ID, removed.Rev)
	e.want(e.appeal(ana, removed.ID, "removed", removed.Rev, "It was my own shop, not spam."), 200, "")
	e.clock.Advance(6 * day)
	e.runJob("expire_mod_events")
	for _, id := range old {
		if e.count(`SELECT count(*) FROM mod_events WHERE id = $1`, id) != 0 {
			t.Fatal("retention kept the older, retracted decision")
		}
	}
	e.mustOps("comments", "unsilence", c.String(), "--account", "@ana", "--rev", itoa(silent.Rev))
	if e.count(`SELECT count(*) FROM mod_events WHERE id = $1 AND NOT silent AND state = 'active'`, silent.ID) != 1 {
		t.Fatal("unsilence did not act on the decision it named")
	}
	e.mustOps("appeals", "uphold", removed.ID, "--account", "@ana", "--rev", itoa(removed.Rev))
	if e.count(`SELECT count(*) FROM mod_appeals WHERE event_id = $1 AND state <> 'waiting'`, removed.ID) != 1 {
		t.Fatal("the answer did not go to the appeal of the decision it named")
	}
}
