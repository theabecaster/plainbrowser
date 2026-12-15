package notices_test

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/reportalerts"
)

// The push and the emails (design §6, §7): 10 minutes held, sent under the
// decision's lock, dropped when it moved on; generic text; 2 pushes a day;
// one email per ban, unban and ban answer, only to an email sign-in, with
// no sign-in link.
func TestOutboxSends(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 0 || len(e.mail.Sent()) != 0 {
		t.Fatal("sent inside the 10 minutes")
	}
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	pushes, mails := e.push.Sent(), e.mail.Sent()
	if len(pushes) != 1 || len(mails) != 1 || e.outbox(ev.ID) != "push1sent,email1sent" {
		t.Fatalf("sent %d pushes, %d mails; %s", len(pushes), len(mails), e.outbox(ev.ID))
	}
	var payload map[string]any
	_ = json.Unmarshal(pushes[0].N.Payload, &payload)
	if string(pushes[0].N.Payload) != `{"aps":{"alert":{"loc-key":"An update about your account"},"mutable-content":1}}` || pushes[0].N.CollapseID != "plain.account" {
		t.Fatalf("push: %s", pushes[0].N.Payload)
	}
	m := mails[0]
	if m.To != "ana@example.org" || m.Subject != "Your Plain account was closed" || !strings.Contains(m.Text, "@ana for breaking this rule: Harassment.") ||
		!strings.Contains(m.Text, "Plain never asks you to sign in from an email.") || strings.Count(m.Text, "https://") != 1 ||
		!strings.Contains(m.Text, "https://plainbrowser.com/terms") || m.HTML != "" || m.IdempotencyKey != "plain-mod-"+ev.ID+"-1" {
		t.Fatalf("email: %+v", m)
	}
	// A repeat of the job sends nothing more.
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 1 || len(e.mail.Sent()) != 1 {
		t.Fatal("sent twice")
	}
	// The answer to a ban appeal: a push and an email.
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "ban", 1, "I did nothing wrong at all."), 200, "")
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.mail.Sent()) != 2 || e.mail.Sent()[1].Subject != "Plain answered your appeal" || len(e.push.Sent()) != 2 {
		t.Fatalf("answer: %d mails, %d pushes", len(e.mail.Sent()), len(e.push.Sent()))
	}
	// The unban: the day's two pushes are used, so its push is cancelled;
	// its email goes.
	e.mustOps("unban", "@ana", "--rev", "2")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 2 || len(e.mail.Sent()) != 3 || e.mail.Sent()[2].Subject != "Your Plain account is open again" ||
		e.count(`SELECT count(*) FROM mod_outbox WHERE outcome = 'day_limit'`) != 1 {
		t.Fatalf("unban: %d pushes, %d mails", len(e.push.Sent()), len(e.mail.Sent()))
	}
}

// A decision that moved on before its row was due: only the newest is
// sent; a comment decision never mails; an account without an email
// address gets none; an account without a device, no push.
func TestOutboxMovedOnAndNoAddress(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.clock.Advance(time.Minute)
	e.seen(ana, ev.ID, 1) // told in the app: the unban is no mistake
	e.mustOps("unban", "@ana", "--rev", "1")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if e.outbox(ev.ID) != "push1cancelled,email1cancelled,push2sent,email2sent" || e.mail.Sent()[0].Subject != "Your Plain account is open again" {
		t.Fatalf("moved on: %s", e.outbox(ev.ID))
	}
	// Ben: no email address, no device.
	e.exec(`DELETE FROM devices WHERE account_id = $1`, ben.id)
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	bev := e.banEvent(ben)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if e.str(`SELECT string_agg(channel || ':' || outcome, ',' ORDER BY id) FROM mod_outbox WHERE event_id::text = $1`, bev.ID) != "push:no_device,email:no_address" {
		t.Fatalf("no address: %s", e.str(`SELECT string_agg(channel || ':' || outcome, ',') FROM mod_outbox WHERE event_id::text = $1`, bev.ID))
	}
	if len(e.mail.Sent()) != 1 {
		t.Fatal("mailed an account without an address")
	}
}

