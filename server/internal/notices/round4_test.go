package notices_test

import (
	"bytes"
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
)

// The fixes after the third code review: each test failed before its fix.

// A removal the person was shown, restored by a previous build during a
// deploy with no appeal waiting: the backfill reverses its decision and
// tells the person as comments restore would (a push: they saw the
// removal), exactly once however often it runs. A hold a previous build
// removed while its appeal waited is answered by the removal with a push,
// as appeals uphold does.
func TestBackfillRepairTellsShownRemoval(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed and seen")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c) // the previous build's restore
	e.mustOps("notices", "backfill")
	got := e.commentEvent(c)
	if got.State != "reversed" || got.ToastRev != got.Rev || e.outbox(got.ID) != "push"+itoa(got.Rev)+"pending" {
		t.Fatalf("repaired reversal of a shown removal: %+v %s", got, e.outbox(got.ID))
	}
	e.mustOps("notices", "backfill")
	e.runJob("expire_mod_events")
	if e.outbox(got.ID) != "push"+itoa(got.Rev)+"pending" || e.commentEvent(c).Rev != got.Rev {
		t.Fatalf("a second run told again: %s", e.outbox(got.ID))
	}
	// Unshown: reversed, no push (as comments restore).
	d := e.post(ana, "removed, never seen")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6")
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, d)
	e.mustOps("notices", "backfill")
	if dv := e.commentEvent(d); dv.State != "reversed" || e.outbox(dv.ID) != "<null>" {
		t.Fatalf("unshown removal: %+v %s", dv, e.outbox(dv.ID))
	}
	// A hold, appealed; the previous build removes it under rule 2.
	h := e.post(ana, "held then removed")
	e.mustOps("comments", "hold", h.String(), "--account", "@ana")
	hv := e.commentEvent(h)
	e.seen(ana, hv.ID, hv.Rev)
	e.want(e.appeal(ana, hv.ID, "hidden", hv.Rev, "Nothing wrong with it."), 200, "")
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, h)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, e.clock.Now(), h.String())
	e.mustOps("notices", "backfill")
	hv = e.commentEvent(h)
	if hv.Phase != "removed" || e.outbox(hv.ID) != "push"+itoa(hv.Rev)+"pending" {
		t.Fatalf("hold answered by a removal: %+v %s", hv, e.outbox(hv.ID))
	}
}

