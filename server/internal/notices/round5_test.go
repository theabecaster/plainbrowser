package notices_test

import (
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The fixes after the fifth code review: each test failed before its fix.

// A client picks a report's id, so a Messages report and a comment report
// can share one. Each reporter gets their own entry, and a hold on one
// kind keeps only that report: the other is deleted at 90 days as before.
func TestReportsOfTwoKindsShareAnID(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported twice")
	x := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+c.String()+"/report", ben.token, map[string]any{"report_id": x, "category": 4}), 202, "")
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, cy.id, x, cy.device, ids.NewV4(), ana.id, e.clock.Now())
	// The ban rests on the comment report.
	e.mustOps("ban", "@ana", "--rule", "3", "--comment-report", x.String())
	if e.count(`SELECT count(*) FROM report_holds WHERE kind = 'comment' AND report_id = $1`, x) != 1 ||
		e.count(`SELECT count(*) FROM report_holds WHERE kind = 'message' AND report_id = $1`, x) != 0 {
		t.Fatal("the ban holds the wrong report")
	}
	e.mustOps("reports", "close", x.String(), "--outcome", "banned", "--rev", itoa(e.count(`SELECT rev FROM comment_reports WHERE id = $1`, x)))
	// The Messages report's close: its reporter's entry, beside Ben's.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err := modevents.ReportOutcome(ctx, tx, modevents.ReportMessage, cy.id, x, e.clock.Now(), nil, false, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if e.str(`SELECT outcome FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, x, ben.id) != "acted" ||
		e.str(`SELECT outcome FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, x, cy.id) != "no_action" {
		t.Fatal("one reporter's entry took the other's")
	}
	// 100 days on: the Messages report goes; the held comment report stays.
	e.clock.Advance(100 * day)
	e.runJob("expire_reports")
	if e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, x) != 0 {
		t.Fatal("a hold on the comment report kept the Messages report")
	}
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, x) != 1 {
		t.Fatal("the held comment report was deleted")
	}
}

// The daily retention beside a removal: a hold whose window had closed,
// on a decision a removal is turning into a new one (its window open
// again), is kept. Retention waits for the removal and reads the decision
// as it is now.
func TestHoldExpiryWaitsForARemoval(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held, then removed")
	r := e.report(ben, c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	if e.count(`SELECT count(*) FROM mod_events WHERE id::text = $1 AND appeal_until IS NOT NULL`, ev.ID) != 1 {
		t.Fatal("the hold has no appeal window")
	}
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, r) != 1 {
		t.Fatal("the hold rests on no report")
	}
	e.clock.Advance(100 * day) // the hold's window closed
	// A removal, mid-transaction: the decision row changed, not committed.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	var pid int
	if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET phase = 'removed', rule = 2, rev = rev + 1, toast_rev = rev + 1, shown_at = NULL,
		appeal_until = NULL, changed_at = $2 WHERE id::text = $1`, ev.ID, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- e.app.Jobs.RunNow(context.Background(), "expire_mod_events") }()
	waited := false
	for i := 0; i < 500 && !waited; i++ {
		select {
		case err := <-done:
			t.Fatalf("retention ran past the removal in flight (err %v)", err)
		case <-time.After(10 * time.Millisecond):
		}
		waited = e.blockers(pid) > 0
	}
	if !waited {
		t.Fatal("retention never waited for the removal")
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, r) != 1 {
		t.Fatal("retention deleted the hold of a decision whose window opened again")
	}
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, r) != 1 {
		t.Fatal("the report went")
	}
}
