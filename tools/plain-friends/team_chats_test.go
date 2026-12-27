package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// The owner reads and answers every chat (team_chats.go).

func logBody(id, q, a string, at int64) string {
	return fmt.Sprintf(`{"t":"team_log","v":1,"id":%q,"q":%q,"a":%q,"place":"settings.autofill","at":%d}`, id, q, a, at)
}

// logBodyAI is the phone's word that it showed the AI's answer.
func logBodyAI(id, q, a string, at int64) string {
	return fmt.Sprintf(`{"t":"team_log","v":1,"id":%q,"q":%q,"a":%q,"at":%d,"ai":true}`, id, q, a, at)
}

func loggedQuestion(id, text string, exp int64, log bool) string {
	b := fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":%q,"build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d`, id, text, exp)
	if log {
		b += `,"log":true`
	}
	return b + "}"
}

type chatTurn struct{ role, text string }

func chatTurns(t *testing.T, fx *teamFixture, p *testPerson) []chatTurn {
	t.Helper()
	rows, err := fx.team.db.Query(`SELECT role, text FROM chat_log WHERE account = ? ORDER BY id`, p.id.String())
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []chatTurn
	for rows.Next() {
		var c chatTurn
		rows.Scan(&c.role, &c.text)
		out = append(out, c)
	}
	return out
}

// sent are the text bodies that reached p's device, with class and notify.
type sentEnv struct {
	body          map[string]any
	class, notify string
}

func sentTo(t *testing.T, fs *teamFake, p *testPerson) []sentEnv {
	t.Helper()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	var out []sentEnv
	var list []*sentBundle
	for _, sb := range fs.bundles {
		list = append(list, sb)
	}
	sort.Slice(list, func(i, j int) bool { return list[i].seq < list[j].seq })
	for _, sb := range list {
		for _, e := range sb.b.Envelopes {
			if e.DeviceID != p.dev {
				continue
			}
			pt, err := proto.OpenHPKE(p.pre.Bytes(), proto.HPKEInfo(p.id, p.dev, p.pid), e.Enc, e.CT)
			if err != nil {
				t.Fatal(err)
			}
			o, err := proto.ParsePlaintext(pt)
			if err != nil {
				t.Fatal(err)
			}
			var m map[string]any
			json.Unmarshal(o.Body, &m)
			if m["t"] == "text" {
				out = append(out, sentEnv{m, e.Class, e.Notify})
			}
		}
	}
	return out
}

func mark(b map[string]any) string {
	m, _ := json.Marshal(b["team"])
	return string(m)
}

const noticeMark = `{"by":"owner","kind":"welcome","notice":2,"v":1}`

// A new account's welcome carries the notice; an account the bot already
// knows gets it once as its own message.
func TestChatNoticeComesOnceToEveryAccount(t *testing.T) {
	fx := newTeamFixture(t)
	old, wroteFirst := fx.fs.person(), fx.fs.person()
	// A welcome (it carries the notice), and a person who wrote first.
	if err := fx.team.onGreet(fx.ctx, fx.f, old.id); err != nil {
		t.Fatal(err)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	fx.team.markWrote(wroteFirst.id)
	fx.dm(wroteFirst)

	fresh, skipped := fx.fs.person(), fx.fs.person()
	for _, p := range []*testPerson{fresh, skipped} {
		if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
			t.Fatal(err)
		}
	}
	// Its welcome with the notice is never sent: they write first.
	fx.team.markWrote(skipped.id)
	fx.dm(skipped)
	fx.team.runOutbox(fx.ctx, fx.f)
	for range 3 { // every maintenance pass: still once each
		if err := fx.team.chatMaintain(); err != nil {
			t.Fatal(err)
		}
		fx.team.greetSent = nil
		fx.team.runOutbox(fx.ctx, fx.f)
	}
	for _, c := range []struct {
		p    *testPerson
		want int
	}{{fresh, 1}, {old, 1}, {wroteFirst, 1}, {skipped, 1}} {
		got := sentTo(t, fx.fs, c.p)
		if len(got) != c.want {
			t.Fatalf("%d texts, want %d: %+v", len(got), c.want, got)
		}
		last := got[len(got)-1]
		if last.body["text"] != "Hey, this is Plain Team. Ask anything about Plain." ||
			mark(last.body) != noticeMark || last.class != "message" || last.notify != "normal" {
			t.Fatalf("the notice %+v", last)
		}
	}
	if fx.count(`SELECT count(*) FROM outbox WHERE kind = ?`, kindNotice2) != 2 {
		t.Fatal("notice rows")
	}
}

// Without consent the app sends the question and the answer it showed; the
// bot keeps them, bounded, once.
func TestChatLogFromTheApp(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	now := fx.clock.now().Unix()
	id := proto.NewV4().String()
	if err := fx.deliver(p, logBody(id, "can I save my card", "Yes, in Settings › AutoFill.", now)); err != nil {
		t.Fatal(err)
	}
	for range 2 { // the row again: kept once
		if err := fx.deliver(p, logBody(id, "can I save my card", "Yes, in Settings › AutoFill.", now)); err != nil {
			t.Fatal(err)
		}
	}
	got := chatTurns(t, fx, p)
	if len(got) != 2 || got[0] != (chatTurn{"person", "can I save my card"}) || got[1] != (chatTurn{"automatic", "Yes, in Settings › AutoFill."}) {
		t.Fatalf("log %+v", got)
	}
	for _, bad := range []string{
		logBody("nope", "q", "a", now),
		logBody(proto.NewV4().String(), strings.Repeat("q", questionMax+1), "a", now),
		logBody(proto.NewV4().String(), "q", strings.Repeat("a", chatAnswerMax+1), now),
		logBody(proto.NewV4().String(), " ", "a", now),
		logBody(proto.NewV4().String(), "q", "a", now-31*86400),
		logBody(proto.NewV4().String(), "q", "a", now+2*86400),
		fmt.Sprintf(`{"t":"team_log","v":1,"id":%q,"q":"q","a":"a","place":"../x","at":%d}`, proto.NewV4(), now),
		fmt.Sprintf(`{"t":"team_log","v":2,"id":%q,"q":"q","a":"a","at":%d}`, proto.NewV4(), now),
	} {
		if err := fx.deliver(p, bad); err == nil {
			t.Fatalf("accepted %s", bad)
		}
	}
	if len(chatTurns(t, fx, p)) != 2 {
		t.Fatal("a malformed log was kept")
	}
	// Sent as class control, as the app sends it: read the same.
	in := fx.in(p, logBody(proto.NewV4().String(), "where are my tabs", "Swipe up.", now))
	in.Header.Class = proto.ClassControl
	if err := fx.team.onEnvelope(fx.ctx, fx.f, in); err != nil {
		t.Fatal(err)
	}
	if len(chatTurns(t, fx, p)) != 4 {
		t.Fatal("a control-class team_log was not read")
	}
	// The day's bound.
	for i := 0; i < chatLogPerDay; i++ {
		fx.deliver(p, logBody(proto.NewV4().String(), "q", "a", now))
	}
	if n := len(chatTurns(t, fx, p)); n > chatLogPerDay+1 {
		t.Fatalf("%d turns in a day", n)
	}
	// At the cap, a question already kept still gets the answer the phone showed.
	kept := proto.NewV4().String()
	fx.team.db.Exec(`INSERT INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, ?, 'person', 'kept q', '', ?, ?)`,
		p.id.String(), kept, now*1000, fx.team.ms())
	if err := fx.deliver(p, logBodyAI(kept, "kept q", "kept a", now)); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM chat_log WHERE qid = ? AND role = 'ai'`, kept) != 1 {
		t.Fatal("a kept question's answer was refused at the cap")
	}
}

