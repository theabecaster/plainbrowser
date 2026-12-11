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

// withPolicy sets chatReadPolicy for one test.
func withPolicy(t *testing.T, v string) {
	t.Helper()
	old := chatReadPolicy
	chatReadPolicy = v
	t.Cleanup(func() { chatReadPolicy = old })
}

// Reading chats in production needs an approved policy version (one that
// holds the reading-log sentences) and PLAIN_TEAM_CHAT_READ_POLICY naming its
// date; with none approved, production can never read. The dev bot
// (PLAIN_TEAM_ENV=dev) may read without it, for Plain Dev testing. Reading
// off always starts.
func TestChatReadNeedsTheApprovedPolicy(t *testing.T) {
	cases := []struct {
		approved, env, read, policy string
		ok, on                      bool
	}{
		{"", "", "on", "", false, false},
		{"", "", "on", "2026-12-10", false, false},
		{"", "prod", "on", "2026-12-10", false, false},
		{"", "dev", "on", "", true, true},
		{"", "", "off", "", true, false},
		{"", "", "", "", true, false},
		{"2027-01-05", "", "on", "", false, false},
		{"2027-01-05", "", "on", "2026-12-10", false, false},
		{"2027-01-05", "", "on", "2027-01-05", true, true},
		{"2027-01-05", "dev", "on", "", true, true},
		{"2027-01-05", "", "off", "2026-01-01", true, false},
	}
	for _, tc := range cases {
		withPolicy(t, tc.approved)
		env := policyEnv()
		env["PLAIN_TEAM_ENV"], env["PLAIN_TEAM_CHAT_READ"], env["PLAIN_TEAM_CHAT_READ_POLICY"] = tc.env, tc.read, tc.policy
		cfg, err := teamConfigFromEnv("/x", func(k string) string { return env[k] })
		if (err == nil) != tc.ok || cfg.ChatRead != tc.on {
			t.Fatalf("%+v: on %v, %v", tc, cfg.ChatRead, err)
		}
		if err != nil && !strings.Contains(err.Error(), "PLAIN_TEAM_CHAT_READ") {
			t.Fatalf("the error does not say why: %v", err)
		}
		if err != nil && tc.approved == "" && !strings.Contains(err.Error(), "no policy version") {
			t.Fatalf("the error does not say no version is approved: %v", err)
		}
	}
}

// The production bot does not start with reading on and no approved policy;
// it says why. The operator commands treat reading as off.
func TestBotRefusesToStartWithoutThePolicyDate(t *testing.T) {
	withPolicy(t, "")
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
		if code != 1 || !strings.Contains(errb.String(), "no policy version") {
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
	for _, on := range []map[string]string{
		{"PLAIN_TEAM_CHAT_READ": "on", "PLAIN_TEAM_ENV": "dev"},
		{"PLAIN_TEAM_CHAT_READ": "on", "PLAIN_TEAM_CHAT_READ_POLICY": "2027-01-05", "approved": "2027-01-05"},
	} {
		withPolicy(t, on["approved"])
		if _, e, code := runChats(t, fx, on, "chats", "list"); code != 0 {
			t.Fatalf("chats %v: %d %s", on, code, e)
		}
	}
}

// chatReadPolicy and the policy change together: while neither policy copy
// holds chatReadMarker (the phrase the owner's reading-log sentences carry),
// no version is approved and chatReadPolicy is ""; once both hold it,
// chatReadPolicy is their "Updated" date.
func TestChatReadPolicyFollowsThePublishedPolicy(t *testing.T) {
	re := regexp.MustCompile(`(?m)^Updated ([A-Z][a-z]+ \d{1,2}, \d{4})\.`)
	var held []bool
	for _, p := range []string{"../../docs/privacy.md", "../../server/internal/web/privacy.md"} {
		data, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		has := strings.Contains(strings.ToLower(string(data)), strings.ToLower(chatReadMarker))
		held = append(held, has)
		if !has {
			if chatReadPolicy != "" {
				t.Fatalf("%s has no %q, so no version is approved, but chatReadPolicy is %q", p, chatReadMarker, chatReadPolicy)
			}
			continue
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
			t.Fatalf("%s holds the reading log and is dated %s; chatReadPolicy is %q", p, got, chatReadPolicy)
		}
	}
	if held[0] != held[1] {
		t.Fatalf("one policy copy holds the reading log and the other does not: %v", held)
	}
}
