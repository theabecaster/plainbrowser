package flowtest_test

import (
	"errors"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
)

// Step 1b of a new device's journey (docs/research/key-recovery-design.md
// §7.1, §0.2): Start Fresh is limited to 3 a day per account (review
// accounts exempt), ends every other session of the account, and sends one
// short email to the account's address.

// freshSignIn signs the address in again after the resend wait.
func (e *env) freshSignIn(email string) string {
	e.t.Helper()
	e.clock.Advance(31 * time.Second)
	return e.emailSignIn(email, 200)
}

func TestStartFreshIsLimitedToThreeADay(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	for i := 0; i < 3; i++ {
		_, r := ana.replaceKey(e.freshSignIn("ana@example.com"))
		e.want(r, 200, "")
		e.clock.Advance(time.Hour)
	}
	tok := e.freshSignIn("ana@example.com")
	_, r := ana.replaceKey(tok)
	e.want(r, 429, "rate_limited")
	wait, _ := r.Body["retry_after_s"].(float64)
	// The first of the three was about 3 hours ago: it ages out in ~21 h.
	if wait < 20*3600 || wait > 22*3600 {
		t.Fatalf("retry_after_s %v, want about 21 hours", wait)
	}
	// The refusal did not spend the sign-in's grant.
	if n := e.count(`SELECT count(*) FROM sessions WHERE reauth_at IS NOT NULL AND account_id = $1`, ana.account); n == 0 {
		t.Fatal("the refused Start Fresh spent the re-authentication")
	}
	// Once the oldest ages out, Start Fresh works again.
	e.clock.Advance(time.Duration(wait) * time.Second)
	_, r = ana.replaceKey(e.freshSignIn("ana@example.com"))
	e.want(r, 200, "")
}

func TestReviewAccountsStartFreshWithoutTheLimit(t *testing.T) {
	e := newDeviceEnv(t)
	rev, _ := e.emailPerson("review@example.com", "reviewer")
	e.exec(`UPDATE email_identities SET review = true WHERE account_id = $1`, rev.account)
	for i := 0; i < 5; i++ {
		_, r := rev.replaceKey(e.freshSignIn("review@example.com"))
		e.want(r, 200, "")
	}
	// Nothing is ever emailed to a review address.
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	if got := len(e.mail.Sent()); got != before {
		t.Fatalf("a review address got %d Start Fresh emails", got-before)
	}
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 0 {
		t.Fatalf("%d notices left after the job", n)
	}
}

func TestStartFreshEndsEveryOtherSession(t *testing.T) {
	e := newDeviceEnv(t)
	ana, d1 := e.emailPerson("ana@example.com", "ana")
	// A phone that signed in and never finished setting up (unbound).
	idle := e.freshSignIn("ana@example.com")
	// Another phone starts fresh.
	tok := e.freshSignIn("ana@example.com")
	d2, r := ana.replaceKey(tok)
	e.want(r, 200, "")
	for name, token := range map[string]string{"the old device": d1.token, "the unbound sign-in": idle} {
		r := e.want(e.call("GET", "/v1/account/status", token, nil), 401, "session_invalid")
		if r.str("reason") != "device_replaced" {
			t.Fatalf("%s: reason %q, want device_replaced", name, r.str("reason"))
		}
	}
	// The phone that started fresh keeps its session, now bound.
	e.want(e.call("GET", "/v1/queue", d2.token, nil), 200, "")
}

func TestStartFreshEmailsTheAccountOnce(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	at := e.clock.Now()
	_, r := ana.replaceKey(tok)
	e.want(r, 200, "")
	if n := e.count(`SELECT count(*) FROM start_fresh_mail WHERE account_id = $1`, ana.account); n != 1 {
		t.Fatalf("%d notices queued, want 1", n)
	}
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	sent := e.mail.Sent()[before:]
	if len(sent) != 1 {
		t.Fatalf("%d emails, want 1", len(sent))
	}
	m := sent[0]
	if m.To != "ana@example.com" || m.Subject != "Your Plain messages were reset" {
		t.Fatalf("email %q to %q", m.Subject, m.To)
	}
	// The owner's exact words (2026-12-10).
	want := "Messages for @ana were set up again on a new device on " + at.UTC().Format("January 2, 2006 at 15:04 UTC") +
		". Your earlier messages are not on that device, and your other devices were signed out.\n\n" +
		"If this was you, you don't need to do anything.\n\n" +
		"If it wasn't you, someone else can read this email account. Do this, in order:\n" +
		"1. Change the password of this email account.\n" +
		"2. Open Plain on your phone, tap Messages and sign in again.\n" +
		"3. Tap Start Fresh, not Use Another Device. That signs the other device out.\n\n" +
		"Plain\n"
	if m.Text != want {
		t.Fatalf("text %q, want %q", m.Text, want)
	}
	// The HTML part has the same words, each step on its own line.
	for _, line := range []string{"Your Plain messages were reset", "If this was you, you don&#39;t need to do anything.",
		"1. Change the password of this email account.<br>2. Open Plain on your phone, tap Messages and sign in again.<br>3. Tap Start Fresh, not Use Another Device. That signs the other device out."} {
		if !strings.Contains(m.HTML, line) {
			t.Fatalf("the HTML part lacks %q", line)
		}
	}
	// Text only: no link, no button, nothing that leads to a sign-in page.
	for _, part := range []string{m.Text, m.HTML} {
		if strings.Contains(part, "href") || strings.Contains(part, "http://") || strings.Contains(strings.ReplaceAll(part, "https://plainbrowser.com/brand/", ""), "https://") {
			t.Fatalf("the notice carries a link: %q", part)
		}
	}
	// Sent once: a second run sends nothing.
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+1 {
		t.Fatal("the notice was sent twice")
	}
	// The sign-in code still reads from the code email, not the notice.
	e.freshSignIn("ana@example.com")
}

