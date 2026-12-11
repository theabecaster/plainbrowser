package flowtest_test

import (
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
)

// App Review's sign-in (auth/review.go, ops/review.go; decisions "App
// Review: the review accounts").

const (
	reviewEmail = "review-k3x9@plainbrowser.com"
	teamEmail   = "team-q7w2@plainbrowser.com"
)

// withReview restarts the server with both review sign-ins set and
// returns their codes. The codes and addresses are secrets: no log may
// hold them (X1).
func (e *env) withReview() (reviewCode, teamCode string) {
	e.t.Helper()
	reviewCode, teamCode = e.secret("480613"), e.secret("926175")
	e.secret(reviewEmail)
	e.secret(teamEmail)
	e.restart(func(c *config.Config) {
		c.Review = []config.ReviewSignIn{{Role: "reviewer", Email: reviewEmail, Code: reviewCode}, {Role: "team", Email: teamEmail, Code: teamCode}}
	})
	return reviewCode, teamCode
}

func (e *env) reviewStart(email, token string, body map[string]any) {
	e.t.Helper()
	before := len(e.mail.Sent())
	e.want(e.call("POST", "/v1/auth/email/start", token, body), 204, "")
	if len(e.mail.Sent()) != before {
		e.t.Fatalf("an email went to a review address")
	}
}

func (e *env) reviewFinish(email, code string, status int, want string) resp {
	e.t.Helper()
	return e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": email, "code": code}), status, want)
}

// RV1: the code signs in only to the accounts the review command made; it
// never makes one, never emails, and nothing else takes it.
func TestReviewSignIn(t *testing.T) {
	e := newEnv(t)
	code, teamCode := e.withReview()

	// Before setup: the address answers like any other, and nothing signs in.
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	e.reviewFinish(reviewEmail, code, 401, "email_code_expired")
	if e.count(`SELECT count(*) FROM accounts`) != 0 {
		t.Fatal("a review code made an account")
	}

	out := e.mustOps("review", "setup")
	if !strings.Contains(out, "@plain.review") || !strings.Contains(out, "@plain.team") || strings.Count(out, "created") != 2 ||
		!strings.Contains(out, "friends   yes") || strings.Contains(out, code) || strings.Contains(out, reviewEmail) {
		t.Fatalf("setup: %s", out)
	}
	if e.count(`SELECT count(*) FROM accepted`) != 2 || e.count(`SELECT count(*) FROM email_identities WHERE review`) != 2 {
		t.Fatal("not friends, or not marked")
	}
	// Again: nothing new.
	if out := e.mustOps("review", "setup"); strings.Contains(out, "created") {
		t.Fatalf("rerun: %s", out)
	}

	// The reviewer signs in with the fixed code, typed as people type it.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": "  Review-K3X9@PlainBrowser.com "})
	e.reviewFinish(reviewEmail, teamCode, 401, "email_code_wrong") // the other review code
	e.reviewFinish(reviewEmail, "000000", 401, "email_code_wrong")
	r := e.reviewFinish(reviewEmail, code, 200, "")
	tok := e.secret(r.str("session_token"))
	if r.str("account", "handle") != "plain.review" || r.str("account", "state") != "active" {
		t.Fatalf("account %v", r.Body)
	}
	// The code is used up like any code; the next start sets it again.
	e.reviewFinish(reviewEmail, code, 401, "email_code_expired")

	// The bot's address takes only its own code.
	e.reviewStart(teamEmail, "", map[string]any{"email": teamEmail})
	e.reviewFinish(teamEmail, code, 401, "email_code_wrong")
	if r := e.reviewFinish(teamEmail, teamCode, 200, ""); r.str("account", "handle") != "plain.team" {
		t.Fatalf("team %v", r.Body)
	}

	// Any other address, even a near one, gets a real email and refuses the review code.
	for _, other := range []string{"ana@example.com", "review-k3x9+x@plainbrowser.com", "review@plainbrowser.com"} {
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": other}), 204, "")
		if e.lastCode(other) == code {
			continue // one chance in a million: the real code is the review code
		}
		e.reviewFinish(other, code, 401, "email_code_wrong")
	}

	// Delete Account: the reauth takes the same code, with no email.
	e.clock.Advance(6 * time.Minute)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 403, "reauth_required")
	e.reviewStart(reviewEmail, tok, map[string]any{"purpose": "reauth"})
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": teamCode}), 401, "email_code_wrong")
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": code}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")

	// Deleted: the code makes no new account; setup brings it back with its handle.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	e.reviewFinish(reviewEmail, code, 401, "email_code_expired")
	if out := e.mustOps("review", "status"); !strings.Contains(out, "reviewer no account") {
		t.Fatalf("status: %s", out)
	}
	e.mustOps("review", "setup")
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	if r := e.reviewFinish(reviewEmail, code, 200, ""); r.str("account", "handle") != "plain.review" {
		t.Fatalf("recreated %v", r.Body)
	}
	if out := e.mustOps("review", "status"); !strings.Contains(out, "@plain.review") || !strings.Contains(out, "friends  true") {
		t.Fatalf("status: %s", out)
	}

	logs := e.logs.String()
	if !strings.Contains(logs, `"kind":"review_sign_in"`) || !strings.Contains(logs, "review sign-in: wrong code") {
		t.Fatal("review sign-ins are not logged")
	}
}