// blockers counts the backends of this test's database waiting on a lock
// pid holds.
func (e *env) blockers(pid int) int {
	return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()
		AND $1 = ANY(pg_blocking_pids(pid))`, pid)
}

// notices backfill beside an unban: it takes the account's row as unban
// does, so an unban in flight is waited for, and the ban it lifts never
// gets a decision written from what the backfill read before (the person
// would read "account closed" on an open account). Then the two race
// freely: whichever goes first, a ban and its decision always agree.
func TestBackfillWaitsForUnban(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	oldBan := func(u *user) {
		e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, u.id, e.clock.Now())
		e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, u.id, e.clock.Now())
	}
	ana := e.user("ana")
	// An earlier ban this build made and lifted (decisions to lock) and the
	// account's guard row, so the lock check below has rows to take.
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "earlier")
	e.mustOps("unban", "@ana", "--rev", "1")
	e.exec(`INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, ana.id)
	oldBan(ana) // a previous build's ban: no decision
	// The package's tests run one at a time: the process's deadlock count
	// moves only for this test's transactions. Backfill and unban keep one
	// lock order, so none is broken (and retried).
	deadlocks := db.Deadlocks()
	defer func() {
		if got := db.Deadlocks() - deadlocks; got != 0 {
			t.Errorf("%d deadlocks between backfill and unban", got)
		}
	}()
	// The unban's transaction, open: the account row locked, the ban gone.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }() // a no-op once committed
	var pid int
	if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, ana.id); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := e.ops("notices", "backfill")
		done <- err
	}()
	finished := false
	for i := 0; i < 1000 && !finished && e.blockers(pid) == 0; i++ {
		select {
		case err := <-done:
			finished = true
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(10 * time.Millisecond):
		}
	}
	// The backfill waits at the account's row, its first lock: it holds
	// nothing the unban takes after it (the decisions, the sanctions), so
	// the two can never wait on each other. NOWAIT fails if it did.
	if !finished && e.blockers(pid) == 0 {
		t.Fatal("the backfill neither waited for the unban nor finished")
	}
	if !finished {
		if e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1`, ana.id) == 0 || e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1`, ana.id) == 0 ||
			e.count(`SELECT count(*) FROM account_guard WHERE account_id = $1`, ana.id) == 0 {
			t.Fatal("no rows to take: the check proves nothing")
		}
		for _, q := range []string{`SELECT 1 FROM mod_events WHERE account_id = $1 FOR UPDATE NOWAIT`,
			`SELECT 1 FROM sanctions WHERE account_id = $1 FOR UPDATE NOWAIT`, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE NOWAIT`} {
			if _, err := tx.Exec(ctx, q, ana.id); err != nil {
				t.Fatalf("the waiting backfill holds a lock the unban takes later: %v", err)
			}
		}
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if !finished {
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(30 * time.Second):
			t.Fatal("the backfill never ended")
		}
	}
	if n := e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1 AND kind = 'ban' AND state = 'active'`, ana.id); n != 0 {
		t.Fatalf("an unbanned account got %d active ban decisions", n)
	}
	for i := 0; i < 20; i++ {
		u := e.user("racer" + itoa(i))
		oldBan(u)
		start := make(chan struct{})
		errs := make(chan error, 2)
		go func() {
			<-start
			_, err := e.ops("notices", "backfill")
			errs <- err
		}()
		go func() {
			<-start
			// Refused with "pass --rev" when the backfill wrote the decision
			// first: then the ban stands, with its decision.
			_, err := e.ops("unban", u.id.String())
			if err != nil && !strings.Contains(err.Error(), "pass --rev") {
				errs <- err
				return
			}
			errs <- nil
		}()
		close(start)
		for range 2 {
			if err := <-errs; err != nil {
				t.Fatalf("round %d: %v", i, err)
			}
		}
		if bad := e.count(`SELECT count(*) FROM accounts a WHERE a.id = $1 AND (a.banned_at IS NOT NULL) <>
			EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active')`, u.id); bad != 0 {
			t.Fatalf("round %d: the ban and its decision disagree", i)
		}
	}
}

