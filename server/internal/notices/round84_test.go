package notices_test

import (
	"testing"
	"time"
)

// The fix after code review 84: the test failed before it.

// Review 84-1: the previous build's log row of a removal arrives late,
// after this build's operator restored the comment and removed it again
// under another rule. The row describes a change this build's decision
// already replaced: it moves nothing, and the operator's decision stands.
// (A row that contradicts a decision the backfill inferred still moves the
// count: round76_test.go.)
func TestALateLogRowNeverReplacesTheOperatorsDecision(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, then again")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3")
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c) // the previous build's removal; its log row waits
	e.mustOps("notices", "backfill")
	inferred := e.eventOf(`comment_id = $1 AND kind = 'comment' AND state = 'active'`, c)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(inferred.Rev))
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", e.commentRev(c))
	operator := e.eventOf(`comment_id = $1 AND kind = 'comment' AND state = 'active'`, c)
	e.clock.Advance(time.Minute)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 3, $2)`, e.clock.Now(), c.String()) // the late row
	e.mustOps("notices", "backfill")
	if cur := e.eventOf(`comment_id = $1 AND kind = 'comment' AND state = 'active'`, c); cur.ID != operator.ID || cur.Rev != operator.Rev {
		t.Fatalf("the late row replaced the operator's decision: %+v, was %+v", cur, operator)
	}
	if got := e.str(`SELECT rule::text FROM mod_events WHERE id::text = $1`, operator.ID); got != "6" {
		t.Fatalf("the operator's removal has rule %s", got)
	}
}
