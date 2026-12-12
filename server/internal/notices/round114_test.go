package notices_test

import (
	"context"
	"testing"
)

// Reviews 114 and 115 (Codex, 2026-12-11).

// An appeal's answer on a decision whose comment expired and whose account
// the previous build deleted (it leaves the decision) is refused and makes
// no guard for the gone account (114-1).
func TestAnAnswerForADeletedAccountMakesNoGuard(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "held")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "hidden", ev.Rev, "This was a fair comment."), 200, "")
	ev = e.commentEvent(c)
	// Its thread expired, then the previous build deleted the account: its
	// rows go, the decision stays (that build knows no decisions).
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	ctx := context.Background()
	deletion, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer deletion.Rollback(ctx) //nolint:errcheck
	for _, sql := range []string{
		`SET LOCAL session_replication_role = replica`,
		`DELETE FROM account_guard WHERE account_id = $1`,
		`DELETE FROM accounts WHERE id = $1`,
	} {
		var args []any
		if sql[0] == 'D' {
			args = []any{ana.id}
		}
		if _, err := deletion.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	if err := deletion.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := e.ops("appeals", "reverse", ev.ID, "--account", ana.id.String(), "--rev", itoa(ev.Rev)); err == nil {
		t.Fatal("an answer was given for a deleted account")
	}
	if n := e.count(`SELECT count(*) FROM account_guard WHERE account_id = $1`, ana.id); n != 0 {
		t.Fatal("the answer made a guard for a deleted account")
	}
}

// The previous build bans a banned account again on the report, with the
// same rule: the backfill's decision keeps the first ban's date. Once that
// decision's window has passed with no appeal, the report is let go; the
// later sanction does not keep it waiting for a decision dated after it
// (115-1).
func TestARepeatedBanDoesNotKeepTheReportPastItsWindow(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "the person's words")
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, c, e.clock.Now().Add(5000*day))
	cr := e.report(ben, c)
	e.mustOps("ban", "@ana", "--rule", "6", "--comment-report", cr.String())
	e.clock.Advance(10 * day)
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at, report_id) VALUES ($1, 'ban', 6, $2, $3)`, ana.id, e.clock.Now(), cr)
	e.runJob("expire_mod_events")
	ban := e.banEvent(ana)
	if ban.State != "active" {
		t.Fatalf("the ban's decision is %s", ban.State)
	}
	e.seen(ana, ban.ID, ban.Rev)
	e.clock.Advance(91 * day)
	e.runJob("expire_mod_events")
	e.runJob("expire_mod_events")
	if e.is(`SELECT count(*) FROM report_keeps WHERE kind = 'comment' AND report_id = $1`, cr) {
		t.Fatal("the report is kept past the ban decision's window for a sanction the backfill already decided")
	}
}
