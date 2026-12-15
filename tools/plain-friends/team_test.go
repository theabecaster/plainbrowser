package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// ---- Greetings ----

func TestTeamWelcomeOnceWithExactWords(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	for range 2 { // the row again (a restart before the ack): one welcome
		if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
			t.Fatal(err)
		}
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE key = ?`, "welcome-"+p.id.String()); n != 1 {
		t.Fatalf("outbox rows %d", n)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	fx.team.runOutbox(fx.ctx, fx.f)
	bodies, classes := fx.fs.opened(t, p)
	var welcomes []map[string]any
	for i, b := range bodies {
		if b["t"] == "text" {
			welcomes = append(welcomes, b)
			if classes[i] != "message" {
				t.Fatalf("class %s", classes[i])
			}
		}
	}
	if len(welcomes) != 1 {
		t.Fatalf("welcomes: %d (%v)", len(welcomes), bodies)
	}
	w := welcomes[0]
	if w["text"] != "Hey, I'm Abe. I made Plain. Ask anything here and you'll get a quick automatic answer, by AI if you're OK with that. I read this chat too, and I might jump in." {
		t.Fatalf("text %q", w["text"])
	}
	team, _ := json.Marshal(w["team"])
	if string(team) != `{"by":"owner","kind":"welcome","notice":2,"v":1}` {
		t.Fatalf("team member %s", team)
	}
	if bodies[0]["t"] != "profile" || bodies[0]["name"] != "Plain Team" {
		t.Fatalf("the profile goes first: %v", bodies[0])
	}
	// The row again after it was sent: nothing new.
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	if b, _ := fx.fs.opened(t, p); len(b) != len(bodies) {
		t.Fatalf("sent again: %d then %d", len(bodies), len(b))
	}
}

func TestTeamWelcomeAcrossACrash(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	// The DM, the profile, then the welcome: its answer is lost.
	fx.team.openDM(fx.ctx, fx.f, fx.f.netClient(), p.id, true)
	fx.f.profile(fx.ctx, proto.DMConversationID(fx.f.st.AccountID, p.id))
	fx.f.st.save()
	fx.fs.failNext = 1
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE state = 'pending' AND bundle IS NOT NULL`); n != 1 {
		t.Fatalf("the bundle was not kept: %d", n)
	}
	accepted := fx.fs.accepted()
	// The process dies; a new one starts from the same file.
	fx.open()
	fx.clock.add(time.Minute)
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil { // the row comes again
		t.Fatal(err)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.fs.accepted() != accepted {
		t.Fatalf("a second message: %d then %d", accepted, fx.fs.accepted())
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent' AND kind = 'welcome'`); n != 1 {
		t.Fatalf("not recorded as sent: %d", n)
	}
	last := fx.fs.posts[len(fx.fs.posts)-1]
	first := fx.fs.posts[len(fx.fs.posts)-2]
	if last.ClientID != first.ClientID || !bytes.Equal(last.Hash, first.Hash) {
		t.Fatal("the retry was not the same bundle")
	}
	welcomes := 0
	bodies, _ := fx.fs.opened(t, p)
	for _, b := range bodies {
		if b["t"] == "text" {
			welcomes++
		}
	}
	if welcomes != 1 {
		t.Fatalf("welcomes %d", welcomes)
	}
}

func TestTeamWelcomeResealedAfterIDReuse(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.fs.failNext = 1
	fx.team.runOutbox(fx.ctx, fx.f)
	// The kept bundle is lost (say, an older build of the bot): a fresh seal
	// under the same client id gets id_reused, which means it landed.
	fx.team.db.Exec(`UPDATE outbox SET bundle = NULL`)
	fx.clock.add(time.Minute)
	n := fx.fs.accepted()
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.fs.accepted() != n || fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'sent'`) != 1 {
		t.Fatal("id_reused is not taken as sent")
	}
}

func TestTeamWelcomeSkips(t *testing.T) {
	fx := newTeamFixture(t)
	wrote := fx.fs.person()
	if err := fx.deliver(wrote, `{"t":"text","text":"hello?"}`); err != nil {
		t.Fatal(err)
	}
	gone := fx.fs.person()
	fx.fs.deleted[gone.id] = true
	for _, a := range []proto.ID{wrote.id, gone.id} {
		if err := fx.team.onGreet(fx.ctx, fx.f, a); err != nil {
			t.Fatal(err)
		}
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome'`); n != 0 {
		t.Fatalf("welcomes queued: %d", n)
	}
	// Wrote after the welcome was queued: skipped at send time.
	late := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, late.id)
	fx.deliver(late, `{"t":"text","text":"hi"}`)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'skipped'`); n != 1 {
		t.Fatalf("skipped %d", n)
	}
}

func TestTeamGreetingsRateAndOrder(t *testing.T) {
	fx := newTeamFixture(t)
	var people []*testPerson
	for range 23 {
		p := fx.fs.person()
		people = append(people, p)
		fx.team.onGreet(fx.ctx, fx.f, p.id)
	}
	// An answer queued after the greetings goes first.
	asker := people[22]
	fx.dm(asker)
	fx.team.enqueue(outboxRow{Key: "reply-x", Account: asker.id, Kind: "reply", Lane: laneNow,
		Body: mustJSON(map[string]any{"t": "text", "text": "Thanks, looking at it.", "team": map[string]any{"v": 1, "by": "owner", "kind": "reply"}})})
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'sent'`); n != 19 && n != 20 {
		t.Fatalf("welcomes in the first pass: %d", n)
	}
	var replyDone, firstWelcome int64
	fx.team.db.QueryRow(`SELECT seq FROM outbox WHERE key = 'reply-x'`).Scan(&replyDone)
	fx.team.db.QueryRow(`SELECT min(seq) FROM outbox WHERE kind = 'welcome' AND state = 'sent'`).Scan(&firstWelcome)
	if replyDone == 0 || replyDone > firstWelcome {
		t.Fatalf("the reply went after a welcome: %d, %d", replyDone, firstWelcome)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'sent'`); n > 20 {
		t.Fatalf("more than 20 a minute: %d", n)
	}
	fx.clock.add(61 * time.Second)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'sent'`); n != 23 {
		t.Fatalf("after a minute: %d", n)
	}
}

