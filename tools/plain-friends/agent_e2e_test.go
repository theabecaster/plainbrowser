package main

// The plain-dev CLI end to end against the DEV server, with two dev test
// accounts in place of real people: "owner", the only recipient, and
// "stranger", who must never get through. Opt-in, on the owner's Mac only
// (the CLI's keys live in its Keychain), in three phases around the lead's
// dev steps (docs/messages-prod-deploy.md §9, "The agents' account"):
//
//	PLAIN_DEV_E2E=https://api.dev.plainbrowser.com PLAIN_DEV_E2E_STATE=<0700 dir> \
//	PLAIN_DEV_E2E_PHASE=setup|run|cleanup PLAIN_DEV_BIN=<signed plain-dev> \
//	go test -run TestAgentE2E -v
//
// setup makes the two accounts and logs the owner's id (provisioning needs
// it); run drives the CLI's every path against them; cleanup deletes both
// accounts and runs `plain-dev forget --env dev`, which deletes the dev
// @plain.dev and its Keychain item. The production server is refused
// (prodguard_test.go).

import (
	"bytes"
	"context"
	"encoding/json"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

type e2eIDs struct {
	Owner, Stranger        string // dev sign-in names
	OwnerID, StrangerID    proto.ID
	OwnerHandle, StrHandle string
}

func TestAgentE2E(t *testing.T) {
	server, dir, phase := os.Getenv("PLAIN_DEV_E2E"), os.Getenv("PLAIN_DEV_E2E_STATE"), os.Getenv("PLAIN_DEV_E2E_PHASE")
	if server == "" || dir == "" {
		t.Skip("PLAIN_DEV_E2E and PLAIN_DEV_E2E_STATE are not set")
	}
	if productionHost(strings.TrimPrefix(strings.TrimPrefix(server, "https://"), "http://")) {
		t.Fatal("the dry run never touches production")
	}
	cfg := &Config{Server: server}
	idsPath := filepath.Join(dir, "ids.json")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	person := func(name, handle string) *Friend {
		t.Helper()
		f, err := newFriend(cfg, dir, name, 0)
		if err != nil {
			t.Fatal(err)
		}
		f.devSignIn = name
		f.observe = func(*Incoming) {}
		if err := f.signIn(ctx); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		f.c.Token = f.st.Session
		if !f.st.Bound {
			me, err := f.c.Me(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if me.Handle == nil {
				if err := f.c.SetHandle(ctx, handle); err != nil {
					t.Fatalf("handle %s: %v", handle, err)
				}
			}
		}
		if err := f.ready(ctx); err != nil {
			t.Fatalf("%s ready: %v", name, err)
		}
		return f
	}
	switch phase {
	case "setup":
		letters := func() string {
			b := make([]byte, 6)
			for i := range b {
				b[i] = byte('a' + rand.IntN(26))
			}
			return string(b)
		}
		suf := letters()
		ids := e2eIDs{Owner: "agente2e_owner_" + suf, Stranger: "agente2e_stranger_" + suf,
			OwnerHandle: "agentprobe" + suf, StrHandle: "agentstranger" + suf}
		o, s := person(ids.Owner, ids.OwnerHandle), person(ids.Stranger, ids.StrHandle)
		ids.OwnerID, ids.StrangerID = o.st.AccountID, s.st.AccountID
		b, _ := json.Marshal(ids)
		if err := os.WriteFile(idsPath, b, 0o600); err != nil {
			t.Fatal(err)
		}
		t.Logf("owner stand-in account %s (@%s); stranger @%s", ids.OwnerID, ids.OwnerHandle, ids.StrHandle)
		return
	case "run", "cleanup":
	default:
		t.Fatalf("PLAIN_DEV_E2E_PHASE is setup, run or cleanup")
	}
	var ids e2eIDs
	b, err := os.ReadFile(idsPath)
	if err != nil {
		t.Fatal(err)
	}
	json.Unmarshal(b, &ids)
	owner, stranger := person(ids.Owner, ids.OwnerHandle), person(ids.Stranger, ids.StrHandle)
	bin := os.Getenv("PLAIN_DEV_BIN")
	if phase == "cleanup" {
		greetLiveDelete(t, owner, "owner stand-in")
		greetLiveDelete(t, stranger, "stranger")
		out, err := exec.Command(bin, "forget", "--env", "dev").CombinedOutput()
		t.Logf("plain-dev forget --env dev: %v %s", err, out)
		if err != nil || !bytes.Contains(out, []byte("deleted @plain.dev's account")) {
			t.Error("the dev item or account is left")
		}
		return
	}

	cli := func(env []string, stdin string, args ...string) (int, string, string) {
		t.Helper()
		cmd := exec.Command(bin, append(args[:1:1], append([]string{"--env", "dev"}, args[1:]...)...)...)
		cmd.Env = append(os.Environ(), env...)
		cmd.Stdin = strings.NewReader(stdin)
		var out, errb bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &errb
		err := cmd.Run()
		code := 0
		if ee, ok := err.(*exec.ExitError); ok {
			code = ee.ExitCode()
		} else if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(errb.String(), "Dry run") {
			t.Errorf("%v: stderr shows message text: %q", args, errb.String())
		}
		t.Logf("plain-dev %s: exit %d %s%s", strings.Join(args, " "), code, strings.TrimSpace(out.String()), strings.TrimSpace(" "+errb.String()))
		return code, out.String(), errb.String()
	}
	want := func(got, code int, what string) {
		t.Helper()
		if got != code {
			t.Fatalf("%s: exit %d, want %d", what, got, code)
		}
	}
	// The owner's view: every text from @plain.dev, in order. Only its
	// account counts: a new dev account also gets other DMs (the Plain Team
	// welcome).
	agentID, err := owner.c.LookupHandle(ctx, "plain.dev")
	if err != nil {
		t.Fatalf("@plain.dev: %v", err)
	}
	type seen struct {
		client proto.ID
		text   string
		raw    []byte
	}
	var fromAgents []seen
	owner.observe = func(in *Incoming) {
		if in.Body.T == "text" && in.Body.Text != nil && in.Header.SenderAccount == agentID {
			fromAgents = append(fromAgents, seen{in.Header.ClientID, *in.Body.Text, in.Raw})
		}
	}
	drain := func(f *Friend) {
		t.Helper()
		for i := 0; i < 20; i++ {
			page, err := f.page(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if len(page.Rows) == 0 {
				return
			}
		}
	}
	const lane = "plain-dev-cli"

	statusJSON := func() map[string]any {
		t.Helper()
		code, out, _ := cli(nil, "", "status", "--json")
		want(code, 0, "status")
		var st map[string]any
		json.Unmarshal([]byte(out), &st)
		return st
	}
	code, out, _ := cli(nil, "", "enroll")
	want(code, 0, "enroll")
	// The request is one per item (a fresh one needs a new provision), so a
	// rerun goes on from where an earlier run stopped: the earlier run's log
	// proves the steps it skips. The state is read before the owner reads
	// anything. A rerun starts 10 minutes after lead's last send (the limits
	// below).
	dm := proto.DMConversationID(owner.st.AccountID, agentID)
	// Before the accept a send waits; then the stand-in taps Accept (the
	// test's observer replaces a test friend's own accept).
	acceptRequest := func() {
		t.Helper()
		code, _, _ := cli(nil, "", "send", "--from", "lead", "Dry run: before the owner accepts.")
		want(code, exitPending, "send before the accept")
		drain(owner)
		if err := owner.c.Accept(ctx, dm); err != nil {
			t.Fatalf("the owner's accept: %v", err)
		}
	}
	switch state := statusJSON()["owner"]; state {
	case "accepted", "request":
		t.Logf("an earlier run sent the request (owner %v): its send is skipped", state)
		drain(owner)
		fromAgents = nil
		if state == "request" {
			acceptRequest()
		}
	default:
		code, out, _ = cli(nil, "", "send", "--from", "lead", "Dry run: the first message, which is the request.")
		want(code, 0, "first send")
		if !strings.Contains(out, "a request") {
			t.Fatalf("first send: %q", out)
		}
		acceptRequest()
		if len(fromAgents) != 1 || fromAgents[0].text != "[plainbrowser/lead] Dry run: the first message, which is the request." {
			t.Fatalf("the owner got %+v", fromAgents)
		}
	}
	if st := statusJSON(); st["owner"] != "accepted" || st["enrolled"] != true || len(strings.Fields(st["safety_number"].(string))) != 12 {
		t.Fatalf("status %v", st)
	}
	n := len(fromAgents) // 1, or 0 on a rerun
	code, _, _ = cli(nil, "", "send", "--from", lane, "Dry run: a question from the lane.")
	want(code, 0, "lane send")
	drain(owner)
	if len(fromAgents) != n+1 || fromAgents[n].text != "[plainbrowser/plain-dev-cli] Dry run: a question from the lane." {
		t.Fatalf("the owner got %+v", fromAgents)
	}
	if _, _, err := owner.sayText(ctx, dm, "Dry run: the answer for the lane.", &proto.Reply{ClientID: fromAgents[n].client, SenderAccount: agentID}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := owner.sayText(ctx, dm, "Dry run: a note for every agent.", nil); err != nil {
		t.Fatal(err)
	}
	// A stranger writes to @plain.dev: never shown, never accepted.
	sdm, err := stranger.createDM(ctx, agentID)
	if err != nil {
		// A rerun: the DM is there from the earlier run.
		sdm = proto.DMConversationID(stranger.st.AccountID, agentID)
		if _, cerr := stranger.c.Conversation(ctx, sdm); cerr != nil {
			t.Fatalf("stranger's DM: %v", err)
		}
	}
	if _, _, err := stranger.sayText(ctx, sdm, "Dry run: a stranger writes.", nil); err != nil {
		t.Fatalf("stranger's message: %v", err)
	}

	type line struct{ For, Text string }
	lines := func(s string) (out []line) {
		for _, l := range strings.Split(strings.TrimSpace(s), "\n") {
			var x line
			if json.Unmarshal([]byte(l), &x) == nil && x.Text != "" {
				out = append(out, x)
			}
		}
		return
	}
	code, out, _ = cli(nil, "", "inbox", "--for", lane, "--wait", "90", "--json")
	want(code, 0, "lane inbox")
	got := lines(out)
	if len(got) != 2 || got[0] != (line{"plainbrowser/" + lane, "Dry run: the answer for the lane."}) || got[1] != (line{"", "Dry run: a note for every agent."}) {
		t.Fatalf("lane inbox %+v", got)
	}
	// A countdown from the lane, as the app sends one; the stand-in answers
	// In, as the Live Activity's button does, and the lane's inbox shows it.
	code, out, _ = cli(nil, "", "send", "--from", lane, "--countdown", "5", "Dry run: a countdown from the lane.")
	want(code, 0, "countdown send")
	if !strings.Contains(out, "countdown 5 min: accepted") {
		t.Fatalf("countdown send: %q", out)
	}
	drain(owner)
	cd := fromAgents[len(fromAgents)-1]
	if cd.text != "[plainbrowser/"+lane+"] Dry run: a countdown from the lane.\n⏱ 5 min" || countdownOf(cd.raw) != 300 {
		t.Fatalf("the countdown the owner got: %q %s", cd.text, cd.raw)
	}
	answer := mustJSON(map[string]any{"t": "reaction", "target": cd.client, "target_author": agentID, "emoji": "👍", "remove": false, "answer": "in"})
	if _, _, err := owner.send(ctx, Send{Conv: dm, Body: answer, Class: proto.ClassMessage, SelfCopy: true,
		Notify: func(a proto.ID) uint8 {
			if a == agentID {
				return proto.NotifyQuiet
			}
			return proto.NotifyNone
		}}); err != nil {
		t.Fatalf("the owner's answer: %v", err)
	}
	code, out, _ = cli(nil, "", "inbox", "--for", lane, "--wait", "90", "--json")
	want(code, 0, "lane inbox after the countdown")
	if got := lines(out); len(got) != 1 || got[0] != (line{"plainbrowser/" + lane, "countdown answer: In 👍"}) {
		t.Fatalf("lane inbox after the countdown %+v", got)
	}
	code, out, _ = cli(nil, "", "inbox", "--for", "lead", "--json")
	want(code, 0, "lead inbox")
	if got := lines(out); len(got) != 1 || got[0].Text != "Dry run: a note for every agent." {
		t.Fatalf("lead inbox %+v", got)
	}
	code, _, _ = cli(nil, "", "inbox", "--for", "lead")
	want(code, exitNoNews, "lead inbox again")
	home, _ := os.UserHomeDir()
	logb, err := os.ReadFile(filepath.Join(home, "Library", "Application Support", "plain-dev", "log.dev.jsonl"))
	if err != nil || !bytes.Contains(logb, []byte("Dry run: a note for every agent.")) {
		t.Fatalf("the log: %v", err)
	}
	if bytes.Contains(logb, []byte("stranger")) {
		t.Fatal("the stranger's message reached the log")
	}
	members, err := stranger.c.Conversation(ctx, sdm)
	if err != nil {
		t.Fatal(err)
	}
	agentState := ""
	for _, m := range members {
		if m.AccountID == agentID {
			agentState = m.State
		}
	}
	if agentState != "request" {
		t.Fatalf("@plain.dev's state in the stranger's DM is %q, not an unanswered request", agentState)
	}
	// The limits: 2 in 10 minutes per agent. On a first run lead has sent
	// the request; on a rerun it sends one more first. Then the 2nd goes and
	// the 3rd waits.
	if n == 0 {
		code, _, _ = cli(nil, "", "send", "--from", "lead", "Dry run: the first from lead.")
		want(code, 0, "first lead send")
	}
	code, _, _ = cli(nil, "", "send", "--from", "lead", "Dry run: the second from lead.")
	want(code, 0, "second lead send")
	code, _, errs := cli(nil, "", "send", "--from", "lead", "Dry run: the third from lead.")
	want(code, exitRate, "third lead send")
	if !strings.Contains(errs, "retry_after_s=") {
		t.Fatalf("no retry_after_s: %q", errs)
	}
	code, _, _ = cli([]string{"SSH_CONNECTION=100.64.0.9 50000 100.64.0.1 22"}, "", "status")
	want(code, exitRemote, "over SSH")
	code, _, _ = cli(nil, "", "send", "--from", lane, "Dry run: token=abcdefghijklmnop")
	want(code, exitScope, "a credential")
	code, _, _ = cli(nil, "", "send", "--from", "Someone", "Dry run: a bad name.")
	want(code, exitScope, "a bad name")
	code, _, _ = cli(nil, "", "send", "--from", "aloud/someone", "Dry run: another project's name.")
	want(code, exitScope, "another project's name")
	drain(owner)
	// Four either way: request, lane, countdown, second; or lane, countdown,
	// first, second.
	countdownText := "[plainbrowser/plain-dev-cli] Dry run: a countdown from the lane.\n⏱ 5 min"
	wantTexts := []string{"[plainbrowser/lead] Dry run: the first message, which is the request.", "[plainbrowser/plain-dev-cli] Dry run: a question from the lane.", countdownText, "[plainbrowser/lead] Dry run: the second from lead."}
	if n == 0 {
		wantTexts = []string{wantTexts[1], countdownText, "[plainbrowser/lead] Dry run: the first from lead.", wantTexts[3]}
	}
	if len(fromAgents) != 4 {
		t.Fatalf("the owner got %+v", fromAgents)
	}
	for i, w := range wantTexts {
		if fromAgents[i].text != w {
			t.Fatalf("the owner got %+v", fromAgents)
		}
	}
	t.Logf("dry run passed: %d messages reached the owner stand-in, none from a refused send", len(fromAgents))
}