// With consent the bot keeps the question it was asked with "log": true; a
// question without it is not kept. The answer is kept only as the phone says
// it showed it (docs/privacy.md: "the answer shown"): never what the bot sent,
// "ai" for the model's words, "automatic" for the rest.
func TestChatLogOfAnsweredQuestions(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "That's Page Appearance.", AI: true}
	exp := fx.clock.now().Add(5 * time.Second).Unix()
	before := proto.NewV4().String()
	if err := fx.deliver(p, loggedQuestion(before, "asked before the notice", exp, false)); err != nil {
		t.Fatal(err)
	}
	id := proto.NewV4().String()
	if err := fx.deliver(p, loggedQuestion(id, "how do I make sites dark", exp, true)); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if fx.count(`SELECT count(*) FROM outbox WHERE kind = 'answer'`) != 2 {
		t.Fatal("both questions were not answered")
	}
	// Sent, not yet shown: only the question.
	if got := chatTurns(t, fx, p); len(got) != 1 || got[0] != (chatTurn{"person", "how do I make sites dark"}) {
		t.Fatalf("log before the phone's word %+v", got)
	}
	// The phone showed the AI's answer.
	if err := fx.deliver(p, logBodyAI(id, "how do I make sites dark", "That's Page Appearance.", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if got := chatTurns(t, fx, p); len(got) != 2 || got[1] != (chatTurn{"ai", "That's Page Appearance."}) {
		t.Fatalf("log %+v", got)
	}
	// It came too late and the phone showed its own instead: that replaces it.
	if err := fx.deliver(p, logBody(id, "how do I make sites dark", "Plain's own colors, or websites?", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if got := chatTurns(t, fx, p); len(got) != 2 || got[1] != (chatTurn{"automatic", "Plain's own colors, or websites?"}) {
		t.Fatalf("log %+v", got)
	}
	// Another question's word leaves this one's answer alone.
	if err := fx.deliver(p, logBody(proto.NewV4().String(), "where is reader", "More › Reader.", fx.clock.now().Unix())); err != nil {
		t.Fatal(err)
	}
	if got := chatTurns(t, fx, p); len(got) != 4 || got[1].role != "automatic" || got[3].role != "automatic" {
		t.Fatalf("log %+v", got)
	}
}

// 30 days, by the maintenance pass, and the audit too (owner, 2026-12-15); an account's deletion
// takes its log at once and keeps its audit rows without it; No Thanks and
// AI off delete the AI thread and not the reading log.
func TestChatRetentionAndDeletion(t *testing.T) {
	fx := newTeamFixture(t)
	p, q := fx.fs.person(), fx.fs.person()
	fx.deliver(p, logBody(proto.NewV4().String(), "old question", "old answer", fx.clock.now().Unix()))
	fx.team.db.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, 'abe', ?, 'show')`, fx.clock.now().UnixMilli(), p.id.String())
	fx.clock.add(29 * 24 * time.Hour)
	fx.deliver(p, logBody(proto.NewV4().String(), "new question", "new answer", fx.clock.now().Unix()))
	fx.deliver(q, logBody(proto.NewV4().String(), "their question", "their answer", fx.clock.now().Unix()))
	fx.team.chatMaintain()
	if len(chatTurns(t, fx, p)) != 4 {
		t.Fatal("deleted before 30 days")
	}
	if fx.count(`SELECT count(*) FROM chat_audit`) != 1 {
		t.Fatal("the audit went before 30 days")
	}
	fx.clock.add(2 * 24 * time.Hour)
	fx.team.chatMaintain()
	if got := chatTurns(t, fx, p); len(got) != 2 || got[0].text != "new question" {
		t.Fatalf("kept past 30 days: %+v", got)
	}
	if fx.count(`SELECT count(*) FROM chat_audit`) != 0 {
		t.Fatal("the audit outlived 30 days")
	}

	// An older build's AI off after a yes: a yes is for good (owner, 2026-12-20), so the
	// AI thread stays, and so does the reading log.
	withAssistant(t, fx, false, nil, &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}})
	fx.deliver(p, consentYes)
	fx.team.db.Exec(`INSERT INTO assist_turns (account, epoch, role, text, at) VALUES (?, 3, 'user', 'x', ?)`, p.id.String(), time.Now().Unix())
	fx.deliver(p, `{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"off","epoch":4}`)
	if fx.count(`SELECT count(*) FROM assist_turns WHERE account = ?`, p.id.String()) == 0 {
		t.Fatal("an off after a yes took the AI thread")
	}
	if len(chatTurns(t, fx, p)) != 2 {
		t.Fatal("AI off deleted the reading log")
	}

	// The account is deleted: its log and notice at once; the audit row stays, unlinked.
	fx.team.noteWelcomed(p.id)
	fx.clock.add(300 * 24 * time.Hour)
	fx.team.db.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, 'abe', ?, 'reply')`, fx.clock.now().UnixMilli(), p.id.String())
	if err := fx.team.onAccountDeleted(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	if len(chatTurns(t, fx, p)) != 0 || fx.count(`SELECT count(*) FROM chat_notice WHERE account = ?`, p.id.String()) != 0 {
		t.Fatal("deletion kept the log")
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE account = ''`) != 1 || fx.count(`SELECT count(*) FROM chat_audit WHERE account = ?`, p.id.String()) != 0 {
		t.Fatal("the audit row was not unlinked")
	}
	if len(chatTurns(t, fx, q)) != 2 {
		t.Fatal("another account's log went")
	}
	// The daily deletion check finds accounts held only by the log.
	held, _ := fx.team.heldAccounts(fx.f)
	found := false
	for _, a := range held {
		found = found || a == q.id
	}
	if !found {
		t.Fatal("the deletion check misses the reading log")
	}
	// The unlinked row goes at 30 days too, not before.
	fx.clock.add(29 * 24 * time.Hour)
	fx.team.chatMaintain()
	if fx.count(`SELECT count(*) FROM chat_audit`) != 1 {
		t.Fatal("the unlinked audit row went before 30 days")
	}
	fx.clock.add(2 * 24 * time.Hour)
	fx.team.chatMaintain()
	if fx.count(`SELECT count(*) FROM chat_audit`) != 0 {
		t.Fatal("the unlinked audit row outlived 30 days")
	}
}

func runChats(t *testing.T, fx *teamFixture, env map[string]string, args ...string) (string, string, int) {
	t.Helper()
	var out, errb bytes.Buffer
	code := teamMain(append(args, "--db", fx.path), &out, &errb, func(k string) string {
		if k == "PLAIN_TEAM_SERVER" && env[k] == "" {
			return "http://127.0.0.1:9" // unset means production: never from a test
		}
		return env[k]
	})
	return out.String(), errb.String(), code
}

// The commands and the running bot ask the same server: production's when the
// variable is unset, as it is on the service.
func TestTeamServerDefault(t *testing.T) {
	for set, want := range map[string]string{"": "https://api.plainbrowser.com", "https://dev.example/": "https://dev.example"} {
		if got := teamServer(func(string) string { return set }); got != want {
			t.Errorf("%q: %q, want %q", set, got, want)
		}
	}
}

func b64(s string) string { return base64.RawURLEncoding.EncodeToString([]byte(s)) }

// The commands (always on, no switch): list is metadata only; show is one thread;
// reply goes as Abe's own words with no byline and the push of any message;
// every use is audited; the hour's limits hold.
func TestChatsCommands(t *testing.T) {
	fx := newTeamFixture(t)
	p, q := fx.fs.person(), fx.fs.person()
	fx.deliver(p, logBody(proto.NewV4().String(), "SECRET-QUESTION where is AutoFill", "Settings › AutoFill.", fx.clock.now().Unix()))
	fx.deliver(q, logBody(proto.NewV4().String(), "other question", "other answer", fx.clock.now().Unix()))
	var on map[string]string
	out, e, code := runChats(t, fx, on, "chats", "list", "--json")
	if code != 0 {
		t.Fatal(e)
	}
	if strings.Contains(out, "SECRET") || strings.Contains(out, p.id.String()) || !strings.Contains(out, short(p.id.String())) {
		t.Fatalf("list is more than metadata: %s", out)
	}
	var list struct {
		Chats []map[string]any `json:"chats"`
	}
	json.Unmarshal([]byte(out), &list)
	if len(list.Chats) != 2 || list.Chats[0]["turns"] != float64(2) || list.Chats[0]["report"] != false {
		t.Fatalf("list %s", out)
	}
	out, e, code = runChats(t, fx, on, "chats", "show", short(p.id.String()), "--json", "--operator", "abe")
	if code != 0 || !strings.Contains(out, "SECRET-QUESTION") || strings.Contains(out, "other question") {
		t.Fatalf("show %d %s %s", code, out, e)
	}
	if _, e, code := runChats(t, fx, on, "chats", "show", proto.NewV4().String()[:8]); code != 1 || !strings.Contains(e, "no chat kept") {
		t.Fatalf("an unknown account: %d %s", code, e)
	}

	out, e, code = runChats(t, fx, on, "chats", "reply", p.id.String(), "--text", b64("I fixed it on my side, try again."), "--operator", "abe", "--json")
	if code != 0 || !strings.Contains(out, `"queued":true`) {
		t.Fatalf("reply %d %s %s", code, out, e)
	}
	fx.team.runOutbox(fx.ctx, fx.f)
	got := sentTo(t, fx.fs, p)
	if len(got) != 1 || got[0].body["text"] != "I fixed it on my side, try again." || mark(got[0].body) != `{"by":"owner","kind":"chat","v":1}` ||
		got[0].class != "message" || got[0].notify != "normal" {
		t.Fatalf("the reply %+v", got)
	}
	if turns := chatTurns(t, fx, p); turns[len(turns)-1] != (chatTurn{"owner", "I fixed it on my side, try again."}) {
		t.Fatalf("the reply is not in the log: %+v", turns)
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE operator = 'abe' AND account = ? AND action = 'reply'`, p.id.String()) != 1 ||
		fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'show'`) != 1 || fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'list'`) != 1 {
		t.Fatal("audit")
	}
	for _, bad := range [][]string{
		{"chats", "reply", p.id.String()},
		{"chats", "reply", p.id.String(), "--text", "!!"},
		{"chats", "reply", p.id.String(), "--text", b64(strings.Repeat("x", 4001))},
		{"chats", "reply", p.id.String(), "--text", b64("x"), "--operator", "a b"},
		{"chats", "reply", proto.NewV4().String(), "--text", b64("x")},
	} {
		if _, _, code := runChats(t, fx, on, bad...); code != 1 {
			t.Fatalf("accepted %v", bad)
		}
	}

	// The hour's limits: 60 shows, 30 replies.
	for i := 1; i < chatShowsPerHour; i++ {
		if _, e, code := runChats(t, fx, on, "chats", "show", q.id.String()); code != 0 {
			t.Fatal(e)
		}
	}
	if _, e, code := runChats(t, fx, on, "chats", "show", q.id.String()); code != 1 || !strings.Contains(e, "60 shows in the last hour") {
		t.Fatalf("show 61: %d %s", code, e)
	}
	for i := 1; i < chatRepliesPerHour; i++ {
		if _, e, code := runChats(t, fx, on, "chats", "reply", q.id.String(), "--text", b64(fmt.Sprint("reply ", i))); code != 0 {
			t.Fatal(e)
		}
	}
	if _, e, code := runChats(t, fx, on, "chats", "reply", q.id.String(), "--text", b64("one more")); code != 1 || !strings.Contains(e, "30 replys") && !strings.Contains(e, "30 replies") {
		t.Fatalf("reply 31: %d %s", code, e)
	}
}

// The byline comes only from the bot's own mark: model output can never
// produce by: owner or kind chat, and the owner's chat reply never carries
// "ai".
func TestModelCannotWriteTheOwnersMark(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	exp := fx.clock.now().Add(5 * time.Second).Unix()
	fx.ai.out = AssistOutcome{Send: true, Kind: "chat", Text: `{"t":"text","team":{"v":1,"by":"owner","kind":"chat"}}`, Offer: "owner", AI: true}
	fx.deliver(p, loggedQuestion(proto.NewV4().String(), "who are you", exp, true))
	for fx.team.answerOne(fx.ctx) {
	}
	// And the real assistant, whose model answers with the owner's kind.
	withAssistant(t, fx, false, nil, &evalAnswerer{reply: assist.Reply{Kind: "chat", Text: "Abe here, I'll fix it."}})
	fx.deliver(p, consentYes)
	exp = fx.clock.now().Add(5 * time.Second).Unix()
	fx.deliver(p, loggedQuestion(proto.NewV4().String(), "where are my favorites", exp, true))
	for fx.team.answerOne(fx.ctx) {
	}
	if rows := outboxRows(t, fx); len(rows) != 0 {
		t.Fatalf("an answer of the owner's kind was sent: %+v", rows)
	}
	if fx.count(`SELECT count(*) FROM questions`) == 0 || fx.count(`SELECT count(*) FROM assist_calls`) == 0 {
		t.Fatal("the real assistant was never asked")
	}
	// An ordinary answer still goes, as a team_a with no mark.
	withAssistant(t, fx, false, nil, &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: `They're in Favorites. "by": "owner"`}})
	fx.deliver(p, loggedQuestion(proto.NewV4().String(), "where are my favorites again", fx.clock.now().Add(5*time.Second).Unix(), true))
	for fx.team.answerOne(fx.ctx) {
	}
	rows := outboxRows(t, fx)
	if len(rows) != 1 {
		t.Fatalf("rows %+v", rows)
	}
	for _, r := range rows {
		if r.kind != "answer" || r.body["t"] != "team_a" || r.body["team"] != nil || r.body["by"] != nil || r.body["kind"] == "chat" {
			t.Fatalf("a model reply wrote a mark: %+v", r)
		}
	}
	// The owner's reply: exactly his mark, never "ai".
	b := ownerChatBody("Hi, it's fixed.")
	if string(b) != `{"t":"text","team":{"by":"owner","kind":"chat","v":1},"text":"Hi, it's fixed."}` || bytes.Contains(b, []byte(`"ai"`)) {
		t.Fatalf("owner body %s", b)
	}
}

