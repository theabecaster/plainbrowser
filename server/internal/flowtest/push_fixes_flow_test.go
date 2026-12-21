package flowtest_test

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/protocol"
)

// busyGroup returns a group of ana and ben that is busy (20 messages in a
// minute), with ben's push registered and every earlier push drained.
func busyGroup(t *testing.T) (e *env, g *chat, ana *person, atok string, benDev *device) {
	t.Helper()
	e = newDeviceEnv(t)
	e.gateOff()
	ana, _, atok = e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	benDev = ben.first(btok)
	e.friends(ana, ben)
	g, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	e.registerPush(btok, 0xb0, false)
	for i := 0; i < 19; i++ {
		g.say(ana, atok, protocol.NotifyNormal)
	}
	e.pushes()
	e.clock.Advance(time.Minute)
	g.say(ana, atok, protocol.NotifyNormal) // the 20th: busy from here
	e.clock.Advance(61 * time.Second)
	e.pushes() // its coalesced job goes
	return e, g, ana, atok, benDev
}

// W3: the second of two coalesced messages is unsent; the first one still
// notifies, on the job's due time.
func TestPushUnsendKeepsEarlierBusyMessage(t *testing.T) {
	e, g, ana, atok, bd := busyGroup(t)
	first := g.say(ana, atok, protocol.NotifyNormal)
	e.clock.Advance(10 * time.Second)
	second := g.say(ana, atok, protocol.NotifyNormal)
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND seq = $2`, bd.id, second); n != 1 {
		t.Fatalf("not coalesced to the second: %d", n)
	}
	due := e.text(`SELECT due_at::text FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, bd.id)
	u := uint64(second)
	e.want(g.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &u }), 200, "")
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, bd.id); n != 1 {
		t.Fatalf("%d pending jobs after the unsend, want 1", n)
	}
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND seq = $2 AND kind = 'm'`, bd.id, first); n != 1 {
		t.Fatal("the job does not show the first message")
	}
	if got := e.text(`SELECT due_at::text FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, bd.id); got != due {
		t.Fatalf("due time moved: %s -> %s", due, got)
	}
	e.clock.Advance(time.Minute)
	got := e.pushes()
	if len(got) != 1 || got[0].p["s"] != float64(first) {
		t.Fatalf("%d pushes after the unsend, want the first message's", len(got))
	}
	// Both unsent: nothing is left to notify.
	third := g.say(ana, atok, protocol.NotifyNormal)
	fourth := g.say(ana, atok, protocol.NotifyNormal)
	for _, s := range []int64{fourth, third} {
		u = uint64(s)
		e.want(g.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &u }), 200, "")
	}
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, bd.id); n != 0 {
		t.Fatalf("%d jobs for unsent messages", n)
	}
}

// W4: a job that has failed a send keeps its backoff; a new message gets a
// job of its own with a first attempt.
func TestPushBusyDoesNotFoldIntoRetriedJob(t *testing.T) {
	e, g, ana, atok, bd := busyGroup(t)
	g.say(ana, atok, protocol.NotifyNormal)
	e.exec(`UPDATE push_jobs SET attempts = 3, due_at = $2 WHERE device_id = $1 AND done_at IS NULL`, bd.id, e.clock.Now().Add(time.Minute))
	fresh := g.say(ana, atok, protocol.NotifyNormal)
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, bd.id); n != 2 {
		t.Fatalf("%d pending jobs, want the retried one and a new one", n)
	}
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND attempts = 0 AND seq = $2`, bd.id, fresh); n != 1 {
		t.Fatal("the new message has no fresh job")
	}
}

// M6: an owner push whose answer was lost is retried without a sound.
func TestOwnerPushRetryIsSilent(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.registerPush(otok, 0xd0, false)
	e.mustOps("moderators", "add", "@owner")
	e.push.SetRespond(func(i int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		if i == 1 {
			return apns.Result{}, errors.New("no answer")
		}
		return apns.Result{Status: 200}, nil
	})
	if err := e.app.Devs.OwnerReportPush(context.Background()); err != nil {
		t.Fatal(err)
	}
	if first := e.onePush(); !first.sound() {
		t.Fatal("the first attempt had no sound")
	}
	e.clock.Advance(5 * time.Second)
	if retry := e.onePush(); retry.sound() {
		t.Fatalf("the retry sounded: %s", retry.N.Payload)
	}
}

func insertOpenReport(e *env, at time.Time) {
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 4, '\x00', '\x00', '{}', 1, $1)`, at)
}

