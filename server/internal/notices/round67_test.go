package notices_test

import (
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/notices"
)

// The fixes after code reviews 67 and 68: each test failed before its fix.

// Review 67-5: an appeal's answer whose push the outbox dropped because
// the previous build changed the comment (then its thread expired) is
// pushed after all once the backfill takes the decision as it stands.
func TestAnAdoptedAnswerIsPushedAfterAll(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, appealed, then gone")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev))
	answered := e.commentEvent(c)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 0 || e.count(`SELECT count(*) FROM mod_outbox WHERE outcome = 'moved_on'`) != 1 {
		t.Fatalf("the answer of a moved decision: %d pushes, outbox %s", len(e.push.Sent()), e.outbox(answered.ID))
	}
	e.mustOps("notices", "backfill")
	if cur := e.commentEvent(c); cur.Rev != answered.Rev+1 || cur.ToastRev != cur.Rev {
		t.Fatalf("the decision taken as it stands is not a new revision with its toast: %+v", cur)
	}
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 1 {
		t.Fatalf("the answer was never pushed: outbox %s", e.outbox(answered.ID))
	}
}

// Review 67-2: an operator's release at exactly the keep's end, on both
// report tables, is remembered as the release: once nothing rests on the
// reports they keep it, and the previous build's purge waits its 7 days.
func TestAReleaseAtTheKeepsEndKeepsItsGrace(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported early")
	cr := e.report(ben, c)
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	e.exec(`UPDATE comment_reports SET hold = true, hold_reason = 'lawyer' WHERE id = $1`, cr)
	e.exec(`UPDATE reports SET hold = true, hold_reason = 'lawyer' WHERE report_id = $1`, m)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 2, $2, $3)`, ana.id, m, e.clock.Now())
	e.mustOps("notices", "backfill")
	keptC := e.str(`SELECT kept_until::text FROM report_keeps WHERE kind = 'comment' AND report_id = $1`, cr)
	keptM := e.str(`SELECT kept_until::text FROM report_keeps WHERE kind = 'message' AND report_id = $1`, m)
	// The previous build releases both holds at the very time the keeps end.
	e.clock.Advance(174 * day)
	e.exec(oldHoldOffCommentReport, cr, keptC)
	e.exec(oldHoldOffReport, m, keptM)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.mustOps("unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev))
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM report_keeps`) != 0 ||
		e.str(`SELECT hold_released_at::text FROM comment_reports WHERE id = $1`, cr) != keptC ||
		e.str(`SELECT hold_released_at::text FROM reports WHERE report_id = $1`, m) != keptM {
		t.Fatal("the reports lost the operator's release")
	}
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) != 1 || e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 1 {
		t.Fatal("the previous build's purge deleted a report inside its release's 7 days")
	}
	e.clock.Advance(7 * day)
	e.oldPurge()
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr)+e.count(`SELECT count(*) FROM reports WHERE report_id = $1`, m) != 0 {
		t.Fatal("the reports outlived their release's 7 days")
	}
}

// Review 68-1: a comment's decision revisions are never used again. A hold
// and its restore go, the comment's thread expires and retention removes
// everything about it; its author posts again under the same id and it is
// held again. A remove saved with the first hold's revision is refused.
func TestARevisionIsNeverUsedAgain(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "held, restored, gone")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	saved := e.commentEvent(c).Rev
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(saved))
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	e.clock.Advance(366 * day)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c)+e.count(`SELECT count(*) FROM (SELECT target FROM target_changes UNION ALL SELECT target FROM target_stamps) t WHERE target = 'c:' || $1::text`, c) != 0 {
		t.Fatal("retention kept the decision")
	}
	// The same author, the same id.
	now := e.clock.Now()
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, $2, $3, 'different words', '\x00', 'visible', $4, $5, $5, $6)`, c, host, ana.id, comments.AuthorTag(host, ana.id), now, now.Add(365*day))
	hold := []string{"comments", "hold", c.String(), "--account", "@ana"}
	if r := e.commentRev(c); r != "0" {
		hold = append(hold, "--rev", r)
	}
	e.mustOps(hold...)
	if cur := e.commentEvent(c); cur.Rev <= saved {
		t.Fatalf("the new hold is at revision %d, which an earlier decision on this id had", cur.Rev)
	}
	e.refused("not "+itoa(saved), "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", itoa(saved))
}

// hung is a push provider that takes the connection and never answers.
type hung struct{}

func (hung) Send(ctx context.Context, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
	<-ctx.Done()
	return apns.Result{}, ctx.Err()
}

// Review 68-2: a provider that never answers holds the job run only for
// its time budget: the rows it did not reach stay pending, untried, for
// the next run. Counted on the service's clock (reviews 69-4 and 71-7):
// each row moves it 100 ms, so a 350 ms budget starts exactly 4 rows,
// however the machine schedules the run.
func TestAHungProviderHoldsTheJobOnlyItsBudget(t *testing.T) {
	e := newEnv(t)
	e.app.Notes.Push = hung{}
	notices.SetLimits(e.app.Notes, 20*time.Millisecond, 350*time.Millisecond)
	for i := range 12 {
		u := e.user("u" + itoa(i))
		e.mustOps("ban", u.id.String(), "--rule", "6", "--reason", "account")
	}
	e.clock.Advance(10 * time.Minute)
	notices.SetBetweenSteps(e.app.Notes, func() { e.clock.Advance(100 * time.Millisecond) })
	e.runJob("mod_notices")
	notices.SetBetweenSteps(e.app.Notes, nil)
	// Every row (each ban's push and its email) moves the clock.
	all := e.count(`SELECT count(*) FROM mod_outbox`)
	tried := e.count(`SELECT count(*) FROM mod_outbox WHERE tries > 0 OR state <> 'pending'`)
	untried := e.count(`SELECT count(*) FROM mod_outbox WHERE state = 'pending' AND tries = 0`)
	if all < 12 || tried != 4 || untried != all-4 {
		t.Fatalf("one run tried %d rows and left %d untried, of %d; want 4 and the rest", tried, untried, all)
	}
}
