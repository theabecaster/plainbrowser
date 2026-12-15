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
		"PLAIN_TEAM_SERVER": "http://127.0.0.1:9"}
}

// No switches (lead ruling 2026-12-15): the production bot does not start
// without its AI variables and says which; the operator commands read chats
// with no variable at all.
func TestBotRefusesToStartWithoutItsAIVariables(t *testing.T) {
	env := policyEnv()
	var out, errb bytes.Buffer
	db := filepath.Join(t.TempDir(), "plain-team.db")
	done := make(chan int, 1)
	go func() {
		done <- teamMain([]string{"run", "--db", db}, &out, &errb, func(k string) string { return env[k] })
	}()
	select {
	case code := <-done:
		if code != 1 || !strings.Contains(errb.String(), "PLAIN_TEAM_AI_KEY") {
			t.Fatalf("exit %d: %s", code, errb.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the bot started")
	}
	if _, err := os.Stat(db); err == nil {
		t.Fatal("the bot opened its state before refusing")
	}
	fx := newTeamFixture(t)
	if _, e, code := runChats(t, fx, nil, "chats", "list"); code != 0 {
		t.Fatalf("chats with no variable: %d %s", code, e)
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