// A failing provider is retried with a growing wait for a day, then the
// row fails; a token APNs calls gone is forgotten.
func TestOutboxRetries(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mail.SetFail(errors.New("down"))
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 410, Reason: "Unregistered"}, nil
	})
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if e.count(`SELECT count(*) FROM devices WHERE account_id = $1 AND push_token IS NULL`, ana.id) != 1 {
		t.Fatal("a gone token was kept")
	}
	if e.str(`SELECT outcome FROM mod_outbox WHERE event_id::text = $1 AND channel = 'email'`, ev.ID) != "retry:mail" {
		t.Fatal("no retry")
	}
	for i := 0; i < 40; i++ {
		e.clock.Advance(time.Hour)
		e.runJob("mod_notices")
	}
	if e.str(`SELECT state FROM mod_outbox WHERE event_id::text = $1 AND channel = 'email'`, ev.ID) != "failed" {
		t.Fatal("never gave up")
	}
}

// The operator hears of appeals by email only (owner, 2026-12-09: no push
// to his phone): the alert mail names a new appeal once, under the alerts'
// pace and caps, and the digest lists every waiting one; each by decision
// id, kind, age and handle, never the appeal's text or who reported.
func TestAppealsInOperatorMail(t *testing.T) {
	e := newEnvWith(t, func(c *config.Config) { c.ReportAlertEmail = "ops@example.org" })
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "public words")
	e.report(ben, c)
	e.runJob("report_alerts") // the report's alert
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "SECRET-APPEAL-TEXT please."), 200, "")
	e.clock.Advance(time.Hour)
	before := len(e.mail.Sent())
	e.runJob("report_alerts")
	sent := e.mail.Sent()
	if len(sent) != before+1 {
		t.Fatalf("%d mails", len(sent)-before)
	}
	m := sent[len(sent)-1]
	if m.To != "ops@example.org" || !strings.Contains(m.Subject, "1 new appeal") || !strings.Contains(m.Text, ev.ID) || !strings.Contains(m.Text, "@ana") {
		t.Fatalf("alert: %+v", m)
	}
	for _, never := range []string{"SECRET-APPEAL-TEXT", "@ben"} {
		if strings.Contains(m.Text, never) || strings.Contains(m.Subject, never) {
			t.Fatalf("the alert holds %q", never)
		}
	}
	// Named once: the next alert run sends nothing for it.
	e.clock.Advance(time.Hour)
	e.runJob("report_alerts")
	if len(e.mail.Sent()) != before+1 {
		t.Fatal("the appeal was alerted twice")
	}
	// The digest lists it, overdue after 14 days.
	e.clock.Advance(15 * day)
	e.clock.Set(time.Date(e.clock.Now().Year(), e.clock.Now().Month(), e.clock.Now().Day(), 23, 0, 0, 0, time.UTC))
	e.runJob("report_digest")
	d := e.mail.Sent()[len(e.mail.Sent())-1]
	if !strings.Contains(d.Subject, "1 appeal waiting") || !strings.Contains(d.Subject, "1 overdue") || !strings.Contains(d.Text, ev.ID) ||
		strings.Contains(d.Text, "SECRET-APPEAL-TEXT") {
		t.Fatalf("digest: %+v", d)
	}
	// Nothing about appeals ever goes to a phone.
	if len(e.push.Sent()) != 0 {
		t.Fatal("a push for the operator")
	}
}

// sendsWith runs during while a mail is on its way.
type sendsWith struct {
	mail.Sender
	during func()
}

func (s *sendsWith) Send(ctx context.Context, m mail.Message) error {
	if s.during != nil {
		s.during()
		s.during = nil
	}
	return s.Sender.Send(ctx, m)
}

