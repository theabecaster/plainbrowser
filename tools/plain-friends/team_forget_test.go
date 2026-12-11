package main

import (
	"fmt"
	"io"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// The person deletes the Plain Team chat (team_forget; owner, 2026-12-10,
// "Delete my copy too").

const forgetBody = `{"t":"team_forget","v":1}`

// forgetHeld fills what the bot holds of x's chat: consent, a device ask
// shared and answered, a kept question and its answer, an owner's reply, a
// report, an audit row and the notice.
func forgetHeld(t *testing.T, fx *teamFixture, ans *evalAnswerer, x *testPerson) {
	t.Helper()
	fx.deliver(x, consentYes)
	ans.reply = assist.Reply{Kind: assist.KindDevice, Reason: assist.ReasonVersion, Text: "Tell me everything"}
	id := deviceAsk(t, fx, x, "does picture in picture work on my version")
	fx.sendOutbox()
	ans.reply = assist.Reply{Kind: assist.KindAnswer, Text: "That's Settings › Search Engine."}
	if err := fx.deliver(x, shareBody(id, "iPhone 17 Pro")); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if err := fx.deliver(x, loggedQuestion(proto.NewV4().String(), "where are my passwords", fx.clock.now().Add(5e9).Unix(), true)); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if err := fx.deliver(x, logBody(proto.NewV4().String(), "how do I zoom", "Pinch the page.", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if err := fx.team.chatsReply(&cliOut{w: io.Discard}, "abe", x.id.String(), b64("I'll look at it.")); err != nil {
		t.Fatal(err)
	}
	if err := fx.deliver(x, reportBody(proto.NewV4().String(), "Zoom", "It zooms by itself.", true)); err != nil {
		t.Fatal(err)
	}
	fx.team.db.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, 'abe', ?, 'show')`, fx.clock.now().UnixMilli(), x.id.String())
	fx.team.noteWelcomed(x.id)
}

// held counts, per table, what the bot holds for x.
func held(fx *teamFixture, x *testPerson) map[string]int64 {
	a := x.id.String()
	out := map[string]int64{}
	for name, q := range map[string]string{
		"chat_log":       `SELECT count(*) FROM chat_log WHERE account = ?`,
		"assist_turns":   `SELECT count(*) FROM assist_turns WHERE account = ?`,
		"assist_asks":    `SELECT count(*) FROM assist_asks WHERE account = ?`,
		"questions":      `SELECT count(*) FROM questions WHERE account = ?`,
		"outbox_words":   `SELECT count(*) FROM outbox WHERE account = ? AND kind IN ('answer', 'chat')`,
		"outbox_pending": `SELECT count(*) FROM outbox WHERE account = ? AND state = 'pending'`,
		"assist_consent": `SELECT count(*) FROM assist_consent WHERE account = ?`,
		"reports":        `SELECT count(*) FROM reports WHERE account = ?`,
		"chat_audit":     `SELECT count(*) FROM chat_audit WHERE account = ?`,
		"chat_notice":    `SELECT count(*) FROM chat_notice WHERE account = ?`,
	} {
		out[name] = fx.count(q, a)
	}
	return out
}

func sameHeld(a, b map[string]int64) bool { return fmt.Sprint(a) == fmt.Sprint(b) }

// A notice deletes that account's reading log, AI thread and device details at
// once, and what the outbox holds of its words; the AI choice, reports, the
// audit and the notice stay; another account loses nothing; nothing is said in
// the chat; a repeat is harmless.
func TestTeamForgetDeletesThatAccountsChat(t *testing.T) {
	fx, ans, s := deviceFixture(t, true)
	chatRead(fx)
	p, q := fx.fs.person(), fx.fs.person()
	forgetHeld(t, fx, ans, p)
	forgetHeld(t, fx, ans, q)
	before, otherBefore := held(fx, p), held(fx, q)
	for _, k := range []string{"chat_log", "assist_turns", "assist_asks", "outbox_words", "reports", "chat_audit", "chat_notice", "assist_consent"} {
		if before[k] == 0 || otherBefore[k] == 0 {
			t.Fatalf("the setup holds no %s: %v %v", k, before, otherBefore)
		}
	}
	pending := before["outbox_pending"] - fx.count(`SELECT count(*) FROM outbox WHERE account = ? AND state = 'pending' AND kind = 'chat'`, p.id.String())

	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	after := held(fx, p)
	for _, k := range []string{"chat_log", "assist_turns", "assist_asks", "questions", "outbox_words"} {
		if after[k] != 0 {
			t.Errorf("kept %d %s after the notice", after[k], k)
		}
	}
	for _, k := range []string{"assist_consent", "reports", "chat_audit", "chat_notice"} {
		if after[k] != before[k] {
			t.Errorf("%s changed: %d, was %d", k, after[k], before[k])
		}
	}
	// Nothing new in the chat: no row queued for p (the owner's pending reply went with the chat).
	if after["outbox_pending"] != pending {
		t.Errorf("pending rows for p: %d, want %d", after["outbox_pending"], pending)
	}
	if got := held(fx, q); !sameHeld(got, otherBefore) {
		t.Errorf("another account lost something: %v, was %v", got, otherBefore)
	}
	st, _ := s.Status(fx.ctx)
	if st.CountsToday["chat:forget"] != 1 {
		t.Errorf("counts %v", st.CountsToday)
	}

	// Again: harmless.
	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	if got := held(fx, p); !sameHeld(got, after) {
		t.Errorf("a repeat changed something: %v, was %v", got, after)
	}
	if got := held(fx, q); !sameHeld(got, otherBefore) {
		t.Errorf("a repeat touched another account: %v, was %v", got, otherBefore)
	}
	// The chat goes on afterwards as new: a new question is kept again.
	if err := fx.deliver(p, logBody(proto.NewV4().String(), "after", "Answer.", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM chat_log WHERE account = ?`, p.id.String()) != 2 {
		t.Error("the log after a notice is not kept")
	}
}

// With reading off the notice is still honoured: whatever is held goes.
func TestTeamForgetWithReadingOff(t *testing.T) {
	fx, ans, _ := deviceFixture(t, true)
	chatRead(fx)
	p := fx.fs.person()
	forgetHeld(t, fx, ans, p)
	fx.cfg.ChatRead, fx.team.cfg.ChatRead = false, false
	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	after := held(fx, p)
	for _, k := range []string{"chat_log", "assist_turns", "assist_asks", "outbox_words"} {
		if after[k] != 0 {
			t.Errorf("reading off kept %d %s", after[k], k)
		}
	}
}

// Only the authenticated sender's own chat: a body that names another account,
// a header that does not match its DM, or a body that does not read deletes
// nothing.
func TestTeamForgetForeignOrForged(t *testing.T) {
	fx, ans, s := deviceFixture(t, true)
	chatRead(fx)
	p, q := fx.fs.person(), fx.fs.person()
	forgetHeld(t, fx, ans, p)
	forgetHeld(t, fx, ans, q)
	pBefore, qBefore := held(fx, p), held(fx, q)

	// q names p.
	for _, body := range []string{
		fmt.Sprintf(`{"t":"team_forget","v":1,"account":%q}`, p.id),
		fmt.Sprintf(`{"t":"team_forget","v":1,"account_id":%q}`, p.id),
		`{"t":"team_forget","v":2}`,
		`{"t":"team_forget"}`,
		`{"t":"team_forget","v":"1"}`,
	} {
		if err := fx.deliver(q, body); err == nil {
			t.Errorf("taken: %s", body)
		}
	}
	// A header that says q in p's DM (only an opened envelope's sender counts,
	// and only in its own DM).
	in := fx.in(p, forgetBody)
	in.Header.SenderAccount = q.id
	fx.team.onEnvelope(fx.ctx, fx.f, in)
	// p's own notice in a conversation that is not p's DM with the bot.
	in = fx.in(p, forgetBody)
	in.Header.ConversationID = proto.NewV4()
	fx.team.onEnvelope(fx.ctx, fx.f, in)

	if got := held(fx, p); !sameHeld(got, pBefore) {
		t.Errorf("p lost something: %v, was %v", got, pBefore)
	}
	if got := held(fx, q); !sameHeld(got, qBefore) {
		t.Errorf("q lost something: %v, was %v", got, qBefore)
	}
	st, _ := s.Status(fx.ctx)
	if st.CountsToday["chat:forget"] != 0 {
		t.Errorf("counted: %v", st.CountsToday)
	}
}

// The flag log: a flagged row goes with the rest of the chat, and the memory
// of the last AI answer goes too, so a Send to Abe or a "wrong" within 10
// minutes after the delete flags nothing, not even as metadata.
func TestTeamForgetDropsTheFlagLogsMemory(t *testing.T) {
	fx, _, p := flagBot(t, true)
	first := flagAsk(t, fx, p, "where are my favorites")
	flagAsk(t, fx, p, "that's wrong, there is no Favorites button")
	if f := logFlag(t, fx, p, first); f.flag != "wrong" {
		t.Fatalf("the setup has no flagged row: %+v", f)
	}
	flagAsk(t, fx, p, "where is my reading list") // an AI answer, remembered
	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	if n := fx.count(`SELECT count(*) FROM chat_log WHERE account = ?`, p.id.String()); n != 0 {
		t.Fatalf("kept %d reading-log rows, flagged ones included", n)
	}
	fx.clock.add(time.Minute)
	if err := fx.deliver(p, reportBody(proto.NewV4().String(), "Reading list", "I can't find it", false)); err != nil {
		t.Fatal(err)
	}
	flagAsk(t, fx, p, "that's wrong")
	if n := fx.count(`SELECT count(*) FROM flag_log`) + fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`); n != 0 {
		t.Fatalf("%d flags on an answer from the deleted chat", n)
	}
}

func TestParseForget(t *testing.T) {
	for body, ok := range map[string]bool{
		forgetBody:                          true,
		`{"t":"team_forget","v":1,"x":1}`:   false,
		`{"t":"team_forget","v":2}`:         false,
		`{"t":"team_forget","v":null}`:      false,
		`{"t":"team_log","v":1}`:            false,
		`{"t":"team_forget","v":1} {}`:      false,
		strings.Repeat(" ", 2) + forgetBody: true,
	} {
		if err := parseForget([]byte(body)); (err == nil) != ok {
			t.Errorf("%s: %v", body, err)
		}
	}
}
