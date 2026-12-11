package notices_test

import (
	"strings"
	"testing"
	"time"
)

// The fixes after code review 72: each test failed before its fix.

// Review 72-4: the previous build removes an already removed comment again
// under another rule (its state stays 'removed'). That is a change of the
// comment: the silent decision is no longer its target's, so a delayed
// unsilence is refused, and the backfill makes the removal in force its own
// decision, with that build's rule, told as any removal is.
func TestAPreviousBuildsRemovalOfARemovedCommentIsAChange(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	q := e.post(ana, "bulk words")
	e.mustOps("comments", "remove", q.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk spam")
	old := e.commentEvent(q)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, q)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 1, $2)`, e.clock.Now(), q.String())
	e.refused("changed since this decision", "comments", "unsilence", q.String(), "--account", "@ana", "--rev", itoa(old.Rev))
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "events reversed 1") {
		t.Fatalf("backfill: %s", out)
	}
	if e.str(`SELECT state FROM mod_events WHERE id::text = $1`, old.ID) != "reversed" ||
		e.str(`SELECT phase || ':' || rule::text || ':' || silent::text FROM mod_events WHERE comment_id = $1 AND state = 'active'`, q) != "removed:1:false" {
		t.Fatal("the removal in force has no decision of its own with its rule")
	}
}