// A hold's appeal is in the operator's alert; while that mail is on its
// way, the hold is upheld (the comment removed) and its removal appealed.
// That new appeal was in no mail: the next alert names it.
func TestAnAppealMadeWhileItsAlertIsSentIsAlertedNext(t *testing.T) {
	e := newEnvWith(t, func(c *config.Config) { c.ReportAlertEmail = "ops@example.org" })
	ana := e.user("ana")
	c := e.post(ana, "public words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "This was a fair comment."), 200, "")
	sender := &sendsWith{Sender: e.mail, during: func() {
		e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--rule", "3")
		e.seen(ana, ev.ID, 2)
		e.want(e.appeal(ana, ev.ID, "removed", 2, "Still a fair comment."), 200, "")
	}}
	alerts := &reportalerts.Service{Pool: e.app.Pool, Clock: e.clock, Log: slog.New(slog.DiscardHandler), Mail: sender,
		To: "ops@example.org", Rules: config.DefaultReportAlerts()}
	e.clock.Advance(time.Hour)
	if err := alerts.Alert(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := e.str(`SELECT string_agg(phase || ':' || (alerted_at IS NOT NULL)::text, ',' ORDER BY phase) FROM mod_appeals WHERE event_id::text = $1`, ev.ID); got != "hidden:false,removed:false" {
		t.Fatalf("after the first mail: %s", got)
	}
	e.clock.Advance(time.Hour)
	before := len(e.mail.Sent())
	if err := alerts.Alert(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(e.mail.Sent()) != before+1 || e.str(`SELECT (alerted_at IS NOT NULL)::text FROM mod_appeals WHERE event_id::text = $1 AND phase = 'removed'`, ev.ID) != "true" {
		t.Fatal("the removal's appeal was not alerted")
	}
}

// A reopening still waiting when the previous build closes the account
// again (it makes no decision) never says the account is open (review 56).
func TestAReopeningAfterAPreviousBuildsBanIsCancelled(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	ev := e.banEvent(ana)
	e.mustOps("unban", "@ana", "--rev", "1")
	// The previous build's ban: the account's row, no decision.
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if got := e.outbox(ev.ID); !strings.HasSuffix(got, "push2cancelled,email2cancelled") {
		t.Fatalf("outbox: %s", got)
	}
	for _, m := range e.mail.Sent() {
		if m.Subject == "Your Plain account is open again" {
			t.Fatal("told the account is open while it is closed")
		}
	}
}

// A moderation-notice APNs 410 clears activity_token, activity_token_at and
// activity_tag alongside the alert push token, guarded by WHERE push_token = $2
// so a concurrently refreshed token (and its activity fields) is kept.
func TestOutboxTokenGoneClearsActivityFields(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	ben := e.user("ben")
	now := e.clock.Now()
	const (
		anaActTok = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		anaActTag = "anaTag_0123456789abcdef"
		benActTok = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		benActTag = "benTag_0123456789abcdef"
		benNewTok = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
	)
	e.exec(`UPDATE devices SET activity_token = $2, activity_token_at = $3, activity_tag = $4 WHERE device_id = $1`,
		ana.device, anaActTok, now, anaActTag)
	e.exec(`UPDATE devices SET activity_token = $2, activity_token_at = $3, activity_tag = $4 WHERE device_id = $1`,
		ben.device, benActTok, now, benActTag)

	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 410, Reason: "Unregistered"}, nil
	})
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")

	if got := e.count(`SELECT count(*) FROM devices WHERE device_id = $1
		AND push_token IS NULL AND push_environment IS NULL AND push_secret IS NULL AND NOT push_filtering
		AND activity_token IS NULL AND activity_token_at IS NULL AND activity_tag IS NULL`, ana.device); got != 1 {
		t.Fatalf("ana device after 410: expected all push and activity fields cleared, matched %d rows", got)
	}

	// Guard check: if the device's push_token changed before the 410 cleanup
	// runs, neither push_token nor the activity fields are cleared.
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		e.exec(`UPDATE devices SET push_token = $2 WHERE device_id = $1`, ben.device, benNewTok)
		return apns.Result{Status: 410, Reason: "Unregistered"}, nil
	})
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")

	if got := e.count(`SELECT count(*) FROM devices WHERE device_id = $1
		AND push_token = $2 AND activity_token = $3 AND activity_token_at IS NOT NULL AND activity_tag = $4`,
		ben.device, benNewTok, benActTok, benActTag); got != 1 {
		t.Fatalf("ben device after guarded 410: expected refreshed token and activity fields kept, matched %d rows", got)
	}
}

