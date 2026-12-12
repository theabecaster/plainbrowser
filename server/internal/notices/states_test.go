package notices_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
)

// The event's transitions (design §8, E1 to E11) and the appeal's (A1 to
// A5), each with its side effects; and every rejection, with nothing
// changed.

func (e *env) outbox(event string) string {
	e.t.Helper()
	return e.str(`SELECT string_agg(channel || rev || state, ',' ORDER BY id) FROM mod_outbox WHERE event_id::text = $1`, event)
}

func (e *env) holds(event string) int {
	return e.count(`SELECT count(*) FROM report_holds WHERE event_id::text = $1`, event)
}

// E1 by the operator: the comment is held, the decision recorded quiet
// (no toast, nothing sent), resting on the open reports.
func TestE1Hold(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "a comment")
	e.report(ben, c)
	out := e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	if !strings.HasPrefix(out, c.String()+": held") || !strings.Contains(out, "@ana") || !strings.Contains(out, `"a comment"`) || !strings.Contains(out, "rev 1") {
		t.Fatalf("line: %s", out)
	}
	ev := e.commentEvent(c)
	if e.state(c) != "held" || ev.Phase != "hidden" || ev.State != "active" || ev.Rev != 1 || ev.ToastRev != 0 || e.holds(ev.ID) != 1 || e.outbox(ev.ID) != "<null>" {
		t.Fatalf("hold: %s %+v holds %d outbox %s", e.state(c), ev, e.holds(ev.ID), e.outbox(ev.ID))
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments hold' AND account_id = $1`, ana.id) != 1 {
		t.Fatal("the log row names no account")
	}
	// A repeat says so and changes nothing (no second event, no log row).
	before := e.snapshot()
	if out := e.mustOps("comments", "hold", c.String(), "--account", "@ana"); !strings.Contains(out, "already held") {
		t.Fatalf("repeat: %s", out)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments hold'`) != 1 {
		t.Fatal("a repeated hold changed something")
	}
	// The notice: quiet, hidden, no reporter, no count.
	n := e.notices(ana).list("notices")[0]
	if n["phase"] != "hidden" || n["toast"] != false || n["seen"] != false || n["can_appeal"] != false || n["auto"] != false || n["text"] != "a comment" {
		t.Fatalf("notice: %v", n)
	}
	for _, k := range []string{"reporter", "reports", "report_ids", "source", "decided_by"} {
		if _, ok := n[k]; ok {
			t.Fatalf("the notice has %q", k)
		}
	}
}

// E1 by the server: three counted reporters hold the comment; the event
// says auto, rests on those reports, and is decided by "auto".
func TestE1AutoHold(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "brigaded")
	for _, h := range []string{"r1", "r2", "r3"} {
		e.report(e.user(h), c)
	}
	if e.state(c) != "held" {
		t.Fatal("not held automatically")
	}
	ev := e.commentEvent(c)
	if ev.Phase != "hidden" || e.holds(ev.ID) != 3 || e.str(`SELECT decided_by FROM mod_events WHERE id::text = $1`, ev.ID) != "auto" ||
		e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments auto-hold' AND account_id = $1`, ana.id) != 1 {
		t.Fatalf("auto hold: %+v holds %d", ev, e.holds(ev.ID))
	}
	n := e.notices(ana).list("notices")[0]
	if n["auto"] != true {
		t.Fatalf("auto not said while hidden: %v", n)
	}
	// After a removal, auto is no longer sent (a removal by hand says
	// nothing of reports).
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", "1")
	if n := e.notices(ana).list("notices")[0]; n["auto"] != false || n["phase"] != "removed" {
		t.Fatalf("after removal: %v", n)
	}
}

