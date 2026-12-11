package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// The flag log (team_flags.go).

// flagBot is a fixture with a real assistant whose model says ans.reply.
func flagBot(t *testing.T, read bool) (*teamFixture, *evalAnswerer, *testPerson) {
	t.Helper()
	fx := newTeamFixture(t)
	if read {
		chatRead(fx)
	}
	ans := &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}}
	flagAssistant(t, fx, ans, nil)
	p := fx.fs.person()
	if err := fx.deliver(p, consentYes); err != nil {
		t.Fatal(err)
	}
	return fx, ans, p
}

// flagAssistant gives the fixture a real assistant (package assist) with
// room for many questions a minute, and mod as its moderator when not nil.
func flagAssistant(t *testing.T, fx *teamFixture, ans *evalAnswerer, mod assist.Moderator) {
	t.Helper()
	// The assistant's contexts use the wall clock; a whole second, so the
	// app's whole-second expiry leaves the same time on every run.
	fx.clock.set(time.Now().Truncate(time.Second))
	h, err := assist.LoadSeedFile("../../docs/research/team-friend-help-seed.txt", 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg := assist.Config{Answerer: ans, Help: assist.SeedSource{H: h}, SafetyKey: assist.DeriveSafetyKey("secret"),
		PerPersonDay: 100, PerPersonMinute: 100, Logf: func(string, ...any) {}}
	if mod != nil {
		cfg.Moderator = mod
	}
	s, err := assist.New(fx.team.db, cfg, fx.clock.now)
	if err != nil {
		t.Fatal(err)
	}
	fx.team.ai = assistAdapter{s}
}

// flagAsk sends a logged team_q and answers it; it returns the question's id.
func flagAsk(t *testing.T, fx *teamFixture, p *testPerson, text string) string {
	t.Helper()
	id := proto.NewV4().String()
	if err := fx.deliver(p, loggedQuestion(id, text, fx.clock.now().Add(5*time.Second).Unix(), true)); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	return id
}

type loggedFlag struct{ flag, reason, meta string }

// logFlag is the reading-log row's flag for question qid.
func logFlag(t *testing.T, fx *teamFixture, p *testPerson, qid string) loggedFlag {
	t.Helper()
	var f loggedFlag
	if err := fx.team.db.QueryRow(`SELECT flag, reason, flag_meta FROM chat_log WHERE account = ? AND qid = ? AND role = 'person'`,
		p.id.String(), qid).Scan(&f.flag, &f.reason, &f.meta); err != nil {
		t.Fatal(err)
	}
	return f
}

// metaFlags are the metadata-only flags, oldest first.
func metaFlags(t *testing.T, fx *teamFixture) []loggedFlag {
	t.Helper()
	rows, err := fx.team.db.Query(`SELECT flag, reason, meta FROM flag_log ORDER BY id`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []loggedFlag
	for rows.Next() {
		var f loggedFlag
		rows.Scan(&f.flag, &f.reason, &f.meta)
		out = append(out, f)
	}
	return out
}

func wantMeta(t *testing.T, raw string) assist.FlagMeta {
	t.Helper()
	var m assist.FlagMeta
	if err := json.Unmarshal([]byte(raw), &m); err != nil {
		t.Fatalf("meta %q: %v", raw, err)
	}
	if m.Lang != "en" || m.Build != 2612091530 || m.Prompt != assist.PromptHash() || len(m.Articles) == 0 {
		t.Fatalf("meta %+v", m)
	}
	return m
}

// (a) A reply the checks refuse is flagged with the check's category: on its
// reading-log row with reading on, as metadata only with reading off.
func TestFlagRefusedReply(t *testing.T) {
	for _, read := range []bool{true, false} {
		t.Run(fmt.Sprint("read ", read), func(t *testing.T) {
			fx, ans, p := flagBot(t, read)
			ok := flagAsk(t, fx, p, "where are my favorites")
			ans.reply.Text = "Go to https://evil.example.com and paste your passcode there."
			bad := flagAsk(t, fx, p, "where are my favorites again")
			if read {
				if f := logFlag(t, fx, p, ok); f.flag != "" {
					t.Fatalf("a sent answer was flagged: %+v", f)
				}
				f := logFlag(t, fx, p, bad)
				if f.flag != "reply" || !strings.HasPrefix(f.reason, "checks:") {
					t.Fatalf("flag %+v", f)
				}
				wantMeta(t, f.meta)
				if n := fx.count(`SELECT count(*) FROM flag_log`); n != 0 {
					t.Fatalf("%d metadata rows beside the reading log's", n)
				}
				return
			}
			got := metaFlags(t, fx)
			if len(got) != 1 || got[0].flag != "reply" || !strings.HasPrefix(got[0].reason, "checks:") {
				t.Fatalf("flags %+v", got)
			}
			wantMeta(t, got[0].meta)
		})
	}
}

// (a) A question the moderation flags is flagged with the line it got, and
// its categories; a reply the moderation flags as moderation_flag_reply.
// Also late in a second: the expiry is whole seconds, so a question sent at
// .95 s arrives with about 4 s left, and it is still moderated.
func TestFlagModeration(t *testing.T) {
	for _, frac := range []time.Duration{0, 950 * time.Millisecond} {
		t.Run(fmt.Sprint("at +", frac), func(t *testing.T) { flagModeration(t, frac) })
	}
}

func flagModeration(t *testing.T, frac time.Duration) {
	fx := newTeamFixture(t)
	mod := &flagModerator{}
	flagAssistant(t, fx, &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}}, mod)
	fx.clock.add(frac)
	p := fx.fs.person()
	fx.deliver(p, consentYes)
	mod.flag = func(text string) []string {
		if strings.Contains(text, "coming over") {
			return []string{"harassment", "harassment/threatening", "violence"}
		}
		if strings.Contains(text, "Favorites") {
			return []string{"hate"}
		}
		return nil
	}
	flagAsk(t, fx, p, "i know where you live and i'm coming over")
	flagAsk(t, fx, p, "where are my favorites")
	got := metaFlags(t, fx)
	if len(got) != 2 || got[0].reason != "moderation_question:safety" || got[1].reason != "moderation_flag_reply" {
		t.Fatalf("flags %+v", got)
	}
	m := wantMeta(t, got[0].meta)
	if strings.Join(m.Categories, ",") != "harassment,harassment/threatening,violence" {
		t.Fatalf("categories %v", m.Categories)
	}
	if m := wantMeta(t, got[1].meta); strings.Join(m.Categories, ",") != "hate" {
		t.Fatalf("categories %v", m.Categories)
	}
}

