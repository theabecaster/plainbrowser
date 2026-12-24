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

// POST /v1/dev/testers: the command over HTTP, dev with the secret only.
func TestTestersEndpoint(t *testing.T) {
	e := newEnv(t)
	secret := e.secret(strings.Repeat("t", 40))
	body := map[string]any{"secret": secret, "invites": 2}
	// prod: no route.
	e.want(e.call("POST", "/v1/dev/testers", "", body), 404, "not_found")
	// dev without the secret: no route.
	e.restart(func(c *config.Config) { c.Env = "dev" })
	e.want(e.call("POST", "/v1/dev/testers", "", body), 404, "not_found")
	e.restart(func(c *config.Config) { c.Env = "dev"; c.DevAuthSecret = secret })
	e.want(e.call("POST", "/v1/dev/testers", "", map[string]any{"secret": strings.Repeat("x", 40)}), 404, "not_found")
	e.want(e.call("POST", "/v1/dev/testers", "", map[string]any{"secret": secret, "invites": 21}), 400, "bad_request")
	r := e.call("POST", "/v1/dev/testers", "", body)
	if r.Status != 200 {
		t.Fatalf("%d %v", r.Status, r.Body)
	}
	inv, _ := r.Body["invites"].([]any)
	hs, _ := r.Body["handles"].([]any)
	if len(inv) != 2 || len(hs) != 3 || hs[0] != "plain.ana" || len(inv[0].(string)) != 14 {
		t.Fatalf("answer: %v", r.Body)
	}
	// The code works as an invite: its preview is valid.
	p := e.call("POST", "/v1/invites/preview", "", map[string]any{"code": inv[0]})
	if p.Status != 200 || p.Body["state"] != "valid" {
		t.Fatalf("preview: %d %v", p.Status, p.Body)
	}
	// Again with no invites: same friends, no codes.
	r = e.call("POST", "/v1/dev/testers", "", map[string]any{"secret": secret, "invites": 0})
	if inv, _ := r.Body["invites"].([]any); r.Status != 200 || len(inv) != 0 {
		t.Fatalf("rerun: %d %v", r.Status, r.Body)
	}
	s := e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "friend_kai"})
	if s.Status != 200 || s.str("account", "handle") != "plain.kai" {
		t.Fatalf("friend sign-in: %d %v", s.Status, s.Body)
	}
}
