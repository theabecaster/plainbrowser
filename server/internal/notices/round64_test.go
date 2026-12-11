package notices_test

import (
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The fixes after code reviews 63 and 64: each test failed before its fix.

// one reads one entry through its own route.
func (e *env) one(u *user, id string) map[string]any {
	e.t.Helper()
	return e.want(e.call("GET", "/v1/account/notices/"+id, u.token, nil), 200, "").obj("notice")
}

// toasts is the list's toast flag of each entry, by id.
func (e *env) toasts(u *user) map[string]bool {
	e.t.Helper()
	out := map[string]bool{}
	for _, n := range e.notices(u).list("notices") {
		id, _ := n["id"].(string)
		out[id] = n["toast"] == true
	}
	return out
}

// Review 63-2: an unban the person has not seen yet asks for its toast
// ("Your account is open again") only while that reversal is still the
// account's ban state. Once the account is banned again it asks for none: not
// in the list, not in the entry's own read, and the seen answer claims none
// (an app that read the list before the ban shows nothing). After the next
// unban the newest reversal's toast is offered as usual; the older one, whose
// ban changed since, stays quiet (one "open again", not two).
func TestAnUnseenUnbanAsksNoToastOnceBannedAgain(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	first := map[string]event{}
	for _, u := range []*user{ana, ben} {
		e.mustOps("ban", "@"+u.handle, "--rule", "2", "--reason", "account")
		ev := e.banEvent(u)
		e.seen(u, ev.ID, ev.Rev)
		e.mustOps("unban", "@"+u.handle, "--rev", itoa(ev.Rev))
		ev = e.banEvent(u)
		if n := e.one(u, ev.ID); n["state"] != "reversed" || n["toast"] != true {
			t.Fatalf("the unban asks for no toast: %v", n)
		}
		first[u.handle] = ev
		// Left unseen, the account is banned again.
		e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account", "--rev", e.banRev(u))
		if again := e.banEvent(u); again.ID == ev.ID || again.State != "active" {
			t.Fatalf("no new ban decision: %+v", again)
		}
	}
	for _, u := range []*user{ana, ben} {
		old := first[u.handle]
		if l := e.toasts(u); l[old.ID] || !l[e.banEvent(u).ID] {
			t.Fatalf("while banned the list asks for toasts %v (the old unban %s)", l, old.ID)
		}
		if n := e.one(u, old.ID); n["toast"] != false || n["seen"] != false {
			t.Fatalf("while banned the entry asks for a toast: %v", n)
		}
	}
	// An app that read the list before the ban acknowledges the old unban:
	// seen, and no toast claimed.
	if n := e.seen(ana, first["ana"].ID, first["ana"].Rev); n["seen"] != true || n["toast"] != false || n["claimed"] != false {
		t.Fatalf("the seen answer claims an \"open again\" while banned: %v", n)
	}
	// Ben sees his new ban, then is unbanned again: that unban's toast, and
	// only that one.
	cur := e.banEvent(ben)
	e.seen(ben, cur.ID, cur.Rev)
	e.mustOps("unban", "@ben", "--rev", itoa(cur.Rev))
	if l := e.toasts(ben); !l[cur.ID] || l[first["ben"].ID] {
		t.Fatalf("after the second unban the list asks for toasts %v (newest %s, old %s)", l, cur.ID, first["ben"].ID)
	}
	if n := e.seen(ben, cur.ID, e.banEvent(ben).Rev); n["claimed"] != true {
		t.Fatalf("the newest unban's toast is not claimed: %v", n)
	}
	if n := e.seen(ben, first["ben"].ID, first["ben"].Rev); n["claimed"] != false {
		t.Fatalf("the old unban's toast is claimed too: %v", n)
	}
}

// The previous build's `reports hold <id> off`, copied from
// origin/server-prod (server/internal/ops/ops.go, ops/comments.go).
const (
	oldHoldOffReport        = `UPDATE reports SET hold = false, hold_released_at = $2 WHERE report_id = $1 AND hold`
	oldHoldOffCommentReport = `UPDATE comment_reports SET hold = false, hold_released_at = $2 WHERE id = $1 AND hold`
)

// Review 64-1: a report a decision rests on, on the operator's hold, is
// released by the previous build during the deploy overlap. Its release
// time does not shorten the keep: eight days later that build's purge still
// keeps the report. Once nothing rests on it, the operator's release time
// is what it has, and both builds' retention applies from it.
func TestOldBuildHoldOffKeepsAKeptReport(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported early")
	cr := e.report(ben, c)
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	e.exec(`UPDATE comment_reports SET hold = true, hold_reason = 'lawyer' WHERE id = $1`, cr)
	e.exec(`UPDATE reports SET hold = true, hold_reason = 'lawyer' WHERE report_id = $1`, m)
	e.clock.Advance(85 * day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 2, $2, $3)`, ana.id, m, e.clock.Now())
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_keeps WHERE report_id = ANY($1)`, []ids.ID{cr, m}) != 2 {
		t.Fatal("the decisions keep no reports")
	}
	// The previous build lifts the operator's holds.
	released := e.clock.Now()
	e.exec(oldHoldOffCommentReport, cr, released)
	e.exec(oldHoldOffReport, m, released)
	// Eight days after the release, 93 after the reports: its purge runs.
	e.clock.Advance(8 * day)
	e.oldPurge()
	e.runJob("expire_reports")
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 || e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 1 {
		t.Fatal("the previous build's purge deleted a report a decision rests on, after that build released its hold")
	}
	if e.count(`SELECT count(*) FROM report_keeps WHERE report_id = ANY($1) AND prev_released_at = $2`, []ids.ID{cr, m}, released) != 2 {
		t.Fatal("the keeps do not remember the operator's release")
	}
	// Nothing rests on the reports any more: they get the operator's
	// release time back, and the previous build's purge deletes them.
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev))
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1 AND hold_released_at = $2`, cr, released) != 1 ||
		e.count(`SELECT count(*) FROM reports WHERE report_id = $1 AND hold_released_at = $2`, m, released) != 1 ||
		e.count(`SELECT count(*) FROM report_keeps`) != 0 {
		t.Fatal("the reports did not get the operator's release time back")
	}
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr)+e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 0 {
		t.Fatal("a report outlived its decision and its release")
	}
}

// Review 64-2: the previous build lifts a ban and bans again during the
// deploy overlap. Until the backfill decides again, an appeal of the old
// decision is refused (409 moved with the entry: the app keeps the words
// and offers Try Again), stores nothing and counts as a read; after it, the replacement
// ban's decision takes the appeal.
func TestAnAppealOfAReplacedBanWaitsForTheBackfill(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "2", "--reason", "account")
	old := e.banEvent(ana)
	e.seen(ana, old.ID, old.Rev)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id)
	e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, ana.id, e.clock.Now())
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, ana.id, e.clock.Now())
	reads := func() int {
		return e.count(`SELECT coalesce(sum(n), 0)::int FROM rate_limits WHERE key = $1 AND bucket = 'notices_read'`, ana.id[:])
	}
	before := reads()
	r := e.want(e.appeal(ana, old.ID, "ban", old.Rev, "I never sent spam to anyone."), 409, "moved")
	if r.Body["notice"] == nil || r.Body["notice"].(map[string]any)["id"] != old.ID {
		t.Fatalf("the refusal does not name the entry: %s", r.Raw)
	}
	if e.count(`SELECT count(*) FROM mod_appeals`) != 0 || e.count(`SELECT count(*) FROM rate_limits WHERE key = $1 AND bucket = 'appeal_account'`, ana.id[:]) != 0 {
		t.Fatal("a refused appeal was stored or counted as an appeal")
	}
	if reads() != before+1 {
		t.Fatalf("the refused appeal counted %d reads", reads()-before)
	}
	e.mustOps("notices", "backfill")
	cur := e.banEvent(ana)
	if cur.ID == old.ID || cur.State != "active" {
		t.Fatalf("the backfill made no decision of the new ban: %+v", cur)
	}
	e.seen(ana, cur.ID, cur.Rev)
	e.want(e.appeal(ana, cur.ID, "ban", cur.Rev, "I never sent spam to anyone."), 200, "")
}

// Reviews 65-1 and 67: an acknowledgment of a decision that is not its
// target's claims no toast and starts no appeal window. An unseen removal's
// comment is changed by the previous build, then its thread expires; one
// phone acknowledges the toast it read before: seen, nothing claimed, no
// window. Once the backfill takes the decision as it stands, it is a new
// revision with its toast owed: the other phone's next read shows it unseen
// with its toast (a phone that kept the old revision's facts takes the
// higher one), and its acknowledgment claims it and starts the window.
func TestAnUnclaimedAcknowledgmentKeepsTheToast(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	other := e.session(ana)
	c := e.post(ana, "removed, then gone")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	if n := e.one(ana, ev.ID); n["toast"] != true {
		t.Fatalf("the removal asks for no toast: %v", n)
	}
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	if n := e.seen(ana, ev.ID, ev.Rev); n["seen"] != true || n["toast"] != false || n["claimed"] != false || n["appeal_until"] != nil {
		t.Fatalf("the acknowledgment of a moved decision: %v", n)
	}
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "taken as they stand 1") {
		t.Fatalf("backfill: %s", out)
	}
	var n map[string]any
	for _, x := range e.want(e.call("GET", "/v1/account/notices", other, nil), 200, "").list("notices") {
		if x["id"] == ev.ID {
			n = x
		}
	}
	if n == nil || n["state"] != "active" || n["rev"] != float64(ev.Rev+1) || n["toast"] != true || n["seen"] != false || n["appeal_until"] != nil {
		t.Fatalf("the decision taken as it stands is not a new revision with its toast: %v", n)
	}
	r := e.want(e.call("POST", "/v1/account/notices/seen", other, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": ev.Rev + 1}}}), 200, "")
	if a := r.list("notices")[0]; a["seen"] != true || a["claimed"] != true || a["appeal_until"] == nil || a["can_appeal"] != true {
		t.Fatalf("the owed toast is not claimed, or the window did not start: %v", a)
	}
}

// Review 65-2: an operator's release later than a keep's end is
// remembered too. A held comment's report keeps through day 173; its
// hold is released on day 174; the comment is removed on day 175 (the keep
// goes on) and restored on day 176. Once nothing rests on the report, it
// has the day-174 release, and the previous build's purge keeps it the 7
// days after that release, then deletes it.
func TestALateReleaseOutlivesTheKeep(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported, held")
	cr := e.report(ben, c)
	e.mustOps("reports", "hold", cr.String(), "on", "--reason", "lawyer")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	if e.count(`SELECT count(*) FROM report_keeps WHERE report_id = $1`, cr) != 1 {
		t.Fatal("the hold keeps no report")
	}
	e.clock.Advance(174 * day)
	e.mustOps("reports", "hold", cr.String(), "off", "--reason", "done")
	released := e.str(`SELECT hold_released_at::text FROM comment_reports WHERE id = $1`, cr)
	e.clock.Advance(day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", itoa(e.commentEvent(c).Rev))
	e.clock.Advance(day)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM report_keeps`) != 0 {
		t.Fatal("the keep outlived its decision")
	}
	if got := e.str(`SELECT hold_released_at::text FROM comment_reports WHERE id = $1`, cr); got != released {
		t.Fatalf("the report's release is %s, not the operator's %s", got, released)
	}
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 {
		t.Fatal("the previous build's purge deleted the report 2 days after its release")
	}
	e.clock.Advance(6 * day)
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 0 {
		t.Fatal("the report outlived its release's 7 days")
	}
}