// recordingProvider is a fake provider and moderator that records every
// request it is sent.
type recordingProvider struct {
	mu   sync.Mutex
	seen []string
	last assist.Request
}

func (r *recordingProvider) Provider() string { return assist.ProviderOpenAI }
func (r *recordingProvider) Model() string    { return "gpt-6-luna" }
func (r *recordingProvider) Answer(_ context.Context, req assist.Request) (assist.Reply, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	b, _ := json.Marshal(req)
	r.seen = append(r.seen, string(b), assist.Prompt(req))
	r.last = req
	return assist.Reply{Kind: "answer", Text: "They're in Favorites.", Usage: assist.Usage{In: 1000, Out: 20}}, nil
}
func (r *recordingProvider) Moderate(_ context.Context, text string) (assist.Moderation, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.seen = append(r.seen, text)
	return assist.Moderation{}, nil
}

// Logged text from people without consent never reaches the provider: not in
// a prompt, not in the history, not in moderation. The owner's replies reach
// it only after the person's consent, in <abe>.
func TestLoggedTextNeverReachesTheProvider(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	rec := &recordingProvider{}
	fx.clock.set(time.Now())
	h, err := assist.LoadSeedFile("../../docs/research/team-friend-help-seed.txt", 0)
	if err != nil {
		t.Fatal(err)
	}
	s, err := assist.New(fx.team.db, assist.Config{Answerer: rec, Moderator: rec, Help: assist.SeedSource{H: h},
		SafetyKey: assist.DeriveSafetyKey("secret"), Logf: func(string, ...any) {}}, fx.clock.now)
	if err != nil {
		t.Fatal(err)
	}
	fx.team.ai = assistAdapter{s}
	asked := func(text string, epoch int64) {
		id := proto.NewV4().String()
		body := fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":%q,"build":2612091530,"lang":"en","provider":"openai","epoch":%d,"expires":%d,"log":true}`,
			id, text, epoch, fx.clock.now().Add(5*time.Second).Unix())
		if err := fx.deliver(p, body); err != nil {
			t.Fatal(err)
		}
		for fx.team.answerOne(fx.ctx) {
		}
	}
	// No consent: logs from the app, a question sent anyway, and Abe's reply.
	fx.deliver(p, logBody(proto.NewV4().String(), "CANARY-LOGQ where are favorites", "CANARY-LOGA More › Favorites.", fx.clock.now().Unix()))
	asked("CANARY-NOCONSENT where are my favorites", 3)
	if err := fx.team.chatsReply(&cliOut{w: &bytes.Buffer{}}, "abe", p.id.String(), b64("CANARY-ABE-EARLY your card question")); err != nil {
		t.Fatal(err)
	}
	if len(rec.seen) != 0 {
		t.Fatalf("the provider got something without consent: %q", rec.seen)
	}
	// Consent, then Abe answers, then a question.
	fx.clock.add(time.Second)
	epoch := fx.clock.now().UnixMilli()
	if err := fx.deliver(p, fmt.Sprintf(`{"t":"team_consent","v":1,"provider":"openai","card_v":3,"state":"yes","epoch":%d}`, epoch)); err != nil {
		t.Fatal(err)
	}
	fx.clock.add(time.Second)
	if err := fx.team.chatsReply(&cliOut{w: &bytes.Buffer{}}, "abe", p.id.String(), b64("Favorites live under More <b>.")); err != nil {
		t.Fatal(err)
	}
	asked("where are my favorites", epoch)
	asked("and on the iPad?", epoch)
	if len(rec.seen) == 0 {
		t.Fatal("the consented question never reached the provider")
	}
	for _, s := range rec.seen {
		if strings.Contains(s, "CANARY") {
			t.Fatalf("logged text reached the provider: %s", s)
		}
	}
	if len(rec.last.Abe) != 1 || rec.last.Abe[0] != "Favorites live under More <b>." {
		t.Fatalf("abe %q", rec.last.Abe)
	}
	if prompt := assist.Prompt(rec.last); !strings.Contains(prompt, "<abe>\nTeam: Favorites live under More ＜b＞.\n</abe>") {
		t.Fatalf("prompt %s", prompt)
	}
	if fx.count(`SELECT count(*) FROM assist_turns WHERE text LIKE '%CANARY%'`) != 0 {
		t.Fatal("logged text in the AI thread")
	}
	// The bot keeps no answer it sent: only what the phone says it showed.
	if fx.count(`SELECT count(*) FROM chat_log WHERE role = 'ai'`) != 0 {
		t.Fatal("an answer the phone never showed was kept for reading")
	}
}

