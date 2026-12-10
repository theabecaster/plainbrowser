package notices_test

import (
	"bytes"
	"context"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
)

// The fixes after the fifth code review: each test failed before its fix.

// A client picks a report's id, so a Messages report and a comment report
// can share one. The operator's commands refuse to guess which is meant;
// each reporter gets their own entry; a hold on one kind keeps only that
// report, and the other is deleted at 90 days as before.
func TestReportsOfTwoKindsShareAnID(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported twice")
	x := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+c.String()+"/report", ben.token, map[string]any{"report_id": x, "category": 4}), 202, "")
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, cy.id, x, cy.device, ids.NewV4(), ana.id, e.clock.Now())
	e.refused("pass --kind comment or --kind message", "reports", "show", x.String())
	e.refused("pass --kind comment or --kind message", "reports", "close", x.String(), "--outcome", "no_action", "--rev", "1")
	e.refused("no such ai report", "reports", "show", x.String(), "--kind", "ai")
	e.mustOps("reports", "show", x.String(), "--kind", "message", "--json")
	// The ban rests on the comment report.
	e.mustOps("ban", "@ana", "--rule", "3", "--comment-report", x.String())
	if e.count(`SELECT count(*) FROM report_holds WHERE kind = 'comment' AND report_id = $1`, x) != 1 ||
		e.count(`SELECT count(*) FROM report_holds WHERE kind = 'message' AND report_id = $1`, x) != 0 {
		t.Fatal("the ban holds the wrong report")
	}
	if e.str(`SELECT report_kind FROM sanctions WHERE account_id = $1`, ana.id) != "comment" {
		t.Fatal("the ban does not say which report it rests on")
	}
	e.mustOps("reports", "close", x.String(), "--kind", "comment", "--outcome", "banned", "--rev", itoa(e.count(`SELECT rev FROM comment_reports WHERE id = $1`, x)))
	e.mustOps("reports", "close", x.String(), "--kind", "message", "--outcome", "no_action", "--rev", itoa(e.count(`SELECT rev FROM reports WHERE report_id = $1`, x)))
	if e.str(`SELECT outcome FROM comment_reports WHERE id = $1`, x) != "banned" || e.str(`SELECT outcome FROM reports WHERE report_id = $1`, x) != "no_action" {
		t.Fatal("a close changed the other report")
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'reports close banned --kind comment' AND report_id = $1`, x) != 1 ||
		e.count(`SELECT count(*) FROM ops_log WHERE command = 'reports close no_action --kind message' AND report_id = $1`, x) != 1 {
		t.Fatal("the log does not say which report each close was")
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

// A ban the previous build made names its report by id alone. When both
// tables hold a report with that id, the backfill keeps both: it cannot
// tell which the ban rests on, and keeping one too many is the safe side.
func TestLegacyBanOnASharedIDHoldsBothReports(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported twice")
	x := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+c.String()+"/report", ben.token, map[string]any{"report_id": x, "category": 4}), 202, "")
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, cy.id, x, cy.device, ids.NewV4(), ana.id, e.clock.Now())
	// The previous build's ban: no decision, no report kind.
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 3, $2, $3)`, ana.id, x, e.clock.Now())
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, x) != 2 {
		t.Fatal("the backfill held one report of an ambiguous ban")
	}
	e.clock.Advance(100 * day)
	e.oldPurge()
	e.runJob("expire_reports")
	if e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, x)+e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, x) != 2 {
		t.Fatal("a report the ban may rest on was deleted")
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

// lockedBuffer is an Out two commands can write at once.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

// Commands that share one Env (the TUI's) never take each other's
// --kind: a command given --kind runs on its own copy, so its tag is on
// its own log rows only. Run with -race, the shared tag this replaced
// failed here.
func TestAKindTagStaysWithItsCommand(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported twice")
	x := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+c.String()+"/report", ben.token, map[string]any{"report_id": x, "category": 4}), 202, "")
	y := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, cy.id, y, cy.device, ids.NewV4(), ana.id, e.clock.Now())
	shared := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &lockedBuffer{}, Operator: "owner", Notices: e.mode, ServerEnv: "prod", Version: "test"}
	const rounds = 20
	var wg sync.WaitGroup
	errs := make(chan error, 2*rounds)
	for range rounds {
		wg.Add(2)
		go func() {
			defer wg.Done()
			errs <- shared.Run(context.Background(), []string{"reports", "show", x.String(), "--kind", "comment"})
		}()
		go func() {
			defer wg.Done()
			errs <- shared.Run(context.Background(), []string{"reports", "show", y.String()})
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE report_id = $1 AND command = 'reports show'`, y); n != rounds {
		t.Fatalf("%d untagged shows of the Messages report, want %d", n, rounds)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE report_id = $1 AND command = 'reports show --kind comment'`, x); n != rounds {
		t.Fatalf("%d tagged shows of the comment report, want %d", n, rounds)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE report_id = $1 AND command LIKE '%--kind%'`, y); n != 0 {
		t.Fatal("a Messages report's show took the other command's --kind")
	}
}