// E2: a visible comment removed; reports closed as removed, reporters
// told quietly that Plain acted; a toast; nothing sent.
func TestE2Remove(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "spam spam")
	r := e.report(ben, c)
	e.mustOps("comments", "remove", c.String(), "--account", ana.id.String(), "--rule", "6")
	ev := e.commentEvent(c)
	if e.state(c) != "removed" || ev.Phase != "removed" || ev.Rev != 1 || ev.ToastRev != 1 || e.holds(ev.ID) != 1 || e.outbox(ev.ID) != "<null>" {
		t.Fatalf("remove: %+v", ev)
	}
	if e.str(`SELECT outcome FROM comment_reports WHERE id = $1`, r) != "removed" {
		t.Fatal("report not closed")
	}
	rep := e.notices(ben).list("notices")
	if len(rep) != 1 || rep[0]["kind"] != "report" || rep[0]["outcome"] != "acted" || rep[0]["toast"] != false || rep[0]["host"] != host || rep[0]["text"] != nil {
		t.Fatalf("reporter's entry: %v", rep)
	}
	if n := e.notices(ana).list("notices")[0]; n["toast"] != true || n["rule"] != float64(6) {
		t.Fatalf("author's entry: %v", n)
	}
	// Removed already: refused, nothing changed (the repeat guard).
	e.refused("already removed", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", "1")
	// Deleted and missing comments are refused too.
	e.refused("no such comment", "comments", "remove", ids.NewV7(t0).String(), "--account", "none", "--rule", "6")
}

// E2 on a held comment that has no decision (held before decisions were
// recorded): a removal is a new decision.
func TestE2HeldWithoutEvent(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "old hold")
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2")
	if ev := e.commentEvent(c); ev.Phase != "removed" || ev.Rev != 1 {
		t.Fatalf("%+v", ev)
	}
}

// E3: a hidden comment's decision becomes its removal: a new decision,
// its window cleared to start again when shown; refused while an appeal of
// the hold waits.
func TestE3HoldToRemoval(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "first")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "This was a fair comment."), 200, "")
	e.refused("an appeal of this decision waits", "comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", "1")
	// The same through appeals uphold (A2 for a hold): --rule needed, no
	// --answer or --note.
	e.refused("--rule <1-11> is needed", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1")
	e.refused("no --answer or --note", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--rule", "3", "--answer", "kept")
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--rule", "3")
	ev = e.commentEvent(c)
	if e.state(c) != "removed" || ev.Phase != "removed" || ev.Rev != 2 || ev.ToastRev != 2 || ev.Shown {
		t.Fatalf("E3: %s %+v", e.state(c), ev)
	}
	if e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1 AND phase = 'hidden'`, ev.ID) != "upheld" || e.outbox(ev.ID) != "push2pending" {
		t.Fatal("the hold's appeal was not answered by the removal")
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments remove' AND account_id = $1 AND rule = 3`, ana.id) != 1 {
		t.Fatal("the removal by uphold is not in the log the repeat counts read")
	}
	// The removal can be appealed once more, once shown.
	n := e.seen(ana, ev.ID, 2)
	if n["can_appeal"] != true || n["appeal"] != nil {
		t.Fatalf("the removal is not appealable: %v", n)
	}
	e.want(e.appeal(ana, ev.ID, "removed", 2, "Still a fair comment, please."), 200, "")

	// Plain E3 by remove --rev on a hold without an appeal.
	d := e.post(ana, "second")
	e.mustOps("comments", "hold", d.String(), "--account", "@ana")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6", "--rev", "1")
	if ev := e.commentEvent(d); ev.Phase != "removed" || ev.Rev != 2 {
		t.Fatalf("%+v", ev)
	}
}

