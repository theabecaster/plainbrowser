package notices_test

import (
	"strings"
	"testing"
	"time"
)

// The fixes after code reviews 73 and 74: each test failed before its fix.

// Review 74-1: the previous build unbans an account and bans it again; the
// active decision is the earlier ban's. status says so, by the backfill's
// own rule, and says it no more once the backfill ran.
func TestStatusCountsADecisionOfAnEarlierBan(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id)
	e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, ana.id, e.clock.Now())
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 5 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 5, $2)`, ana.id, e.clock.Now())
	if out := e.mustOps("status"); !strings.Contains(out, "1 ban decisions not the account's ban as it stands") {
		t.Fatalf("status: %s", out)
	}
	e.mustOps("notices", "backfill")
	if out := e.mustOps("status"); !strings.Contains(out, "every ban has its decision") {
		t.Fatalf("status after the backfill: %s", out)
	}
}

// Review 73-4: the comments' revision floor keeps one row after retention,
// whatever number of decisions went, and a new decision still starts past
// it.
func TestTheRevisionFloorKeepsOneRow(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	var high int
	for i := range 3 {
		c := e.post(ana, "held, restored, gone "+itoa(i))
		e.mustOps("comments", "hold", c.String(), "--account", "@ana")
		e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
		high = e.commentEvent(c).Rev
		e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
		e.clock.Advance(366 * day)
		e.runJob("expire_mod_events")
	}
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM mod_floor`); n != 1 {
		t.Fatalf("the floor has %d rows after retention", n)
	}
	c := e.post(ana, "a new one")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	if cur := e.commentEvent(c); cur.Rev <= high {
		t.Fatalf("a new decision starts at %d, not past the floor %d", cur.Rev, high)
	}
}