// reports close carries the report's revision: a delayed close with
// another outcome is refused once the report changed (by this build, the
// previous build or a comment move), and the newer outcome and the
// reporter's entry stand; the same outcome again changes nothing and logs
// nothing, whatever --rev it carries.
func TestReportCloseNeedsRev(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "x")
	r := e.report(ben, c)
	r0 := e.crev(r)
	e.refused("--rev <n> is needed", "reports", "close", r.String(), "--outcome", "no_action")
	e.refused(fmt.Sprintf("revision %d, not %d", r0, r0+1), "reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(r0+1))
	out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(r0))
	r1 := e.crev(r)
	if r1 <= r0 || !strings.Contains(out, fmt.Sprintf("rev %d", r1)) {
		t.Fatalf("close: %s (rev %d, then %d)", out, r0, r1)
	}
	before := e.snapshot()
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(r0)); !strings.Contains(out, "already") {
		t.Fatalf("repeat: %s", out)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM ops_log WHERE command = 'reports close no_action'`) != 1 ||
		e.count(`SELECT rev FROM mod_events WHERE report_id = $1`, r) != 1 {
		t.Fatal("a repeated close changed something")
	}
	// A comment move closes a report too, and so moves its revision.
	d := e.post(ana, "y")
	r2 := e.report(ben, d)
	read := e.crev(r2)
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "2")
	e.refused(fmt.Sprintf("revision %d, not %d", e.crev(r2), read), "reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(read))
	// Ana is banned on the first report and it is closed as banned at
	// its revision now.
	e.mustOps("ban", "@ana", "--rule", "2", "--comment-report", r.String())
	e.mustOps("reports", "close", r.String(), "--outcome", "banned", "--rev", itoa(r1))
	// The no_action close typed before (at that revision) arrives late.
	e.refused(fmt.Sprintf("revision %d, not %d", e.crev(r), r1), "reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(r1))
	if e.str(`SELECT outcome FROM comment_reports WHERE id = $1`, r) != "banned" || e.str(`SELECT outcome FROM mod_events WHERE report_id = $1`, r) != "acted" {
		t.Fatal("the newer outcome was overwritten")
	}
	// A Messages report closed by the previous build (its SQL, without a
	// revision): the triggers give it one and move it all the same.
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	m0 := e.mrev(m)
	e.exec(`UPDATE reports SET state = 'closed', outcome = 'banned', closed_at = $2 WHERE report_id = $1`, m, e.clock.Now())
	m1 := e.mrev(m)
	e.refused(fmt.Sprintf("revision %d, not %d", m1, m0), "reports", "close", m.String(), "--outcome", "no_action", "--rev", itoa(m0))
	if out := e.mustOps("reports", "show", m.String(), "--json"); !strings.Contains(out, fmt.Sprintf(`"rev":%d`, m1)) {
		t.Fatalf("show --json has no rev: %s", out)
	}
}

// Revisions come from one sequence: no two reports share one, so a report
// purged and sent again under its id never takes the revision an operator
// read of the old one (review 14), in any of the three tables.
func TestReportRevisionsAreNeverShared(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "x")
	r := e.report(ben, c)
	old := e.crev(r)
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, r, c, ben.id, host, ana.id, e.clock.Now())
	if e.crev(r) == old {
		t.Fatal("a report sent again took the old one's revision")
	}
	e.refused(fmt.Sprintf("revision %d, not %d", e.crev(r), old), "reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(old))
	// A report of each other kind, opened and closed by any build: still
	// no revision shared.
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	e.exec(`UPDATE reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE report_id = $1`, m, e.clock.Now())
	e.exec(`INSERT INTO ai_reports (report_id, feature, reason, answer, page_url, model, platform, created_at, received_at)
		VALUES ($1, 'summarize', 1, 'a', 'https://example.com/', 'm', 'ios', 0, $2)`, ids.NewV7(e.clock.Now()), e.clock.Now())
	e.exec(`UPDATE ai_reports SET state = 'closed', outcome = 'no_action' WHERE state = 'open'`)
	if e.count(`SELECT count(*) FROM ai_reports`) != 1 || e.count(`SELECT count(*) FROM reports`) != 1 {
		t.Fatal("not every kind holds a report")
	}
	if e.count(`SELECT count(DISTINCT rev) FROM (SELECT rev FROM comment_reports UNION ALL SELECT rev FROM reports UNION ALL SELECT rev FROM ai_reports) x`) !=
		e.count(`SELECT (SELECT count(*) FROM comment_reports) + (SELECT count(*) FROM reports) + (SELECT count(*) FROM ai_reports)`) {
		t.Fatal("two reports share a revision")
	}
}

// The previous build's expire_reports, copied from origin/server-prod
// (server/internal/devices/reports.go and comments/account.go): it runs
// during the deploy overlap and knows nothing of report_holds.
const (
	oldPurgeReports = `DELETE FROM reports WHERE NOT hold AND received_at < $1
		AND (hold_released_at IS NULL OR hold_released_at < $2)`
	oldPurgeCommentReports = `DELETE FROM comment_reports WHERE NOT hold AND created_at < $1
		AND (hold_released_at IS NULL OR hold_released_at < $2)`
)

func (e *env) oldPurge() {
	e.t.Helper()
	now := e.clock.Now()
	e.exec(oldPurgeReports, now.Add(-90*day), now.Add(-7*day))
	e.exec(oldPurgeCommentReports, now.Add(-90*day), now.Add(-7*day))
}

// A report a decision rests on outlives the previous build's retention
// while the decision can be appealed: a comment report behind a removal,
// and a Messages report behind a ban that build made (kept by the
// backfill). Once nothing rests on them, both builds delete them as
// before, and the operator's own hold flag is never touched.
func TestOldBuildPurgeKeepsHeldReports(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported early")
	cr := e.report(ben, c)
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	e.clock.Advance(80 * day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 2, $2, $3)`, ana.id, m, e.clock.Now())
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = ANY($1)`, []ids.ID{cr, m}) != 2 {
		t.Fatal("the decisions hold no reports")
	}
	// 100 days after the reports: the previous build's purge runs.
	e.clock.Advance(20 * day)
	e.oldPurge()
	e.runJob("expire_reports")
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 || e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 1 {
		t.Fatal("the previous build deleted a report a decision rests on")
	}
	if e.count(`SELECT count(*) FROM comment_reports WHERE hold`)+e.count(`SELECT count(*) FROM reports WHERE hold`) != 0 {
		t.Fatal("the operator's hold flag was set")
	}
	// Both decisions are reversed: nothing rests on the reports. The daily
	// job gives their release time back, and the previous build's purge
	// deletes them.
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev))
	e.runJob("expire_mod_events")
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr)+e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 0 ||
		e.count(`SELECT count(*) FROM report_keeps`) != 0 {
		t.Fatal("a report outlived its decision")
	}
}

// appeals reverse of a comment's decision needs no bucket; of a ban's it
// does (the banned/ object goes), checked once the decision is read and
// before anything changes.
func TestAppealsReverseBucketOnlyForBans(t *testing.T) {
	if ops.NeedsBucket([]string{"appeals", "reverse", "x"}) || !ops.NeedsBucket([]string{"ban", "@a"}) || !ops.NeedsBucket([]string{"unban", "@a"}) {
		t.Fatal("NeedsBucket")
	}
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	noBucket := func(args ...string) (string, error) {
		var out bytes.Buffer
		env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Operator: "owner", Notices: e.mode,
			ServerEnv: "prod", Version: "test", NoBucket: true}
		err := env.Run(context.Background(), args)
		return out.String(), err
	}
	c := e.post(ana, "removed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "removed", ev.Rev, "Please look again."), 200, "")
	if _, err := noBucket("appeals", "reverse", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev)); err != nil {
		t.Fatalf("a comment's reversal without a bucket: %v", err)
	}
	if e.state(c) != "visible" {
		t.Fatal("not restored")
	}
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "x")
	bv := e.banEvent(ben)
	e.seen(ben, bv.ID, bv.Rev)
	e.want(e.appeal(ben, bv.ID, "ban", bv.Rev, "Please lift my ban."), 200, "")
	before := e.snapshot()
	if _, err := noBucket("appeals", "reverse", bv.ID, "--account", "@ben", "--rev", itoa(bv.Rev)); err == nil || !strings.Contains(err.Error(), "bucket") {
		t.Fatalf("a ban's reversal without a bucket: %v", err)
	}
	if e.snapshot() != before {
		t.Fatal("the refused reversal changed something")
	}
}

// A log row naming an account waits for a Delete Account in progress, so
// the deletion's clearing sees it, or it names nobody: no comment or appeal
// row names a deleted account, whichever goes first.
func TestALogRowWaitsForADeleteAccountInProgress(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	var pid int
	if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	// Delete Account's first lock: the account's row.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, ana.id); err != nil {
		t.Fatal(err)
	}
	shown := make(chan error, 1)
	go func() {
		_, err := e.ops("appeals", "show", ev.ID)
		shown <- err
	}()
	for i := 0; e.blockers(pid) == 0; i++ {
		select {
		case err := <-shown:
			t.Fatalf("the log row did not wait for the account's lock: %v", err)
		case <-time.After(10 * time.Millisecond):
		}
		if i == 1000 {
			t.Fatal("appeals show neither waited nor finished")
		}
	}
	deleted := make(chan error, 1)
	go func() { deleted <- e.app.Auth.DeleteWithoutSession(context.Background(), ana.id, true, nil, nil) }()
	for i := 0; e.blockers(pid) < 2 && i < 1000; i++ {
		time.Sleep(10 * time.Millisecond)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-shown; err != nil {
		t.Fatal(err)
	}
	if err := <-deleted; err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE account_id = $1 AND (command LIKE 'comments %' OR command LIKE 'appeals %')`, ana.id); n != 0 {
		t.Fatalf("%d comment or appeal log rows name the deleted account", n)
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'appeals show' AND note = $1`, ev.ID) != 1 {
		t.Fatal("the show's row went")
	}
}

// A previous build's Delete Account left its comment and appeal log rows
// naming the account: the daily job clears them; a ban's row keeps it.
func TestTheJobClearsAGoneAccountFromTheLog(t *testing.T) {
	e := newEnv(t)
	gone := ids.NewV4()
	e.exec(`INSERT INTO ops_log (at, command, account_id, note) VALUES ($1, 'comments hold', $2, 'x'), ($1, 'appeals show', $2, 'y'), ($1, 'ban', $2, 'z')`, e.clock.Now(), gone)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM ops_log WHERE account_id = $1`, gone) != 1 || e.count(`SELECT count(*) FROM ops_log WHERE account_id = $1 AND command = 'ban'`, gone) != 1 {
		t.Fatal("the log still names a gone account outside its ban")
	}
}