// E4: a hold restored: quiet without an appeal; with a waiting appeal it
// answers it (A3), with a toast and a push.
func TestE4RestoreHold(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "fine words")
	r := e.report(ben, c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	ev := e.commentEvent(c)
	if e.state(c) != "visible" || ev.State != "reversed" || ev.Rev != 2 || ev.ToastRev != 0 || e.holds(ev.ID) != 0 || e.outbox(ev.ID) != "<null>" {
		t.Fatalf("E4 quiet: %+v", ev)
	}
	if e.str(`SELECT outcome FROM comment_reports WHERE id = $1`, r) != "no_action" {
		t.Fatal("report not closed no_action")
	}
	if rep := e.notices(ben).list("notices"); len(rep) != 1 || rep[0]["outcome"] != "no_action" {
		t.Fatalf("reporter: %v", rep)
	}
	if n := e.notices(ana).list("notices")[0]; n["state"] != "reversed" || n["restored"] != true {
		t.Fatalf("notice: %v", n)
	}
	// With an appeal waiting. A new decision on the same comment starts
	// past the old one's revisions (3), so an old --rev never matches it.
	// It names the comment's last revision (2), so a delayed hold sent
	// before the restore never holds it again.
	e.refused("pass --rev 2", "comments", "hold", c.String(), "--account", "@ana")
	e.refused("revision 2, not 1", "comments", "hold", c.String(), "--account", "@ana", "--rev", "1")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--rev", "2")
	ev = e.commentEvent(c)
	if ev.Rev != 3 {
		t.Fatalf("second decision's rev %d", ev.Rev)
	}
	e.refused("revision 3, not 1", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	e.seen(ana, ev.ID, 3)
	e.want(e.appeal(ana, ev.ID, "hidden", 3, "Please look again at this."), 200, "")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "3")
	ev = e.commentEvent(c)
	if ev.ToastRev != 4 || e.outbox(ev.ID) != "push4pending" || e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != "reversed" {
		t.Fatalf("E4 with appeal: %+v %s", ev, e.outbox(ev.ID))
	}
	// Restoring a visible comment is refused: reversed goes nowhere.
	e.refused("it is visible", "comments", "restore", c.String(), "--account", "@ana")
}

// E5: a removal undone. The comment is readable again (restored true); a
// push only when the removal had been shown.
func TestE5RestoreRemoval(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed then back")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	ev = e.commentEvent(c)
	if e.state(c) != "visible" || ev.State != "reversed" || ev.ToastRev != 2 || e.outbox(ev.ID) != "<null>" {
		t.Fatalf("unshown removal reversed: %+v %s", ev, e.outbox(ev.ID))
	}
	if e.str(`SELECT restored::text FROM mod_events WHERE id::text = $1`, ev.ID) != "true" {
		t.Fatal("restored not true")
	}
	// Shown first: the reversal sends a push.
	d := e.post(ana, "second one")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6")
	ev = e.commentEvent(d)
	e.seen(ana, ev.ID, 1)
	e.mustOps("comments", "restore", d.String(), "--account", "@ana", "--rev", "1")
	if e.outbox(ev.ID) != "push2pending" {
		t.Fatalf("shown removal reversed: %s", e.outbox(ev.ID))
	}
	// A removal whose author's comments are now off for the site: back, but
	// not readable, and the notice says so.
	f := e.post(ana, "third")
	e.mustOps("comments", "remove", f.String(), "--account", "@ana", "--rule", "6")
	e.mustOps("comments", "host", host, "off")
	e.mustOps("comments", "restore", f.String(), "--account", "@ana", "--rev", "1")
	if e.str(`SELECT restored::text FROM mod_events WHERE comment_id = $1`, f) != "false" {
		t.Fatal("restored is true on a site that is off")
	}
}

