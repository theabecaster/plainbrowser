package flowtest_test

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"regexp"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

var agentSecret = bytes.Repeat([]byte{0x3c}, 32)

// The agents' account (docs/messages-auth.md §4C): `agent setup` makes
// @plain.dev once and nothing else; POST /v1/auth/agent is off until both
// variables are set, then signs the CLI in by the secret's hash; every
// refusal is one 401; every try counts, per address and in all; the
// account reaches a person only as a request.
func TestAgentAccount(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	secret := e.secret(b(agentSecret))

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
		"a log line": `SELECT 1 - count(*) FROM ops_log WHERE command = 'agent setup' AND account_id = $1`,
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
	e.restart(func(c *config.Config) {
		c.Agent = config.Agent{Account: id, SecretHash: auth.AgentSecretHash(agentSecret)}
	})

	// A fresh device id: an unbound session, which publishes the first
	// identity like any first device.
	r := e.want(try("", id, ids.NewV4(), secret), 200, "")
	tok := e.secret(r.str("session_token"))
	if r.Body["created"] != false || r.str("account", "id") != id.String() {
		t.Fatalf("%v", r.Body)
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
	if n := e.count(`SELECT count(*) FROM sessions WHERE account_id = $1 AND auth_method = 'agent'`, id); n != 1 {
		t.Fatalf("%d agent sessions", n)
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
		if r := call("", body); r.Status != 401 || r.Body["code"] != "agent_sign_in_refused" {
			t.Errorf("%s: %d %v", name, r.Status, r.Body["code"])
		}
	}

	// It reaches a person only as a request; the person's accept is the
	// only friendship.
	c := e.dmChat(agent, ad, ana)
	c.say(agent, ad.token, protocol.NotifyNormal)
	if st := e.stateOf(atok, c.id); st != "request" {
		t.Fatalf("ana's state %q", st)
	}
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/accept", atok, nil), 204, "")
	c.say(agent, ad.token, protocol.NotifyNormal)

	// Every try counts: 5 an hour per address, then 5 an hour in all.
	e.limitsOn()
	for i := 0; i < 5; i++ {
		if r := try("10.98.0.1", id, ad.id, wrong); r.Status != 401 {
			t.Fatalf("try %d: %d", i+1, r.Status)
		}
	}
	e.want(try("10.98.0.1", id, ad.id, secret), 429, "rate_limited")
	e.want(try("10.98.0.2", id, ad.id, secret), 429, "rate_limited") // the five in all are spent too
	logs := e.logs.String()
	if !strings.Contains(logs, `"kind":"agent_sign_in"`) || !strings.Contains(logs, `"account":"`+id.String()+`"`) ||
		!strings.Contains(logs, `"outcome":"rate_limited_all"`) {
		t.Fatal("agent sign-ins are not logged")
	}

	// Unsetting either variable is the revoke.
	e.restart(func(c *config.Config) { c.Agent = config.Agent{} })
	e.want(try("10.98.0.3", id, ad.id, secret), 404, "not_found")
}