// RV2: a review setting that names someone's real address never signs in
// to that account, and the command refuses to adopt it.
func TestReviewNeverTakesOver(t *testing.T) {
	e := newEnv(t)
	// A person signed up with the address before it was configured.
	tok := e.emailSignIn(reviewEmail, 201)
	e.setHandle(tok, "realperson")
	code, _ := e.withReview()
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	e.reviewFinish(reviewEmail, code, 401, "email_code_expired")
	// Their own Delete Account reauth cannot take it either.
	e.reviewStart(reviewEmail, tok, map[string]any{"purpose": "reauth"})
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": code}), 401, "email_code_expired")
	if _, err := e.ops("review", "setup"); err == nil || !strings.Contains(err.Error(), "did not make") {
		t.Fatalf("setup adopted a real account: %v", err)
	}
	// The finish re-checks the mark in its transaction: a code stored while the
	// address was marked does not sign in once it is not (the start's guard alone
	// would not catch this).
	e.exec(`UPDATE email_identities SET review = true WHERE email = $1`, reviewEmail)
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	e.reviewStart(reviewEmail, tok, map[string]any{"purpose": "reauth"})
	e.exec(`UPDATE email_identities SET review = false WHERE email = $1`, reviewEmail)
	e.reviewFinish(reviewEmail, code, 401, "email_code_expired")
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": code}), 401, "email_code_expired")
	// The team account was made (setup does it first); the person's stays theirs, unmarked.
	if e.count(`SELECT count(*) FROM accounts WHERE handle = 'realperson'`) != 1 ||
		e.count(`SELECT count(*) FROM email_identities WHERE review AND email = $1`, reviewEmail) != 0 {
		t.Fatal("the real account changed")
	}
}

// RV3: wrong codes share one budget a day across every source; the
// address's start limits hold; neither is the email budget.
func TestReviewLimits(t *testing.T) {
	e := newEnv(t)
	code, _ := e.withReview()
	e.mustOps("review", "setup")
	e.limitsOn()
	e.exec(`UPDATE rate_limits SET n = 0`)
	// Two sources, five wrong codes each (each code takes five), then the
	// right code from a third source is refused for the day.
	for i, src := range []string{"203.0.113.1", "203.0.113.2"} {
		if i > 0 {
			e.clock.Advance(31 * time.Second)
		}
		e.want(e.callFrom(src, "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
		for j := 0; j < 5; j++ {
			e.want(e.callFrom(src, "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": "000000"}), 401, "email_code_wrong")
		}
	}
	e.clock.Advance(31 * time.Second)
	e.want(e.callFrom("203.0.113.3", "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
	e.want(e.callFrom("203.0.113.3", "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": code}), 429, "rate_limited")
	if !strings.Contains(e.logs.String(), "review sign-in locked for the day") {
		t.Fatal("the lockout is not logged")
	}
	// A day later it works again.
	e.clock.Advance(24*time.Hour + time.Minute)
	e.want(e.callFrom("203.0.113.4", "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
	e.want(e.callFrom("203.0.113.4", "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": code}), 200, "")
	// The address's own start limit (5 an hour) holds for review addresses.
	n := 1
	for ; n < 10; n++ {
		e.clock.Advance(31 * time.Second)
		r := e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail})
		if r.Status == 429 {
			break
		}
	}
	if n != 5 {
		t.Fatalf("start %d was the first refused, want the 5th in the hour", n)
	}
	// No email was counted against the service's budget.
	if e.count(`SELECT count(*) FROM rate_limits WHERE bucket = 'email_send_all' AND n > 0`) != 0 {
		t.Fatal("a review start used the email budget")
	}
}

// RV4: finishes sent at once cannot pass the wrong-code budget together: it
// is checked and counted under the code row's lock. unlock clears it.
func TestReviewLimitsConcurrent(t *testing.T) {
	e := newEnv(t)
	code, _ := e.withReview()
	e.mustOps("review", "setup")
	e.limitsOn()
	e.exec(`UPDATE rate_limits SET n = 0`)
	wrongs := func(n int, src string) {
		e.want(e.callFrom(src, "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
		for j := 0; j < n; j++ {
			e.want(e.callFrom(src, "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": "000000"}), 401, "email_code_wrong")
		}
		e.clock.Advance(31 * time.Second)
	}
	wrongs(5, "203.0.113.1")
	wrongs(4, "203.0.113.2") // 9 of 10
	e.want(e.callFrom("203.0.113.3", "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
	var wg sync.WaitGroup
	statuses := make([]int, 5)
	for i := range statuses {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r := e.callFrom(fmt.Sprintf("203.0.114.%d", i+1), "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": "111111"})
			statuses[i] = r.Status
		}()
	}
	wg.Wait()
	wrong := 0
	for _, st := range statuses {
		if st == 401 {
			wrong++
		}
	}
	if wrong != 1 || e.count(`SELECT coalesce(sum(n), 0)::int FROM rate_limits WHERE bucket = 'review_fail'`) != 10 {
		t.Fatalf("%d wrong codes were tried past the 9th (%v), want 1", wrong, statuses)
	}
	e.want(e.callFrom("203.0.113.4", "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": code}), 429, "rate_limited")
	// unlock (after a rotation) clears the day's budget.
	if out := e.mustOps("review", "unlock"); !strings.Contains(out, "cleared 1") {
		t.Fatalf("unlock: %s", out)
	}
	e.clock.Advance(31 * time.Second)
	e.want(e.callFrom("203.0.113.5", "POST", "/v1/auth/email/start", "", map[string]any{"email": reviewEmail}), 204, "")
	e.want(e.callFrom("203.0.113.5", "POST", "/v1/auth/email/finish", "", map[string]any{"email": reviewEmail, "code": code}), 200, "")
}
