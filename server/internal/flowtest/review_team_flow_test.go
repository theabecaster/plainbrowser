package flowtest_test

import (
	"context"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
)

// The review code never reaches the Plain Team account (lead, 2026-12-16):
// while PLAIN_TEAM_ACCOUNT names it, only POST /v1/auth/team signs in to it.
// A code asked for its address is answered as for an address nobody reads
// (204, nothing sent), and no code, right or stored before, signs in, for a
// sign-in (a new device) or a re-check (Start Fresh, Delete Account). The
// reviewer's own code works as before.
func TestReviewCodeNeverReachesPlainTeam(t *testing.T) {
	e := newEnv(t)
	code, teamCode := e.withReview()
	e.mustOps("review", "setup")
	var team ids.ID
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT id FROM accounts WHERE handle = 'plain.team'`).Scan(&team); err != nil {
		t.Fatal(err)
	}
	// Before Plain Team is set, the team code signs in, as today; its
	// session is kept, and a code is left stored for the address.
	e.reviewStart(teamEmail, "", map[string]any{"email": teamEmail})
	tok := e.secret(e.reviewFinish(teamEmail, teamCode, 200, "").str("session_token"))
	e.clock.Advance(31 * time.Second)
	e.reviewStart(teamEmail, "", map[string]any{"email": teamEmail})
	reauth := func() (at time.Time) {
		t.Helper()
		if err := e.app.Pool.QueryRow(context.Background(), `SELECT coalesce(max(reauth_at), 'epoch') FROM sessions WHERE account_id = $1`, team).Scan(&at); err != nil {
			t.Fatal(err)
		}
		return at
	}
	// refused: a random stored code may, once in a million, equal the review
	// code; then the right code is refused as expired instead of wrong.
	refused := func(r resp) {
		t.Helper()
		if r.Status != 401 || (r.code() != "email_code_wrong" && r.code() != "email_code_expired") {
			t.Fatalf("not refused: %d %v", r.Status, r.Body)
		}
	}
	before := reauth()

	e.secret(b(teamSecret))
	e.restart(func(c *config.Config) {
		c.Review = []config.ReviewSignIn{{Role: "reviewer", Email: reviewEmail, Code: code}, {Role: "team", Email: teamEmail, Code: teamCode}}
		c.Team = config.Team{Account: team, Secret: teamSecret, Provider: "anthropic", Processors: map[string]string{"anthropic": "Example Co."},
			RetentionDays: 30}
	})
	// The code stored before: right, and still refused.
	e.reviewFinish(teamEmail, teamCode, 401, "email_code_expired")
	// A new sign-in (a new device): 204 and nothing sent, as for any address
	// nobody reads; the review code is wrong for it.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(teamEmail, "", map[string]any{"email": teamEmail})
	refused(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": teamEmail, "code": teamCode}))
	// The re-check (Start Fresh, a device change, Delete Account) with the
	// team's earlier session: the same.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(teamEmail, tok, map[string]any{"purpose": "reauth"})
	refused(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": teamCode}))
	if !reauth().Equal(before) {
		t.Fatal("a re-check was granted")
	}
	// No email ever went to the team's address (reviewStart checks each start too).
	for _, m := range e.mail.Sent() {
		if m.To == teamEmail {
			t.Fatal("a code was mailed to the team's address")
		}
	}
	// The reviewer is untouched.
	e.clock.Advance(31 * time.Second)
	e.reviewStart(reviewEmail, "", map[string]any{"email": reviewEmail})
	if r := e.reviewFinish(reviewEmail, code, 200, ""); r.str("account", "handle") != "plain.review" {
		t.Fatalf("reviewer %v", r.Body)
	}
}
