package main

// The owner reads and answers every Plain Team chat (option A, owner,
// 2026-12-10; docs/research/team-assistant-next.md §3), behind
// PLAIN_TEAM_CHAT_READ=on (off by default).
//
//   - The notice comes first. The welcome says "I can read this chat and may
//     answer myself" and carries "notice": 2 in its mark. New accounts get it
//     as their welcome; every account the bot already knows gets it once as
//     its own message (outbox key notice2-<account>). The app keeps nothing
//     for reading until that welcome's cell was on screen on that device,
//     and only questions asked after it.
//   - The reading log (chat_log): each question and the answer shown. With
//     AI consent the bot already has the question (team_q with "log": true)
//     and keeps it with the answer it sent; without, the app sends both as a
//     team_log body. Kept 30 days, deleted with the account, and when the
//     person deletes the chat (team_forget.go). Never read by
//     the assistant: only the owner's own replies reach the model, for an
//     account that consented, after that consent (answerOne, ownerTurns).
//   - The operator commands (plain-team chats list | show | reply), audited
//     in chat_audit for a year, with hourly limits and no bulk export.
//
// Off, nothing here runs: team_log bodies are dropped unread, team_q's
// "log" is ignored, the welcome carries no notice and no notice goes out,
// and the commands refuse. The app learns nothing new: it logs only after
// a notice it was sent, and the bot drops what it sends while off.

