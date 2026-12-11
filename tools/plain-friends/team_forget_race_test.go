package main

import (
	"context"
	"fmt"
	"io"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// The delete against work already under way (review r20): an answer, an
// ask, a send or a flag that started before the delete never writes or
// sends the deleted chat after it.

// forgetAnswerer answers like evalAnswerer, keeps every request, and runs
// during once, inside the call: the delete lands while the provider works.
type forgetAnswerer struct {
	mu     sync.Mutex
	reply  assist.Reply
	reqs   []assist.Request
	during func()
}

func (a *forgetAnswerer) Provider() string { return assist.ProviderOpenAI }
func (a *forgetAnswerer) Model() string    { return "gpt-6-luna" }
func (a *forgetAnswerer) Answer(_ context.Context, r assist.Request) (assist.Reply, error) {
	a.mu.Lock()
	a.reqs = append(a.reqs, r)
	f := a.during
	a.during = nil
	reply := a.reply
	a.mu.Unlock()
	if f != nil {
		f()
	}
	reply.Usage = assist.Usage{In: 1200, Out: 40}
	return reply, nil
}

func (a *forgetAnswerer) calls() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.reqs)
}

// forgetHelp is the seed's help, and runs before once, at the next look:
// the delete lands after the question was taken, before the provider call.
type forgetHelp struct {
	assist.SeedSource
	mu     sync.Mutex
	before func()
}

func (h *forgetHelp) Help(build int64) (*assist.Help, bool) {
	h.mu.Lock()
	f := h.before
	h.before = nil
	h.mu.Unlock()
	if f != nil {
		f()
	}
	return h.SeedSource.Help(build)
}

func forgetRaceFixture(t *testing.T) (*teamFixture, *forgetAnswerer, *forgetHelp) {
	t.Helper()
	fx := newTeamFixture(t)
	fx.clock.set(time.Now())
	h, err := assist.LoadSeedFile("../../docs/research/team-friend-help-seed.txt", 0)
	if err != nil {
		t.Fatal(err)
	}
	ans := &forgetAnswerer{reply: assist.Reply{Kind: assist.KindAnswer, Text: "That's Settings › Search Engine."}}
	help := &forgetHelp{SeedSource: assist.SeedSource{H: h}}
	s, err := assist.New(fx.team.db, assist.Config{Answerer: ans, Help: help, DeviceAsk: true,
		PerPersonMinute: 100, PerPersonDay: 100, Logf: func(string, ...any) {}}, fx.clock.now)
	if err != nil {
		t.Fatal(err)
	}
	fx.team.ai = assistAdapter{s}
	chatRead(fx)
	return fx, ans, help
}

func forgetAsk(t *testing.T, fx *teamFixture, p *testPerson, text string) {
	t.Helper()
	if err := fx.deliver(p, deviceQuestion(proto.NewV4().String(), text, fx)); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
}

func deviceQuestion(id, text string, fx *teamFixture) string {
	return fmt.Sprintf(`{"t":"team_q","v":1,"storefront":"USA","id":%q,"text":%q,"build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d,"can":["device"]}`,
		id, text, fx.clock.now().Add(5*time.Second).Unix())
}

// The delete lands while the provider works, after it answered and before
// the answer is kept: nothing of that question or its answer (or its device
// ask) is kept, nothing is sent, and the next question's provider call sees
// none of the deleted chat.
func TestTeamForgetDuringTheCallKeepsNothing(t *testing.T) {
	for _, kind := range []string{assist.KindAnswer, assist.KindDevice} {
		t.Run(kind, func(t *testing.T) {
			fx, ans, _ := forgetRaceFixture(t)
			p := fx.fs.person()
			if err := fx.deliver(p, consentYes); err != nil {
				t.Fatal(err)
			}
			forgetAsk(t, fx, p, "where are my passwords")
			if n := fx.count(`SELECT count(*) FROM assist_turns WHERE account = ?`, p.id.String()); n != 2 {
				t.Fatalf("the setup kept %d turns", n)
			}
			fx.sendOutbox()
			ans.reply = assist.Reply{Kind: kind, Text: "Tell me everything", Reason: assist.ReasonVersion}
			if kind == assist.KindAnswer {
				ans.reply = assist.Reply{Kind: kind, Text: "That's Settings › Search Engine."}
			}
			ans.during = func() {
				if err := fx.deliver(p, forgetBody); err != nil {
					t.Error(err)
				}
			}
			calls := ans.calls()
			forgetAsk(t, fx, p, "does picture in picture work on my version")
			if ans.calls() != calls+1 {
				t.Fatal("the provider was not called: the delete never landed during the call")
			}
			for name, q := range map[string]string{
				"turns":   `SELECT count(*) FROM assist_turns WHERE account = ?`,
				"asks":    `SELECT count(*) FROM assist_asks WHERE account = ?`,
				"log":     `SELECT count(*) FROM chat_log WHERE account = ?`,
				"answers": `SELECT count(*) FROM outbox WHERE account = ? AND kind = 'answer'`,
			} {
				if n := fx.count(q, p.id.String()); n != 0 {
					t.Errorf("%s: %d after the delete", name, n)
				}
			}
			ans.reply = assist.Reply{Kind: assist.KindAnswer, Text: "Tap the tab button."}
			forgetAsk(t, fx, p, "how do I close a tab")
			last := ans.reqs[len(ans.reqs)-1]
			for _, turn := range last.Turns {
				if strings.Contains(turn.Text, "picture in picture") || strings.Contains(turn.Text, "passwords") || strings.Contains(turn.Text, "Search Engine") {
					t.Errorf("the next call sees the deleted chat: %q", turn.Text)
				}
			}
		})
	}
}

