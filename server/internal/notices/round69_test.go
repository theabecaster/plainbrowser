package notices_test

import (
	"strings"
	"testing"
	"time"
)

// The fixes after code reviews 69 and 70: each test failed before its fix.

// Review 69-1: an app that read a decision while it was not its target's
// (no toast then) and never acknowledged it learns of its toast once the
// backfill takes the decision as it stands: that is a new revision, which
// the app takes over the facts it kept of the old one.
func TestAReadWhileMovedThenAdoptedIsANewRevision(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, read while moved")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	if n := e.one(ana, ev.ID); n["rev"] != float64(ev.Rev) || n["toast"] != false || n["seen"] != false {
		t.Fatalf("the read of a moved decision: %v", n)
	}
	e.mustOps("notices", "backfill")
	if n := e.one(ana, ev.ID); n["state"] != "active" || n["rev"] != float64(ev.Rev+1) || n["toast"] != true || n["seen"] != false {
		t.Fatalf("the decision taken as it stands is not a new revision with its toast: %v", n)
	}
}

// Review 69-2: a push still waiting when the backfill takes its decision
// as it stands goes with the new revision; it is neither dropped as stale
// nor sent twice.
func TestAWaitingPushGoesOnWithTheAdoptedRevision(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, appealed, answered, then gone")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev))
	answered := e.commentEvent(c)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	e.seen(ana, answered.ID, answered.Rev)          // while moved: claims nothing
	e.mustOps("notices", "backfill")                // before the outbox runs
	if cur := e.commentEvent(c); cur.Rev != answered.Rev+1 {
		t.Fatalf("the adoption is not a new revision: %+v", cur)
	}
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 1 {
		t.Fatalf("the waiting push did not go: %d pushes, outbox %s", len(e.push.Sent()), e.outbox(answered.ID))
	}
	e.clock.Advance(time.Hour)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 1 {
		t.Fatalf("the push went twice: outbox %s", e.outbox(answered.ID))
	}
}

// Review 69-3: nothing kept for good names a comment. After retention, the
// only row about comments' revisions is the floor.
func TestNoRowNamesADeletedComment(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "held, restored, gone")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(e.commentEvent(c).Rev))
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // the thread expired
	e.clock.Advance(366 * day)
	e.runJob("expire_mod_events")
	// The revision floor (mod_floor) is one number and names nothing; the
	// comment's change count and stamp went with it (reviews 69, 86).
	if n := e.count(`SELECT count(*) FROM (SELECT target FROM target_changes UNION ALL SELECT target FROM target_stamps) t WHERE target = 'c:' || $1::text`, c); n != 0 {
		t.Fatal("the comment's change count outlived it")
	}
	if e.str(`SELECT coalesce(to_regclass('mod_targets')::text, '')`) != "" {
		t.Fatal("a per-target revision table is back")
	}
}

// Review 70-2: a switch a command does not use is refused before anything
// changes, with nothing printed: no silent unban, no silent or mistaken
// appeal answer.
func TestUnusedSwitchesAreRefused(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	e.refused("--silent", "unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev), "--silent")
	c := e.post(ben, "removed, appealed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ben", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ben, ev.ID, ev.Rev)
	e.want(e.appeal(ben, ev.ID, "removed", ev.Rev, "This was not spam at all."), 200, "")
	for _, sw := range []string{"--silent", "--mistake"} {
		for _, verb := range []string{"uphold", "reverse"} {
			e.refused("--silent and --mistake", "appeals", verb, ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), sw)
		}
	}
	for _, args := range [][]string{
		{"unban", "@ana", "--rev", itoa(e.banEvent(ana).Rev), "--silent"},
		{"appeals", "reverse", ev.ID, "--account", "@ben", "--rev", itoa(ev.Rev), "--silent"},
	} {
		if out, err := e.ops(args...); err == nil || strings.TrimSpace(out) != "" {
			t.Fatalf("plain-server %v: printed %q, error %v", args, out, err)
		}
	}
}
