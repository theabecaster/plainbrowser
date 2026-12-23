package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

const announceWords = "Plain is on the App Store 🎉 Thank you for testing it! Want new things first? Stay on TestFlight, there's nothing to do. " +
	"Prefer the regular version? It's a little behind TestFlight for now: https://apps.apple.com/app/id6839659861"

type announceOut struct {
	Recipients int            `json:"recipients"`
	Queued     int            `json:"queued"`
	DryRun     bool           `json:"dry_run"`
	LeftOut    announceSkips  `json:"left_out"`
	Delivery   map[string]int `json:"delivery"`
	Note       string         `json:"note"`
}

// welcomed makes n people whose welcome was sent at the fixture's time.
func (fx *teamFixture) welcomed(n int) []*testPerson {
	fx.t.Helper()
	var out []*testPerson
	for range n {
		p := fx.fs.person()
		if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
			fx.t.Fatal(err)
		}
		out = append(out, p)
	}
	fx.sendAll()
	return out
}

func (fx *teamFixture) sendAll() {
	fx.team.greetSent = nil
	fx.team.runOutbox(fx.ctx, fx.f)
}

func announceArgs(fx *teamFixture, id, text string, more ...string) []string {
	return append([]string{"announce", "--id", id, "--text", b64(text), "--welcomed-before", time.Now().UTC().Format(time.RFC3339), "--json"}, more...)
}

func announce(t *testing.T, fx *teamFixture, args []string) (announceOut, string, int) {
	t.Helper()
	out, e, code := runChats(t, fx, map[string]string{"PLAIN_TEAM_SERVER": fx.fs.srv.URL}, args...)
	var a announceOut
	if code == 0 {
		if err := json.Unmarshal([]byte(out), &a); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
	} else if out != "" {
		t.Fatalf("a refused command printed %s", out)
	}
	return a, out + e, code
}

// announced is how many announcements reached p.
func announced(t *testing.T, fx *teamFixture, p *testPerson) int {
	n := 0
	for _, e := range sentTo(t, fx.fs, p) {
		if e.body["text"] == announceWords {
			if mark(e.body) != `{"by":"owner","kind":"chat","v":1}` || e.class != "message" || e.notify != "normal" {
				t.Fatalf("the announcement %+v", e)
			}
			n++
		}
	}
	return n
}