// E5 through appeals reverse when the comment cannot come back: the
// thread expired; the decision alone is reversed (restored false).
func TestE5DecisionAlone(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "gone soon")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "This was not spam at all."), 200, "")
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	out := e.mustOps("appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "1", "--note", "Sorry, @ana, our mistake.")
	if !strings.Contains(out, "decision alone") {
		t.Fatalf("line: %s", out)
	}
	n := e.notices(ana).list("notices")[0]
	ap, _ := n["appeal"].(map[string]any)
	if n["state"] != "reversed" || n["restored"] != false || ap["state"] != "reversed" || ap["note"] != "Sorry, @ana, our mistake." {
		t.Fatalf("notice: %v", n)
	}
	// Repeated: the decision is no longer active.
	e.refused("no longer active", "appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "2")
}

// E6 and E7: a ban records its decision, a push and an email; a repeat
// changes nothing; another rule is refused; an unban reverses it with a
// push and an email; a second unban changes nothing.
func TestE6E7BanUnban(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	out := e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	if !strings.Contains(out, "banned (rule 3)") || ev.State != "active" || ev.Rev != 1 || ev.ToastRev != 1 || e.outbox(ev.ID) != "push1pending,email1pending" {
		t.Fatalf("ban: %s %+v %s", out, ev, e.outbox(ev.ID))
	}
	if e.str(`SELECT basis FROM mod_events WHERE id::text = $1`, ev.ID) != "account" {
		t.Fatal("basis")
	}
	// The repeat guard.
	before := e.snapshot()
	if out := e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account"); !strings.Contains(out, "already banned (rule 3)") {
		t.Fatalf("repeat: %s", out)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM ops_log WHERE command = 'ban'`) != 1 {
		t.Fatal("a repeated ban changed something")
	}
	e.refused("unban first", "ban", "@ana", "--rule", "6", "--reason", "account")
	// A lost banned/ object is written again by a repeat, nothing else.
	_ = e.bucket.Delete(t.Context(), "banned/"+ana.id.String()+".json")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	if _, err := e.bucket.Get(t.Context(), "banned/"+ana.id.String()+".json"); err != nil {
		t.Fatal("the object was not written again")
	}
	// Unban: --rev is needed.
	e.refused("pass --rev 1", "unban", ana.id.String())
	e.refused("revision 1, not 2", "unban", ana.id.String(), "--rev", "2")
	e.mustOps("unban", "@ana", "--rev", "1")
	ev = e.banEvent(ana)
	if ev.State != "reversed" || ev.Rev != 2 || ev.ToastRev != 2 || e.outbox(ev.ID) != "push1pending,email1pending,push2pending,email2pending" {
		t.Fatalf("unban: %+v %s", ev, e.outbox(ev.ID))
	}
	// The unban repeat guard.
	before = e.snapshot()
	if out := e.mustOps("unban", "@ana"); !strings.Contains(out, "not banned") {
		t.Fatalf("repeat unban: %s", out)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM sanctions WHERE kind = 'unban'`) != 1 {
		t.Fatal("a repeated unban changed something")
	}
	// Flags that do not belong are refused.
	e.refused("not for a ban", "ban", "@ana", "--rule", "3", "--reason", "account", "--silent")
}

// E8: --mistake retracts a decision nobody was told of (never listed,
// nothing sent); once an app showed it, or a push left, it is an ordinary
// reversal and the person is told.
func TestE8Mistake(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "slip")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	out := e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1", "--mistake")
	ev := e.commentEvent(c)
	if !strings.Contains(out, "retracted") || ev.State != "retracted" || e.state(c) != "visible" || len(e.notices(ana).list("notices")) != 0 {
		t.Fatalf("retraction: %s %+v", out, ev)
	}
	// A ban, retracted within the 10 minutes: its push and email never go.
	e.withEmail(ben)
	e.mustOps("ban", "@ben", "--rule", "6", "--reason", "account")
	e.mustOps("unban", "@ben", "--rev", "1", "--mistake")
	bev := e.banEvent(ben)
	if bev.State != "retracted" || e.outbox(bev.ID) != "push1cancelled,email1cancelled" {
		t.Fatalf("ban retraction: %+v %s", bev, e.outbox(bev.ID))
	}
	e.clock.Advance(11 * time.Minute)
	e.runJob("mod_notices")
	if len(e.mail.Sent()) != 0 || len(e.push.Sent()) != 0 {
		t.Fatal("a retracted ban was told")
	}
	// Once shown: the mistake is a reversal, and the person is told.
	d := e.post(ana, "slip two")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6")
	dev := e.commentEvent(d)
	e.seen(ana, dev.ID, 1)
	out = e.mustOps("comments", "restore", d.String(), "--account", "@ana", "--rev", "1", "--mistake")
	if dev = e.commentEvent(d); dev.State != "reversed" || !strings.Contains(out, "already told") {
		t.Fatalf("told mistake: %s %+v", out, dev)
	}
	// Once a push left: a ban's mistake is a reversal, also after the
	// outbox rows aged out (told_at stays).
	e.mustOps("ban", "@ben", "--rule", "6", "--reason", "account", "--rev", e.banRev(ben))
	e.clock.Advance(11 * time.Minute)
	e.runJob("mod_notices")
	e.exec(`DELETE FROM mod_outbox WHERE account_id = $1`, ben.id)
	e.mustOps("unban", "@ben", "--rev", "3", "--mistake")
	if bev = e.banEvent(ben); bev.State != "reversed" {
		t.Fatalf("sent ban's mistake: %+v", bev)
	}
	// A retried unban of the first ban never lifts a newer one, and a
	// retried ban sent before that unban never closes the account again.
	e.refused("pass --rev 4", "ban", "@ben", "--rule", "6", "--reason", "account")
	e.mustOps("ban", "@ben", "--rule", "6", "--reason", "account", "--rev", e.banRev(ben))
	e.refused("revision 5, not 4", "unban", "@ben", "--rev", "4")
	e.refused("--mistake is only for", "comments", "hold", d.String(), "--account", "@ana", "--mistake")
}

