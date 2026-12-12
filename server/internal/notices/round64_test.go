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

// currents is the list's current flag of each entry, by id.
func (e *env) currents(u *user) map[string]bool {
	e.t.Helper()
	out := map[string]bool{}
	for _, n := range e.notices(u).list("notices") {
		id, _ := n["id"].(string)
		c, ok := n["current"].(bool)
		if !ok {
			e.t.Fatalf("notice %s has no bool current: %v", id, n)
		}
		out[id] = c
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
		if n := e.one(u, ev.ID); n["state"] != "reversed" || n["toast"] != true || n["current"] != true {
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
		again := e.banEvent(u)
		if l := e.toasts(u); l[old.ID] || !l[again.ID] {
			t.Fatalf("while banned the list asks for toasts %v (the old unban %s)", l, old.ID)
		}
		if c := e.currents(u); c[old.ID] || !c[again.ID] {
			t.Fatalf("while banned the list reads current %v (old unban %s, new ban %s)", c, old.ID, again.ID)
		}
		if n := e.one(u, old.ID); n["toast"] != false || n["seen"] != false || n["current"] != false {
			t.Fatalf("while banned the entry asks for a toast or reads current: %v", n)
		}
		if n := e.one(u, again.ID); n["current"] != true {
			t.Fatalf("while banned the new ban entry is not current: %v", n)
		}
	}
	// An app that read the list before the ban acknowledges the old unban:
	// seen, and no toast claimed.
	if n := e.seen(ana, first["ana"].ID, first["ana"].Rev); n["seen"] != true || n["toast"] != false || n["claimed"] != false || n["current"] != false {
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
	if c := e.currents(ben); !c[cur.ID] || c[first["ben"].ID] {
		t.Fatalf("after the second unban the list reads current %v (newest %s, old %s)", c, cur.ID, first["ben"].ID)
	}
	if n := e.seen(ben, cur.ID, e.banEvent(ben).Rev); n["claimed"] != true || n["current"] != true {
		t.Fatalf("the newest unban's toast is not claimed: %v", n)
	}
	if n := e.seen(ben, first["ben"].ID, first["ben"].Rev); n["claimed"] != false || n["current"] != false {
		t.Fatalf("the old unban's toast is claimed too: %v", n)
	}
}

// Codex 137-1: a reversed comment decision is current only while no newer
// decision has acted on that comment. Once the restored comment is held or
// removed again, the old entry reads current: false (in both the list and
// the one-entry read), and the new entry reads current: true. A report
// entry is always current: true.
func TestARestoredCommentHiddenAgainIsNotCurrent(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "restored, then hidden again")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	old := e.commentEvent(c)
	e.seen(ana, old.ID, old.Rev)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(old.Rev))
	old = e.commentEvent(c)
	if n := e.one(ana, old.ID); n["state"] != "reversed" || n["restored"] != true || n["current"] != true {
		t.Fatalf("restored comment before re-hide: %v", n)
	}
	if cur := e.currents(ana); !cur[old.ID] {
		t.Fatalf("list before re-hide: %v", cur)
	}
	// The same comment is held again: a new decision takes over.
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--rev", e.commentRev(c))
	again := e.commentEvent(c)
	if again.ID == old.ID || again.State != "active" {
		t.Fatalf("no new comment decision: %+v", again)
	}
	if cur := e.currents(ana); cur[old.ID] || !cur[again.ID] {
		t.Fatalf("after re-hide the list reads current %v (old %s, new %s)", cur, old.ID, again.ID)
	}
	if n := e.one(ana, old.ID); n["state"] != "reversed" || n["restored"] != false || n["current"] != false {
		t.Fatalf("old reversed entry after re-hide: %v", n)
	}
	if n := e.one(ana, again.ID); n["state"] != "active" || n["current"] != true {
		t.Fatalf("new hold entry: %v", n)
	}
	// A held comment restored and then removed again follows the same rule.
	d := e.post(ana, "held, restored, then removed")
	e.mustOps("comments", "hold", d.String(), "--account", "@ana")
	holdOld := e.commentEvent(d)
	e.seen(ana, holdOld.ID, holdOld.Rev)
	e.mustOps("comments", "restore", d.String(), "--account", "@ana", "--rev", itoa(holdOld.Rev))
	holdOld = e.commentEvent(d)
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "2", "--rev", e.commentRev(d))
	removedAgain := e.commentEvent(d)
	if removedAgain.ID == holdOld.ID || removedAgain.State != "active" {
		t.Fatalf("no new removal decision: %+v", removedAgain)
	}
	if cur := e.currents(ana); cur[holdOld.ID] || !cur[removedAgain.ID] {
		t.Fatalf("after re-removal the list reads current %v (old %s, new %s)", cur, holdOld.ID, removedAgain.ID)
	}
	if n := e.one(ana, holdOld.ID); n["current"] != false {
		t.Fatalf("old restored hold after re-removal: %v", n)
	}
	if n := e.one(ana, removedAgain.ID); n["current"] != true {
		t.Fatalf("new removal entry: %v", n)
	}
	// A report entry is always current: true.
	repComment := e.post(ana, "reported, no action")
	cr := e.report(ben, repComment)
	e.mustOps("reports", "close", cr.String(), "--outcome", "no_action", "--rev", itoa(e.crev(cr)))
	repList := e.notices(ben).list("notices")
	if len(repList) != 1 || repList[0]["kind"] != "report" || repList[0]["current"] != true {
		t.Fatalf("report entry in list: %v", repList)
	}
	repID := repList[0]["id"].(string)
	if n := e.one(ben, repID); n["kind"] != "report" || n["current"] != true {
		t.Fatalf("report entry one-read: %v", n)
	}
	if n := e.seen(ben, repID, 1); n["kind"] != "report" || n["current"] != true {
		t.Fatalf("report entry seen: %v", n)
	}
}

