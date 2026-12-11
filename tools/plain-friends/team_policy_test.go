package main

import (
	"bytes"
	"encoding/base64"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

func policyEnv() map[string]string {
	s := func() string { return base64.RawURLEncoding.EncodeToString(randSeed()) }
	// A server that is never reached, so a bot that starts by mistake talks to nobody.
	return map[string]string{"PLAIN_TEAM_ACCOUNT_ID": proto.NewV4().String(), "PLAIN_TEAM_SECRET": s(),
		"PLAIN_TEAM_ACCOUNT_KEY_SEED": s(), "PLAIN_TEAM_DEVICE_KEY_SEED": s(), "PLAIN_TEAM_PREKEY_SEED": s(),
		"PLAIN_TEAM_SERVER": "http://127.0.0.1:9", "PLAIN_TEAM_AI": "off"}
}

// Reading chats on needs PLAIN_TEAM_CHAT_READ_POLICY set to the date of the
// privacy policy this bot ships with; reading off needs nothing.
func TestChatReadNeedsThePolicyDate(t *testing.T) {
	cases := []struct {
		read, policy string
		ok, on       bool
	}{
		{"on", "", false, false},
		{"on", "2026-12-09", false, false},
		{"on", "December 10, 2026", false, false},
		{"on", chatReadPolicy, true, true},
		{"off", "", true, false},
		{"", "", true, false},
		{"off", "2026-01-01", true, false},
	}
	for _, tc := range cases {
		env := policyEnv()
		env["PLAIN_TEAM_CHAT_READ"], env["PLAIN_TEAM_CHAT_READ_POLICY"] = tc.read, tc.policy
		cfg, err := teamConfigFromEnv("/x", func(k string) string { return env[k] })
		if (err == nil) != tc.ok || cfg.ChatRead != tc.on {
			t.Fatalf("read %q policy %q: on %v, %v", tc.read, tc.policy, cfg.ChatRead, err)
		}
		if err != nil && (!strings.Contains(err.Error(), "PLAIN_TEAM_CHAT_READ_POLICY") || !strings.Contains(err.Error(), chatReadPolicy)) {
			t.Fatalf("the error does not say why: %v", err)
		}
	}
}

// The bot does not start with reading on and no approved policy date; it
// says why. The operator commands treat reading as off.
func TestBotRefusesToStartWithoutThePolicyDate(t *testing.T) {
	env := policyEnv()
	env["PLAIN_TEAM_CHAT_READ"] = "on"
	var out, errb bytes.Buffer
	db := filepath.Join(t.TempDir(), "plain-team.db")
	done := make(chan int, 1)
	go func() {
		done <- teamMain([]string{"run", "--db", db}, &out, &errb, func(k string) string { return env[k] })
	}()
	select {
	case code := <-done:
		if code != 1 || !strings.Contains(errb.String(), "PLAIN_TEAM_CHAT_READ_POLICY") {
			t.Fatalf("exit %d: %s", code, errb.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the bot started")
	}
	if _, err := os.Stat(db); err == nil {
		t.Fatal("the bot opened its state before refusing")
	}
	// A command: reading counts as off.
	fx := newTeamFixture(t)
	if _, e, code := runChats(t, fx, map[string]string{"PLAIN_TEAM_CHAT_READ": "on"}, "chats", "list"); code != 1 ||
		!strings.Contains(e, "reading chats is off") {
		t.Fatalf("chats without the policy date: %d %s", code, e)
	}
	on := map[string]string{"PLAIN_TEAM_CHAT_READ": "on", "PLAIN_TEAM_CHAT_READ_POLICY": chatReadPolicy}
	if _, e, code := runChats(t, fx, on, "chats", "list"); code != 0 {
		t.Fatalf("chats with the policy date: %d %s", code, e)
	}
}

// chatReadPolicy is the date both privacy policy copies carry.
func TestChatReadPolicyIsThePublishedDate(t *testing.T) {
	re := regexp.MustCompile(`(?m)^Updated ([A-Z][a-z]+ \d{1,2}, \d{4})\.`)
	for _, p := range []string{"../../docs/privacy.md", "../../server/internal/web/privacy.md"} {
		data, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		m := re.FindSubmatch(data)
		if m == nil {
			t.Fatalf("%s: no Updated line", p)
		}
		d, err := time.Parse("January 2, 2006", string(m[1]))
		if err != nil {
			t.Fatal(err)
		}
		if got := d.Format("2006-01-02"); got != chatReadPolicy {
			t.Fatalf("%s is dated %s; chatReadPolicy is %s: update the constant (team_cli.go) with the policy", p, got, chatReadPolicy)
		}
	}
}
