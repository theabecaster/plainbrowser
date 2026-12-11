package notices_test

import (
	"testing"
	"time"
)

// The fixes after code reviews 85 and 86: each test failed before its fix.

// Review 85-1: this build's operator holds a comment; the previous build
// removes it under rule 6, its log row late. A backfill between reads the
// earlier rule-3 row and turns the hold into a removal: that removal is the
// backfill's inference, not the operator's, so the late row contradicts it
// and the next backfill decides again with rule 6.
func TestAnInferredRemovalOfAnOperatorsHoldTakesTheLateRow(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, restored, held")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--rev", e.commentRev(c))
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c) // the previous build's removal; its log row waits
	e.mustOps("notices", "backfill")
	e.clock.Advance(time.Minute)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 6, $2)`, e.clock.Now(), c.String()) // the late row
	e.mustOps("notices", "backfill")
	if got := e.str(`SELECT phase || ':' || rule::text FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active'`, c); got != "removed:6" {
		t.Fatalf("the removal in force is %s, want the late row's rule 6", got)
	}
}

// Review 86-1: once a lifted ban's decisions are gone, nothing names the
// account's ban history: no revision row and no change count. A new ban
// still starts past every revision the old ones had.
func TestNothingNamesALiftedBanAfterRetention(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev))
	old := e.banEvent(ana).Rev
	e.clock.Advance(400 * day)
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1`, ana.id); n != 0 {
		t.Fatalf("retention kept %d decisions", n)
	}
	if n := e.count(`SELECT count(*) FROM (SELECT target FROM target_changes UNION ALL SELECT target FROM target_stamps) t WHERE target = 'b:' || $1::text`, ana.id); n != 0 {
		t.Fatal("the account's ban change count outlived its decisions")
	}
	if e.str(`SELECT coalesce(to_regclass('mod_targets')::text, '')`) != "" {
		if n := e.count(`SELECT count(*) FROM mod_targets WHERE target = 'b:' || $1::text`, ana.id); n != 0 {
			t.Fatal("a revision row names the account")
		}
	}
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	if cur := e.banEvent(ana); cur.Rev <= old {
		t.Fatalf("a new ban starts at %d, not past %d", cur.Rev, old)
	}
}