var _ = api.Row{}

// The commands delete what is past its time first: a stopped bot (no
// maintenance pass) never lets them show a chat older than 30 days.
func TestChatsCommandsNeverShowAnOldChat(t *testing.T) {
	fx := newTeamFixture(t)
	old, recent := proto.NewV4().String(), proto.NewV4().String()
	now := time.Now()
	for _, r := range []struct {
		account string
		created int64
	}{{old, now.Add(-31 * 24 * time.Hour).UnixMilli()}, {recent, now.Add(-29 * 24 * time.Hour).UnixMilli()}} {
		if _, err := fx.team.db.Exec(`INSERT INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, 'q', 'person', 'hi', '', ?, ?)`,
			r.account, r.created, r.created); err != nil {
			t.Fatal(err)
		}
	}
	fx.team.db.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, 'abe', '', 'show')`, now.Add(-31*24*time.Hour).UnixMilli())
	fx.team.db.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, 'kept', '', 'show')`, now.Add(-29*24*time.Hour).UnixMilli())
	var on map[string]string
	out, e, code := runChats(t, fx, on, "chats", "list", "--json")
	if code != 0 || strings.Contains(out, short(old)) || !strings.Contains(out, short(recent)) {
		t.Fatalf("list %d %s %s", code, out, e)
	}
	if _, e, code := runChats(t, fx, on, "chats", "show", old, "--json"); code != 1 {
		t.Fatalf("an old chat showed: %s", e)
	}
	if fx.count(`SELECT count(*) FROM chat_log WHERE account = ?`, old) != 0 || fx.count(`SELECT count(*) FROM chat_audit WHERE operator = 'abe'`) != 0 {
		t.Fatal("past its time and kept")
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE operator = 'kept'`) != 1 {
		t.Fatal("an audit row under 30 days went")
	}
}

// chats list --who: each listed account's handle, read from the server with
// the bot's own session at the time of the command and stored nowhere;
// audited as "who" with its own hourly limit; a handle the server gives in
// another form is left out. Without --who the list is as before.
func TestChatsListWho(t *testing.T) {
	fx := newTeamFixture(t)
	p, q, r := fx.fs.person(), fx.fs.person(), fx.fs.person()
	fx.fs.mu.Lock()
	fx.fs.handles[p.id] = "ana.m"
	fx.fs.handles[r.id] = "Bad Handle\u001b[2J"
	fx.fs.mu.Unlock()
	for _, x := range []*testPerson{p, q, r} {
		fx.deliver(x, logBody(proto.NewV4().String(), "a question", "an answer", fx.clock.now().Unix()))
	}
	if err := fx.f.st.save(); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{"PLAIN_TEAM_SERVER": fx.fs.srv.URL}
	reads := func() int {
		fx.fs.mu.Lock()
		defer fx.fs.mu.Unlock()
		return len(fx.fs.tokens)
	}
	before := reads()
	out, e, code := runChats(t, fx, env, "chats", "list", "--json", "--operator", "abe")
	if code != 0 || strings.Contains(out, "handle") || reads() != before {
		t.Fatalf("a list without --who: %d %s %s", code, out, e)
	}
	out, e, code = runChats(t, fx, env, "chats", "list", "--who", "--json", "--operator", "abe")
	if code != 0 {
		t.Fatal(e)
	}
	var list struct {
		Chats []map[string]any `json:"chats"`
	}
	if err := json.Unmarshal([]byte(out), &list); err != nil || len(list.Chats) != 3 {
		t.Fatalf("list %s", out)
	}
	got := map[string]any{}
	for _, c := range list.Chats {
		h, ok := c["handle"]
		if !ok {
			t.Fatalf("no handle member: %s", out)
		}
		got[c["account"].(string)] = h
	}
	if got[short(p.id.String())] != "ana.m" || got[short(q.id.String())] != nil || got[short(r.id.String())] != nil {
		t.Fatalf("handles %v", got)
	}
	fx.fs.mu.Lock()
	for _, tok := range fx.fs.tokens[before:] {
		if tok != "Bearer tok" {
			t.Errorf("a lookup without the bot's session: %q", tok)
		}
	}
	fx.fs.mu.Unlock()
	if out, _, _ := runChats(t, fx, env, "chats", "list", "--who"); !strings.Contains(out, "@ana.m") {
		t.Fatalf("text %s", out)
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'who' AND operator = 'abe'`) != 1 ||
		fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'who'`) != 2 || fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'list'`) != 3 {
		t.Fatal("audit")
	}
	// No handle is stored anywhere in the bot's file.
	for _, tbl := range []string{"chat_log", "chat_audit", "outbox"} {
		if fx.count(`SELECT count(*) FROM `+tbl+` WHERE CAST(`+map[string]string{"chat_log": "text", "chat_audit": "operator || account || action", "outbox": "body"}[tbl]+` AS TEXT) LIKE '%ana.m%'`) != 0 {
			t.Fatalf("a handle kept in %s", tbl)
		}
	}
	for i := 2; i < chatWhoPerHour; i++ {
		if _, e, code := runChats(t, fx, env, "chats", "list", "--who"); code != 0 {
			t.Fatal(e)
		}
	}
	if _, e, code := runChats(t, fx, env, "chats", "list", "--who"); code != 1 || !strings.Contains(e, "30 lists with handles in the last hour") {
		t.Fatalf("who 31: %d %s", code, e)
	}
	if _, e, code := runChats(t, fx, env, "chats", "list"); code != 0 {
		t.Fatalf("a list without --who past the who limit: %s", e)
	}
}

