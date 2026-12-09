package flowtest_test

import (
	"errors"
	"regexp"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
)

var codeInMail = regexp.MustCompile(`\b(\d{6})\b`)

// lastCode is the code of the last email sent to to.
func (e *env) lastCode(to string) string {
	e.t.Helper()
	sent := e.mail.Sent()
	for i := len(sent) - 1; i >= 0; i-- {
		if sent[i].To == to && strings.HasSuffix(sent[i].Subject, "is your Plain code") {
			m := codeInMail.FindStringSubmatch(sent[i].Text)
			if m == nil {
				e.t.Fatalf("no code in %q", sent[i].Text)
			}
			return e.secret(m[1])
		}
	}
	e.t.Fatalf("no email to %s", to)
	return ""
}

// emailSignIn starts and finishes with the code that arrived.
func (e *env) emailSignIn(email string, status int) string {
	e.t.Helper()
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": email}), 204, "")
	r := e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": email, "code": e.lastCode(strings.ToLower(strings.TrimSpace(email)))}), status, "")
	return e.secret(r.str("session_token"))
}

// E1: an address signs up, then signs in to the same account; the
// address is stored normalized and the code never in the clear.
func TestEmailSignUpAndSignIn(t *testing.T) {
	e := newEnv(t)
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "not an email"}), 400, "email_invalid")
	tok := e.emailSignIn("  Ana@Example.com ", 201)
	first := e.accountID(tok)
	if e.count(`SELECT count(*) FROM email_identities WHERE email = 'ana@example.com'`) != 1 {
		t.Fatal("the address was not stored normalized")
	}
	sent := e.mail.Sent()
	if len(sent) != 1 || !strings.HasSuffix(sent[0].Subject, "is your Plain code") {
		t.Fatalf("mail %v", sent)
	}
	// The code leads the subject and the text, and the last line binds it to the web host.
	code := codeInMail.FindString(sent[0].Subject)
	if !strings.HasPrefix(sent[0].Text, "Your Plain code is "+code) || !strings.HasSuffix(sent[0].Text, "@plainbrowser.com #"+code+"\n") ||
		!strings.Contains(sent[0].HTML, code) {
		t.Fatalf("template %q", sent[0].Text)
	}
	if e.count(`SELECT count(*) FROM email_purpose_codes WHERE attempts < 5`) != 0 {
		t.Fatal("a used code still works")
	}
	// The resend wait outlives the code's use.
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "ana@example.com"}), 429, "rate_limited")
	e.setHandle(tok, "ana")
	// 30 seconds later, the same address signs in to the same account.
	e.clock.Advance(31 * time.Second)
	again := e.emailSignIn("ana@example.com", 200)
	if e.accountID(again) != first {
		t.Fatal("the same address made a second account")
	}
	if e.count(`SELECT count(*) FROM sessions WHERE auth_method = 'email'`) != 2 {
		t.Fatal("the sessions are not email sessions")
	}
}

// E2: a wrong code counts; the fifth ends the code; a code dies after 10
// minutes; a resend within 30 seconds is refused; only the newest works.
func TestEmailCodeRules(t *testing.T) {
	e := newEnv(t)
	start := func() { e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "kai@example.com"}), 204, "") }
	finish := func(code string, status int, want string) {
		e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "kai@example.com", "code": code}), status, want)
	}
	finish("123456", 401, "email_code_expired") // no code yet
	start()
	code := e.lastCode("kai@example.com")
	wrong := "000000"
	if code == wrong {
		wrong = "111111"
	}
	finish("12345", 401, "email_code_wrong")
	for i := 0; i < 5; i++ {
		finish(wrong, 401, "email_code_wrong")
	}
	finish(code, 401, "email_code_expired") // five wrong ended it
	// Resend waits 30 seconds.
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "kai@example.com"}), 429, "rate_limited")
	e.clock.Advance(30 * time.Second)
	start()
	old := e.lastCode("kai@example.com")
	e.clock.Advance(30 * time.Second)
	start()
	newest := e.lastCode("kai@example.com")
	if old != newest {
		finish(old, 401, "email_code_wrong")
	}
	e.clock.Advance(10 * time.Minute)
	finish(newest, 401, "email_code_expired")
	if e.count(`SELECT count(*) FROM accounts`) != 0 {
		t.Fatal("a refused code made an account")
	}
}

// E3: Delete Account reauthenticates with a fresh code to the account's
// address, and the address goes with the account.
func TestEmailReauthAndDelete(t *testing.T) {
	e := newEnv(t)
	tok := e.emailSignIn("leo@example.com", 201)
	e.setHandle(tok, "leo")
	// The sign-in's own grant lasts 5 minutes (auth §5.5).
	e.clock.Advance(5*time.Minute + time.Second)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 403, "reauth_required")
	e.want(e.call("POST", "/v1/auth/email/start", tok, map[string]any{"purpose": "reauth"}), 204, "")
	code := e.lastCode("leo@example.com")
	// A reauth code does not sign in.
	e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "leo@example.com", "code": code}), 401, "email_code_expired")
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": code}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM email_identities`) != 0 || e.count(`SELECT count(*) FROM email_purpose_codes WHERE attempts < 5`) != 0 {
		t.Fatal("the address outlived its account")
	}
	// An Apple account has no address to reauthenticate with.
	atok, _ := e.appleSignIn(subA)
	e.want(e.call("POST", "/v1/auth/email/start", atok, map[string]any{"purpose": "reauth"}), 403, "email_no_method")
}

// E4: mail off answers 503; a failed send leaves no code behind; the dev
// route hands the last code to a caller with the secret.
func TestEmailUnavailableAndDevCode(t *testing.T) {
	e := newEnv(t)
	e.mail.SetFail(errors.New("provider down"))
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "mia@example.com"}), 502, "email_send_failed")
	if e.count(`SELECT count(*) FROM email_purpose_codes`) != 0 {
		t.Fatal("an unsent code was kept")
	}
	e.mail.SetFail(nil)
	secret := e.secret(strings.Repeat("s", 40))
	e.restart(func(c *config.Config) { c.Env = "dev"; c.DevAuthSecret = secret })
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "mia@example.com"}), 204, "")
	e.want(e.call("POST", "/v1/dev/email-code", "", map[string]any{"secret": strings.Repeat("x", 40), "email": "mia@example.com"}), 404, "not_found")
	r := e.want(e.call("POST", "/v1/dev/email-code", "", map[string]any{"secret": secret, "email": "MIA@example.com"}), 200, "")
	if r.str("code") != e.lastCode("mia@example.com") {
		t.Fatal("the dev route gave another code")
	}
}
