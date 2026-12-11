package notices_test

import (
	"context"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The lead's rulings on reviews 72/73 and 70 (2026-12-11): each test failed
// before its fix.

// A hold or removal never acts on another comment than the one the
// operator read: its author deleted it and posted again under the same id
// between the read and the command. comments show gives the comment's
// incarnation; a command given a stale one is refused and changes nothing.
// Without --incarnation it still acts, with a warning on stderr.
func TestAHoldNeverActsOnACommentPostedAgain(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	read := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"]
	token, _ := read.(string)
	if token == "" {
		t.Fatalf("comments show --json gives no incarnation: %v", read)
	}
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // its author deletes it...
	now := e.clock.Now()
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		SELECT $1, host, account_id, 'different words', '\x00', 'visible', author_tag, $2, $2, expires_at FROM comments WHERE id = $3`,
		c, now, e.post(ana, "a template row")) // ...and posts again under the same id
	for _, verb := range []string{"hold", "remove"} {
		args := []string{"comments", verb, c.String(), "--account", "@ana", "--incarnation", token}
		if verb == "remove" {
			args = append(args, "--rule", "6")
		}
		e.refused("not the one you read", args...)
	}
	fresh := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	if fresh == token {
		t.Fatal("the comment posted again has the same incarnation")
	}
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--incarnation", fresh)
	if e.state(c) != "held" {
		t.Fatal("the hold with the comment's own incarnation did not act")
	}
	e.warned.Reset()
	d := e.post(ana, "held without the flag")
	if out := e.mustOps("comments", "hold", d.String(), "--account", "@ana"); strings.Contains(out, "warning") {
		t.Fatalf("the warning went to stdout: %s", out)
	}
	if !strings.Contains(e.warned.String(), "--incarnation") || e.state(d) != "held" {
		t.Fatalf("without the flag: state %s, stderr %q", e.state(d), e.warned.String())
	}
}

// ban --reason takes a code where Plain saw it first-hand (account or
// comments), never free text: ops_log keeps no words. The code is the
// decision's basis, as the notice says it.
func TestABanReasonIsACodeNotText(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.refused("no free text", "ban", "@ana", "--rule", "3", "--reason", "harassment in DMs to @ben")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "comments")
	if got := e.str(`SELECT basis FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, ana.id); got != "comments" {
		t.Fatalf("the ban's basis is %s", got)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE command = 'ban' AND note IS NOT NULL AND note NOT IN ('account', 'comments')`); n != 0 {
		t.Fatal("a ban's log row holds free text")
	}
}

// Review 89-1: two comments under one id never share an incarnation, even
// posted again in the same microsecond (a clock stepped back, or the
// previous build's insert): the database numbers every comment it inserts.
func TestARepostInTheSameMicrosecondHasItsOwnIncarnation(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	token := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	created := e.str(`SELECT created_at::text FROM comments WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		SELECT $1, host, account_id, 'different words', '\x00', 'visible', author_tag, $2::timestamptz, $2::timestamptz, expires_at FROM comments WHERE id = $3`,
		c, created, e.post(ana, "a template row")) // the same instant
	e.refused("not the one you read", "comments", "hold", c.String(), "--account", "@ana", "--incarnation", token)
}

// Review 88-1: a ban the previous build makes during the deploy overlap,
// after the backfill ran, keeps the report it rests on from its own
// transaction (0031's sanctions_kept), in either report table: neither
// build's purge, nor the daily release of keeps, deletes it before the
// backfill gives the ban its decision and the decision holds the report.
// Once nothing rests on it, both builds' retention applies as before.
func TestAnOldBuildBanKeepsItsReportAtOnce(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	cr := e.report(ben, e.post(cy, "reported early"))
	e.clock.Advance(85 * day)
	e.mustOps("notices", "backfill") // the deploy's backfill: nothing to decide yet
	// The previous build bans ana on the Messages report and cy on the
	// comment report: its sanction names no report_kind.
	for _, b := range []struct {
		u      *user
		report ids.ID
	}{{ana, m}, {cy, cr}} {
		e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, b.u.id, e.clock.Now())
		e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 2, $2, $3)`, b.u.id, b.report, e.clock.Now())
	}
	kept := func(when string) {
		t.Helper()
		if e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 1 || e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 {
			t.Fatalf("%s: a report a ban rests on was deleted", when)
		}
	}
	// 95 days after the reports, before any backfill: the daily release of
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
	// The repair: the backfill gives both bans their decision, which holds
	// the reports.
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_holds WHERE (kind = 'message' AND report_id = $1) OR (kind = 'comment' AND report_id = $2)`, m, cr) != 2 {
		t.Fatal("the backfilled bans hold no reports")
	}
	e.runJob("expire_mod_events")
	e.oldPurge()
	e.runJob("expire_reports")
	kept("after the backfill")
	// Both bans lifted: nothing rests on the reports, and both builds'
	// retention deletes them.
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev))
	e.mustOps("unban", "@cy", "--rev", itoa(e.banEvent(cy).Rev))
	e.runJob("expire_mod_events")
	e.oldPurge()
	if e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m)+e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 0 ||
		e.count(`SELECT count(*) FROM report_keeps`) != 0 {
		t.Fatal("a report outlived the bans that rested on it")
	}
}

// generation is account history's generation token for u ("" when none).
func (e *env) generation(u *user) string {
	e.t.Helper()
	g, _ := decode(e.t, e.mustOps("account", "history", u.id.String(), "--json"))["generation"].(string)
	return g
}

// Review 88-2: a ban command never runs again on an account that is not
// as the operator read it, even once retention deleted every decision and
// ban count it had. account history gives the account's generation; ban,
// unban, invite hold|release and moderators add|remove take --generation
// and refuse a stale one under the account's lock, changing nothing.
// Without the flag they act and warn on stderr.
func TestABanIsNeverReplayedAfterRetention(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	read := e.generation(ana)
	if read == "" {
		t.Fatal("account history --json gives no generation")
	}
	if out := e.mustOps("account", "history", "@ana"); !strings.Contains(out, "generation "+read) {
		t.Fatalf("account history prints no generation: %s", out)
	}
	ban := []string{"ban", "@ana", "--rule", "3", "--reason", "account", "--generation", read}
	e.mustOps(ban...)
	after := e.generation(ana)
	if after == read {
		t.Fatal("a ban did not move the generation")
	}
	// Every account verb refuses the generation read before the ban.
	for _, args := range [][]string{
		{"unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev), "--generation", read},
		{"invite", "release", "@ana", "--generation", read},
		{"moderators", "add", "@ana", "--generation", read},
	} {
		e.refused("not as you read it", args...)
	}
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev), "--generation", after)
	// A year on, retention deleted the decision and the ban count.
	e.clock.Advance(400 * day)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1`, ana.id)+
		e.count(`SELECT count(*) FROM target_changes WHERE target = 'b:' || $1::text`, ana.id) != 0 {
		t.Fatal("retention kept the ban's decision or count")
	}
	// The first ban, replayed with what was read before it: refused.
	e.refused("not as you read it", ban...)
	fresh := e.generation(ana)
	if fresh == read {
		t.Fatal("the generation after retention is the one read before the ban")
	}
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account", "--generation", fresh)
	// Without the flag: acts, and warns on stderr only.
	e.warned.Reset()
	if out := e.mustOps("invite", "release", "@ana"); strings.Contains(out, "warning") {
		t.Fatalf("the warning went to stdout: %s", out)
	}
	if !strings.Contains(e.warned.String(), "--generation") {
		t.Fatalf("no warning without --generation: %q", e.warned.String())
	}
}