func TestAnnounceReachesEachPersonOnce(t *testing.T) {
	fx := newTeamFixture(t)
	people := fx.welcomed(3)
	args := announceArgs(fx, "app-store", announceWords, "--expect", "3", "--operator", "abe")
	a, e, code := announce(t, fx, args)
	if code != 0 || a.Recipients != 3 || a.Queued != 3 || a.Delivery["pending"] != 3 {
		t.Fatalf("%d %+v %s", code, a, e)
	}
	for _, p := range people {
		if strings.Contains(e, p.id.String()) {
			t.Fatal("an account id in the output")
		}
	}
	// Run again before anything went, half-way, and after all of it.
	announce(t, fx, args)
	fx.team.greetSent = make([]time.Time, greetPerMinute-1)
	for i := range fx.team.greetSent {
		fx.team.greetSent[i] = fx.clock.now()
	}
	fx.team.runOutbox(fx.ctx, fx.f) // one goes
	if a, _, _ := announce(t, fx, args); a.Queued != 0 || a.Delivery["sent"] != 1 || a.Delivery["pending"] != 2 {
		t.Fatalf("half-way %+v", a)
	}
	fx.open() // a restart
	fx.sendAll()
	if a, _, code := announce(t, fx, args); code != 0 || a.Queued != 0 || a.Delivery["sent"] != 3 {
		t.Fatalf("after %+v", a)
	}
	// Days later the sent rows are still there: the day's prune is for replies.
	fx.clock.add(48 * time.Hour)
	if err := fx.team.chatMaintain(); err != nil {
		t.Fatal(err)
	}
	// And a deleted chat does not free the key.
	if err := fx.deliver(people[0], `{"t":"team_forget","v":1}`); err != nil {
		t.Fatal(err)
	}
	if a, e, code := announce(t, fx, args); code != 0 || a.Queued != 0 {
		t.Fatalf("days later %+v %s", a, e)
	}
	fx.sendAll()
	for _, p := range people {
		if n := announced(t, fx, p); n != 1 {
			t.Fatalf("%d announcements, want 1", n)
		}
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE operator = 'abe' AND account = '' AND action = 'announce app-store 3'`) != 1 {
		t.Fatal("audit")
	}
	// Another id is another announcement.
	if a, _, _ := announce(t, fx, announceArgs(fx, "app-store-2", "Second", "--expect", "3")); a.Queued != 3 || a.Delivery["sent"] != 0 {
		t.Fatalf("another id %+v", a)
	}
}

// An answer lost on the way is posted again under the same id.
func TestAnnounceLostAnswer(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.welcomed(1)[0]
	announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", "1"))
	fx.fs.mu.Lock()
	fx.fs.failNext = 1
	fx.fs.mu.Unlock()
	fx.sendAll()
	fx.open()
	fx.clock.add(time.Hour)
	fx.sendAll()
	if n := announced(t, fx, p); n != 1 || fx.count(`SELECT count(*) FROM outbox WHERE kind = 'announce' AND state = 'sent'`) != 1 {
		t.Fatalf("%d announcements", n)
	}
}

// Commands run at once, beside the sending bot, still give one each.
func TestAnnounceAtTheSameTime(t *testing.T) {
	fx := newTeamFixture(t)
	people := fx.welcomed(4)
	args := announceArgs(fx, "a", announceWords, "--expect", "4")
	var wg sync.WaitGroup
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, e, code := runChats(t, fx, map[string]string{"PLAIN_TEAM_SERVER": fx.fs.srv.URL}, slices.Clone(args)...); code != 0 {
				t.Error(e)
			}
		}()
	}
	for range 20 {
		fx.sendAll()
		time.Sleep(5 * time.Millisecond)
	}
	wg.Wait()
	fx.sendAll()
	for _, p := range people {
		if n := announced(t, fx, p); n != 1 {
			t.Fatalf("%d announcements, want 1", n)
		}
	}
}

func TestAnnounceLeavesOut(t *testing.T) {
	fx := newTeamFixture(t)
	ps := fx.welcomed(5)
	ok, deleted, review, signedOut, noChat := ps[0], ps[1], ps[2], ps[3], ps[4]
	// Known to the bot, but never welcomed; and one whose welcome waits.
	wrote, waiting := fx.fs.person(), fx.fs.person()
	fx.deliver(wrote, logBody(proto.NewV4().String(), "q", "a", fx.clock.now().Unix()))
	if err := fx.team.onGreet(fx.ctx, fx.f, waiting.id); err != nil {
		t.Fatal(err)
	}
	// Welcomed after the given time.
	late := fx.fs.person()
	if err := fx.team.enqueue(outboxRow{Key: "welcome-" + late.id.String(), Account: late.id, Kind: "welcome", Lane: laneGreet, Body: fx.team.welcomeBody()}); err != nil {
		t.Fatal(err)
	}
	fx.dm(late)
	fx.team.finish("welcome-"+late.id.String(), "sent", 1, "")
	fx.team.db.Exec(`UPDATE outbox SET done_at = ? WHERE account = ?`, time.Now().Add(time.Hour).UnixMilli(), late.id.String())

	fx.fs.mu.Lock()
	fx.fs.deleted[deleted.id] = true
	fx.fs.handles[review.id] = "plain.review"
	// The server keeps a signed-out device in the list.
	gone := slices.Clone(fx.fs.devs[signedOut.id])
	for i := range gone {
		gone[i].SignedOut, gone[i].Dormant = true, true
	}
	fx.fs.devs[signedOut.id] = gone
	fx.fs.mu.Unlock()
	fx.f.st.dropConv(proto.DMConversationID(fx.f.st.AccountID, noChat.id))
	if err := fx.f.st.save(); err != nil {
		t.Fatal(err)
	}
	a, e, code := announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", "1"))
	if code != 0 || a.Recipients != 1 || a.Queued != 1 || a.LeftOut != (announceSkips{Deleted: 1, SignedOut: 1, Review: 1, NoChat: 1}) {
		t.Fatalf("%d %+v %s", code, a, e)
	}
	if fx.count(`SELECT count(*) FROM outbox WHERE kind = 'announce' AND account = ?`, ok.id.String()) != 1 {
		t.Fatal("not the one recipient")
	}
	// A purged account is gone from the count, and nothing is held for it.
	if err := fx.team.onAccountDeleted(fx.ctx, fx.f, ok.id); err != nil {
		t.Fatal(err)
	}
	if a, _, _ := announce(t, fx, announceArgs(fx, "a", announceWords, "--dry-run")); a.Recipients != 0 {
		t.Fatalf("after the purge %+v", a)
	}
}

// An account the server does not answer for stops the command.
func TestAnnounceUnreadAccountStops(t *testing.T) {
	fx := newTeamFixture(t)
	ps := fx.welcomed(2)
	fx.fs.mu.Lock()
	delete(fx.fs.lists, ps[1].id)
	fx.fs.mu.Unlock()
	_, e, code := announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", "1"))
	if code != 1 || !strings.Contains(e, "did not answer for 1 accounts") || fx.count(`SELECT count(*) FROM outbox WHERE kind = 'announce'`) != 0 {
		t.Fatalf("%d %s", code, e)
	}
}

func TestAnnounceRefusals(t *testing.T) {
	fx := newTeamFixture(t)
	fx.welcomed(2)
	nothing := func(what string) {
		t.Helper()
		if fx.count(`SELECT count(*) FROM outbox WHERE kind = 'announce'`)+fx.count(`SELECT count(*) FROM team_meta WHERE k LIKE 'announce-%'`)+
			fx.count(`SELECT count(*) FROM chat_audit`) != 0 {
			t.Fatalf("%s wrote something", what)
		}
	}
	for want, args := range map[string][]string{
		"--expect <n> is required":  announceArgs(fx, "a", announceWords),
		"--expect says 3":           announceArgs(fx, "a", announceWords, "--expect", "3"),
		"--expect must be a number": announceArgs(fx, "a", announceWords, "--expect", "all"),
		"--id is":                   announceArgs(fx, "A_b", announceWords, "--expect", "2"),
		"has spaces":                announceArgs(fx, "a", announceWords+"\n", "--expect", "2"),
		"--text <base64url>":        {"announce", "--id", "a", "--welcomed-before", "2026-12-22T18:00:00Z", "--expect", "2"},
		"--welcomed-before must":    {"announce", "--id", "a", "--text", b64("x"), "--expect", "2"},
		"in the future":             {"announce", "--id", "a", "--text", b64("x"), "--expect", "2", "--welcomed-before", "2199-01-01T00:00:00Z"},
	} {
		if _, e, code := announce(t, fx, args); code != 1 || !strings.Contains(e, want) {
			t.Fatalf("%s: %d %s", want, code, e)
		}
		nothing(want)
	}
	a, e, code := announce(t, fx, announceArgs(fx, "a", announceWords, "--dry-run"))
	if code != 0 || !a.DryRun || a.Recipients != 2 || a.Queued != 0 || a.Note != announceBlocked {
		t.Fatalf("dry run %d %+v %s", code, a, e)
	}
	nothing("a dry run")

	// The first send fixes the id's text.
	if _, e, code := announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", strconv.Itoa(a.Recipients))); code != 0 {
		t.Fatal(e)
	}
	for _, more := range [][]string{{"--expect", "2"}, {"--dry-run"}} {
		if _, e, code := announce(t, fx, announceArgs(fx, "a", "Other words", more...)); code != 1 || !strings.Contains(e, "already sent with another text") {
			t.Fatalf("a second text: %d %s", code, e)
		}
	}
}

// Kept as the owner's turn only where a chat is kept, so the assistant sees
// it there as his words, and no chat is made for anybody else. No question
// comes of it.
func TestAnnounceAndTheKeptChat(t *testing.T) {
	fx := newTeamFixture(t)
	ps := fx.welcomed(2)
	fx.deliver(ps[0], logBody(proto.NewV4().String(), "a question", "an answer", fx.clock.now().Unix()))
	announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", "2"))
	announce(t, fx, announceArgs(fx, "a", announceWords, "--expect", "2"))
	fx.sendAll()
	if turns := chatTurns(t, fx, ps[0]); len(turns) != 3 || turns[2] != (chatTurn{"owner", announceWords}) {
		t.Fatalf("turns %+v", turns)
	}
	if fx.count(`SELECT count(*) FROM chat_log WHERE account = ?`, ps[1].id.String()) != 0 {
		t.Fatal("a chat was made")
	}
	if fx.count(`SELECT count(*) FROM questions`) != 0 || len(fx.ai.asked) != 0 {
		t.Fatal("a question was asked")
	}
}

// A dry run cannot write: no file is made, SQLite refuses a write by any
// command, and a forgotten value never swallows --dry-run.
func TestDryRunCannotWrite(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "none.db")
	var out, e strings.Builder
	if code := teamMain([]string{"announce", "--dry-run", "--db", missing}, &out, &e, func(string) string { return "" }); code == 0 {
		t.Fatal("a missing file opened")
	}
	if _, err := os.Stat(missing); !os.IsNotExist(err) {
		t.Fatal("a dry run made a file")
	}
	fx := newTeamFixture(t)
	p := fx.welcomed(1)[0]
	fx.deliver(p, logBody(proto.NewV4().String(), "q", "a", fx.clock.now().Unix()))
	if _, e, code := runChats(t, fx, nil, "chats", "reply", p.id.String(), "--text", b64("x"), "--dry-run"); code == 0 {
		t.Fatalf("a reply was written in a dry run: %s", e)
	}
	args := announceArgs(fx, "a", announceWords, "--expect", "1", "--operator", "--dry-run")
	if _, e, code := runChats(t, fx, map[string]string{"PLAIN_TEAM_SERVER": fx.fs.srv.URL}, args...); code != 64 || !strings.Contains(e, "--operator needs a value") {
		t.Fatalf("%d %s", code, e)
	}
	if fx.count(`SELECT count(*) FROM outbox WHERE kind IN ('announce', 'chat')`) != 0 {
		t.Fatal("something was written")
	}
}