func TestStartFreshWithoutAnAddressSendsNothing(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	// The address goes (an Apple-only account has none): nothing to send.
	tok := e.freshSignIn("ana@example.com")
	e.exec(`DELETE FROM email_identities WHERE account_id = $1`, ana.account)
	_, r := ana.replaceKey(tok)
	e.want(r, 200, "")
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before {
		t.Fatal("an account without an address got an email")
	}
}

func TestStartFreshNoticeGoesWithTheAccount(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	d2, r := ana.replaceKey(tok)
	e.want(r, 200, "")
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", d2.token, map[string]any{"purpose": "reauth"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", d2.token, map[string]any{"purpose": "reauth", "code": e.lastCode("ana@example.com")}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", d2.token, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 0 {
		t.Fatalf("%d notices outlived the account", n)
	}
}

// The daily send budget spent: Start Fresh still works, its notice is
// held back and logged, and it goes once the budget has room again.
func TestStartFreshWithTheEmailBudgetSpent(t *testing.T) {
	e := newDeviceEnv(t)
	e.restart(func(c *config.Config) { c.MailDailyBudget = 1 })
	ana, _ := e.emailPerson("ana@example.com", "ana")
	ben, _ := e.emailPerson("ben@example.com", "ben")
	anaTok := e.freshSignIn("ana@example.com")
	benTok := e.freshSignIn("ben@example.com")
	e.limitsOn() // from here the budget counts: one email a day
	_, r := ana.replaceKey(anaTok)
	e.want(r, 200, "")
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+1 {
		t.Fatal("the first notice was not sent")
	}
	_, r = ben.replaceKey(benTok)
	e.want(r, 200, "") // never held by the budget
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+1 {
		t.Fatal("a notice went past the spent budget")
	}
	if !strings.Contains(e.logs.String(), `"for":"start_fresh"`) {
		t.Fatal("the skipped notice was not logged")
	}
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 1 {
		t.Fatalf("%d notices wait for the budget, want 1", n)
	}
	// The next day the budget has room: the notice goes, once.
	e.clock.Advance(25 * time.Hour)
	e.run("start_fresh_mail")
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+2 {
		t.Fatalf("%d notices sent once the budget had room, want 1", len(e.mail.Sent())-before-1)
	}
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 0 {
		t.Fatalf("%d notices left after the send", n)
	}
}

// A send that fails (the mail provider down) is never the end of the
// notice: it waits, is never tried again at once, and goes on a later run.
func TestAFailedStartFreshNoticeIsSentLater(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	_, r := ana.replaceKey(e.freshSignIn("ana@example.com"))
	e.want(r, 200, "")
	before := len(e.mail.Sent())
	e.mail.SetFail(errors.New("provider down"))
	e.run("start_fresh_mail")
	e.mail.SetFail(nil)
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 1 {
		t.Fatalf("%d notices kept after a failed send, want 1", n)
	}
	// Never at once: the next run within the wait sends nothing.
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before {
		t.Fatal("tried again before its wait")
	}
	e.clock.Advance(11 * time.Minute)
	e.run("start_fresh_mail")
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+1 {
		t.Fatalf("%d notices sent after the wait, want 1", len(e.mail.Sent())-before)
	}
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 0 {
		t.Fatalf("%d notices left after the send", n)
	}
}

// A notice that never goes is dropped after its tries, and logged: the
// queue never grows with it.
func TestAStartFreshNoticeIsDroppedAfterItsTries(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	_, r := ana.replaceKey(e.freshSignIn("ana@example.com"))
	e.want(r, 200, "")
	e.mail.SetFail(errors.New("provider down"))
	defer e.mail.SetFail(nil)
	runs := 0
	for e.count(`SELECT count(*) FROM start_fresh_mail`) > 0 && runs < 20 {
		e.run("start_fresh_mail")
		e.clock.Advance(48 * time.Hour)
		runs++
	}
	if runs != 9 {
		t.Fatalf("dropped after %d tries, want 9", runs)
	}
	if !strings.Contains(e.logs.String(), "start fresh mail dropped") {
		t.Fatal("the dropped notice was not logged")
	}

	// A row past its tries (the delete after its last failure was lost) goes unsent.
	e.mail.SetFail(nil)
	_, r = ana.replaceKey(e.freshSignIn("ana@example.com"))
	e.want(r, 200, "")
	e.exec(`UPDATE start_fresh_mail SET attempts = 9`)
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before {
		t.Fatal("a notice past its tries was sent again")
	}
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 0 {
		t.Fatalf("%d notices past their tries left", n)
	}
}

// Sign-ups that use up the part of the budget new addresses may use never
// silence the notice: it draws on the whole budget, as a re-check does.
func TestStartFreshNoticeOutlastsSignUps(t *testing.T) {
	e := newDeviceEnv(t)
	e.restart(func(c *config.Config) { c.MailDailyBudget = 10 }) // 5 for new addresses, 5 kept
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	e.limitsOn()
	for i := 0; i < 5; i++ {
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": string(rune('a'+i)) + "@example.com"}), 204, "")
	}
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "z@example.com"}), 503, "email_unavailable")
	_, r := ana.replaceKey(tok)
	e.want(r, 200, "")
	before := len(e.mail.Sent())
	e.run("start_fresh_mail")
	if len(e.mail.Sent()) != before+1 {
		t.Fatal("sign-ups silenced the Start Fresh notice")
	}
}