// E9 and A4: the author deletes a held comment: the decision closes
// quietly and a waiting appeal is withdrawn.
func TestE9AuthorDeletes(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "mine")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "I will delete it myself."), 200, "")
	e.want(e.call("DELETE", "/v1/comments/"+c.String(), ana.token, nil), 204, "")
	ev = e.commentEvent(c)
	if ev.State != "closed" || ev.Rev != 2 || ev.ToastRev != 0 || e.holds(ev.ID) != 0 ||
		e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != "withdrawn" {
		t.Fatalf("E9: %+v", ev)
	}
	// Nothing reopens a closed decision.
	e.refused("cannot be restored: its author deleted it", "comments", "restore", c.String(), "--account", "@ana")
	e.refused("no longer active", "appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "2")
}

// E10: a silent removal (rule 6 and a reason; never listed) becomes an
// ordinary one. --silent is refused on a hold, a ban, a comment with a
// decision, another rule and without a reason.
func TestE10Silent(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "buy cheap pills")
	e.refused("rule 6", "comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--silent", "--reason", "bulk")
	e.refused("rule 6", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent")
	e.refused("only for comments remove", "comments", "hold", c.String(), "--account", "@ana", "--silent")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "same text on 40 sites")
	ev := e.commentEvent(c)
	if !ev.Silent || len(e.notices(ana).list("notices")) != 0 || e.holds(ev.ID) != 0 {
		t.Fatalf("silent: %+v", ev)
	}
	e.want(e.call("GET", "/v1/account/notices/"+ev.ID, ana.token, nil), 404, "not_found")
	d := e.post(ana, "held first")
	e.mustOps("comments", "hold", d.String(), "--account", "@ana")
	e.refused("its author may have seen", "comments", "remove", d.String(), "--account", "@ana", "--rule", "6", "--rev", "1", "--silent", "--reason", "x")
	// Unsilence.
	e.refused("pass --rev 1", "comments", "unsilence", c.String(), "--account", "@ana")
	e.mustOps("comments", "unsilence", c.String(), "--account", "@ana", "--rev", "1")
	ev = e.commentEvent(c)
	var n []map[string]any
	for _, x := range e.notices(ana).list("notices") {
		if x["id"] == ev.ID {
			n = append(n, x)
		}
	}
	if ev.Silent || ev.Rev != 2 || ev.ToastRev != 2 || len(n) != 1 || n[0]["toast"] != true {
		t.Fatalf("unsilenced: %+v %v", ev, n)
	}
	e.refused("only an active silent removal", "comments", "unsilence", c.String(), "--account", "@ana", "--rev", "2")
}