// ---- Reports ----

func TestTeamReportLimitsAndDedup(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	var ids []string
	for i := range 6 {
		id := proto.NewV4().String()
		ids = append(ids, id)
		if err := fx.deliver(p, reportBody(id, fmt.Sprintf("Blank page %d", i), "It goes blank.", true)); err != nil {
			t.Fatal(err)
		}
	}
	if n := fx.count(`SELECT count(*) FROM reports`); n != 5 {
		t.Fatalf("reports %d", n)
	}
	var body []byte
	fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, "notice-"+ids[5]).Scan(&body)
	if !strings.Contains(string(body), linePerPerson) {
		t.Fatalf("refusal %s", body)
	}
	// The same id again: dropped, no second refusal.
	fx.deliver(p, reportBody(ids[0], "Blank page 0", "It goes blank.", true))
	fx.deliver(p, reportBody(ids[5], "Blank page 5", "It goes blank.", true))
	if fx.count(`SELECT count(*) FROM reports`) != 5 || fx.count(`SELECT count(*) FROM outbox WHERE kind = 'notice'`) != 1 {
		t.Fatal("a repeat id was taken")
	}
	// Tomorrow the person may send again.
	fx.clock.add(24 * time.Hour)
	fx.deliver(p, reportBody(proto.NewV4().String(), "Again", "Still blank.", true))
	if n := fx.count(`SELECT count(*) FROM reports`); n != 6 {
		t.Fatalf("next day %d", n)
	}
}