// M7: several reports overdue in one run each get a "Report waiting" push.
func TestReportReminderPerReport(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.registerPush(otok, 0xd0, false)
	e.mustOps("moderators", "add", "@owner")
	now := e.clock.Now()
	for i := 0; i < 3; i++ {
		insertOpenReport(e, now.Add(time.Duration(i)*time.Minute))
	}
	e.clock.Advance(21 * time.Hour)
	e.bindAlive(otok)
	e.run("report_reminder")
	got := e.pushes()
	ids := map[string]bool{}
	for _, p := range got {
		if p.aps["alert"].(map[string]any)["body"] != "Report waiting" {
			t.Fatalf("%s", p.N.Payload)
		}
		ids[p.N.CollapseID] = true
	}
	if len(got) != 3 || len(ids) != 3 {
		t.Fatalf("%d pushes with %d collapse ids, want 3 and 3", len(got), len(ids))
	}
	e.run("report_reminder")
	e.noPush()
}

// M8: the digest counts and dates every case while it lists only the first
// 100 of each section.
func TestDigestCountsPastTheLines(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	e.restart(func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	now := e.clock.Now()
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		SELECT gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), CASE WHEN i = 1 THEN 1 ELSE 4 END, '\x00', '\x00', '{}', 1,
			$1::timestamptz - (i || ' minutes')::interval FROM generate_series(1, 130) i`, now)
	e.exec(`INSERT INTO ai_reports (report_id, feature, reason, answer, model, platform, created_at, received_at)
		SELECT gen_random_uuid(), 'summarize', 1, 'a', 'm', 'ios', 0, $1::timestamptz - (i || ' hours')::interval FROM generate_series(1, 30) i`, now)
	e.clock.Advance(24 * time.Hour)
	for e.clock.Now().UTC().Hour() < 14 { // the digest goes from 14:00 UTC
		e.clock.Advance(time.Hour)
	}
	base := len(e.mail.Sent())
	e.run("report_digest")
	sent := e.mail.Sent()[base:]
	if len(sent) != 1 {
		t.Fatalf("%d digests", len(sent))
	}
	m := sent[0]
	oldest := int(e.clock.Now().Sub(now.Add(-30*time.Hour)) / time.Hour) // the oldest is the 30th AI report
	for _, want := range []string{fmt.Sprintf("160 open reports, oldest %d hours", oldest), "and 60 more"} {
		if !strings.Contains(m.Text, want) {
			t.Fatalf("digest lacks %q:\n%s", want, m.Text)
		}
	}
	if !strings.HasPrefix(m.Subject, "Plain: 160 open reports") || !strings.Contains(m.Subject, "past 20 hours") {
		t.Fatalf("subject: %s", m.Subject)
	}
	// The oldest 100 overall are listed, newest of them last.
	if n := strings.Count(m.Text, "\n  "); n < 100 {
		t.Fatalf("%d listed lines", n)
	}
}

// M9: a stored alert mail that cannot be sent does not stop the health
// check: the failure state still follows what is true.
func TestTeamWatchdogChecksWhileMailIsStuck(t *testing.T) {
	e, _, td := teamEnv(t, func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	e.exec(`UPDATE device_queues SET acked_through = last_q WHERE device_id = $1`, td.id)
	run := func() { _ = e.app.Jobs.RunNow(context.Background(), "team_watch") }
	e.mail.SetFail(errors.New("mail down"))
	for i := 0; i < 4; i++ {
		run()
		e.clock.Advance(5 * time.Minute)
	}
	if e.count(`SELECT count(*) FROM team_state WHERE mail_kind = 'alert' AND cardinality(problems) > 0`) != 1 {
		t.Fatal("the alert is not stored with its problems")
	}
	// The bot comes back while the mail is still stuck.
	s := e.open(td.token, -1, false)
	s.next()
	run()
	if n := e.count(`SELECT count(*) FROM team_state WHERE mail_kind = 'alert' AND cardinality(problems) = 0`); n != 1 {
		t.Fatal("the problems did not follow the bot coming back")
	}
	// Mail returns: the stored alert goes, then the clear mail.
	e.mail.SetFail(nil)
	base := len(e.mail.Sent())
	run()
	e.clock.Advance(5 * time.Minute)
	run()
	sent := e.mail.Sent()[base:]
	if len(sent) != 2 || sent[0].Subject != "Plain Team is not working" || sent[1].Subject != "Plain Team is working again" {
		t.Fatalf("mails after recovery: %+v", sent)
	}
}
