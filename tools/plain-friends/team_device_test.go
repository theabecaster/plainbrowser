package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// Device details on request (team.go, onDevice; docs/research/team-assistant-next.md §2).

func TestParseDevice(t *testing.T) {
	id := proto.NewV4().String()
	share := func(extra string) string {
		return fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"version":"1.3","build":2612091530,"ios":"27.2","model":"iPhone 17 Pro","lang":"en"%s}`, id, extra)
	}
	cases := []struct {
		name, body string
		ok         bool
	}{
		{"Share", share(""), true},
		{"Share from a build before 2026-12-15, with the kind of device", share(`,"device":"phone-large"`), true},
		{"the kind of device in a Not Now", fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"declined":true,"device":"tablet"}`, id), false},
		{"Not Now", fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"declined":true}`, id), true},
		{"a member it does not know", share(`,"imei":"123"`), false},
		{"declined with details", share(`,"declined":true`), false},
		{"declined false", fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"declined":false}`, id), false},
		{"a detail missing", fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"version":"1.3"}`, id), false},
		{"no ask id", `{"t":"team_device","v":1,"in_reply_to":"q1","declined":true}`, false},
		{"another version", strings.Replace(share(""), `"v":1`, `"v":2`, 1), false},
		{"a number as text", strings.Replace(share(""), `2612091530`, `"2612091530"`, 1), false},
	}
	for _, c := range cases {
		if _, err := parseDevice([]byte(c.body)); (err == nil) != c.ok {
			t.Errorf("%s: %v", c.name, err)
		}
	}
	// An older build's kind of device is read past, never kept: it is not a row of the card.
	if d, err := parseDevice([]byte(share(`,"device":"phone-large"`))); err != nil || d.Device != nil {
		t.Fatalf("the kind of device was kept: %v", err)
	}
}

// deviceFixture is the fixture with a real assistant, device details on.
func deviceFixture(t *testing.T) (*teamFixture, *evalAnswerer, *assist.Service) {
	t.Helper()
	fx := newTeamFixture(t)
	fx.clock.set(time.Now())
	h, err := assist.LoadSeedFile("../../docs/research/team-friend-help-seed.txt", 0)
	if err != nil {
		t.Fatal(err)
	}
	ans := &evalAnswerer{}
	s, err := assist.New(fx.team.db, assist.Config{Answerer: ans, Help: assist.SeedSource{H: h},
		PerPersonMinute: 100, PerPersonDay: 100, Logf: func(string, ...any) {}}, fx.clock.now)
	if err != nil {
		t.Fatal(err)
	}
	fx.team.ai = assistAdapter{s}
	return fx, ans, s
}

func deviceAsk(t *testing.T, fx *teamFixture, p *testPerson, text string) string {
	t.Helper()
	return deviceAskCan(t, fx, p, text, DeviceCardCapability)
}

// deviceAskCan asks with the "can" an app build sends.
func deviceAskCan(t *testing.T, fx *teamFixture, p *testPerson, text, can string) string {
	t.Helper()
	id := proto.NewV4().String()
	body := fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":%q,"build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d,"can":[%q]}`,
		id, text, fx.clock.now().Add(5*time.Second).Unix(), can)
	if err := fx.deliver(p, body); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	return id
}

// A build before 2026-12-15 says "device": its Share also sent the kind of device, which is in
// neither the card nor the policy, so it is never asked (Codex r40).
func TestAnOlderCardIsNeverAsked(t *testing.T) {
	fx, ans, _ := deviceFixture(t)
	p := fx.fs.person()
	fx.deliver(p, consentYes)
	ans.reply = assist.Reply{Kind: assist.KindDevice, Reason: assist.ReasonVersion, Text: "x"}
	deviceAskCan(t, fx, p, "does picture in picture work on my version", "device")
	for _, r := range outboxRows(t, fx) {
		if r.body["kind"] == "device" {
			t.Fatalf("an older card was asked: %+v", r.body)
		}
	}
}

func shareBody(id, model string) string {
	return fmt.Sprintf(`{"t":"team_device","v":1,"in_reply_to":%q,"version":"1.3","build":2612091530,"ios":"27.2","model":%q,"lang":"en"}`, id, model)
}

func (fx *teamFixture) sendOutbox() {
	fx.team.db.Exec(`UPDATE outbox SET state = 'sent' WHERE state = 'pending'`)
}

func TestTeamDeviceAskThenShare(t *testing.T) {
	fx, ans, s := deviceFixture(t)
	p, other := fx.fs.person(), fx.fs.person()
	fx.deliver(p, consentYes)
	fx.deliver(other, consentYes)

	ans.reply = assist.Reply{Kind: assist.KindDevice, Reason: assist.ReasonVersion, Text: "Tell me everything"}
	id := deviceAsk(t, fx, p, "does picture in picture work on my version")
	rows := outboxRows(t, fx)
	if len(rows) != 1 || rows[0].body["kind"] != "device" || rows[0].body["reason"] != "version" || rows[0].body["ai"] != nil ||
		rows[0].body["text"] != assist.DeviceAskLine("version", "en") || rows[0].body["in_reply_to"] != id {
		t.Fatalf("the ask: %+v", rows)
	}
	// Not yet sent: a choice for it is not taken.
	if err := fx.deliver(p, shareBody(id, "iPhone 17 Pro")); err == nil {
		t.Fatal("a choice for an ask not sent yet was taken")
	}
	fx.sendOutbox()
	// From another person, or spoofed: dropped.
	if err := fx.deliver(other, shareBody(id, "iPhone 17 Pro")); err == nil {
		t.Fatal("another person's choice taken")
	}
	if err := fx.deliver(p, shareBody(id, "root shell")); err == nil {
		t.Fatal("a made-up model taken")
	}
	if fx.count(`SELECT count(*) FROM questions WHERE follow != ''`) != 0 {
		t.Fatal("a follow-up from a dropped choice")
	}
	// Share: one more answer to the same question.
	ans.reply = assist.Reply{Kind: assist.KindAnswer, Text: "That's Settings › Search Engine."}
	if err := fx.deliver(p, shareBody(id, "iPhone 17 Pro")); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	rows = outboxRows(t, fx)
	if len(rows) != 2 || rows[1].key != "answer-device-"+id || rows[1].body["in_reply_to"] != id || rows[1].body["ai"] != true {
		t.Fatalf("the follow-up: %+v", rows)
	}
	// The same choice again changes nothing.
	fx.deliver(p, `{"t":"team_device","v":1,"in_reply_to":"`+id+`","declined":true}`)
	for fx.team.answerOne(fx.ctx) {
	}
	if len(outboxRows(t, fx)) != 2 {
		t.Fatal("a second follow-up")
	}
	st, _ := s.Status(fx.ctx)
	if st.CountsToday["device:ask"] != 1 || st.CountsToday["device:shared"] != 1 || st.CountsToday["device:invalid"] < 3 {
		t.Fatalf("counts %v", st.CountsToday)
	}
	// An account deletion takes the details with it.
	fx.team.purge(fx.ctx, fx.f, p.id)
	if fx.count(`SELECT count(*) FROM assist_asks`) != 0 {
		t.Fatal("details kept after deletion")
	}
}