func TestTeamReportTotalAndOpenCaps(t *testing.T) {
	fx := newTeamFixture(t)
	day := fx.team.day()
	for i := range reportsPerDay {
		fx.team.db.Exec(`INSERT INTO reports (id, account, device, conv, subject, words, created, day, state) VALUES (?, ?, '', '', 's', 'w', 0, ?, 'closed')`,
			fmt.Sprint("x", i), proto.NewV4().String(), day)
	}
	p := fx.fs.person()
	id := proto.NewV4().String()
	fx.deliver(p, reportBody(id, "Crash", "It crashed.", false))
	var body []byte
	fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, "notice-"+id).Scan(&body)
	if !strings.Contains(string(body), lineTotal) || fx.count(`SELECT count(*) FROM reports WHERE id = ?`, id) != 0 {
		t.Fatalf("over 100 a day: %s", body)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE kind = 'report'`) != 0 {
		t.Fatal("a refused report was mailed")
	}
	// 1,000 open, on another day.
	fx.clock.add(24 * time.Hour)
	for i := range reportsOpenMax {
		fx.team.db.Exec(`INSERT INTO reports (id, account, device, conv, subject, words, created, day, state) VALUES (?, ?, '', '', 's', 'w', 0, 'old', 'open')`,
			fmt.Sprint("o", i), proto.NewV4().String())
	}
	id = proto.NewV4().String()
	fx.deliver(p, reportBody(id, "Crash", "It crashed.", false))
	if fx.count(`SELECT count(*) FROM reports WHERE id = ?`, id) != 0 || fx.count(`SELECT count(*) FROM outbox WHERE key = ?`, "notice-"+id) != 1 {
		t.Fatal("over 1,000 open")
	}
}

func TestTeamReportMalformedIgnored(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	for _, raw := range []string{
		`{"t":"team_report","v":2,"id":"` + proto.NewV4().String() + `","subject":"a","words":"b","version":"1","build":1,"ios":"1","device":"tablet","lang":"en","contact":true}`,
		`{"t":"team_report","v":1,"id":"nope","subject":"a","words":"b","version":"1","build":1,"ios":"1","device":"tablet","lang":"en","contact":true}`,
		`{"t":"team_report","v":1,"id":"` + proto.NewV4().String() + `","subject":"","words":"b","version":"1","build":1,"ios":"1","device":"tablet","lang":"en","contact":true}`,
		`{"t":"team_report","v":1,"id":"` + proto.NewV4().String() + `","subject":"a","words":"b","version":"1","build":1,"ios":"1","device":"iPhone 15","lang":"en","contact":true}`,
		`{"t":"team_report","v":1,"id":"` + proto.NewV4().String() + `","subject":"` + strings.Repeat("a", 81) + `","words":"b","version":"1","build":1,"ios":"1","device":"tablet","lang":"en","contact":true}`,
		`{"t":"team_report","v":1,"id":"` + proto.NewV4().String() + `","subject":"a","words":"b","version":"1","build":1,"ios":"1","device":"tablet","lang":"en"}`,
	} {
		err := fx.deliver(p, raw)
		var s errSkip
		if !errors.As(err, &s) {
			t.Fatalf("%s: %v", raw, err)
		}
	}
	if fx.count(`SELECT count(*) FROM reports`) != 0 {
		t.Fatal("a malformed report was filed")
	}
}

func TestTeamLegacyTextGoesToAbe(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	if err := fx.deliver(p, `{"t":"text","text":"the share sheet is slow"}`); err != nil {
		t.Fatal(err)
	}
	// A quote, a card, a mention: not a message to Abe.
	in := fx.in(p, `{"t":"text","text":"quoted"}`)
	in.Header.Reply = &proto.Reply{ClientID: proto.NewV4(), SenderAccount: fx.f.st.AccountID}
	fx.team.onEnvelope(fx.ctx, fx.f, in)
	fx.deliver(p, `{"t":"card","url":"https://example.com"}`)
	rs, _ := fx.team.reports(`ORDER BY num`)
	if len(rs) != 1 || !rs[0].Legacy || rs[0].Words != "the share sheet is slow" {
		t.Fatalf("%+v", rs)
	}
	var subject, body string
	fx.team.db.QueryRow(`SELECT subject, body FROM mail`).Scan(&subject, &body)
	if subject != "Plain: question for you" || !strings.HasPrefix(body, "the share sheet is slow\n") || strings.Contains(body, "Abe") {
		t.Fatalf("mail %q %q", subject, body)
	}
	// Same limits as reports.
	for i := range 6 {
		fx.deliver(p, fmt.Sprintf(`{"t":"text","text":"again %d"}`, i))
	}
	if n := fx.count(`SELECT count(*) FROM reports`); n != 5 {
		t.Fatalf("legacy over the limit: %d", n)
	}
}

func TestTeamIgnoresEverythingElse(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	for _, raw := range []string{`{"t":"reaction","target":"` + proto.NewV4().String() + `","target_author":"` + p.id.String() + `","emoji":"x","remove":false}`,
		// A photo, as the app's strict bodies have it (one item at least).
		`{"t":"media","items":[{"id":"01a23e59-d788-77ed-85e7-19a7d552df44","key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",` +
			`"sha256":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8","size":10,"type":"image/jpeg","w":2,"h":3,"duration_ms":0,` +
			`"expires_at":1799222400000,"thumb":"AAAA"}]}`,
		`{"t":"something_new"}`} {
		if err := fx.deliver(p, raw); err != nil {
			t.Fatal(err)
		}
	}
	if fx.count(`SELECT count(*) FROM reports`)+fx.count(`SELECT count(*) FROM outbox`) != 0 {
		t.Fatal("acted on an ignored body")
	}
}

// ---- Questions and consent ----

func question(id string, expires int64) string {
	return fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":"how do I make sites dark","build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d}`, id, expires)
}

func TestTeamAnswerToTheAskingDeviceOnly(t *testing.T) {
	fx := newTeamFixture(t)
	// A second device of the same account must not get the answer.
	other := &testPerson{}
	p := fx.fs.personWith(other)
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "That's Page Appearance.", Place: "page.appearance", Offer: "report"}
	id := proto.NewV4().String()
	exp := fx.clock.now().Add(5 * time.Second).Unix()
	if err := fx.deliver(p, question(id, exp)); err != nil {
		t.Fatal(err)
	}
	if len(fx.ai.asked) != 0 || fx.count(`SELECT count(*) FROM questions WHERE state = 'pending'`) != 1 {
		t.Fatal("the assistant was called on the receive loop")
	}
	for fx.team.answerOne(fx.ctx) {
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM questions WHERE text != ''`) != 0 {
		t.Fatal("the question's words were kept")
	}
	if len(fx.ai.asked) != 1 || fx.ai.asked[0].Text != "how do I make sites dark" || fx.ai.asked[0].Device != p.dev.String() ||
		fx.ai.asked[0].Epoch != 3 || fx.ai.asked[0].Provider != "openai" {
		t.Fatalf("asked %+v", fx.ai.asked)
	}
	bodies, classes := fx.fs.opened(t, p)
	if len(bodies) != 1 || classes[0] != "control" {
		t.Fatalf("got %v %v", bodies, classes)
	}
	b, _ := json.Marshal(bodies[0])
	want := `{"in_reply_to":"` + id + `","kind":"answer","offer":"report","place":"page.appearance","t":"team_a","text":"That's Page Appearance.","v":1}`
	if string(b) != want {
		t.Fatalf("team_a %s", b)
	}
	fx.fs.mu.Lock()
	for _, sb := range fx.fs.bundles {
		for _, e := range sb.b.Envelopes {
			if e.DeviceID == other.dev {
				t.Error("the answer reached another device")
			}
		}
	}
	fx.fs.mu.Unlock()
	// The row again: never asked twice.
	fx.deliver(p, question(id, exp))
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.asked) != 1 {
		t.Fatal("asked twice")
	}
}

