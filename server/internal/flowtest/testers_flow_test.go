package flowtest_test

import (
	"strings"
	"testing"

	"plainbrowser.com/server/internal/config"
)

// The testers command (ops/testers.go): dev only; it mints invites and
// makes the plain.<name> friends that POST /v1/auth/dev signs in to.
func TestTestersCommand(t *testing.T) {
	e := newEnv(t)
	if _, err := e.ops("testers"); err == nil || !strings.Contains(err.Error(), "dev") {
		t.Fatalf("prod: %v, want a refusal", err)
	}
	secret := e.secret(strings.Repeat("s", 40))
	e.restart(func(c *config.Config) { c.Env = "dev"; c.DevAuthSecret = secret })
	if _, err := e.ops("testers", "Ana"); err == nil {
		t.Fatal("an uppercase name is refused")
	}
	out := e.mustOps("testers", "--invites", "2", "ana", "robin")
	if strings.Count(out, "-") < 4 || !strings.Contains(out, "@plain.ana") || !strings.Contains(out, "@plain.robin") ||
		strings.Count(out, "created") != 2 {
		t.Fatalf("output: %s", out)
	}
	// The bot's dev sign-in reaches the same, active account.
	r := e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "friend_ana"})
	if r.Status != 200 || r.str("account", "handle") != "plain.ana" || r.str("account", "state") != "active" {
		t.Fatalf("sign in: %d %v", r.Status, r.Body)
	}
	// Again: idempotent, no new account, no new invites.
	out = e.mustOps("testers", "--invites", "0", "ana")
	if strings.Contains(out, "created") || strings.Contains(out, "Invite") || !strings.Contains(out, "ready") {
		t.Fatalf("rerun: %s", out)
	}
	// A dev account that set its own handle keeps it: refused, not renamed.
	r = e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "friend_zed"})
	e.setHandle(e.secret(r.str("session_token")), "zedtester")
	if _, err := e.ops("testers", "--invites", "0", "zed"); err == nil {
		t.Fatal("a renamed tester is refused")
	}
}
