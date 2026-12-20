package flowtest_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/protocol"
)

// App Review tests Messages in Plain Team's chat (owner, 2026-12-20). In
// production PLAIN_TEAM_ACCOUNT is the @plain.team account `review setup`
// made, so the reviewer is greeted like any new account: at the first
// identity its phone publishes, after `review setup` and after a reset
// (Delete Account, then setup). The bot's hello opens the DM, so
// GET /v1/friends lists @plain.team, and the reviewer can write to it. A
// block still cancels the greeting.
func TestReviewerGreetedByPlainTeam(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	code, teamCode := e.withReview()
	e.mustOps("review", "setup")

	// The team account publishes its keys (in production the bot, signed in
	// with its secret; here with the team's code before Plain Team is set).
	e.reviewStart(teamEmail, "", map[string]any{"email": teamEmail})
	ttok := e.reviewFinish(teamEmail, teamCode, 200, "").str("session_token")
	_, tkey, _ := ed25519.GenerateKey(rand.Reader)
	team := &person{e: e, account: e.accountID(ttok), accountKey: tkey}
	td := team.first(ttok)
	e.secret(b(teamSecret))
	e.restart(func(c *config.Config) {
		c.Review = []config.ReviewSignIn{{Role: "reviewer", Email: reviewEmail, Code: code}, {Role: "team", Email: teamEmail, Code: teamCode}}
		c.Team = teamConfig(team)
	})

	// The reviewer signs in on a phone with the fixed code.
	reviewer := func() (*person, *device) {
		t.Helper()
		e.clock.Advance(31 * time.Second)
		e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
		tok := e.reviewFinish(reviewEmail, code, 200, "").str("session_token")
		_, key, _ := ed25519.GenerateKey(rand.Reader)
		p := &person{e: e, account: e.accountID(tok), accountKey: key}
		return p, p.first(tok)
	}
	rev, rd := reviewer()
	if !e.friendsWithTeam(team, rev) || e.greets(td, rev) != 1 {
		t.Fatalf("reviewer not greeted: friends %v rows %d", e.friendsWithTeam(team, rev), e.greets(td, rev))
	}
	if st, _ := e.greeting(rev); st != "pending" {
		t.Fatalf("greeting %q", st)
	}
	if out := e.mustOps("review", "status"); !strings.Contains(out, "friends  true") || !strings.Contains(out, "greeting pending") ||
		strings.Contains(out, "PLAIN_TEAM_ACCOUNT is not") {
		t.Fatalf("status:\n%s", out)
	}

	// The bot's hello: the DM is a conversation, Plain Team is a friend in
	// GET /v1/friends (the card shows Message), and the reviewer can write.
	c := e.dmChat(team, td, rev)
	c.say(team, td.token, protocol.NotifyNormal)
	if st, _ := e.greeting(rev); st != "done" {
		t.Fatalf("after the hello: %q", st)
	}
	r := e.want(e.call("GET", "/v1/friends", rd.token, nil), 200, "")
	if fs := r.Body["friends"].([]any); len(fs) != 1 || fs[0].(map[string]any)["handle"] != "plain.team" {
		t.Fatalf("friends %v", r.Body)
	}
	c.say(rev, rd.token, protocol.NotifyNormal)

	// Reset: Delete Account through the API, then setup. The new reviewer is
	// greeted again.
	e.clock.Advance(6 * time.Minute)
	e.reviewStart(reviewEmail, rd.token, map[string]any{"purpose": "reauth"})
	e.want(e.call("POST", "/v1/auth/email/finish", rd.token, map[string]any{"purpose": "reauth", "code": code}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", rd.token, map[string]any{}), 200, "")
	e.mustOps("review", "setup")
	rev2, rd2 := reviewer()
	if rev2.account == rev.account || !e.friendsWithTeam(team, rev2) || e.greets(td, rev2) != 1 {
		t.Fatal("the reset reviewer was not greeted")
	}
	if out := e.mustOps("review", "status"); !strings.Contains(out, "friends  true") || !strings.Contains(out, "greeting pending") {
		t.Fatalf("status after reset:\n%s", out)
	}

	// A block still cancels it, and withdraws the queued row.
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), rd2.token, nil), 204, "")
	if st, _ := e.greeting(rev2); st != "cancelled" || e.greets(td, rev2) != 0 {
		t.Fatalf("after a block: %q rows %d", st, e.greets(td, rev2))
	}
}

// review status says so when PLAIN_TEAM_ACCOUNT is some other account than
// the @plain.team setup made: the reviewer's friend would not be the bot.
func TestReviewStatusWrongTeamAccount(t *testing.T) {
	e, team, _ := teamEnv(t)
	code, teamCode := e.withReview()
	e.restart(func(c *config.Config) {
		c.Review = []config.ReviewSignIn{{Role: "reviewer", Email: reviewEmail, Code: code}, {Role: "team", Email: teamEmail, Code: teamCode}}
		c.Team = teamConfig(team)
	})
	e.mustOps("review", "setup")
	if out := e.mustOps("review", "status"); !strings.Contains(out, "PLAIN_TEAM_ACCOUNT is not @plain.team's account") ||
		!strings.Contains(out, "greeting none yet") {
		t.Fatalf("status:\n%s", out)
	}
	// Keys published with no greeting (made before Plain Team): never
	// greeted, so status says to reset.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	tok := e.reviewFinish(reviewEmail, code, 200, "").str("session_token")
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	e.restart(func(c *config.Config) {
		c.Review = []config.ReviewSignIn{{Role: "reviewer", Email: reviewEmail, Code: code}, {Role: "team", Email: teamEmail, Code: teamCode}}
	})
	(&person{e: e, account: e.accountID(tok), accountKey: key}).first(tok)
	if out := e.mustOps("review", "status"); !strings.Contains(out, "PLAIN_TEAM_ACCOUNT is not set") ||
		!strings.Contains(out, "never will be") {
		t.Fatalf("status with keys and no greeting:\n%s", out)
	}
}