func TestTeamQuestionDropped(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.ai.out = AssistOutcome{Send: false}
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	for fx.team.answerOne(fx.ctx) {
	}
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "x"}
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(-time.Second).Unix())) // expired
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.asked) != 1 || fx.count(`SELECT count(*) FROM outbox`) != 0 {
		t.Fatalf("an expired question was asked: %d", len(fx.ai.asked))
	}
	fx.team.cfg.AIOff = true // the production AI gate shut
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.asked) != 1 || fx.count(`SELECT count(*) FROM outbox`) != 0 {
		t.Fatal("sent or asked with the AI gate shut")
	}
}

func TestTeamConsentPassedOn(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, `{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"yes","epoch":4}`)
	fx.deliver(p, `{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"maybe","epoch":5}`)
	if len(fx.ai.consents) != 1 || fx.ai.consents[0] != (AssistConsent{Provider: "openai", State: "yes", CardV: 1, Epoch: 4}) {
		t.Fatalf("%+v", fx.ai.consents)
	}
}

// ---- Groups ----

func TestTeamLeavesGroups(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	gid := proto.NewV4()
	members := []proto.Member{{Account: p.id, Role: proto.RoleAdmin}, {Account: fx.f.st.AccountID, Role: proto.RoleMember}}
	proto.SortMembers(members)
	c := &proto.Commit{ConversationID: gid, Kind: proto.KindGroup, NewVersion: 1, Op: proto.OpCreate, ActorAccount: p.id, ActorDevice: p.dev,
		IssuedAt: uint64(time.Now().UnixMilli()), Members: members}
	cb, sig := proto.SignCommit(c, p.devKey)
	fx.fs.commits[gid] = []api.CommitEntry{{Seq: 1, Commit: cb, Sig: sig}}
	if err := fx.f.process(fx.ctx, api.Row{Kind: "commit", Q: 1, Seq: 1, ConversationID: gid, Commit: cb, Sig: sig}); err != nil {
		t.Fatal(err)
	}
	cs := fx.fs.commits[gid]
	if len(cs) != 2 {
		t.Fatalf("no leave: %d commits", len(cs))
	}
	leave, _ := proto.ParseCommit(cs[1].Commit)
	if leave.Op != proto.OpLeave || len(leave.Members) != 1 || leave.Members[0].Account != p.id {
		t.Fatalf("%+v", leave)
	}
}

// ---- Mail ----

func TestTeamMailAllocatorAndDigest(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	for i := range 3 {
		fx.deliver(p, reportBody(proto.NewV4().String(), fmt.Sprintf("Bug %d", i), fmt.Sprintf("words %d", i), true))
	}
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || fx.mail.sent[0].Subject != "Plain bug: Bug 0" {
		t.Fatalf("at once: %+v", fx.mail.sent)
	}
	body := fx.mail.sent[0].Text
	for _, want := range []string{"words 0\n", "Plain 1.0 (2612091530) · iOS 27.2 · phone-large · en", "Report 1", "Reply in plain-mod, Feedback, 1"} {
		if !strings.Contains(body, want) {
			t.Fatalf("body lacks %q:\n%s", want, body)
		}
	}
	if strings.Contains(body, "Abe") {
		t.Fatal("the mail names Abe")
	}
	// 13:59: no digest yet.
	fx.clock.set(time.Date(2026, 12, 9, 13, 59, 0, 0, time.UTC))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 {
		t.Fatal("a digest before 14:00")
	}
	fx.clock.set(time.Date(2026, 12, 9, 14, 0, 0, 0, time.UTC))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 2 || !strings.Contains(fx.mail.sent[1].Text, "words 1") || !strings.Contains(fx.mail.sent[1].Text, "words 2") {
		t.Fatalf("digest: %+v", fx.mail.sent)
	}
	if fx.team.sentOn("2026-12-09") != 2 || fx.count(`SELECT count(*) FROM mail WHERE kind = 'report' AND state = 'sent'`) != 3 {
		t.Fatal("not all recorded")
	}
	// A fourth today waits for tomorrow's digest; only one digest a day.
	fx.deliver(p, reportBody(proto.NewV4().String(), "Bug 3", "words 3", true))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 2 {
		t.Fatal("over the daily share")
	}
	fx.clock.set(time.Date(2026, 12, 10, 9, 0, 0, 0, time.UTC))
	fx.deliver(p, reportBody(proto.NewV4().String(), "Bug 4", "words 4", true))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 3 || fx.mail.sent[2].Subject != "Plain bug: Bug 4" {
		t.Fatalf("next day's first: %+v", fx.mail.sent[2:])
	}
	fx.clock.set(time.Date(2026, 12, 10, 14, 5, 0, 0, time.UTC))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 4 || !strings.Contains(fx.mail.sent[3].Text, "words 3") {
		t.Fatalf("the waiting one: %+v", fx.mail.sent[3:])
	}
}