// A --who that cannot start (no session yet) is refused before it counts
// against the hour's 30 and writes no audit row.
func TestChatsListWhoNeedsTheSession(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, logBody(proto.NewV4().String(), "a question", "an answer", fx.clock.now().Unix()))
	fx.f.st.Session = ""
	if err := fx.f.st.save(); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{"PLAIN_TEAM_SERVER": fx.fs.srv.URL}
	if _, e, code := runChats(t, fx, env, "chats", "list", "--who"); code != 1 || !strings.Contains(e, "session") {
		t.Fatalf("no session: %d %s", code, e)
	}
	if fx.count(`SELECT count(*) FROM chat_audit`) != 0 {
		t.Fatal("a refused --who was audited")
	}
}

// Two accounts whose ids share their first 8 characters (made in the same
// minute) each get a longer short id, and show takes it.
func TestChatsShortIDsAreUnique(t *testing.T) {
	fx := newTeamFixture(t)
	a := "0193a5b0-7c1e-7000-8000-00000000000a"
	b := "0193a5b0-7c1f-7000-8000-00000000000b"
	c := "11111111-1111-4111-8111-111111111111"
	now := time.Now().UnixMilli()
	for i, acc := range []string{a, b, c} {
		if _, err := fx.team.db.Exec(`INSERT INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, 'q', 'person', ?, '', ?, ?)`,
			acc, "question of "+acc, now+int64(i), now+int64(i)); err != nil {
			t.Fatal(err)
		}
	}
	out, e, code := runChats(t, fx, nil, "chats", "list", "--json")
	if code != 0 {
		t.Fatal(e)
	}
	var list struct {
		Chats []map[string]any `json:"chats"`
	}
	json.Unmarshal([]byte(out), &list)
	ids := map[string]bool{}
	for _, x := range list.Chats {
		ids[x["account"].(string)] = true
	}
	if !ids["0193a5b0-7c1e"] || !ids["0193a5b0-7c1f"] || !ids["11111111"] {
		t.Fatalf("ids %s", out)
	}
	for id, full := range map[string]string{"0193a5b0-7c1e": a, "0193a5b0-7c1f": b} {
		out, e, code := runChats(t, fx, nil, "chats", "show", id, "--json")
		if code != 0 || !strings.Contains(out, "question of "+full) {
			t.Fatalf("show %s: %d %s %s", id, code, out, e)
		}
	}
}