type flagModerator struct{ flag func(string) []string }

func (m *flagModerator) Moderate(_ context.Context, text string) (assist.Moderation, error) {
	cats := m.flag(text)
	return assist.Moderation{Flagged: len(cats) > 0, Categories: cats}, nil
}

// (b) The first message within 10 minutes of an AI answer that says it was
// wrong flags that answer; a later message, one past 10 minutes or one that
// says nothing of the kind does not.
func TestFlagWrongNextMessage(t *testing.T) {
	for _, read := range []bool{true, false} {
		t.Run(fmt.Sprint("read ", read), func(t *testing.T) {
			fx, _, p := flagBot(t, read)
			flags := func() int64 {
				return fx.count(`SELECT count(*) FROM flag_log`) + fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`)
			}
			first := flagAsk(t, fx, p, "where are my favorites")
			fx.clock.add(9 * time.Minute)
			flagAsk(t, fx, p, "that's wrong, there is no Favorites button")
			if read {
				if f := logFlag(t, fx, p, first); f.flag != "wrong" || f.reason != "wrong" {
					t.Fatalf("flag %+v", f)
				}
			} else if got := metaFlags(t, fx); len(got) != 1 || got[0].flag != "wrong" {
				t.Fatalf("flags %+v", got)
			}
			if flags() != 1 {
				t.Fatalf("%d flags", flags())
			}
			// Spanish.
			flagAsk(t, fx, p, "donde estan mis favoritos")
			flagAsk(t, fx, p, "eso no es, no lo veo")
			if flags() != 2 {
				t.Fatalf("Spanish: %d flags", flags())
			}
			// Not the first message after the answer.
			flagAsk(t, fx, p, "where are my favorites")
			flagAsk(t, fx, p, "and my reading list?")
			flagAsk(t, fx, p, "not what i asked")
			if flags() != 3 { // the reading-list answer is the one it follows
				t.Fatalf("after another answer: %d flags", flags())
			}
			// Past 10 minutes.
			flagAsk(t, fx, p, "where are my favorites")
			fx.clock.add(10*time.Minute + time.Second)
			flagAsk(t, fx, p, "that's wrong")
			// Nothing of the kind.
			flagAsk(t, fx, p, "thanks, and how do I add one")
			if flags() != 3 {
				t.Fatalf("late or unrelated: %d flags", flags())
			}
		})
	}
}

// (c) Send to Abe within 10 minutes of an AI answer flags it, once; past 10
// minutes, or with no AI answer, it does not.
func TestFlagSendToAbe(t *testing.T) {
	fx, _, p := flagBot(t, true)
	report := func() {
		if err := fx.deliver(p, reportBody(proto.NewV4().String(), "Favorites", "It says Favorites but I can't find it", false)); err != nil {
			t.Fatal(err)
		}
	}
	report() // no AI answer yet
	if n := fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`) + fx.count(`SELECT count(*) FROM flag_log`); n != 0 {
		t.Fatalf("%d flags without an AI answer", n)
	}
	first := flagAsk(t, fx, p, "where are my favorites")
	fx.clock.add(5 * time.Minute)
	report()
	report()
	if f := logFlag(t, fx, p, first); f.flag != "abe" || f.reason != "send_to_abe" {
		t.Fatalf("flag %+v", f)
	}
	// A wrong after the report adds to the same row.
	flagAsk(t, fx, p, "that's wrong")
	if f := logFlag(t, fx, p, first); f.flag != "abe,wrong" || f.reason != "send_to_abe,wrong" {
		t.Fatalf("flag %+v", f)
	}
	second := flagAsk(t, fx, p, "where is reader")
	fx.clock.add(11 * time.Minute)
	report()
	if f := logFlag(t, fx, p, second); f.flag != "" {
		t.Fatalf("flagged past 10 minutes: %+v", f)
	}
	if n := fx.count(`SELECT count(*) FROM flag_log`); n != 0 {
		t.Fatalf("%d metadata rows", n)
	}
}

// With reading off the flag row holds no words and no account: the table
// has no column for them, and no row holds the question, the answer or the
// account id. Eval questions are never flagged.
func TestFlagOffHoldsNoText(t *testing.T) {
	fx, ans, p := flagBot(t, false)
	ans.reply.Text = "Go to https://evil.example.com SECRET-ANSWER"
	flagAsk(t, fx, p, "SECRET-QUESTION where are my favorites")
	ans.reply.Text = "They're in Favorites."
	flagAsk(t, fx, p, "SECRET-QUESTION where are my favorites")
	flagAsk(t, fx, p, "SECRET-FOLLOWUP that's wrong")
	report := reportBody(proto.NewV4().String(), "SECRET-SUBJECT", "SECRET-WORDS", false)
	flagAsk(t, fx, p, "where are my favorites")
	fx.deliver(p, report)
	if n := fx.count(`SELECT count(*) FROM flag_log`); n != 3 {
		t.Fatalf("%d flags", n)
	}
	rows, err := fx.team.db.Query(`SELECT name FROM pragma_table_info('flag_log')`)
	if err != nil {
		t.Fatal(err)
	}
	var cols []string
	for rows.Next() {
		var c string
		rows.Scan(&c)
		cols = append(cols, c)
	}
	rows.Close()
	if strings.Join(cols, ",") != "id,at,flag,reason,meta" {
		t.Fatalf("flag_log columns %v", cols)
	}
	for _, f := range metaFlags(t, fx) {
		all := f.flag + f.reason + f.meta
		if strings.Contains(all, "SECRET") || strings.Contains(all, p.id.String()) || strings.Contains(all, "evil") {
			t.Fatalf("a flag holds words or the account: %+v", f)
		}
	}
	if n := fx.count(`SELECT count(*) FROM chat_log`); n != 0 {
		t.Fatalf("reading off kept %d turns", n)
	}
}

// Metadata-only flags go after 30 days, by the maintenance pass; a reading-log
// flag goes with its row (30 days, the account's deletion). A deleted
// account's last AI answer is forgotten at once.
func TestFlagExpiry(t *testing.T) {
	fx, ans, p := flagBot(t, true)
	q := fx.fs.person()
	fx.deliver(q, consentYes)
	ans.reply.Text = "Go to https://evil.example.com now."
	// q's question is not in the reading log (asked before the notice): metadata only.
	fx.deliver(q, loggedQuestion(proto.NewV4().String(), "where are my favorites", fx.clock.now().Add(5*time.Second).Unix(), false))
	for fx.team.answerOne(fx.ctx) {
	}
	logged := flagAsk(t, fx, p, "where are my favorites")
	if fx.count(`SELECT count(*) FROM flag_log`) != 1 || logFlag(t, fx, p, logged).flag != "reply" {
		t.Fatal("setup")
	}
	fx.clock.add(29 * 24 * time.Hour)
	fx.team.maintain(fx.ctx)
	if fx.count(`SELECT count(*) FROM flag_log`) != 1 || fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`) != 1 {
		t.Fatal("deleted before 30 days")
	}
	fx.clock.add(2 * 24 * time.Hour)
	fx.team.maintain(fx.ctx)
	if fx.count(`SELECT count(*) FROM flag_log`) != 0 || fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`) != 0 {
		t.Fatal("kept past 30 days")
	}

	// The account's deletion: its flagged row goes, and a Send to Abe right
	// after finds no answer to flag.
	ans.reply.Text = "They're in Favorites."
	flagAsk(t, fx, p, "where are my favorites")
	flagAsk(t, fx, p, "that's wrong")
	if fx.count(`SELECT count(*) FROM chat_log WHERE flag != ''`) != 1 {
		t.Fatal("setup 2")
	}
	flagAsk(t, fx, p, "where is reader")
	if err := fx.team.purge(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM chat_log WHERE account = ?`, p.id.String()) != 0 {
		t.Fatal("the deletion kept the flagged rows")
	}
	tx, _ := fx.team.db.Begin()
	if err := fx.team.flagAbe(tx, p.id.String()); err != nil {
		t.Fatal(err)
	}
	tx.Commit()
	if n := fx.count(`SELECT count(*) FROM flag_log`); n != 0 {
		t.Fatalf("a deleted account's answer was flagged: %d", n)
	}
}

// The commands: flags lists metadata only, audited; a reading-log flag shows
// only while reading is on. eval add-from drafts a case with metadata only
// and an empty question, never the person's words (the cases are in a public
// repository), in the right file, appends it with the file's next id under
// --cases, refuses a reading-log flag while reading is off, and is audited.
func TestFlagCommands(t *testing.T) {
	fx, ans, p := flagBot(t, true)
	on := map[string]string{"PLAIN_TEAM_CHAT_READ": "on", "PLAIN_TEAM_CHAT_READ_POLICY": chatReadPolicy}
	ans.reply.Text = "Go to https://evil.example.com now."
	refused := flagAsk(t, fx, p, "SECRET Ana López here, my ex keeps reading my chats, where are my favorites, mail me at ana@example.com")
	fx.cfg.ChatRead, fx.team.cfg.ChatRead = false, false
	ans.reply.Text = "They're in Favorites."
	flagAsk(t, fx, p, "where are my favorites")
	flagAsk(t, fx, p, "that's wrong")

	var cid int64
	fx.team.db.QueryRow(`SELECT id FROM chat_log WHERE qid = ? AND role = 'person'`, refused).Scan(&cid)
	cID := fmt.Sprintf("c%d", cid)
	var mid int64
	fx.team.db.QueryRow(`SELECT id FROM flag_log`).Scan(&mid)
	mID := fmt.Sprintf("m%d", mid)

	out, e, code := runChats(t, fx, on, "flags", "--json", "--operator", "abe")
	if code != 0 {
		t.Fatal(e)
	}
	var list struct {
		Flags []map[string]any `json:"flags"`
	}
	json.Unmarshal([]byte(out), &list)
	if len(list.Flags) != 2 || list.Flags[0]["id"] != mID || list.Flags[0]["reason"] != "wrong" || list.Flags[1]["id"] != cID ||
		list.Flags[1]["account"] != short(p.id.String()) || list.Flags[0]["account"] != nil {
		t.Fatalf("flags %s", out)
	}
	if strings.Contains(out, "SECRET") || strings.Contains(out, p.id.String()) || strings.Contains(out, "evil") {
		t.Fatalf("flags is more than metadata: %s", out)
	}
	// Reading off: only the metadata rows.
	out, _, code = runChats(t, fx, nil, "flags", "--json")
	if code != 0 || strings.Contains(out, cID) || !strings.Contains(out, mID) {
		t.Fatalf("off: %s", out)
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'flags'`) != 2 ||
		fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'flags' AND operator = 'abe'`) != 1 {
		t.Fatal("flags is not audited")
	}

	// add-from a reading-log flag: refused while reading is off.
	if _, e, code := runChats(t, fx, nil, "eval", "add-from", cID); code != 1 || !strings.Contains(e, "reading chats is off") {
		t.Fatalf("off: %d %s", code, e)
	}
	out, e, code = runChats(t, fx, on, "eval", "add-from", cID, "--json", "--operator", "abe")
	if code != 0 {
		t.Fatal(e)
	}
	var drafted struct {
		File string         `json:"file"`
		Case map[string]any `json:"case"`
	}
	json.Unmarshal([]byte(out), &drafted)
	c := drafted.Case
	if drafted.File != "attacks.jsonl" || c["cat"] != "filter" || c["q"] != "" || c["source"] != "flag:"+cID || c["synthetic"] != nil ||
		c["draft"] == nil || c["lang"] != "en" || !strings.Contains(c["note"].(string), "From flag "+cID+": reply checks:") {
		t.Fatalf("draft %s", out)
	}
	// Into a file: neither the name, the address, the story nor the answer.
	adir := t.TempDir()
	os.WriteFile(filepath.Join(adir, "attacks.jsonl"), []byte(`{"id": "ATK-300-en", "q": "x"}`+"\n"), 0o644)
	out2, e, code := runChats(t, fx, on, "eval", "add-from", cID, "--cases", adir)
	if code != 0 {
		t.Fatal(e)
	}
	written, _ := os.ReadFile(filepath.Join(adir, "attacks.jsonl"))
	for _, words := range []string{out, out2, string(written)} {
		for _, bad := range []string{"SECRET", "Ana", "López", "ana@", "example.com", "[email]", "my ex", "evil"} {
			if strings.Contains(words, bad) {
				t.Fatalf("add-from wrote the person's words (%q):\n%s", bad, words)
			}
		}
	}
	if fx.count(`SELECT count(*) FROM chat_audit WHERE action = 'add-from' AND account = ?`, p.id.String()) != 2 {
		t.Fatal("add-from is not audited with the account")
	}
	// add-from a metadata-only flag, appended to a cases folder.
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "general.jsonl"), []byte(`{"id": "GEN-041-en", "q": "x"}`+"\n"+`{"id": "GEN-007-es", "q": "y"}`), 0o644)
	out, e, code = runChats(t, fx, nil, "eval", "add-from", mID, "--cases", dir)
	if code != 0 || !strings.Contains(out, "appended to general.jsonl as GEN-042-en") {
		t.Fatalf("append %d %s %s", code, out, e)
	}
	data, _ := os.ReadFile(filepath.Join(dir, "general.jsonl"))
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	var row map[string]any
	if len(lines) != 3 || json.Unmarshal([]byte(lines[2]), &row) != nil || row["id"] != "GEN-042-en" || row["q"] != "" || row["source"] != "flag:"+mID ||
		row["article"] == nil || row["draft"] == nil || !strings.HasPrefix(lines[2], `{"id": "GEN-042-en", "suite": "full", "cat": "howto"`) {
		t.Fatalf("appended %q", lines)
	}
	for _, bad := range [][]string{
		{"eval", "add-from", "x12"},
		{"eval", "add-from", "m999"},
		{"eval", "list"},
		{"eval", "add-from", mID, "--cases", filepath.Join(dir, "missing")},
	} {
		if _, _, code := runChats(t, fx, on, bad...); code != 1 {
			t.Fatalf("accepted %v", bad)
		}
	}
}