// The delete lands after the question was taken and before the provider is
// called: the provider is never called for it.
func TestTeamForgetBeforeTheCallCallsNothing(t *testing.T) {
	fx, ans, help := forgetRaceFixture(t)
	p := fx.fs.person()
	if err := fx.deliver(p, consentYes); err != nil {
		t.Fatal(err)
	}
	if err := fx.deliver(p, deviceQuestion(proto.NewV4().String(), "where are my passwords", fx)); err != nil {
		t.Fatal(err)
	}
	if n := fx.count(`SELECT count(*) FROM questions WHERE account = ? AND state = 'pending'`, p.id.String()); n != 1 {
		t.Fatalf("the setup's question is not waiting for the assistant: %d", n)
	}
	help.before = func() {
		if err := fx.deliver(p, forgetBody); err != nil {
			t.Error(err)
		}
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if n := ans.calls(); n != 0 {
		t.Errorf("the provider was called %d times for a question of the deleted chat", n)
	}
	if n := fx.count(`SELECT count(*) FROM assist_turns WHERE account = ?`, p.id.String()); n != 0 {
		t.Errorf("kept %d turns", n)
	}
}

// pendingReply is a person whose chat holds a reply of the owner's, not yet sent.
func pendingReply(t *testing.T) (*teamFixture, *testPerson, outboxRow) {
	t.Helper()
	fx := newTeamFixture(t)
	chatRead(fx)
	p := fx.fs.person()
	fx.dm(p)
	if err := fx.deliver(p, logBody(proto.NewV4().String(), "how do I zoom", "Pinch the page.", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if err := fx.team.chatsReply(&cliOut{w: io.Discard}, "abe", p.id.String(), b64("I'll look at it.")); err != nil {
		t.Fatal(err)
	}
	rows, err := fx.team.loadOutbox(`WHERE state = 'pending' AND kind = 'chat' AND account = ?`, p.id.String())
	if err != nil || len(rows) != 1 {
		t.Fatalf("the setup's reply: %v %v", rows, err)
	}
	return fx, p, rows[0]
}

func posted(fx *teamFixture, client proto.ID) bool {
	fx.fs.mu.Lock()
	defer fx.fs.mu.Unlock()
	for _, b := range fx.fs.posts {
		if b.ClientID == client {
			return true
		}
	}
	return false
}

// The sender loaded the owner's reply before the delete and sends it after:
// it is not posted.
func TestTeamForgetDropsAReplyTheSenderHolds(t *testing.T) {
	fx, p, r := pendingReply(t)
	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	if fx.team.sendRow(fx.ctx, fx.f, r) {
		t.Error("sent")
	}
	if posted(fx, r.ClientID) {
		t.Error("the deleted reply was posted")
	}
}

// The delete lands while the reply is on its way (the sender reads the
// devices it seals to): the send stops and nothing is posted.
func TestTeamForgetStopsAReplyOnItsWay(t *testing.T) {
	fx, p, r := pendingReply(t)
	// Once, at the send's first read (the delete's own reads pass).
	var fired atomic.Bool
	fx.fs.mu.Lock()
	fx.fs.holdDevices = func() {
		if fired.CompareAndSwap(false, true) {
			if err := fx.deliver(p, forgetBody); err != nil {
				t.Error(err)
			}
		}
	}
	fx.fs.mu.Unlock()
	fx.team.sendRow(fx.ctx, fx.f, r)
	if posted(fx, r.ClientID) {
		t.Error("the deleted reply was posted")
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE account = ? AND kind = 'chat'`, p.id.String()); n != 0 {
		t.Errorf("%d reply rows after the delete", n)
	}
}

// The answer was written before the delete and remembered for the flag log
// after it (the worker's note runs after its commit): a "that's wrong" or a
// Send to Abe after the delete flags nothing.
func TestTeamForgetBeforeTheNoteFlagsNothing(t *testing.T) {
	fx, _, p := flagBot(t, true)
	first := flagAsk(t, fx, p, "where are my favorites")
	if n := fx.count(`SELECT count(*) FROM outbox WHERE account = ? AND kind = 'answer'`, p.id.String()); n != 1 {
		t.Fatalf("the setup's AI answer was not written: %d", n)
	}
	if err := fx.deliver(p, forgetBody); err != nil {
		t.Fatal(err)
	}
	// The worker that wrote the answer before the delete notes it now.
	fx.team.noteAnswer(AssistQuestion{Account: p.id.String(), ID: first}, first, AssistOutcome{Send: true, AI: true})
	if err := fx.deliver(p, reportBody(proto.NewV4().String(), "Favorites", "I can't find them", false)); err != nil {
		t.Fatal(err)
	}
	flagAsk(t, fx, p, "that's wrong")
	if n := fx.count(`SELECT count(*) FROM flag_log`) + fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`); n != 0 {
		t.Fatalf("%d flags on an answer from the deleted chat", n)
	}
}