// J1c item 2 (round 1 item 10 remainder): moderation-notice 410 token cleanup
// shares the countdown start fence's row lock protocol (lockTargetCountdownsForDevices
// before updating devices, with hasUnlockedTargetCountdowns restart). Holding
// an affected countdowns row FOR UPDATE in another transaction must block the
// moderation cleanup until released, and let it clear the tokens once released.
func TestOutboxTokenGoneLocksCountdownRow(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	e := newEnv(t)
	alice := e.user("alice")
	ana := e.user("ana")
	now := e.clock.Now()

	const (
		anaActTok = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
		anaActTag = "anaTag_lock_test_012345"
	)
	e.exec(`UPDATE devices SET activity_token = $2, activity_token_at = $3, activity_tag = $4 WHERE device_id = $1`,
		ana.device, anaActTok, now, anaActTag)

	// Seed a countdown sent by Alice targeting Ana's device.
	conv := ids.NewV4()
	var memHash [32]byte
	copy(memHash[:], conv[:])
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		VALUES ($1, 'group', 1, $2, 1, $3)`, conv, memHash[:], now)
	clientID := ids.NewV7(now)
	key := countdowns.Key(conv, alice.id, clientID)
	e.exec(`INSERT INTO countdowns (key, conversation_id, sender, seq, at, duration_s, ends_at, expires_at)
		VALUES ($1, $2, $3, 1, $4, 600, $5, $6)`,
		key, conv, alice.id, now, now.Add(600*time.Second), now.Add(countdowns.Life))
	e.exec(`INSERT INTO countdown_targets (key, device_id, created_at) VALUES ($1, $2, $3)`, key, ana.device, now)

	// Ban Ana so mod_outbox queues a push notice for Ana's device, then advance
	// past the 10-minute hold.
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.push.SetRespond(func(_ int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 410, Reason: "Unregistered"}, nil
	})

	// Hold the affected countdowns row FOR UPDATE in another transaction.
	lockTx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if lockTx != nil {
			_ = lockTx.Rollback(ctx)
		}
	}()
	var lockPID int32
	if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&lockPID); err != nil {
		t.Fatal(err)
	}
	if _, err := lockTx.Exec(ctx, `SELECT 1 FROM countdowns WHERE key = $1 FOR UPDATE`, key); err != nil {
		t.Fatal(err)
	}

	sendDone := make(chan error, 1)
	sendJoined := false
	go func() {
		sendDone <- e.app.Notes.Send(ctx)
	}()
	defer func() {
		if lockTx != nil {
			_ = lockTx.Rollback(ctx)
		}
		if !sendJoined {
			select {
			case <-sendDone:
			case <-ctx.Done():
			}
		}
	}()

	// Observe the moderation cleanup blocked on lockPID via pg_stat_activity.
	var blockedQuery string
	deadline := time.Now().Add(5 * time.Second)
	for {
		select {
		case err := <-sendDone:
			sendJoined = true
			t.Fatalf("moderation token-gone cleanup completed without waiting on countdowns row lock (err=%v)", err)
		default:
		}
		var waiterPID int32
		err := e.app.Pool.QueryRow(ctx, `SELECT pid, query FROM pg_stat_activity
			WHERE datname = current_database() AND $1 = ANY(pg_blocking_pids(pid))
			LIMIT 1`, lockPID).Scan(&waiterPID, &blockedQuery)
		if err == nil {
			break
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			t.Fatal(err)
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for moderation token-gone cleanup to block on countdowns row lock (pid %d)", lockPID)
		}
		timer := time.NewTimer(5 * time.Millisecond)
		select {
		case <-timer.C:
		case err := <-sendDone:
			timer.Stop()
			sendJoined = true
			t.Fatalf("moderation token-gone cleanup completed without waiting on countdowns row lock (err=%v)", err)
		case <-ctx.Done():
			timer.Stop()
			t.Fatalf("context done waiting for moderation cleanup to block on pid %d: %v", lockPID, ctx.Err())
		}
	}
	if !strings.Contains(blockedQuery, "FROM countdowns") || !strings.Contains(blockedQuery, "FOR UPDATE") {
		t.Fatalf("blocked query = %q, want countdowns FOR UPDATE", blockedQuery)
	}
	// While blocked, Ana's push and activity fields must still be intact.
	if got := e.count(`SELECT count(*) FROM devices WHERE device_id = $1
		AND push_token IS NOT NULL AND activity_token = $2 AND activity_tag = $3`,
		ana.device, anaActTok, anaActTag); got != 1 {
		t.Fatalf("ana device tokens cleared before countdowns row lock released: matched %d rows", got)
	}

	// Release the countdowns row lock and require cleanup to complete and clear tokens.
	if err := lockTx.Rollback(ctx); err != nil {
		t.Fatal(err)
	}
	lockTx = nil

	var sendErr error
	select {
	case sendErr = <-sendDone:
		sendJoined = true
	case <-ctx.Done():
		t.Fatal("timed out waiting for moderation notice Send after releasing countdowns row lock")
	}
	if sendErr != nil {
		t.Fatalf("moderation notice Send: %v", sendErr)
	}
	if got := e.count(`SELECT count(*) FROM devices WHERE device_id = $1
		AND push_token IS NULL AND push_environment IS NULL AND push_secret IS NULL AND NOT push_filtering
		AND activity_token IS NULL AND activity_token_at IS NULL AND activity_tag IS NULL`, ana.device); got != 1 {
		t.Fatalf("ana device after 410 cleanup: expected all push and activity fields cleared, matched %d rows", got)
	}
}