func TestTeamMailRefusedRetriesThenListed(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash on open", "It crashes.", true))
	fx.mail.fail = &mailError{status: 422, name: "validation_error"} // refused: never stored by Resend
	for range 40 {
		fx.team.runMail(fx.ctx)
		if fx.team.sentOn(fx.team.day()) != 0 {
			t.Fatal("a refused attempt kept its place in the share")
		}
		fx.clock.add(2 * time.Hour)
	}
	keys := map[string]bool{}
	for _, k := range fx.mail.keys {
		keys[k] = true
	}
	if len(fx.mail.keys) < 5 || len(keys) != 1 {
		t.Fatalf("tries %v", fx.mail.keys)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE kind = 'report' AND state = 'failed'`) != 1 {
		t.Fatal("not given up after 3 days")
	}
	fx.mail.fail = nil
	fx.clock.set(time.Date(2026, 12, 13, 14, 0, 0, 0, time.UTC)) // Sunday
	fx.team.db.Exec(`DELETE FROM team_meta WHERE k = 'digest_day'`)
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || !strings.Contains(fx.mail.sent[0].Text, "Could not be mailed") || !strings.Contains(fx.mail.sent[0].Text, "It crashes.") {
		t.Fatalf("not listed: %+v", fx.mail.sent)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE state = 'failed' AND listed = 0`) != 0 {
		t.Fatal("listed again")
	}
}

func TestTeamMailNoAnswerStopsInsideTheKeysLife(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash on open", "It crashes.", true))
	fx.mail.fail = &mailError{ambiguous: true} // no answer: it may have gone
	start := fx.clock.now()
	var last time.Time
	reportTries := func() (n int) {
		for _, k := range fx.mail.keys {
			if strings.HasPrefix(k, "plain-team-report-") {
				n++
			}
		}
		return n
	}
	for range 200 {
		before := reportTries()
		fx.team.runMail(fx.ctx)
		if reportTries() > before {
			last = fx.clock.now()
		}
		fx.clock.add(10 * time.Minute)
	}
	if last.Sub(start) >= 24*time.Hour {
		t.Fatalf("a retry %s after the first, past the key's life", last.Sub(start))
	}
	if fx.count(`SELECT count(*) FROM mail WHERE kind = 'report' AND state = 'unknown'`) != 1 {
		t.Fatal("not stopped as may-have-been-sent")
	}
	// Each attempt was counted in its day's share before it was made.
	var counted int
	fx.team.db.QueryRow(`SELECT sum(sent) FROM mail_days`).Scan(&counted)
	if counted != len(fx.mail.keys) {
		t.Fatalf("attempts %d, counted %d", len(fx.mail.keys), counted)
	}
	fx.mail.fail = nil
	fx.clock.set(fx.clock.now().Add(48 * time.Hour).Truncate(24 * time.Hour).Add(14 * time.Hour))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || !strings.Contains(fx.mail.sent[0].Text, "May have been sent already") ||
		!strings.Contains(fx.mail.sent[0].Text, "It crashes.") {
		t.Fatalf("not listed: %+v", fx.mail.sent)
	}
}

