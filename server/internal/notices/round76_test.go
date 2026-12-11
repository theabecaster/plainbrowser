package notices_test

import (
	"testing"
	"time"
)

// The fixes after code review 76: each test failed before its fix.

// Review 76-1: the previous build removes a removed comment again under
// another rule in two transactions, the state first and its log row after.
// A backfill between the two decides with the earlier row's rule; the log
// row moves the comment's count again, so the decision is no longer its
// target's (an answer at its revision is refused) and the next backfill
// decides with the rule the log row names.
func TestABackfillBetweenTheStateAndItsLogRowDecidesAgain(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed twice")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3")
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c) // the previous build's first transaction
	e.mustOps("notices", "backfill")
	between := e.eventOf(`comment_id = $1 AND kind = 'comment' AND state = 'active'`, c)
	if between.ID == "" {
		t.Fatal("the backfill left the removal without a decision")
	}
	e.clock.Advance(time.Minute)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 6, $2)`, e.clock.Now(), c.String()) // its second
	e.refused("changed since this decision", "comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(between.Rev))
	e.mustOps("notices", "backfill")
	if got := e.str(`SELECT phase || ':' || rule::text FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active'`, c); got != "removed:6" {
		t.Fatalf("the removal in force is %s, want the log row's rule 6", got)
	}
}
