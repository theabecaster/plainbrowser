package notices_test

import (
	"context"
	"strings"
	"testing"
)

// Review 112 (Codex, 2026-12-11).

// The previous build bans a banned account again on another report with the
// same rule: its row does not change, only a new record is written. The
// account's generation moves all the same, so an unban read before it is
// refused (112-1).
func TestABanAgainWithTheSameRuleMovesTheGeneration(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	read := e.generation(ana)
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 6, $2)`, ana.id, e.clock.Now())
	if e.generation(ana) == read {
		t.Fatal("the generation stayed after the previous build banned the account again")
	}
	if _, err := e.ops("unban", "@ana", "--generation", read); err == nil {
		t.Fatal("an unban on the generation read before the second ban ran")
	}
}

// The backfill of a decision whose comment is gone takes the account's row
// before the guard: a deletion that finishes meanwhile (and takes the
// decision with it) gets no guard back (112-2). The deletion here is the
// rows Delete Account removes, with the foreign keys' triggers off for its
// transaction only.
func TestTheBackfillMakesNoGuardForAnAccountDeletedMeanwhile(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "held")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	// The previous build restored it, then its thread expired: the decision
	// stands alone and is no longer its comment's, so the backfill takes it.
	e.oldState(c, "visible")
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1 AND state = 'active'`, c) != 1 {
		t.Fatal("no lone decision to backfill")
	}
	ctx := context.Background()
	deletion, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer deletion.Rollback(ctx) //nolint:errcheck
	for _, sql := range []string{
		`SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`,
		`SET LOCAL session_replication_role = replica`,
		`DELETE FROM account_guard WHERE account_id = $1`,
		`DELETE FROM mod_events WHERE account_id = $1`,
		`DELETE FROM accounts WHERE id = $1`,
	} {
		var args []any
		if strings.Contains(sql, "$1") {
			args = []any{ana.id}
		}
		if _, err := deletion.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan error, 1)
	go func() {
		_, err := e.ops("notices", "backfill")
		done <- err
	}()
	waitBlocked(t, e, done)
	if err := deletion.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM account_guard WHERE account_id = $1`, ana.id); n != 0 {
		t.Fatal("the backfill made a guard for an account deleted meanwhile")
	}
}
