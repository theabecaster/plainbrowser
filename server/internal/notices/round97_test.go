package notices_test

import (
	"bytes"
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/notices"
)

// Review 97 and 98 (Codex, 2026-12-11): each test failed before its fix.
// (97-1 and 97-2 are kinds of the property test: "comments restore after
// the previous build" / "backfill and retention", and "delete account".)

// 97-3: a keep another decision made (a ban's, on a comment report) never
// waits for the comment's own decision: once no decision rests on the
// report and its operator hold is released, the keep goes.
func TestABansKeepNeverWaitsForAnOldRemoval(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "silently removed")
	cr := e.report(ben, c)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk spam")
	e.mustOps("reports", "hold", cr.String(), "on", "--reason", "lawyer", "--rev", itoa(e.crev(cr)))
	e.clock.Advance(100 * day)
	e.runJob("expire_mod_events") // the silent decision goes
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c) != 0 {
		t.Fatal("the silent decision outlived its 90 days")
	}
	e.mustOps("ban", "@ana", "--rule", "6", "--comment-report", cr.String())
	e.mustOps("unban", "@ana", "--rev", e.banRev(ana))
	e.mustOps("reports", "hold", cr.String(), "off", "--reason", "done", "--rev", itoa(e.crev(cr)))
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM report_keeps WHERE kind = 'comment' AND report_id = $1`, cr); n != 0 {
		t.Fatal("the ban's keep waits for a removal it never was")
	}
}

// stallOne is a push provider that never answers for one token and lets
// the rest through to a recorder.
type stallOne struct {
	token string
	rest  *apnstest.Fake
}

func (s stallOne) Send(ctx context.Context, env apns.Environment, n apns.Notification) (apns.Result, error) {
	if n.Token == s.token {
		<-ctx.Done()
		return apns.Result{}, ctx.Err()
	}
	return s.rest.Send(ctx, env, n)
}

// 98-1: a device whose push never answers does not starve the account's
// other devices: each gets the push within the same run's limit.
func TestAStalledDeviceDoesNotStarveTheOthers(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	second := e.user("ana2").device
	e.exec(`UPDATE devices SET account_id = $2 WHERE device_id = $1`, second, ana.id)
	// The stalled device is the one the sends reach first (by device id).
	stalled, other := ana.device, second
	if bytes.Compare(other[:], stalled[:]) < 0 {
		stalled, other = other, stalled
	}
	token := e.str(`SELECT push_token FROM devices WHERE device_id = $1`, stalled)
	e.app.Notes.Push = stallOne{token, e.push}
	notices.SetLimits(e.app.Notes, 200*time.Millisecond, 5*time.Second)
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if e.count(`SELECT count(*) FROM mod_outbox WHERE account_id = $1 AND channel = 'push' AND $2 = ANY (pushed_to)`, ana.id, other) != 1 {
		t.Fatalf("the healthy device never got the push: outbox %s", e.outbox(e.banEvent(ana).ID))
	}
}
