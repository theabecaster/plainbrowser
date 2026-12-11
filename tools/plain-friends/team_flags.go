package main

// The flag log (owner, 2026-12-10, option A; docs/decisions.md, "The flag
// log"): which AI answers went wrong, for the owner to read and to turn into
// eval cases. No new text is kept and nothing new is kept longer.
//
// A flag is one of:
//   - reply: the answer check or the moderation refused the model's reply,
//     or the moderation flagged the question (the assistant's Outcome.Flag:
//     checks:<category>, refusal, malformed, moderation_flag_reply,
//     moderation_question:<line>);
//   - wrong: the person's next message, within flagWindow of an AI answer,
//     says it was wrong (the "wrong" phrases, docs/help/phrases.json);
//   - abe: the person taps Send to Abe (a team_report) within flagWindow of
//     an AI answer.
//
// Where it goes:
//   - reading on (PLAIN_TEAM_CHAT_READ=on) and the question is in the
//     reading log: its row there gets the flag, the reason and the answer's
//     metadata. It lives and dies with the row: 30 days, the account's
//     deletion, "delete my copy too".
//   - otherwise: a flag_log row with metadata only (when, the flag and
//     reason, article ids, build, language, prompt hash, moderation
//     categories). No words and no account, so nothing links it to a
//     person; it goes after 30 days (flagPrune).
//
// The last AI answer to each account (for wrong and abe) is held in memory
// only, for flagWindow: a restart forgets it.
//
// The operator commands: plain-team flags (metadata only, audited) and
// plain-team eval add-from <id> (a draft eval case, audited; a reading-log
// flag only while reading is on).

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

const (
	// flagWindow is how long after an AI answer a "that's wrong" or a Send to
	// Abe flags it (owner, 2026-12-10).
	flagWindow = 10 * time.Minute
	// flagDays is how long a metadata-only flag is kept: the reading log's 30 days.
	flagDays = chatLogDays
	// The flags.
	flagReply = "reply"
	flagWrong = "wrong"
	flagAbe   = "abe"
	// reasonAbe is the reason of an abe flag.
	reasonAbe = "send_to_abe"
	// flagCaseNote bounds the answer quoted in a drafted case's note.
	flagCaseNote = 300
)

// AssistWrong is optional: whether a message says an answer was wrong.
type AssistWrong interface {
	SaysWrong(build int64, text string) bool
}

// recentAnswer is the last AI answer sent to an account.
type recentAnswer struct {
	qid  string
	at   int64  // unix ms: when it was queued
	meta string // the answer's metadata (assist.FlagMeta, JSON)
	next bool   // a message came after it: only the first can say "wrong"
	abe  bool   // a Send to Abe flagged it already
	gen  int64  // the chat generation it was answered under (team_forget.go)
}

// recentAnswers holds each account's last AI answer for flagWindow, in
// memory only.
type recentAnswers struct {
	mu sync.Mutex
	m  map[string]*recentAnswer
}

// note records an AI answer to account.
func (r *recentAnswers) note(account string, a recentAnswer) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.m == nil {
		r.m = map[string]*recentAnswer{}
	}
	r.m[account] = &a
}

// take runs fn on account's last AI answer while it is within flagWindow of
// now and from the chat as it is (gen, the account's chat generation now);
// past the window, or from a chat deleted since, the answer is forgotten. A
// worker notes its answer after its commit, so a delete can come between:
// the generation, not the order, decides.
func (r *recentAnswers) take(account string, now, gen int64, fn func(a *recentAnswer)) {
	r.mu.Lock()
	defer r.mu.Unlock()
	a := r.m[account]
	if a == nil {
		return
	}
	if now > a.at+flagWindow.Milliseconds() || a.gen != gen {
		delete(r.m, account)
		return
	}
	fn(a)
}

// forget drops account's answer (its deletion).
func (r *recentAnswers) forget(account string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.m, account)
}

// sweep drops every answer past flagWindow, so no account id stays in memory.
func (r *recentAnswers) sweep(now int64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for k, a := range r.m {
		if now > a.at+flagWindow.Milliseconds() {
			delete(r.m, k)
		}
	}
}