import (
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

const (
	// chatNotice is the welcome's notice level that says Abe can read the chat.
	chatNotice = 2
	// chatLogDays is how long the reading log is kept (owner, 2026-12-10).
	chatLogDays = 30
	// chatAuditDays is how long the operator's audit is kept.
	chatAuditDays = 365
	// chatAnswerMax bounds an answer the app logs (team_a answers are at most 1,000).
	chatAnswerMax = 2000
	// chatLogPerDay bounds what one account can add to the log in a day.
	chatLogPerDay = 400
	// The operator's limits: an hour's shows and replies, a list's rows, a
	// thread's turns.
	chatShowsPerHour   = 60
	chatRepliesPerHour = 30
	chatListMax        = 50
	chatShowMax        = 200
	// chatOwnerTurns is how many of the owner's replies a question carries to
	// the assistant (it keeps at most assist.MaxAbeTurns).
	chatOwnerTurns = 3
	// chatNoticeBatch is how many notices one maintenance pass queues (the
	// outbox sends welcomes at 20 a minute).
	chatNoticeBatch = 200
	// kindNotice2 is the outbox kind of the notice sent to a known account.
	kindNotice2 = "notice2"
)

// welcomeBody is the welcome (text and mark); with reading on, its mark says
// notice 2.
func (t *Team) welcomeBody() []byte {
	team := map[string]any{"v": 1, "by": "owner", "kind": "welcome"}
	if t.cfg.ChatRead {
		team["notice"] = chatNotice
	}
	return mustJSON(map[string]any{"t": "text", "text": teamWelcome, "team": team})
}

// noteWelcomed records that account's welcome carries the notice, so no
// second one goes (unless that welcome is never sent: chatNotices).
func (t *Team) noteWelcomed(account proto.ID) error {
	if !t.cfg.ChatRead {
		return nil
	}
	_, err := t.db.Exec(`INSERT INTO chat_notice (account, key, at) VALUES (?, ?, ?) ON CONFLICT (account) DO NOTHING`,
		account.String(), "welcome-"+account.String(), t.ms())
	return err
}

// chatNotices queues the notice for known accounts that have not had it:
// those with a welcome row or that wrote, and those whose welcome with the
// notice was never sent (they wrote first, or it failed). At most
// chatNoticeBatch a pass; each account once.
func (t *Team) chatNotices() (int, error) {
	if !t.cfg.ChatRead {
		return 0, nil
	}
	rows, err := t.db.Query(`SELECT a FROM (SELECT account a FROM outbox WHERE kind = 'welcome' UNION SELECT account FROM wrote)
		WHERE a NOT IN (SELECT account FROM chat_notice)
		UNION SELECT n.account FROM chat_notice n JOIN outbox o ON o.key = n.key
		WHERE n.key LIKE 'welcome-%' AND o.state IN ('skipped', 'failed')
		LIMIT ?`, chatNoticeBatch)
	if err != nil {
		return 0, err
	}
	var accounts []proto.ID
	for rows.Next() {
		var s string
		if rows.Scan(&s) == nil {
			if id, err := proto.ParseID(s); err == nil {
				accounts = append(accounts, id)
			}
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, err
	}
	tx, err := t.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	body := t.welcomeBody()
	for _, a := range accounts {
		key := kindNotice2 + "-" + a.String()
		if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
			VALUES (?, ?, ?, '', ?, ?, ?, 'pending', ?, 0, ?) ON CONFLICT (key) DO NOTHING`,
			key, proto.NewV7(t.now()).String(), a.String(), kindNotice2, laneGreet, body, t.ms(), time.Now().UnixMilli()); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(`INSERT INTO chat_notice (account, key, at) VALUES (?, ?, ?)
			ON CONFLICT (account) DO UPDATE SET key = excluded.key, at = excluded.at`, a.String(), key, t.ms()); err != nil {
			return 0, err
		}
	}
	return len(accounts), tx.Commit()
}

// ---- The reading log ----

type teamLogBody struct {
	V     *int64  `json:"v"`
	ID    string  `json:"id"`
	Q     *string `json:"q"`
	A     *string `json:"a"`
	Place string  `json:"place"`
	At    *int64  `json:"at"` // unix seconds: when the question was asked
}

// chatLogEntry is a team_log, checked.
type chatLogEntry struct {
	ID, Q, A, Place string
	At              int64 // unix ms
}

// parseLog checks a team_log: every member bounded, the time within the
// log's lifetime.
func parseLog(raw []byte, now time.Time) (chatLogEntry, error) {
	var l teamLogBody
	if err := json.Unmarshal(raw, &l); err != nil {
		return chatLogEntry{}, err
	}
	var e chatLogEntry
	switch {
	case l.V == nil || *l.V != 1:
		return e, errors.New("v")
	case !isUUID(l.ID):
		return e, errors.New("id")
	case l.Q == nil || scalars(strings.TrimSpace(proto.Clean(*l.Q))) < 1 || scalars(proto.Clean(*l.Q)) > questionMax:
		return e, errors.New("q")
	case l.A == nil || scalars(strings.TrimSpace(proto.Clean(*l.A))) < 1 || scalars(proto.Clean(*l.A)) > chatAnswerMax:
		return e, errors.New("a")
	case l.Place != "" && !validPlace(l.Place):
		return e, errors.New("place")
	case l.At == nil || *l.At <= 0 || *l.At > now.Add(24*time.Hour).Unix() || *l.At < now.Add(-chatLogDays*24*time.Hour).Unix():
		return e, errors.New("at")
	}
	at := min(*l.At*1000, now.UnixMilli())
	return chatLogEntry{ID: l.ID, Q: strings.TrimSpace(proto.Clean(*l.Q)), A: strings.TrimSpace(proto.Clean(*l.A)), Place: l.Place, At: at}, nil
}

// overLogLimit reports whether account has added chatLogPerDay turns in the
// last day.
func (t *Team) overLogLimit(q interface {
	QueryRow(string, ...any) *sql.Row
}, account string) bool {
	var n int64
	q.QueryRow(`SELECT count(*) FROM chat_log WHERE account = ? AND created > ?`, account, t.ms()-(24*time.Hour).Milliseconds()).Scan(&n)
	return n >= chatLogPerDay
}

// onLog keeps a team_log: a question answered on the phone and the answer it
// showed. Off: dropped unread.
func (t *Team) onLog(f *Friend, in *Incoming) error {
	if !t.cfg.ChatRead {
		return nil
	}
	e, err := parseLog(in.Raw, t.now())
	if err != nil {
		return skip("team_log: malformed " + err.Error())
	}
	account := in.Header.SenderAccount.String()
	tx, err := t.db.Begin()
	if err != nil {
		return t.fail(f, "team_log", err)
	}
	defer tx.Rollback()
	if t.overLogLimit(tx, account) {
		return skip("team_log: over the day's limit")
	}
	// The phone showed this answer: it replaces one the bot queued that came
	// too late to show (kept when it was queued, logAnswer).
	if _, err := tx.Exec(`DELETE FROM chat_log WHERE account = ? AND qid = ? AND role IN ('ai', 'automatic')`, account, e.ID); err != nil {
		return t.fail(f, "team_log", err)
	}
	for _, r := range [][3]string{{"person", e.Q, ""}, {"automatic", e.A, e.Place}} {
		// A question already kept (the bot had it, or the row came again) stays as it is.
		if _, err := tx.Exec(`INSERT OR IGNORE INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			account, e.ID, r[0], r[1], r[2], e.At, t.ms()); err != nil {
			return t.fail(f, "team_log", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return t.fail(f, "team_log", err)
	}
	return nil
}

// logQuestion keeps a team_q sent with "log": true (the device showed the
// notice); its answer joins it when it is sent (logAnswer). Eval questions
// are never kept.
func (t *Team) logQuestion(in *Incoming, q *teamQBody, eval bool) error {
	if !t.cfg.ChatRead || eval || q.Log == nil || !*q.Log {
		return nil
	}
	account := in.Header.SenderAccount.String()
	if t.overLogLimit(t.db, account) {
		return nil
	}
	at := in.Row.At
	if at <= 0 {
		at = t.ms()
	}
	_, err := t.db.Exec(`INSERT OR IGNORE INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, ?, 'person', ?, '', ?, ?)`,
		account, q.ID, strings.TrimSpace(proto.Clean(*q.Text)), at, t.ms())
	return err
}

// logAnswer keeps the answer the bot sent to a question it keeps, in the
// transaction that queues it: "ai" for the model's own words, "automatic"
// for a fixed line. Not when the phone already said what it showed instead.
func (t *Team) logAnswer(tx *sql.Tx, account, qid, text, place string, ai bool) error {
	if !t.cfg.ChatRead {
		return nil
	}
	role := "automatic"
	if ai {
		role = "ai"
	}
	_, err := tx.Exec(`INSERT OR IGNORE INTO chat_log (account, qid, role, text, place, at, created)
		SELECT ?, ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM chat_log WHERE account = ? AND qid = ? AND role = 'person')
		AND NOT EXISTS (SELECT 1 FROM chat_log WHERE account = ? AND qid = ? AND role IN ('ai', 'automatic'))`,
		account, qid, role, text, place, t.ms(), t.ms(), account, qid, account, qid)
	return err
}

// ownerTurns are the owner's own replies to account the assistant may see:
// written at or after the consent the question was asked under (epoch, unix
// ms), in the last day, the newest chatOwnerTurns, oldest first. Only past
// the assistant's consent check do they reach a provider.
func (t *Team) ownerTurns(account string, epoch int64) []string {
	rows, err := t.db.Query(`SELECT text FROM chat_log WHERE account = ? AND role = 'owner' AND at >= ? AND created > ?
		ORDER BY id DESC LIMIT ?`, account, epoch, t.ms()-(24*time.Hour).Milliseconds(), chatOwnerTurns)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var newest []string
	for rows.Next() {
		var s string
		if rows.Scan(&s) == nil {
			newest = append(newest, s)
		}
	}
	out := make([]string, 0, len(newest))
	for i := len(newest) - 1; i >= 0; i-- {
		out = append(out, newest[i])
	}
	return out
}

// chatMaintain is the reading log's part of the maintenance pass: the log
// past 30 days, the audit past a year and sent replies past a day go; with
// reading on, the next notices are queued.
func (t *Team) chatMaintain() error {
	if err := t.chatPrune(); err != nil {
		return err
	}
	_, err := t.chatNotices()
	return err
}

// chatPrune deletes what is past its time: the log past 30 days, the audit
// past a year, sent replies past a day. The maintenance pass runs it, and so
// does every chats command first, so a stopped bot never shows an old chat.
func (t *Team) chatPrune() error {
	now := t.ms()
	day := (24 * time.Hour).Milliseconds()
	for _, s := range []struct {
		q   string
		arg int64
	}{
		{`DELETE FROM chat_log WHERE created < ?`, now - chatLogDays*day},
		{`DELETE FROM chat_audit WHERE at < ?`, now - chatAuditDays*day},
		{`DELETE FROM outbox WHERE kind = 'chat' AND state != 'pending' AND done_at < ?`, now - day},
	} {
		if _, err := t.db.Exec(s.q, s.arg); err != nil {
			return err
		}
	}
	return nil
}

// purgeChats is the reading log's part of an account's purge, in its
// transaction: the log and the notice go; the audit keeps its rows without
// the account.
func purgeChats(tx *sql.Tx, account string) error {
	for _, q := range []string{
		`DELETE FROM chat_log WHERE account = ?`,
		`DELETE FROM chat_notice WHERE account = ?`,
		`UPDATE chat_audit SET account = '' WHERE account = ?`,
	} {
		if _, err := tx.Exec(q, account); err != nil {
			return err
		}
	}
	return nil
}

// chatHeldAccounts is the reading log's part of heldAccounts' query.
const chatHeldAccounts = ` UNION SELECT account FROM chat_log UNION SELECT account FROM chat_notice
	UNION SELECT account FROM chat_audit WHERE account != ''`

// ---- Operator commands ----

var reOperator = regexp.MustCompile(`^[A-Za-z0-9._-]{1,32}$`)

// short is an account's short id in a list: its first 8 characters.
func short(account string) string {
	if len(account) < 8 {
		return account
	}
	return account[:8]
}

// chatAccount finds the account a command names: a full id, or a short one
// that matches exactly one kept chat.
func (t *Team) chatAccount(arg string) (string, error) {
	arg = strings.ToLower(strings.TrimSpace(arg))
	if isUUID(arg) {
		return arg, nil
	}
	if len(arg) < 8 || strings.Trim(arg, "0123456789abcdef-") != "" {
		return "", fmt.Errorf("%q is not an account (its id, or the short id chats list shows)", arg)
	}
	rows, err := t.db.Query(`SELECT DISTINCT account FROM chat_log WHERE substr(account, 1, ?) = ? LIMIT 2`, len(arg), arg)
	if err != nil {
		return "", err
	}
	defer rows.Close()
	var found []string
	for rows.Next() {
		var s string
		if rows.Scan(&s) == nil {
			found = append(found, s)
		}
	}
	switch len(found) {
	case 0:
		return "", fmt.Errorf("no chat kept for %s", arg)
	case 1:
		return found[0], nil
	}
	return "", fmt.Errorf("%s matches more than one account: use the full id", arg)
}

// audit records an operator action (in tx), refusing it past the hour's
// limit for its kind (0: none).
func (t *Team) audit(tx *sql.Tx, operator, account, action string, perHour int64) error {
	if perHour > 0 {
		var n int64
		if err := tx.QueryRow(`SELECT count(*) FROM chat_audit WHERE action = ? AND at > ?`, action,
			t.ms()-time.Hour.Milliseconds()).Scan(&n); err != nil {
			return err
		}
		if n >= perHour {
			return fmt.Errorf("%d %ss in the last hour, the most allowed: try again later", perHour, action)
		}
	}
	_, err := tx.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, ?, ?, ?)`, t.ms(), operator, account, action)
	return err
}

func (t *Team) cmdChats(o *cliOut, c cliArgs) error {
	if len(c.pos) < 2 {
		return errors.New("chats list | show <account> | reply <account> --text <base64url> [--operator <name>]")
	}
	if !t.cfg.ChatRead {
		return errors.New("reading chats is off (PLAIN_TEAM_CHAT_READ=on turns it on)")
	}
	if err := t.chatPrune(); err != nil {
		return err
	}
	operator := c.flags["operator"]
	if operator == "" {
		operator = "-"
	} else if !reOperator.MatchString(operator) {
		return errors.New("--operator is 1 to 32 of A-Z a-z 0-9 . _ -")
	}
	account := func() (string, error) {
		if len(c.pos) < 3 {
			return "", errors.New("which account? (its id, or the short id chats list shows)")
		}
		return t.chatAccount(c.pos[2])
	}
	switch c.pos[1] {
	case "list":
		return t.chatsList(o, operator)
	case "show":
		a, err := account()
		if err != nil {
			return err
		}
		return t.chatsShow(o, operator, a)
	case "reply":
		a, err := account()
		if err != nil {
			return err
		}
		return t.chatsReply(o, operator, a, c.flags["text"])
	}
	return fmt.Errorf("unknown chats command %q", c.pos[1])
}

// chatsList is metadata only: short id, last activity, turns, whether a
// report exists; the newest chatListMax.
func (t *Team) chatsList(o *cliOut, operator string) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := t.audit(tx, operator, "", "list", 0); err != nil {
		return err
	}
	rows, err := tx.Query(`SELECT account, max(created), count(*), EXISTS (SELECT 1 FROM reports r WHERE r.account = l.account)
		FROM chat_log l GROUP BY account ORDER BY max(created) DESC LIMIT ?`, chatListMax)
	if err != nil {
		return err
	}
	list := []map[string]any{}
	var b strings.Builder
	for rows.Next() {
		var a string
		var last, turns int64
		var report bool
		if err := rows.Scan(&a, &last, &turns, &report); err != nil {
			rows.Close()
			return err
		}
		list = append(list, map[string]any{"account": short(a), "last_at": msTime(last), "turns": turns, "report": report})
		fmt.Fprintf(&b, "%s\t%s\t%d turns\treport: %v\n", short(a), msShow(last), turns, report)
	}
	rows.Close()
	if err := tx.Commit(); err != nil {
		return err
	}
	o.emit(map[string]any{"ok": true, "chats": list}, b.String())
	return nil
}

// chatsShow is one account's kept chat, its newest chatShowMax turns,
// oldest first.
func (t *Team) chatsShow(o *cliOut, operator, account string) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := t.audit(tx, operator, account, "show", chatShowsPerHour); err != nil {
		return err
	}
	rows, err := tx.Query(`SELECT role, text, place, at FROM (SELECT id, role, text, place, at FROM chat_log WHERE account = ?
		ORDER BY at DESC, id DESC LIMIT ?) ORDER BY at, id`, account, chatShowMax+1)
	if err != nil {
		return err
	}
	turns := []map[string]any{}
	var b strings.Builder
	for rows.Next() {
		var role, text, place string
		var at int64
		if err := rows.Scan(&role, &text, &place, &at); err != nil {
			rows.Close()
			return err
		}
		turns = append(turns, map[string]any{"role": role, "text": safe(text), "place": place, "at": msTime(at)})
	}
	rows.Close()
	if len(turns) == 0 {
		return fmt.Errorf("no chat kept for %s", account)
	}
	more := len(turns) > chatShowMax
	if more {
		turns = turns[1:]
	}
	for _, x := range turns {
		fmt.Fprintf(&b, "%s %s: %s\n", *x["at"].(*string), x["role"], x["text"])
	}
	var report bool
	tx.QueryRow(`SELECT EXISTS (SELECT 1 FROM reports WHERE account = ?)`, account).Scan(&report)
	if err := tx.Commit(); err != nil {
		return err
	}
	o.emit(map[string]any{"ok": true, "account": account, "report": report, "more": more, "turns": turns},
		fmt.Sprintf("Chat with %s (report: %v)\n%s", account, report, b.String()))
	return nil
}

// chatsReply queues the owner's words in the person's chat: a text marked
// `by: owner, kind: chat` (no byline in the app), sent with the push of any
// friend's message, and kept in the log as an owner turn.
func (t *Team) chatsReply(o *cliOut, operator, account, raw string) error {
	if raw == "" {
		return errors.New("--text <base64url> is required")
	}
	b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(raw, "="))
	if err != nil {
		return errors.New("--text must be base64url")
	}
	if !utf8.Valid(b) {
		return errors.New("--text is not valid UTF-8")
	}
	text := strings.TrimSpace(proto.Clean(norm.NFC.String(string(b))))
	if scalars(text) < 1 || scalars(text) > 4000 {
		return errors.New("the reply must be 1 to 4,000 characters")
	}
	id, err := proto.ParseID(account)
	if err != nil {
		return err
	}
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var kept int64
	tx.QueryRow(`SELECT count(*) FROM chat_log WHERE account = ?`, account).Scan(&kept)
	if kept == 0 {
		return fmt.Errorf("no chat kept for %s", account)
	}
	if err := t.audit(tx, operator, account, "reply", chatRepliesPerHour); err != nil {
		return err
	}
	res, err := tx.Exec(`INSERT INTO chat_log (account, qid, role, text, place, at, created) VALUES (?, '', 'owner', ?, '', ?, ?)`,
		account, text, t.ms(), t.ms())
	if err != nil {
		return err
	}
	n, _ := res.LastInsertId()
	key := fmt.Sprintf("chat-%d", n)
	body := ownerChatBody(text)
	if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, '', 'chat', ?, ?, 'pending', ?, 0, ?)`, key, proto.NewV7(t.now()).String(), id.String(), laneNow, body,
		t.ms(), time.Now().UnixMilli()); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	accepted := t.replicated(time.Now())
	text2 := fmt.Sprintf("accepted: the reply to %s is saved and goes out with the bot's next pass (%s)\n", short(account), key)
	if !accepted {
		text2 = fmt.Sprintf("queued, not yet in the replica: the reply to %s is saved here and goes once the replica has it (%s); do not send it again\n",
			short(account), key)
	}
	o.emit(map[string]any{"ok": true, "accepted": accepted, "queued": true, "account": account, "outbox": key}, text2)
	return nil
}

// answerKind reports whether a team_a may carry kind: only the assistant's
// own kinds, so no answer ever names the owner's (chat, reply, welcome).
func answerKind(kind string) bool {
	// A device ask (device.go): the service gives it only to a build that
	// said it can show the card (team_q "can").
	if kind == assist.KindDevice {
		return true
	}
	for _, k := range assist.Kinds {
		if k == kind {
			return true
		}
	}
	return false
}

// ownerChatBody is the owner's reply in a chat. The mark is built here
// only: no model output and no client body ever writes it.
func ownerChatBody(text string) []byte {
	return mustJSON(map[string]any{"t": "text", "text": text, "team": map[string]any{"v": 1, "by": "owner", "kind": "chat"}})
}
