package notices_test

import (
	"context"
	"testing"

	"plainbrowser.com/server/internal/modevents"
)

// Review 96-2: a hold the previous build makes during the deploy overlap
// keeps the comment's reports from its own transaction (0031's
// comments_kept): neither build's purge, nor the daily release of keeps,
// deletes them before the backfill gives the hold its decision, which then
// holds them. (The trigger dates the keep by the database's clock, not the
// tests' fake one: its end lies past every time this test reaches.)
func TestAnOldBuildHoldKeepsItsReportsAtOnce(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported early")
	cr := e.report(ben, c)
	e.clock.Advance(85 * day)
	e.mustOps("notices", "backfill") // the deploy's backfill: nothing to decide yet
	// The previous build holds it: the state, then its log row.
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, e.clock.Now(), c.String())
	kept := func(when string) {
		t.Helper()
		if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 {
			t.Fatalf("%s: a report the hold rests on was deleted", when)
		}
	}
	// 95 days after the report, before any backfill: the daily release of
	// keeps, then the previous build's purge, then this build's.
	e.clock.Advance(10 * day)
	if err := modevents.Expire(context.Background(), e.app.Pool, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	e.oldPurge()
	kept("the previous build's purge")
	if err := e.app.Devs.ExpireReports(context.Background()); err != nil {
		t.Fatal(err)
	}
	kept("this build's purge")
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_holds WHERE kind = 'comment' AND report_id = $1`, cr) != 1 {
		t.Fatal("the backfilled hold holds no report")
	}
	e.runJob("expire_mod_events")
	e.oldPurge()
	e.runJob("expire_reports")
	kept("after the backfill")
}