// E11 and A5: Delete Account takes every decision, appeal and pending
// notice of the account; the ban record stays and unban still lifts it.
func TestE11DeleteAccount(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "Please look again at it."), 200, "")
	e.want(e.notices(ana), 200, "")
	ben := e.user("ben")
	e.want(e.notices(ben), 200, "")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	counters := func(u *user) int {
		return e.count(`SELECT count(*) FROM rate_limits WHERE key = $1 AND bucket IN ('notices_read', 'notices_seen', 'appeal_account')`, u.id[:])
	}
	if counters(ana) != 3 {
		t.Fatalf("Ana's Notices counters before: %d", counters(ana))
	}
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	for _, table := range []string{"mod_events", "mod_appeals", "mod_outbox"} {
		if n := e.count(`SELECT count(*) FROM `+table+` WHERE account_id = $1`, ana.id); n != 0 {
			t.Fatalf("%s kept %d rows", table, n)
		}
	}
	// The counters keyed by the account go with it (design §9); another's stay.
	if counters(ana) != 0 || counters(ben) != 1 {
		t.Fatalf("Notices counters after the deletion: Ana's %d (want 0), Ben's %d (want 1)", counters(ana), counters(ben))
	}
	key := "banned/" + ana.id.String() + ".json"
	if !e.bucket.Has(key) || e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1`, ana.id) == 0 {
		t.Fatal("the ban record went")
	}
	if out := e.mustOps("unban", ana.id.String()); !strings.Contains(out, ": unbanned") {
		t.Fatalf("unban of a deleted account: %s", out)
	}
	if e.bucket.Has(key) || e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1 AND kind = 'unban'`, ana.id) != 1 {
		t.Fatal("the unban did not lift the record")
	}
}