func TestTeamMailCrashMidAttempt(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "w", true))
	var key string
	fx.team.db.QueryRow(`SELECT key FROM mail`).Scan(&key)
	if res, _, err := fx.team.reserveMail(key, "report"); res != reserved || err != nil {
		t.Fatal(res, err)
	}
	// The process dies with the attempt under way.
	if err := fx.team.recoverMail(); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE state = 'ready' AND ambiguous = 1`) != 1 || fx.team.sentOn(fx.team.day()) != 1 {
		t.Fatal("a cut attempt is not taken as may-have-gone")
	}
	fx.team.runMail(fx.ctx) // the share (1 at once) is used by the cut attempt
	if len(fx.mail.keys) != 0 {
		t.Fatal("sent past the share")
	}
}

func TestTeamMondayRollUp(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.clock.set(time.Date(2026, 12, 14, 9, 0, 0, 0, time.UTC)) // Monday
	fx.deliver(p, reportBody(proto.NewV4().String(), "Share sheet slow", "slow", true))
	fx.deliver(p, reportBody(proto.NewV4().String(), "Share sheet is slow", "very slow", true))
	fx.team.runMail(fx.ctx)
	fx.clock.set(time.Date(2026, 12, 14, 14, 0, 0, 0, time.UTC))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 2 || !strings.Contains(fx.mail.sent[1].Text, "Suggested group: 2 reports (1, 2)") {
		t.Fatalf("%+v", fx.mail.sent)
	}
}

func TestMailSubjectClean(t *testing.T) {
	r := Report{Subject: "Blank\npage\r\x07 after\u202e rotating"}
	if s := mailSubject(r); s != "Plain bug: Blank page after rotating" {
		t.Fatalf("%q", s)
	}
}

func TestResendRequest(t *testing.T) {
	var got map[string]any
	var key, auth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key, auth = r.Header.Get("Idempotency-Key"), r.Header.Get("Authorization")
		json.NewDecoder(r.Body).Decode(&got)
		w.WriteHeader(200)
		fmt.Fprint(w, `{"id":"x"}`)
	}))
	defer srv.Close()
	m := newResend(MailConfig{Key: "re_test", To: "owner@example.com", Endpoint: srv.URL})
	if err := m.Send(context.Background(), Mail{Key: "k1", Subject: "Plain bug: x", Text: "words"}); err != nil {
		t.Fatal(err)
	}
	if key != "k1" || auth != "Bearer re_test" || got["from"] != "Plain Team <team@plainbrowser.com>" || got["text"] != "words" {
		t.Fatalf("%v %q %q", got, key, auth)
	}
	if _, html := got["html"]; html {
		t.Fatal("not plain text")
	}
}

// ---- Groups of reports ----

func TestSuggestGroups(t *testing.T) {
	day := int64(24 * time.Hour / time.Millisecond)
	rs := []Report{
		{Num: 1, Subject: "The share sheet is slow", State: "open", Created: 0},
		{Num: 2, Subject: "Share sheets slow", State: "open", Created: day},
		{Num: 3, Subject: "Blank page after rotating", State: "open", Created: day},
		{Num: 4, Subject: "share sheet slow", State: "open", Created: 20 * day}, // 19 days after 2
		{Num: 5, Subject: "Share sheet slow", State: "closed", Created: day},
		{Num: 6, Subject: "Página en blanco al rotar", State: "open", Created: day},
		{Num: 7, Subject: "pagina blanco rotar", State: "open", Created: 2 * day},
	}
	got := suggestGroups(rs)
	if fmt.Sprint(got) != "[[1 2] [6 7]]" {
		t.Fatalf("%v", got)
	}
}

// ---- Commands ----

func runCLI(t *testing.T, fx *teamFixture, args ...string) (map[string]any, int) {
	var out, errb bytes.Buffer
	code := teamMain(append(args, "--json", "--db", fx.path), &out, &errb, func(string) string { return "" })
	if code != 0 {
		if out.Len() != 0 || !strings.HasPrefix(errb.String(), "plain-team: ") || strings.Count(errb.String(), "\n") != 1 {
			t.Fatalf("%v: a failure printed %q %q", args, out.String(), errb.String())
		}
		return nil, code
	}
	var m map[string]any
	if err := json.Unmarshal(out.Bytes(), &m); err != nil || m["v"] != float64(1) || strings.Count(out.String(), "\n") != 1 {
		t.Fatalf("%v: %q %q", args, out.String(), errb.String())
	}
	return m, code
}

func TestTeamCommands(t *testing.T) {
	fx := newTeamFixture(t)
	a, b, c := fx.fs.person(), fx.fs.person(), fx.fs.person()
	fx.deliver(a, reportBody(proto.NewV4().String(), "Share sheet slow", "slow for me", true))
	fx.deliver(b, reportBody(proto.NewV4().String(), "The share sheet is slow", "slow here", true))
	fx.deliver(c, reportBody(proto.NewV4().String(), "share sheet slow", "slow\ufeff", false))
	fx.deliver(a, reportBody(proto.NewV4().String(), "Share sheet slow again", "still", true))

	m, code := runCLI(t, fx, "feedback", "list")
	if code != 0 || len(m["reports"].([]any)) != 4 || fmt.Sprint(m["suggested_groups"]) != "[[1 2 3 4]]" {
		t.Fatalf("list %v", m)
	}
	if _, ok := m["reports"].([]any)[0].(map[string]any)["words"]; ok {
		t.Fatal("list shows words")
	}
	m, _ = runCLI(t, fx, "feedback", "show", "3")
	if r := m["report"].(map[string]any); r["words"] != "slow\\u{FEFF}" {
		t.Fatalf("not escaped: %q", r["words"])
	}
	m, _ = runCLI(t, fx, "feedback", "show", "2")
	if r := m["report"].(map[string]any); r["words"] != "slow here" || r["contact"] != true {
		t.Fatalf("show %v", m)
	}
	text := base64.RawURLEncoding.EncodeToString([]byte("Thanks. Fixing it."))
	m, code = runCLI(t, fx, "feedback", "reply", "2", "--text", text, "--place", "page.share")
	if code != 0 || m["accepted"] != true {
		t.Fatalf("reply %v", m)
	}
	var body []byte
	fx.team.db.QueryRow(`SELECT body FROM outbox WHERE key = ?`, m["outbox"]).Scan(&body)
	var rb map[string]any
	json.Unmarshal(body, &rb)
	tm, _ := json.Marshal(rb["team"])
	if rb["text"] != "Thanks. Fixing it." || !strings.Contains(string(tm), `"by":"owner"`) || !strings.Contains(string(tm), `"kind":"reply"`) ||
		!strings.Contains(string(tm), `"place":"page.share"`) {
		t.Fatalf("reply body %s", body)
	}
	if _, code := runCLI(t, fx, "feedback", "reply", "2", "--text", text, "--place", "../x"); code == 0 {
		t.Fatal("a bad place was taken")
	}
	m, code = runCLI(t, fx, "feedback", "group", "confirm", "1", "2", "3", "4")
	if code != 0 {
		t.Fatalf("group %v", m)
	}
	m, code = runCLI(t, fx, "feedback", "close", "1", "--fixed-in", "2612150900", "--version", "1.0.1")
	if code != 0 || fmt.Sprint(m["closed"]) != "[1 2 3 4]" || len(m["fixed_messages"].([]any)) != 2 {
		t.Fatalf("close %v", m)
	}
	rows, _ := fx.team.loadOutbox(`WHERE kind = 'fixed' ORDER BY key`)
	for _, r := range rows {
		if r.Account == c.id {
			t.Fatal("a fixed line to someone who did not agree to contact")
		}
		var fb map[string]any
		json.Unmarshal(r.Body, &fb)
		team := fb["team"].(map[string]any)
		if fb["text"] != "That bug's fixed in Plain 1.0.1. Thanks for the report." || team["kind"] != "fixed" || team["fixed_in"] != float64(2612150900) || team["by"] != "owner" {
			t.Fatalf("fixed %v", fb)
		}
	}
	// Closing again sends nothing new.
	m, _ = runCLI(t, fx, "feedback", "close", "1", "--fixed-in", "2612150900")
	if len(m["fixed_messages"].([]any)) != 0 {
		t.Fatal("fixed twice")
	}
	m, _ = runCLI(t, fx, "status")
	q := m["queues"].(map[string]any)
	if q["outbox_now"] != float64(3) || q["reports_open"] != float64(0) || m["mail_daily"] != float64(2) || m["healthy"] != false {
		t.Fatalf("status %v", m)
	}
	if _, code := runCLI(t, fx, "feedback", "show", "99"); code == 0 {
		t.Fatal("a missing report shown")
	}
}

// ---- Deletion and retention ----

func TestTeamDeletionPurges(t *testing.T) {
	fx := newTeamFixture(t)
	p, q := fx.fs.person(), fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "my words", true))
	fx.deliver(q, reportBody(proto.NewV4().String(), "Other", "their words", true))
	fx.team.reply(1, "On it.", "")
	fx.ai.forgetErr = errors.New("busy")
	err := fx.f.process(fx.ctx, api.Row{Kind: "account_deleted", Q: 5, AccountID: p.id})
	var later errRowLater
	if !errors.As(err, &later) || fx.count(`SELECT count(*) FROM reports WHERE account = ?`, p.id.String()) != 1 {
		t.Fatalf("a failed forget deleted something or was acknowledged: %v", err)
	}
	fx.ai.forgetErr = nil
	if err := fx.f.process(fx.ctx, api.Row{Kind: "account_deleted", Q: 5, AccountID: p.id}); err != nil {
		t.Fatal(err)
	}
	a := p.id.String()
	for _, tbl := range []string{"reports", "replies", "outbox", "wrote", "report_ids"} {
		if n := fx.count(`SELECT count(*) FROM `+tbl+` WHERE account = ?`, a); n != 0 {
			t.Fatalf("%s holds %d rows", tbl, n)
		}
	}
	if n := fx.count(`SELECT count(*) FROM mail WHERE account = ? OR body LIKE '%my words%'`, a); n != 0 {
		t.Fatalf("mail holds %d", n)
	}
	if len(fx.ai.forgot) != 1 || fx.ai.forgot[0] != a {
		t.Fatalf("forgot %v", fx.ai.forgot)
	}
	if fx.f.st.Convs[proto.DMConversationID(fx.f.st.AccountID, p.id)] != nil || fx.f.st.Pins[p.id] != nil {
		t.Fatal("the DM state is kept")
	}
	if fx.count(`SELECT count(*) FROM reports WHERE account = ?`, q.id.String()) != 1 {
		t.Fatal("another account's report went")
	}
	// The daily check finds a deletion whose row never came.
	fx.fs.deleted[q.id] = true
	fx.f.st.Bound = true
	for range 5 {
		fx.team.runDaily(fx.ctx, fx.f)
		time.Sleep(600 * time.Millisecond)
	}
	if fx.count(`SELECT count(*) FROM reports`) != 0 || fx.team.meta("daily") != fx.team.day() {
		t.Fatal("the daily check did not purge")
	}
}

func TestTeamRetention(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "old open", "w", true))
	fx.deliver(p, reportBody(proto.NewV4().String(), "closed", "w", true))
	fx.team.closeReport(2, 0, "")
	fx.clock.add(91 * 24 * time.Hour)
	fx.team.retention()
	if fx.count(`SELECT count(*) FROM reports WHERE num = 2`) != 0 || fx.count(`SELECT count(*) FROM reports WHERE num = 1 AND state = 'open'`) != 1 {
		t.Fatal("closed + 90 days")
	}
	fx.clock.add(90 * 24 * time.Hour) // 181 days after filing
	fx.team.retention()
	if fx.count(`SELECT count(*) FROM reports WHERE num = 1 AND state = 'closed'`) != 1 {
		t.Fatal("open past 180 days not closed")
	}
	fx.clock.add(91 * 24 * time.Hour)
	fx.team.retention()
	if fx.count(`SELECT count(*) FROM reports`) != 0 {
		t.Fatal("auto-closed not deleted 90 days later")
	}
}

// ---- State, keys, acknowledgement ----

func TestTeamStateInSQLite(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	dm := fx.dm(p)
	if _, err := fx.f.recipients(fx.ctx, p.id); err != nil { // pins p and keeps its device key
		t.Fatal(err)
	}
	fx.f.st.Replay["a|b|c"] = 5
	fx.f.st.touchReplay("a|b|c")
	fx.f.st.LastQ = 42
	if err := fx.f.st.save(); err != nil {
		t.Fatal(err)
	}
	if len(fx.f.st.dirty.convs) != 0 {
		t.Fatal("marks kept after a save")
	}
	fx.open()
	st := fx.f.st
	if st.LastQ != 42 || st.Convs[dm] == nil || st.Convs[dm].Head() == nil || st.Pins[p.id] == nil || st.Pins[p.id].Parsed == nil ||
		st.Replay["a|b|c"] != 5 || st.DeviceID != fx.cfg.Keys.deviceID || len(st.Keys) < 1 {
		t.Fatalf("state after reopen: q %d, convs %d, pins %d, keys %d", st.LastQ, len(st.Convs), len(st.Pins), len(st.Keys))
	}
	// Only touched rows are written: a change made without a mark is not.
	st.Convs[dm].Replies = 99
	st.save()
	fx.open()
	if fx.f.st.Convs[dm].Replies == 99 {
		t.Fatal("an untouched conversation was written")
	}
	// Another account key in the variables: refuse to start.
	other, _ := newTeamKeys(randSeed(), randSeed(), randSeed())
	cfg := fx.cfg
	cfg.Keys = other
	if _, err := newTeamFriend(newTeam(cfg, fx.team.db, nil, nil, nil)); err == nil {
		t.Fatal("started under another account key")
	}
}

func TestTeamKeysDerived(t *testing.T) {
	a, d, p := randSeed(), randSeed(), randSeed()
	k1, _ := newTeamKeys(a, d, p)
	k2, _ := newTeamKeys(a, d, p)
	if k1.deviceID != k2.deviceID || k1.deviceID.IsZero() || k1.deviceID[6]>>4 != 4 {
		t.Fatal("device id not stable")
	}
	now := time.Now()
	w := uint64(now.UnixMilli()) / proto.PrekeyWindow
	pk, _ := k1.prekey(w - 3)
	id := proto.PrekeyID(pk.PublicKey().Bytes())
	if got := k2.find(id, now); !bytes.Equal(got, pk.Bytes()) {
		t.Fatal("a past window's prekey is not found again")
	}
	old, _ := k1.prekey(w - 10) // past the hard limit
	if k2.find(proto.PrekeyID(old.PublicKey().Bytes()), now) != nil {
		t.Fatal("a prekey past the hard limit was derived")
	}
	if _, err := newTeamKeys(a, a, p); err == nil {
		t.Fatal("equal seeds taken")
	}
	// A lost volume: the same device publishes the same prekeys.
	fx := newTeamFixture(t)
	first := fx.f.st.Prekeys[0]
	if first.NotBefore%proto.PrekeyWindow != 0 {
		t.Fatal("not on the grid")
	}
	priv, _ := fx.cfg.Keys.prekey(first.NotBefore / proto.PrekeyWindow)
	if !bytes.Equal(priv.Bytes(), first.Priv) {
		t.Fatal("not derived")
	}
}

func TestTeamBindsOwnDeviceAfterLostVolume(t *testing.T) {
	fx := newTeamFixture(t)
	list := fx.fs.lists[fx.cfg.AccountID]
	// A new file: the volume is gone.
	fx.path = fx.path + ".new"
	fx.cfg.DBPath = fx.path
	fx.team = nil
	fx.open()
	fx.f.st.Bound = false
	bound, err := fx.f.bindOwnDevice(fx.ctx, list)
	if err != nil || !bound || fx.f.st.DeviceID != fx.cfg.Keys.deviceID {
		t.Fatalf("bound %v %v", bound, err)
	}
}

func TestTeamConfigFromEnv(t *testing.T) {
	s := func() string { return base64.RawURLEncoding.EncodeToString(randSeed()) }
	env := map[string]string{"PLAIN_TEAM_ACCOUNT_ID": proto.NewV4().String(), "PLAIN_TEAM_SECRET": s(),
		"PLAIN_TEAM_ACCOUNT_KEY_SEED": s(), "PLAIN_TEAM_DEVICE_KEY_SEED": s(), "PLAIN_TEAM_PREKEY_SEED": s(),
		"PLAIN_TEAM_AI_PROVIDER": "openai", "PLAIN_TEAM_AI_MODEL": "m", "PLAIN_TEAM_AI_KEY": "k", "PLAIN_TEAM_BUCKET_NAME": "b"}
	cfg, err := teamConfigFromEnv("/x", func(k string) string { return env[k] })
	if err != nil || cfg.AIOff || cfg.ReplicaMetrics != "http://127.0.0.1:9090/metrics" || cfg.Server != "https://api.plainbrowser.com" || cfg.Mail.Daily != 2 {
		t.Fatalf("%+v %v", cfg, err)
	}
	// No off switch: production refuses to start without its provider or key, and names it;
	// the dev bot may run without them.
	for _, k := range []string{"PLAIN_TEAM_AI_PROVIDER", "PLAIN_TEAM_AI_KEY"} {
		v := env[k]
		delete(env, k)
		if _, err := teamConfigFromEnv("/x", func(k string) string { return env[k] }); err == nil || !strings.Contains(err.Error(), k) {
			t.Fatalf("without %s: %v", k, err)
		}
		env["PLAIN_TEAM_ENV"] = "dev"
		if _, err := teamConfigFromEnv("/x", func(k string) string { return env[k] }); err != nil {
			t.Fatalf("dev without %s: %v", k, err)
		}
		delete(env, "PLAIN_TEAM_ENV")
		env[k] = v
	}
	delete(env, "PLAIN_TEAM_SECRET")
	if _, err := teamConfigFromEnv("/x", func(k string) string { return env[k] }); err == nil || !strings.Contains(err.Error(), "PLAIN_TEAM_SECRET") {
		t.Fatal(err)
	}
}