// Codex 138-2 / 139-2: a reversed comment reads restored: true only while
// its comment row still exists in a visible state. Deleting a restored reply
// (row deleted) or a restored top-level comment with replies (state 'deleted')
// makes the reversal read restored: false in both the list and one-entry read,
// while another still-visible restored comment on the same page keeps
// restored: true.
func TestARestoredCommentDeletedLaterIsNotBack(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	reply := func(u *user, parent ids.ID, body string) ids.ID {
		t.Helper()
		e.clock.Advance(time.Second)
		id := ids.NewV7(e.clock.Now())
		e.want(e.call("POST", "/v1/comments", u.token, map[string]any{
			"id": id, "host": host, "parent_id": parent, "body": body,
		}), 201, "")
		return id
	}
	listByID := func(u *user) map[string]map[string]any {
		t.Helper()
		out := map[string]map[string]any{}
		for _, n := range e.notices(u).list("notices") {
			id, _ := n["id"].(string)
			out[id] = n
		}
		return out
	}

	// Case 1: a removed reply is restored, then deleted by its author (row deleted).
	root := e.post(ben, "thread root")
	r := reply(ana, root, "a reply restored then deleted")
	e.mustOps("comments", "remove", r.String(), "--account", "@ana", "--rule", "6")
	replyEv := e.commentEvent(r)
	e.seen(ana, replyEv.ID, replyEv.Rev)
	e.mustOps("comments", "restore", r.String(), "--account", "@ana", "--rev", itoa(replyEv.Rev))
	replyEv = e.commentEvent(r)
	if n := e.one(ana, replyEv.ID); n["state"] != "reversed" || n["restored"] != true || n["current"] != true {
		t.Fatalf("restored reply before delete (one): %v", n)
	}
	if n := listByID(ana)[replyEv.ID]; n["state"] != "reversed" || n["restored"] != true || n["current"] != true {
		t.Fatalf("restored reply before delete (list): %v", n)
	}

	e.want(e.call("DELETE", "/v1/comments/"+r.String(), ana.token, nil), 204, "")
	if st := e.state(r); st != "gone" {
		t.Fatalf("deleted reply state %q, want gone", st)
	}
	if n := e.one(ana, replyEv.ID); n["state"] != "reversed" || n["restored"] != false || n["current"] != true {
		t.Fatalf("restored reply after delete (one): %v", n)
	}
	if n := listByID(ana)[replyEv.ID]; n["state"] != "reversed" || n["restored"] != false || n["current"] != true {
		t.Fatalf("restored reply after delete (list): %v", n)
	}
	if n := e.seen(ana, replyEv.ID, replyEv.Rev); n["state"] != "reversed" || n["restored"] != false || n["current"] != true {
		t.Fatalf("restored reply after delete (seen): %v", n)
	}

	// Case 2: a removed top-level comment with replies is restored, then
	// deleted by its author (stays as a row with state 'deleted').
	top := e.post(ana, "top-level restored then deleted")
	_ = reply(ben, top, "a reply keeping the parent row")
	e.mustOps("comments", "remove", top.String(), "--account", "@ana", "--rule", "6")
	topEv := e.commentEvent(top)
	e.seen(ana, topEv.ID, topEv.Rev)
	e.mustOps("comments", "restore", top.String(), "--account", "@ana", "--rev", itoa(topEv.Rev))
	topEv = e.commentEvent(top)
	if n := e.one(ana, topEv.ID); n["state"] != "reversed" || n["restored"] != true {
		t.Fatalf("restored top-level before delete (one): %v", n)
	}
	if n := listByID(ana)[topEv.ID]; n["state"] != "reversed" || n["restored"] != true {
		t.Fatalf("restored top-level before delete (list): %v", n)
	}

	// A third restored comment left visible checks that the batched page query
	// keeps restored: true for live comments alongside deleted ones.
	live := e.post(ana, "still visible after restore")
	e.mustOps("comments", "remove", live.String(), "--account", "@ana", "--rule", "6")
	liveEv := e.commentEvent(live)
	e.seen(ana, liveEv.ID, liveEv.Rev)
	e.mustOps("comments", "restore", live.String(), "--account", "@ana", "--rev", itoa(liveEv.Rev))
	liveEv = e.commentEvent(live)

	e.want(e.call("DELETE", "/v1/comments/"+top.String(), ana.token, nil), 204, "")
	if st := e.state(top); st != "deleted" {
		t.Fatalf("deleted top-level with replies state %q, want deleted", st)
	}
	if n := e.one(ana, topEv.ID); n["state"] != "reversed" || n["restored"] != false {
		t.Fatalf("restored top-level after delete (one): %v", n)
	}
	list := listByID(ana)
	if n := list[topEv.ID]; n["state"] != "reversed" || n["restored"] != false {
		t.Fatalf("restored top-level after delete (list): %v", n)
	}
	if n := list[replyEv.ID]; n["state"] != "reversed" || n["restored"] != false {
		t.Fatalf("restored reply after second delete (list): %v", n)
	}
	if n := list[liveEv.ID]; n["state"] != "reversed" || n["restored"] != true {
		t.Fatalf("still-visible restored comment on the same page (list): %v", n)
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
