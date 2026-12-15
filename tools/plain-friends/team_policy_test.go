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

// chatReadPolicy and the policy change together: both policy copies hold the
// owner's approved Plain Team sentences (the reading log among them) and
// chatReadPolicy is their "Updated" date.
func TestChatReadPolicyFollowsThePublishedPolicy(t *testing.T) {
	re := regexp.MustCompile(`(?m)^Updated ([A-Z][a-z]+ \d{1,2}, \d{4})\.`)
	var held []bool
	for _, p := range []string{"../../docs/privacy.md", "../../server/internal/web/privacy.md"} {
		data, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		// Reading is always on (no switch): both copies must hold the approved sentences.
		for _, phrase := range []string{chatReadMarker, "Plain's owner reads that chat", "with emails and phone numbers masked",
			"If Plain Team asks and you tap Share", "No Thanks, or AI Answers off, deletes at once",
			"the chat kept for Plain's owner and your choice from Plain Team"} {
			if !strings.Contains(string(data), phrase) {
				t.Fatalf("%s lacks the approved %q", p, phrase)
			}
		}
		held = append(held, true)
		if chatReadPolicy == "" {
			t.Fatal("chatReadPolicy is empty while the bot always reads")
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
