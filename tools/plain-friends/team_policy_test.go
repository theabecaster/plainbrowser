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
		// The whole Plain Team bullet, sentence by sentence: the five approved sentences among them.
		for _, phrase := range teamPolicySentences {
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

// teamPolicySentences is docs/privacy.md's Plain Team bullet as the owner
// approved it (2026-12-11), one sentence each.
var teamPolicySentences = []string{
	"every account starts with Plain Team as a friend, with a welcome from Plain's owner.",
	"Plain's owner reads that chat and may answer there, as its first message says.",
	"After your phone shows that message, each question there and the answer shown go encrypted to Plain Team, kept 30 days for him.",
	"Your phone answers from Plain's built-in help until you agree in that chat to answers from {PROVIDER}.",
	"Your choice (Continue, No Thanks, or AI Answers on or off in the chat's Info) goes encrypted to Plain Team, a program Plain runs on Railway.",
	"From then on each question (as you typed it, up to 500 characters), with the version of Plain and your language, goes encrypted to Plain Team, which reads it.",
	"Plain Team sends {PROVIDER} the question, your earlier questions and its answers in that chat from the last day (from any of your devices), up to 3 of Plain's owner's replies there from that day, and the help they need, with emails and phone numbers masked; it never sends your account, username or name.",
	"If Plain Team asks and you tap Share, it also gets your Plain and iOS versions, your iPhone or iPad model and your language, keeps them with that day's questions and sends them to {PROVIDER} with your question.",
	"{PROVIDER} does not train on them and deletes them within {N} days (unless it must keep them longer for abuse or legal reasons under its terms).",
	"Plain Team keeps the questions for a day and its answers for up to two days (its encrypted backup up to 7 days longer), a record of each AI call's time, model and cost, without the words, for two months, and your choice until you delete your account.",
	"No Thanks, or AI Answers off, deletes at once what Plain Team holds of that chat for {PROVIDER}, and answers come only from help on your phone; the copy kept for Plain's owner stays its 30 days.",
	"When you tap Send to Abe, what the card shows (your words, a subject, the version of Plain, the iOS version, your kind of device and your language) goes, encrypted, to Plain Team, which keeps it with a report number and emails it to Plain's owner through Resend; he may answer in the chat, including one short note when a problem you reported is fixed.",
	"A message you write to Plain Team from an older version of Plain goes to Plain's owner the same way.",
	"Plain Team closes an open report after 180 days and keeps a report and Plain's owner's replies until 90 days after it is closed (its encrypted backup up to 7 days longer).",
	"Deleting your account deletes your reports, replies, questions, answers, the chat kept for Plain's owner and your choice from Plain Team; its backup may hold them up to 7 days longer, an AI call's cost record stays, no longer linked to you, for up to two months, and a sent report's number and date stay, unlinked, for up to 100 days so Plain's owner knows which emails to delete.",
	"Plain's owner deletes report emails from his mailbox each week once they are 90 days old; deleting your account cannot recall an email already sent.",
	"You can delete or block the chat like any other.",
	"Deleting it removes it from all your devices and tells Plain Team to delete its copy, including device details you shared.",
	"Your reports and their replies stay, and a backup may keep what was deleted up to 7 days.",
	"Blocking deletes nothing: while Plain Team is blocked it can't be told, so its copy lasts up to 30 days.",
}