// A1 to A3: an appeal is made once per decision; upheld with a fixed code
// and a guarded note, or reversed; never answered twice.
func TestAppealAnswers(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	// Before it was shown: closed.
	e.want(e.appeal(ana, ev.ID, "ban", 1, "I did nothing wrong here."), 409, "appeal_closed")
	n := e.seen(ana, ev.ID, 1)
	if n["can_appeal"] != true || n["appeal_until"] == nil {
		t.Fatalf("after seen: %v", n)
	}
	r := e.want(e.appeal(ana, ev.ID, "ban", 1, "I did nothing wrong here."), 200, "")
	if ap := r.obj("notice")["appeal"].(map[string]any); ap["state"] != "waiting" || r.obj("notice")["can_appeal"] != false {
		t.Fatalf("A1: %s", r.Raw)
	}
	e.want(e.appeal(ana, ev.ID, "ban", 1, "Second try at an appeal."), 409, "appeal_exists")
	// The note's guards.
	e.refused("at most 280", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note", strings.Repeat("a", 281))
	e.refused("link", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note", "see https://x.example/a")
	e.refused("link", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note", "see example.com")
	e.refused("other than the person's own", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note", "@ben said so")
	e.refused("--answer is kept", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--answer", "nope")
	e.refused("another account", "appeals", "uphold", ev.ID, "--account", e.user("ben").id.String(), "--rev", "1")
	e.refused("revision 1, not 3", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "3")
	e.warned.Reset()
	out := e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--answer", "rule", "--note", "@ana: the messages‮ broke rule 3.")
	if !strings.HasPrefix(e.warned.String(), "Shown to the person.") || strings.Contains(out, "Shown to the person.") || !strings.Contains(out, "upheld (rule)") {
		t.Fatalf("A2: %s", out)
	}
	if e.str(`SELECT answer_note FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != "@ana: the messages broke rule 3." {
		t.Fatal("the note was not cleaned")
	}
	if e.outbox(ev.ID) != "push1pending,email1pending,push2pending,email2pending" {
		t.Fatalf("A2 outbox: %s", e.outbox(ev.ID))
	}
	// Answered: no second answer of either kind.
	e.refused("no appeal of the current decision waits", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "2")
	e.refused("no appeal of the current decision waits", "appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "2")
	// A reversal after an upheld appeal (unban): the entry shows the
	// reversal, not the old answer.
	e.mustOps("unban", "@ana", "--rev", "2")
	n = e.notices(ana).list("notices")[0]
	if n["state"] != "reversed" || n["appeal"] != nil || e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL`, ana.id) != 1 {
		t.Fatalf("after reversal: %v", n)
	}
}

// Every mutation refuses a wrong --account or a stale --rev and changes
// nothing; --account is required.
func TestTargetChecks(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "target")
	e.refused("--account", "comments", "hold", c.String())
	e.refused("not the account given", "comments", "hold", c.String(), "--account", "@ben")
	e.refused("not the account given", "comments", "remove", c.String(), "--account", "none", "--rule", "6")
	e.refused("no active decision now", "comments", "hold", c.String(), "--account", "@ana", "--rev", "1")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.refused("pass --rev 1", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	e.refused("revision 1, not 2", "comments", "restore", c.String(), "--account", "@ana", "--rev", "2")
	e.refused("not the account given", "comments", "restore", c.String(), "--account", ben.id.String(), "--rev", "1")
	e.refused("twice", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1", "--rev", "1")
	// A comment whose author is gone: --account none.
	d := e.post(ben, "orphan")
	e.exec(`UPDATE comments SET account_id = NULL WHERE id = $1`, d)
	e.mustOps("comments", "hold", d.String(), "--account", "none")
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, d) != 0 {
		t.Fatal("an event for a comment without an author")
	}
}

// waitFor waits until the query counts at least one row.
func (e *env) waitFor(what, query string, args ...any) {
	e.t.Helper()
	for deadline := time.Now().Add(10 * time.Second); ; {
		if e.count(query, args...) > 0 {
			return
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("never: %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// within receives one value or fails the test after 30 seconds (a worker that failed never
// sends).
func within[T any](t *testing.T, ch <-chan T, what string) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(30 * time.Second):
		t.Fatalf("no answer: %s", what)
		var zero T
		return zero
	}
}

// waitBlocked waits until n backends of the test database wait on a lock.
func (e *env) waitBlocked(n int, what string) {
	e.t.Helper()
	for deadline := time.Now().Add(10 * time.Second); ; {
		if e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0`) >= n {
			return
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("never waited: %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// A Notices read counted before Delete Account takes the account's row: the
// deletion waits for the count, then deletes it.
func TestANoticesCountMadeFirstGoesWithTheAccount(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	ctx := t.Context()
	e.want(e.notices(ana), 200, "")
	// The next count pauses on its counter row, after it took the account's row.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM rate_limits WHERE key = $1 AND bucket = 'notices_read' FOR UPDATE`, ana.id[:]); err != nil {
		t.Fatal(err)
	}
	read := make(chan resp, 1)
	go func() { read <- e.call("GET", "/v1/account/notices", ana.token, nil) }()
	e.waitBlocked(1, "the read on its counter")
	deleted := make(chan error, 1)
	go func() { deleted <- e.app.Auth.DeleteWithoutSession(context.Background(), ana.id, true, nil, nil) }()
	// The deletion waits on the account's rows (lockForDelete), held by the read: not on the
	// counter.
	e.waitFor("the deletion waiting on the account's row", `SELECT count(*) FROM pg_stat_activity
		WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%invited_by = $1 ORDER BY id FOR UPDATE%'`)
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	e.want(within(t, read, "the read"), 200, "")
	if err := within(t, deleted, "the deletion"); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM rate_limits WHERE key = $1`, ana.id[:]); n != 0 {
		t.Fatalf("%d counters outlived the account", n)
	}
}

// Delete Account takes the account's row before a Notices read counts: the
// read waits, finds no account, is refused and counts nothing.
func TestANoticesReadAfterTheDeletionCountsNothing(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	ctx := t.Context()
	// The deletion pauses on its deletion_list row (another transaction is writing the same
	// key), after it took the account's row.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `INSERT INTO deletion_list (account_id, deleted_at) VALUES ($1, now())`, ana.id); err != nil {
		t.Fatal(err)
	}
	deleted := make(chan error, 1)
	go func() { deleted <- e.app.Auth.DeleteWithoutSession(context.Background(), ana.id, true, nil, nil) }()
	e.waitBlocked(1, "the deletion on its deletion_list row")
	read := make(chan resp, 1)
	go func() { read <- e.call("GET", "/v1/account/notices", ana.token, nil) }()
	e.waitBlocked(2, "the read on the account's row")
	if err := tx.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	if err := within(t, deleted, "the deletion"); err != nil {
		t.Fatal(err)
	}
	e.want(within(t, read, "the read"), 401, "session_invalid")
	if n := e.count(`SELECT count(*) FROM rate_limits WHERE key = $1`, ana.id[:]); n != 0 {
		t.Fatalf("a read after the deletion left %d counters", n)
	}
}

// A read over the limit is refused and still counted, as every rate limit
// counts it (ratelimit.Hit).
func TestANoticesReadOverTheLimitIsCounted(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	list := func() resp { return e.call("GET", "/v1/account/notices", ana.token, nil) }
	for i := 0; i < 120; i++ {
		e.want(list(), 200, "")
	}
	e.want(list(), 429, "rate_limited")
	e.want(list(), 429, "rate_limited")
	if n := e.count(`SELECT n FROM rate_limits WHERE key = $1 AND bucket = 'notices_read'`, ana.id[:]); n != 122 {
		t.Fatalf("stored count %d, want 122", n)
	}
}

// A malformed appeal (a bad body, phase or text) counts as a read before
// anything is looked at: repeated, it is refused like any other read past
// the allowance (review 51).
func TestAMalformedAppealCountsAsARead(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	path := "/v1/account/notices/" + ids.NewV4().String() + "/appeal"
	bad := []map[string]any{{}, {"text": "Please look again.", "phase": "elsewhere", "rev": 1}, {"text": "", "phase": "removed", "rev": 1}}
	for i := 0; i < 120; i++ {
		e.want(e.call("POST", path, ana.token, bad[i%len(bad)]), 400, "bad_request")
	}
	e.want(e.call("POST", path, ana.token, bad[0]), 429, "rate_limited")
	e.want(e.call("GET", "/v1/account/notices", ana.token, nil), 429, "rate_limited")
	if n := e.count(`SELECT n FROM rate_limits WHERE key = $1 AND bucket = 'notices_read'`, ana.id[:]); n != 122 {
		t.Fatalf("stored count %d, want 122", n)
	}
}

// An appeal that waits for the account's lock past its window is judged
// when it acts: refused as closed, nothing stored (review 54).
func TestAnAppealThatWaitedPastItsWindowIsClosed(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	ctx := t.Context()
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.clock.Advance(90*day - time.Minute)
	// Another transaction holds the account's row (not its key: the read
	// count still goes through), so the appeal waits inside its own.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR NO KEY UPDATE`, ana.id); err != nil {
		t.Fatal(err)
	}
	done := make(chan resp, 1)
	go func() { done <- e.appeal(ana, ev.ID, "removed", 1, "Please look at this again.") }()
	e.waitBlocked(1, "the appeal on the account's row")
	e.clock.Advance(2 * time.Minute)
	if err := tx.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	e.want(within(t, done, "the appeal"), 409, "appeal_closed")
	if e.count(`SELECT count(*) FROM mod_appeals WHERE event_id = $1`, ev.ID) != 0 {
		t.Fatal("an appeal past its window was stored")
	}
}

// With PLAIN_AUTO_HOLD_REPORTERS at 2, a hold two people's reports made is
// not said to be after reports: the notice says a person will decide
// (review 56). A backfilled hold reads the count from its log note: three
// say it, two do not (TestE1AutoHold: three, live).
func TestAnAutoHoldByTwoIsNotSaidToBeAfterReports(t *testing.T) {
	e := newEnvMode(t, "all", func(c *config.Config) { c.ReportAlerts.HoldReporters = 2 })
	ana := e.user("ana")
	c := e.post(ana, "reported by two")
	e.report(e.user("r1"), c)
	e.report(e.user("r2"), c)
	if e.state(c) != "held" {
		t.Fatal("not held automatically")
	}
	if n := e.notices(ana).list("notices")[0]; n["auto"] != false {
		t.Fatalf("two reporters said as after reports: %v", n)
	}
	// The backfill: decisions gone, the holds and their log rows stay; a
	// hold the previous build made with three reporters (its log note).
	e.exec(`DELETE FROM mod_events`)
	d := e.post(ana, "reported by three")
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, d)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments auto-hold', $2)`, e.clock.Now(),
		d.String()+": 3 reporters (accounts 7+ days old, active, not banned, not blocked by the author)")
	e.mustOps("notices", "backfill")
	if e.str(`SELECT auto::text FROM mod_events WHERE comment_id = $1`, d) != "true" || e.str(`SELECT auto::text FROM mod_events WHERE comment_id = $1`, c) != "false" {
		t.Fatal("the backfill read the reporters wrong")
	}
}