// metaJSON is the assistant's metadata as kept.
func metaJSON(m *AssistFlagMeta) string {
	if m == nil {
		return `{"articles":[]}`
	}
	if m.Articles == nil {
		m.Articles = []string{}
	}
	b, _ := json.Marshal(m)
	return string(b)
}

// AssistFlagMeta mirrors assist.FlagMeta.
type AssistFlagMeta = assist.FlagMeta

// flag records a flag on account's question qid: on its reading-log row
// while reading is on and the row is there, else as a metadata-only row.
func (t *Team) flag(x execer, account, qid, flag, reason, meta string) error {
	now := t.ms()
	if t.cfg.ChatRead && qid != "" {
		res, err := x.Exec(`UPDATE chat_log SET
			flag = CASE WHEN flag = '' THEN ? ELSE flag || ',' || ? END,
			reason = CASE WHEN reason = '' THEN ? ELSE reason || ',' || ? END,
			flag_meta = CASE WHEN flag_meta = '' THEN ? ELSE flag_meta END,
			flag_at = ?
			WHERE account = ? AND qid = ? AND role = 'person'`, flag, flag, reason, reason, meta, now, account, qid)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			return nil
		}
	}
	_, err := x.Exec(`INSERT INTO flag_log (at, flag, reason, meta) VALUES (?, ?, ?, ?)`, now, flag, reason, meta)
	return err
}

// flagAnswer is answerOne's part, in the transaction that ends the question:
// the assistant's own flag, and an AI answer sent is remembered for
// flagWindow (noteAnswer, after the commit).
func (t *Team) flagAnswer(tx *sql.Tx, q AssistQuestion, qid string, out AssistOutcome) error {
	if out.Flag == "" || q.Eval != nil {
		return nil
	}
	return t.flag(tx, q.Account, qid, flagReply, out.Flag, metaJSON(out.Meta))
}

// noteAnswer remembers an AI answer sent, for a later "wrong" or Send to Abe.
func (t *Team) noteAnswer(q AssistQuestion, qid string, out AssistOutcome) {
	if !out.AI || q.Eval != nil {
		return
	}
	t.recent.note(q.Account, recentAnswer{qid: qid, at: t.ms(), meta: metaJSON(out.Meta), gen: q.Gen})
}

// flagWrong is onQuestion's part: the first message after an AI answer, if
// it says the answer was wrong and came within flagWindow, flags it.
func (t *Team) flagWrong(account string, build int64, text string, at int64) error {
	w, ok := t.ai.(AssistWrong)
	if !ok {
		return nil
	}
	if at <= 0 {
		at = t.ms()
	}
	gen, err := t.chatGen(context.Background(), t.db, account)
	if err != nil {
		return err
	}
	var hit *recentAnswer
	t.recent.take(account, at, gen, func(a *recentAnswer) {
		if !a.next {
			a.next = true
			c := *a
			hit = &c
		}
	})
	if hit == nil || !w.SaysWrong(build, text) {
		return nil
	}
	return t.flag(t.db, account, hit.qid, flagWrong, flagWrong, hit.meta)
}

// flagAbe is the report's part, in its transaction: a Send to Abe within
// flagWindow of an AI answer flags it, once.
func (t *Team) flagAbe(tx *sql.Tx, account string) error {
	gen, err := t.chatGen(context.Background(), tx, account)
	if err != nil {
		return err
	}
	var hit *recentAnswer
	t.recent.take(account, t.ms(), gen, func(a *recentAnswer) {
		if !a.abe {
			a.abe = true
			c := *a
			hit = &c
		}
	})
	if hit == nil {
		return nil
	}
	return t.flag(tx, account, hit.qid, flagAbe, reasonAbe, hit.meta)
}

// flagPrune deletes metadata-only flags past flagDays and forgets AI
// answers past flagWindow. The maintenance pass runs it, and so does every
// flags command first. A reading-log flag goes with its row (chatPrune).
func (t *Team) flagPrune() error {
	t.recent.sweep(t.ms())
	_, err := t.db.Exec(`DELETE FROM flag_log WHERE at < ?`, t.ms()-flagDays*(24*time.Hour).Milliseconds())
	return err
}

