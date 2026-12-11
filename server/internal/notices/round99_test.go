package notices_test

import (
	"testing"

	"plainbrowser.com/server/internal/ids"
)

// Review 99 (Codex, 2026-12-11): each test failed before its fix.

// userWithID is user with a chosen account id.
func (e *env) userWithID(handle, id string) *user {
	e.t.Helper()
	u := e.user(handle)
	want, err := ids.Parse(id)
	if err != nil {
		e.t.Fatal(err)
	}
	// Move the account to the chosen id (no decision names it yet).
	e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id)
		SELECT $2, created_at, state, NULL, $3 FROM accounts WHERE id = $1`, u.id, want, want[:])
	e.exec(`UPDATE sessions SET account_id = $2 WHERE account_id = $1`, u.id, want)
	e.exec(`UPDATE devices SET account_id = $2 WHERE account_id = $1`, u.id, want)
	e.exec(`DELETE FROM accounts WHERE id = $1`, u.id)
	e.exec(`UPDATE accounts SET handle = $2 WHERE id = $1`, want, handle)
	u.id = want
	return u
}

// 99-1: two accounts never share a generation, whatever their ids: these
// two collided under a 32-bit hash of the id.
func TestTwoAccountsNeverShareAGeneration(t *testing.T) {
	e := newEnv(t)
	a := e.userWithID("ana", "14af9194-5faf-47e1-9725-c17748420f4a")
	b := e.userWithID("bob", "fb68b112-0eb6-47c6-92d0-5f1ad5058b8e")
	if ga, gb := e.generation(a), e.generation(b); ga == gb {
		t.Fatalf("two accounts share the generation %s", ga)
	}
	e.refused("not as you read it", "ban", "@bob", "--rule", "3", "--reason", "account", "--generation", e.generation(a))
}

// 99-4: retention deleting an older decision of a target makes a token
// read before it stale, even when it moves neither the floor nor the
// target's last revision: a comment with an old reversed hold and a
// standing one, and an account with an old reversed ban and a standing one.
func TestDeletingAnOlderDecisionMakesTheTokenStale(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held, restored, held again")
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, c, e.clock.Now().Add(1000*day))
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	_, rev, _ := e.commentRead(c)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(rev))
	_, _, tr := e.commentRead(c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--rev", itoa(tr))
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	e.mustOps("unban", "@ben", "--rev", e.banRev(ben))
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account", "--rev", e.banRev(ben))
	e.exec(`INSERT INTO mod_floor (rev) VALUES (100)`) // the floor already above every revision here
	tok, rev, _ := e.commentRead(c)
	gen, banRev := e.generation(ben), e.banRev(ben)
	e.clock.Advance(400 * day)
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c); n != 1 {
		t.Fatalf("retention left %d decisions of the comment, want the standing one", n)
	}
	if n := e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, ben.id); n != 1 {
		t.Fatalf("retention left %d ban decisions, want the standing one", n)
	}
	e.refused("not the one you read", "comments", "restore", c.String(), "--account", "@ana", "--incarnation", tok, "--rev", itoa(rev))
	e.refused("not as you read it", "unban", "@ben", "--generation", gen, "--rev", banRev)
}

// 99-3: the wait for a comment's decision is bounded by its own
// restriction's 180 days, never by a keep's end another decision moved: a
// removal the previous build made that the backfill never decides (no log
// row names its rule), then a ban on its report, lifted.
func TestACommentsWaitEndsWithItsOwnRestriction(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "removed by the previous build")
	cr := e.report(ben, c)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	// comments_kept dates the wait by the database's clock; the tests' clock
	// is a fake one: the keep as it would be at the removal's time.
	e.exec(`UPDATE report_keeps SET waits_since = $2, kept_until = $2::timestamptz + interval '173 days' WHERE kind = 'comment' AND report_id = $1`,
		cr, e.clock.Now())
	e.clock.Advance(100 * day)
	e.mustOps("notices", "backfill") // no decision: no log row names the removal's rule
	e.mustOps("ban", "@ana", "--rule", "6", "--comment-report", cr.String())
	e.mustOps("unban", "@ana", "--rev", e.banRev(ana))
	e.clock.Advance(90 * day) // 190 days after the removal
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM report_keeps WHERE kind = 'comment' AND report_id = $1`, cr); n != 0 {
		t.Fatal("the comment's wait outlived its own restriction's 180 days")
	}
}
