package notices_test

import (
	"testing"
)

// Review 93 and 94 (Codex, 2026-12-11): each test failed before its fix.

// 93-1: a generation never repeats for a deleted account either. The
// previous build bans an account, which is then deleted, and retention
// forgets its ban count: the generation read before the ban is refused.
// A sanction written after the deletion (no account row) moves it too.
func TestAGenerationNeverRepeatsForADeletedAccount(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	read := e.generation(ana)
	e.oldBan(ana)
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	e.runJob("expire_mod_events")
	after := e.generation(ana)
	if after == read {
		t.Fatalf("the generation %s came back once the deleted account's count went", after)
	}
	e.refused("not as you read it", "unban", ana.id.String(), "--generation", read)
	// The previous build lifts the deleted account's ban: no account row.
	e.exec(`DELETE FROM tombstones WHERE account_id = $1`, ana.id)
	e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, ana.id, e.clock.Now())
	if g := e.generation(ana); g == after {
		t.Fatalf("a deleted account's unban left its generation at %s", g)
	}
}

// 93-2: a retention run leaves one stamp floor row, even when it forgets
// ban counts after compacting.
func TestRetentionLeavesOneFloorRow(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	for _, u := range []*user{ana, ben} {
		e.oldBan(u)
		e.oldUnban(u)
	}
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM stamp_floor`); n != 1 {
		t.Fatalf("retention left %d stamp floor rows", n)
	}
}

// 94-1: the previous build holds a comment again long after an earlier
// hold and restore, and the backfill runs between its state and its log
// row (two transactions): the decision it inferred from the ancient hold
// is decided again from the late row, with that hold's time, and holds the
// comment's recent report.
func TestALateHoldRowIsNeverHiddenByAnOlderOne(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held long ago")
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, e.clock.Now(), c.String())
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, e.clock.Now(), c.String())
	e.clock.Advance(200 * day)
	recent := e.report(ben, c)
	// The previous build holds it again: the state first...
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
	held := e.clock.Now()
	e.mustOps("notices", "backfill")                                                                     // ...the backfill runs between...
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, held, c.String()) // ...then its log row
	e.mustOps("notices", "backfill")
	at := e.str(`SELECT at::text FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active'`, c)
	if want := e.str(`SELECT $1::timestamptz::text`, held); at != want {
		t.Fatalf("the hold's decision is dated %s, not the hold's time %s", at, want)
	}
	if e.count(`SELECT count(*) FROM report_holds WHERE kind = 'comment' AND report_id = $1`, recent) != 1 {
		t.Fatal("the hold's decision holds no recent report")
	}
}