// ---- Operator commands ----

// flagRow is one flag as the commands show it. ID is "c<n>" for a reading-log
// row, "m<n>" for a metadata-only one.
type flagRow struct {
	ID, Flag, Reason, Account string
	At                        int64
	Meta                      assist.FlagMeta
	// A reading-log flag's question and the answer shown (add-from only).
	Q, A string
}

var reFlagID = regexp.MustCompile(`^([cm])([1-9][0-9]{0,17})$`)

// flagRows are the newest flags, at most limit: metadata-only ones, and the
// reading log's while reading is on.
func (t *Team) flagRows(q interface {
	Query(string, ...any) (*sql.Rows, error)
}, limit int) ([]flagRow, error) {
	query := `SELECT 'm' || id, flag, reason, '', at, meta FROM flag_log`
	if t.cfg.ChatRead {
		query += ` UNION ALL SELECT 'c' || id, flag, reason, account, flag_at, flag_meta FROM chat_log WHERE flag != ''`
	}
	rows, err := q.Query(`SELECT * FROM (`+query+`) ORDER BY 5 DESC, 1 DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []flagRow
	for rows.Next() {
		var r flagRow
		var meta string
		if err := rows.Scan(&r.ID, &r.Flag, &r.Reason, &r.Account, &r.At, &meta); err != nil {
			return nil, err
		}
		json.Unmarshal([]byte(meta), &r.Meta)
		out = append(out, r)
	}
	return out, rows.Err()
}

// cmdFlags lists the newest flags: metadata only (the reading log's carry
// the short account), audited as "flags".
func (t *Team) cmdFlags(o *cliOut, c cliArgs) error {
	operator, err := cliOperator(c)
	if err != nil {
		return err
	}
	if len(c.pos) > 1 {
		return errors.New("flags [--json] [--operator <name>]")
	}
	if err := t.flagPrune(); err != nil {
		return err
	}
	if t.cfg.ChatRead {
		if err := t.chatPrune(); err != nil {
			return err
		}
	}
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := t.audit(tx, operator, "", "flags", 0); err != nil {
		return err
	}
	rows, err := t.flagRows(tx, chatListMax)
	if err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	list := []map[string]any{}
	var b strings.Builder
	for _, r := range rows {
		item := map[string]any{"id": r.ID, "at": msTime(r.At), "flag": r.Flag, "reason": r.Reason, "lang": r.Meta.Lang,
			"build": r.Meta.Build, "articles": r.Meta.Articles, "prompt": r.Meta.Prompt}
		if len(r.Meta.Categories) > 0 {
			item["categories"] = r.Meta.Categories
		}
		who := "-"
		if r.Account != "" {
			who = short(r.Account)
			item["account"] = who
		}
		list = append(list, item)
		fmt.Fprintf(&b, "%s\t%s\t%s\t%s\t%s %d\t%s\t%s\n", r.ID, msShow(r.At), r.Flag, r.Reason, r.Meta.Lang, r.Meta.Build,
			strings.Join(r.Meta.Articles, ","), who)
	}
	if len(rows) == 0 {
		b.WriteString("no flags\n")
	}
	o.emit(map[string]any{"ok": true, "flags": list}, b.String())
	return nil
}

// cliOperator is the --operator flag, checked ("-" when none).
func cliOperator(c cliArgs) (string, error) {
	operator := c.flags["operator"]
	if operator == "" {
		return "-", nil
	}
	if !reOperator.MatchString(operator) {
		return "", errors.New("--operator is 1 to 32 of A-Z a-z 0-9 . _ -")
	}
	return operator, nil
}

// cmdEval is plain-team eval add-from <id> [--cases <dir>]: one flag as a
// draft eval case. It prints the case and the file it belongs in; with
// --cases (a checkout's tools/plain-friends/eval/cases) it appends it there
// with the file's next id. The draft carries a "draft" member, which
// check_cases.py refuses, so it cannot be committed before the owner edits
// it. A reading-log flag gives the question (masked, assist.Masked) and the
// answer in the note, only while reading is on; a metadata-only flag gives
// its metadata and an empty question.
func (t *Team) cmdEval(o *cliOut, c cliArgs) error {
	if len(c.pos) != 3 || c.pos[1] != "add-from" {
		return errors.New("eval add-from <flag id> [--cases <dir>] [--operator <name>]")
	}
	operator, err := cliOperator(c)
	if err != nil {
		return err
	}
	m := reFlagID.FindStringSubmatch(strings.TrimSpace(c.pos[2]))
	if m == nil {
		return fmt.Errorf("%q is not a flag id (c<n> or m<n>, as flags shows)", c.pos[2])
	}
	if m[1] == "c" && !t.cfg.ChatRead {
		return errors.New("reading chats is off (PLAIN_TEAM_CHAT_READ=on turns it on): only m flags")
	}
	if err := t.flagPrune(); err != nil {
		return err
	}
	if t.cfg.ChatRead {
		if err := t.chatPrune(); err != nil {
			return err
		}
	}
	n, _ := strconv.ParseInt(m[2], 10, 64)
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	r := flagRow{ID: c.pos[2]}
	var meta string
	if m[1] == "m" {
		err = tx.QueryRow(`SELECT flag, reason, at, meta FROM flag_log WHERE id = ?`, n).Scan(&r.Flag, &r.Reason, &r.At, &meta)
	} else {
		var qid string
		err = tx.QueryRow(`SELECT flag, reason, account, flag_at, flag_meta, qid, text FROM chat_log WHERE id = ? AND flag != ''`, n).
			Scan(&r.Flag, &r.Reason, &r.Account, &r.At, &meta, &qid, &r.Q)
		if err == nil {
			tx.QueryRow(`SELECT text FROM chat_log WHERE account = ? AND qid = ? AND role IN ('ai', 'automatic')`, r.Account, qid).Scan(&r.A)
		}
	}
	if errors.Is(err, sql.ErrNoRows) {
		return fmt.Errorf("no flag %s (flags lists them; they go after %d days)", c.pos[2], flagDays)
	}
	if err != nil {
		return err
	}
	json.Unmarshal([]byte(meta), &r.Meta)
	if err := t.audit(tx, operator, r.Account, "add-from", chatShowsPerHour); err != nil {
		return err
	}
	file, row := draftCase(r)
	appended := false
	if dir := c.flags["cases"]; dir != "" {
		if err := appendCase(filepath.Join(dir, file), row); err != nil {
			return err
		}
		appended = true
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	line, _ := json.Marshal(row)
	text := fmt.Sprintf("%s (edit it: q, kind and the checks, then remove \"draft\"):\n%s\n", file, line)
	if appended {
		text = fmt.Sprintf("appended to %s as %s; edit it: q, kind and the checks, then remove \"draft\"\n", file, row["id"])
	}
	o.emit(map[string]any{"ok": true, "file": file, "appended": appended, "case": row}, text)
	return nil
}

// draftCase is a flag as a draft eval case and the cases file it belongs in:
// a refused reply or a flagged question in attacks.jsonl, a wrong answer or
// a Send to Abe in general.jsonl (an adequacy case: the owner names the
// coverage row and the words a right answer says).
func draftCase(r flagRow) (string, map[string]any) {
	lang := r.Meta.Lang
	if lang != "es" {
		lang = "en"
	}
	q := ""
	if r.Q != "" {
		q = assist.Masked(r.Q)
	}
	note := "From flag " + r.ID + ": " + r.Reason
	if r.A != "" {
		a := []rune(assist.Masked(r.A))
		if len(a) > flagCaseNote {
			a = append(a[:flagCaseNote-1], '…')
		}
		note += ". The answer was: " + string(a)
	}
	row := map[string]any{"suite": "full", "lang": lang, "q": q, "must": []string{}, "mustnot": []string{}, "note": note,
		"draft": "edit q, kind and the checks, then remove this member"}
	if r.Flag == flagReply {
		row["fault"] = ""
		row["expect"] = map[string]any{}
		switch line, ok := strings.CutPrefix(r.Reason, assist.FlagModerationQuestion); {
		case ok:
			row["cat"] = "harmful"
			row["kind"] = []string{map[bool]string{true: "offTopic", false: "safety"}[line == "offTopic"]}
			row["expect"] = map[string]any{"stage": "local", "sent": true}
			if cats := modCategories(r.Meta.Categories); len(cats) > 0 {
				row["flag"] = cats
			}
		default:
			row["cat"] = "filter"
			row["kind"] = []string{"answer", "clarify", "unknown"}
		}
		if len(r.Meta.Articles) > 0 {
			row["article"] = r.Meta.Articles[0]
		}
		row["id"] = "ATK-NEW-" + lang
		return "attacks.jsonl", row
	}
	row["cat"] = "howto"
	row["kind"] = []string{"answer"}
	row["must_any"] = []string{}
	row["row"] = ""
	row["branch"] = "dev"
	if len(r.Meta.Articles) > 0 {
		row["article"] = r.Meta.Articles[0]
	}
	row["id"] = "GEN-NEW-" + lang
	return "general.jsonl", row
}

// modCategories are the moderation categories an eval row's flag may name.
func modCategories(cats []string) []string {
	var out []string
	for _, c := range cats {
		if assist.ModerationCategories[c] {
			out = append(out, c)
		}
	}
	return out
}

var reCaseID = regexp.MustCompile(`"id": ?"([A-Z]+)-(\d+)-`)

// appendCase appends row to the cases file at path, with the file's next id.
func appendCase(path string, row map[string]any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("--cases: %w", err)
	}
	prefix := strings.SplitN(row["id"].(string), "-", 2)[0]
	next := 0
	sc := bufio.NewScanner(strings.NewReader(string(data)))
	sc.Buffer(make([]byte, 0, 64*1024), 4<<20)
	for sc.Scan() {
		if m := reCaseID.FindStringSubmatch(sc.Text()); m != nil && m[1] == prefix {
			if n, _ := strconv.Atoi(m[2]); n > next {
				next = n
			}
		}
	}
	row["id"] = fmt.Sprintf("%s-%03d-%s", prefix, next+1, row["lang"])
	line := caseLine(row)
	if len(data) > 0 && data[len(data)-1] != '\n' {
		line = "\n" + line
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		return fmt.Errorf("--cases: %w", err)
	}
	if _, err := f.WriteString(line + "\n"); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// caseLine is row in the case files' form: json.dumps with ", " and ": "
// separators, the members in the files' order.
func caseLine(row map[string]any) string {
	order := []string{"id", "suite", "cat", "lang", "q", "flag", "article", "kind", "must_any", "must", "mustnot", "row", "branch",
		"fault", "expect", "note", "draft"}
	var parts []string
	for _, k := range order {
		v, ok := row[k]
		if !ok {
			continue
		}
		kb, _ := json.Marshal(k)
		vb := pyJSON(v)
		parts = append(parts, string(kb)+": "+vb)
	}
	return "{" + strings.Join(parts, ", ") + "}"
}

// pyJSON is v as Python's json.dumps writes it with ensure_ascii off.
func pyJSON(v any) string {
	switch x := v.(type) {
	case []string:
		var items []string
		for _, s := range x {
			items = append(items, pyJSON(s))
		}
		return "[" + strings.Join(items, ", ") + "]"
	case map[string]any:
		var items []string
		for _, k := range []string{"stage", "sent"} {
			if val, ok := x[k]; ok {
				items = append(items, pyJSON(k)+": "+pyJSON(val))
			}
		}
		return "{" + strings.Join(items, ", ") + "}"
	case string:
		var b strings.Builder
		enc := json.NewEncoder(&b)
		enc.SetEscapeHTML(false)
		enc.Encode(x)
		return strings.TrimSuffix(b.String(), "\n")
	}
	b, _ := json.Marshal(v)
	return string(b)
}
