package flowtest_test

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"regexp"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

var agentSecret = bytes.Repeat([]byte{0x3c}, 32)

// The agents' account (docs/messages-auth.md §4B): `agent setup` makes
// @plain.dev once and nothing else; POST /v1/auth/agent is off until both
// variables are set, then signs the CLI in by the secret's hash, only for
// an account with the handle plain.dev; every refusal is one 401; every try
// counts, per address and in all; its sessions hold no re-authentication
// grant and end when the sign-in is unset; Plain Team never befriends or
// greets it; it reaches a person only as a request.
func TestAgentAccount(t *testing.T) {
	e, team, _ := teamEnv(t)
	secret := e.secret(b(agentSecret))
	agentCfg := func(account ids.ID) func(*config.Config) {
		return func(c *config.Config) {
			c.Team = teamConfig(team)
			c.Agent = config.Agent{Account: account, SecretHash: auth.AgentSecretHash(agentSecret)}
		}
	}

	// Setup: only plain.dev, only once.
	if _, err := e.ops("agent", "setup", "plain.team"); err == nil || !strings.Contains(err.Error(), "@plain.dev only") {
		t.Fatalf("another handle: %v", err)
	}
	out := e.mustOps("agent", "setup", "plain.dev")
	m := regexp.MustCompile(`account ([0-9a-f-]{36})`).FindStringSubmatch(out)
	if m == nil {
		t.Fatalf("setup printed %q", out)
	}
	id, err := ids.Parse(m[1])
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.ops("agent", "setup", "plain.dev"); err == nil || !strings.Contains(err.Error(), "runs once") {
		t.Fatalf("second setup: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND state = 'active' AND handle = 'plain.dev'`, id); n != 1 {
		t.Fatal("no active @plain.dev")
	}
	for what, q := range map[string]string{
		"an email":   `SELECT count(*) FROM email_identities WHERE account_id = $1`,
		"a friend":   `SELECT count(*) FROM accepted WHERE a = $1 OR b = $1`,
		"keys":       `SELECT count(*) FROM account_identity WHERE account_id = $1`,
		"a session":  `SELECT count(*) FROM sessions WHERE account_id = $1`,
		"a greeting": `SELECT count(*) FROM team_greetings WHERE account_id = $1`,
		"no log":     `SELECT 1 - count(*) FROM ops_log WHERE command = 'agent setup' AND account_id = $1`,
	} {
		if n := e.count(q, id); n != 0 {
			t.Errorf("setup left %s (%d)", what, n)
		}
	}

	call := func(addr string, body any) resp {
		return e.callFrom(addr, "POST", "/v1/auth/agent", "", body)
	}
	try := func(addr string, account, device ids.ID, s string) resp {
		return call(addr, map[string]any{"account_id": account, "device_id": device, "secret": s})
	}
	// Off until both variables are set.
	e.want(try("", id, ids.NewV4(), secret), 404, "not_found")
	e.restart(agentCfg(id))

	// A fresh device id: an unbound session, which publishes the first
	// identity like any first device, with Plain Team configured.
	r := e.want(try("", id, ids.NewV4(), secret), 200, "")
	tok := e.secret(r.str("session_token"))
	if r.Body["created"] != false || r.str("account", "id") != id.String() {
		t.Fatalf("%v", r.Body)
	}
	if n := e.count(`SELECT count(*) FROM sessions WHERE account_id = $1 AND (reauth_at IS NOT NULL OR reauth_version IS NOT NULL)`, id); n != 0 {
		t.Fatal("the unbound agent session holds a re-authentication grant")
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	agent := &person{e: e, account: id, accountKey: key}
	ad := agent.first(tok)
	// Its device: bound at once, the earlier session ended.
	r = e.want(try("", id, ad.id, secret), 200, "")
	bound := e.secret(r.str("session_token"))
	e.want(e.call("GET", "/v1/queue?after=0", bound, nil), 200, "")
	e.want(e.call("GET", "/v1/queue?after=0", ad.token, nil), 401, "session_invalid")
	ad.token = bound
	if n := e.count(`SELECT count(*) FROM sessions WHERE account_id = $1 AND auth_method LIKE 'agent:%'`, id); n != 1 {
		t.Fatalf("%d agent sessions", n)
	}
	// No grant, ever: it can never link a sign-in method.
	if n := e.count(`SELECT count(*) FROM sessions WHERE account_id = $1 AND (reauth_at IS NOT NULL OR reauth_version IS NOT NULL)`, id); n != 0 {
		t.Fatal("an agent session holds a re-authentication grant")
	}
	// Plain Team: no friendship, no greeting, at the identity or by backfill.
	e.mustOps("team", "backfill")
	if n := e.count(`SELECT count(*) FROM accepted WHERE (a = $1 AND b = $2) OR (a = $2 AND b = $1)`, id, team.account); n != 0 {
		t.Fatal("Plain Team befriended @plain.dev")
	}
	if n := e.count(`SELECT count(*) FROM team_greetings WHERE account_id = $1`, id); n != 0 {
		t.Fatal("Plain Team greets @plain.dev")
	}

	// Every refusal is the same 401.
	ana, _, atok := e.signUp("ana")
	anad := ana.first(atok)
	wrong := b(bytes.Repeat([]byte{1}, 32))
	for name, body := range map[string]any{
		"wrong secret":         map[string]any{"account_id": id, "device_id": ad.id, "secret": wrong},
		"short secret":         map[string]any{"account_id": id, "device_id": ad.id, "secret": b(agentSecret[:16])},
		"other account":        map[string]any{"account_id": ana.account, "device_id": anad.id, "secret": secret},
		"another's device":     map[string]any{"account_id": id, "device_id": anad.id, "secret": secret},
		"no device":            map[string]any{"account_id": id, "device_id": ids.Nil, "secret": secret},
		"malformed account id": map[string]any{"account_id": "plain.dev", "device_id": ad.id, "secret": secret},
		"no body":              nil,
	} {
		if r := call("", body); r.Status != 401 || r.code() != "agent_sign_in_refused" {
			t.Errorf("%s: %d %q", name, r.Status, r.code())
		}
	}
	// An account without the handle plain.dev never signs in this way,
	// even when the variable names it.
	e.restart(agentCfg(ana.account))
	if r := try("", ana.account, ids.NewV4(), secret); r.Status != 401 || r.code() != "agent_sign_in_refused" {
		t.Fatalf("an ordinary account: %d %q", r.Status, r.code())
	}
	e.restart(agentCfg(id))

	// It reaches a person only as a request; the person's accept is the
	// only friendship.
	c := e.dmChat(agent, ad, ana)
	c.say(agent, ad.token, protocol.NotifyNormal)
	if st := e.stateOf(atok, c.id); st != "request" {
		t.Fatalf("ana's state %q", st)
	}
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/accept", atok, nil), 204, "")
	c.say(agent, ad.token, protocol.NotifyNormal)

	// Every try counts, successes and malformed bodies too: 5 an hour per
	// address, then 5 an hour in all.
	e.limitsOn()
	r = e.want(try("10.98.0.1", id, ad.id, secret), 200, "")
	ad.token = e.secret(r.str("session_token"))
	call("10.98.0.1", nil)
	for i := 0; i < 3; i++ {
		try("10.98.0.1", id, ad.id, wrong)
	}
	e.want(try("10.98.0.1", id, ad.id, secret), 429, "rate_limited") // the address
	e.want(try("10.98.0.2", id, ad.id, secret), 429, "rate_limited") // all addresses
	var outcomes []string
	for _, line := range strings.Split(e.logs.String(), "\n") {
		var l map[string]any
		if json.Unmarshal([]byte(line), &l) != nil || l["kind"] != "agent_sign_in" {
			continue
		}
		o, _ := l["outcome"].(string)
		outcomes = append(outcomes, o)
		_, hasAccount := l["account"]
		if signedIn := l["msg"] == "agent sign-in"; signedIn != hasAccount || (hasAccount && l["account"] != id.String()) {
			t.Errorf("log line %v: the account only on a sign-in", l)
		}
	}
	tail := strings.Join(outcomes[len(outcomes)-7:], ",")
	if tail != "bound,malformed,wrong_secret,wrong_secret,wrong_secret,rate_limited,rate_limited_all" {
		t.Fatalf("logged outcomes %s", tail)
	}

	// Either variable unset is the revoke: the route is gone and the
	// session it gave stops working; set again with a new secret, that
	// session never comes back (it is bound to the old hash).
	e.want(e.call("GET", "/v1/queue?after=0", ad.token, nil), 200, "")
	e.restart(func(c *config.Config) {
		c.Team = teamConfig(team)
		c.Agent = config.Agent{Partial: "PLAIN_AGENT_SECRET_HASH is unset"}
	})
	e.want(try("10.98.0.3", id, ad.id, secret), 404, "not_found")
	e.want(e.call("GET", "/v1/queue?after=0", ad.token, nil), 401, "session_invalid")
	newSecret := bytes.Repeat([]byte{0x4d}, 32)
	e.restart(func(c *config.Config) {
		c.Team = teamConfig(team)
		c.Agent = config.Agent{Account: id, SecretHash: auth.AgentSecretHash(newSecret)}
	})
	e.exec(`DELETE FROM rate_limits`)
	e.want(e.call("GET", "/v1/queue?after=0", ad.token, nil), 401, "session_invalid")
	e.want(try("10.98.0.4", id, ad.id, secret), 401, "agent_sign_in_refused") // the old secret
	r = e.want(try("10.98.0.4", id, ad.id, e.secret(b(newSecret))), 200, "")
	ad.token = e.secret(r.str("session_token"))
	e.want(e.call("GET", "/v1/queue?after=0", ad.token, nil), 200, "")

	// plain-dev forget: the account deletes itself (no sign-in method, so
	// no grant needed); setup then makes a new one under the same handle.
	e.want(e.call("POST", "/v1/account/delete", ad.token, map[string]any{}), 200, "")
	out = e.mustOps("agent", "setup", "plain.dev")
	m = regexp.MustCompile(`account ([0-9a-f-]{36})`).FindStringSubmatch(out)
	if m == nil || m[1] == id.String() {
		t.Fatalf("setup after a delete printed %q", out)
	}
	if _, err := e.ops("agent", "setup", "plain.dev"); err == nil || !strings.Contains(err.Error(), "runs once") {
		t.Fatalf("setup over the new account: %v", err)
	}
	// A hold for good (a banned account's deletion leaves no end) is
	// never taken.
	e.exec(`UPDATE handles SET account_id = NULL, active = false, held_until = NULL WHERE handle = 'plain.dev';
		INSERT INTO handles (handle, account_id, active) SELECT 'agentmoved', id, true FROM accounts WHERE handle = 'plain.dev';
		UPDATE accounts SET handle = 'agentmoved' WHERE handle = 'plain.dev'`)
	if _, err := e.ops("agent", "setup", "plain.dev"); err == nil || !strings.Contains(err.Error(), "runs once") {
		t.Fatalf("setup over a hold for good: %v", err)
	}
}
