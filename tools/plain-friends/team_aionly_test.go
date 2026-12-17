package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// autoQuestion is a team_q from a build with no consent card (owner,
// 2026-12-17): provider "auto".
func autoQuestion(id string, expires int64, lang string) string {
	return fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":"how do I make sites dark","build":2612180000,"lang":%q,"provider":"auto","epoch":0,"expires":%d}`, id, lang, expires)
}

func answerBody(t *testing.T, fx *teamFixture, id string) map[string]any {
	t.Helper()
	var body []byte
	if err := fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, "answer-"+id).Scan(&body); err != nil {
		t.Fatalf("no answer for %s: %v", id, err)
	}
	var m map[string]any
	if err := json.Unmarshal(body, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

// An "auto" question is asked under the assistant's own provider and the
// implied consent's epoch.
func TestAnAutoQuestionIsAskedWithItsImpliedConsent(t *testing.T) {
	fx := newTeamFixture(t)
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "That's Page Appearance.", AI: true}
	p := fx.fs.person()
	id := proto.NewV4().String()
	if err := fx.deliver(p, autoQuestion(id, fx.clock.now().Add(5*time.Second).Unix(), "en")); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.implied) != 1 || len(fx.ai.asked) != 1 || fx.ai.asked[0].Provider != "openai" || fx.ai.asked[0].Epoch != 7 || !fx.ai.asked[0].Auto {
		t.Fatalf("implied %v, asked %+v", fx.ai.implied, fx.ai.asked)
	}
	if m := answerBody(t, fx, id); m["text"] != "That's Page Appearance." || m["ai"] != true {
		t.Fatalf("answer %v", m)
	}
}

// Nothing goes unanswered: where the assistant sent nothing, a fixed line
// goes, by where it stopped; a chat that ended gets nothing.
func TestAnAutoQuestionNeverGoesUnanswered(t *testing.T) {
	for _, c := range []struct {
		stop, lang, want, offer string
		err                     error
	}{
		{"provider", "en", lineUnavailable, "report", nil},
		{"budget", "es", lineUnavailableES, "report", nil},
		{"deadline", "en", lineUnavailable, "report", nil},
		{"", "en", lineUnavailable, "report", errors.New("call failed")},
		{"checks names a control not in the build", "en", lineNotSure, "report", nil},
		{"refused", "es", lineNotSureES, "report", nil},
		{"rate", "en", linePerPerson, "", nil},
		{"total", "en", lineTotal, "", nil},
		{"consent", "en", "", "", nil},
	} {
		fx := newTeamFixture(t)
		fx.ai.out = AssistOutcome{Stop: c.stop}
		if c.err != nil {
			fx.team.ai = &erringAI{err: c.err}
		}
		p := fx.fs.person()
		id := proto.NewV4().String()
		if err := fx.deliver(p, autoQuestion(id, fx.clock.now().Add(5*time.Second).Unix(), c.lang)); err != nil {
			t.Fatal(err)
		}
		for fx.team.answerOne(fx.ctx) {
		}
		if c.want == "" {
			if fx.count(`SELECT count(*) FROM outbox WHERE key = ?`, "answer-"+id) != 0 {
				t.Errorf("%s: a line went to a chat that ended", c.stop)
			}
			continue
		}
		m := answerBody(t, fx, id)
		offer, _ := m["offer"].(string)
		if m["text"] != c.want || offer != c.offer || m["ai"] != nil || m["kind"] != "unknown" {
			t.Errorf("%s/%s: %v", c.stop, c.lang, m)
		}
	}
}

// With the assistant off (the gate shut), an "auto" question gets the
// unavailable line at once; an older build's question still gets nothing
// (its phone answers from its own help).
func TestTheGateShutSendsTheUnavailableLine(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.cfg.AIOff = true
	p := fx.fs.person()
	id, old := proto.NewV4().String(), proto.NewV4().String()
	exp := fx.clock.now().Add(5 * time.Second).Unix()
	if err := fx.deliver(p, autoQuestion(id, exp, "en")); err != nil {
		t.Fatal(err)
	}
	if err := fx.deliver(p, question(old, exp)); err != nil {
		t.Fatal(err)
	}
	if m := answerBody(t, fx, id); m["text"] != lineUnavailable || m["offer"] != "report" {
		t.Fatalf("answer %v", m)
	}
	if fx.count(`SELECT count(*) FROM outbox WHERE key = ?`, "answer-"+old) != 0 {
		t.Fatal("an older build's question got a line")
	}
}

// erringAI is an assistant whose call fails.
type erringAI struct {
	fakeAI
	err error
}

func (a *erringAI) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	return AssistOutcome{}, a.err
}
