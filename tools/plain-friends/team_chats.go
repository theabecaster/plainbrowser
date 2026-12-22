package main

// The owner reads and answers every Plain Team chat (option A, owner,
// 2026-12-10; docs/research/team-assistant-next.md §3). Always on: no switch
// (lead ruling 2026-12-15).
//
//   - The notice comes first. The welcome says "I read this chat too, and I
//     might jump in" and carries "notice": 2 in its mark. New accounts get it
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
//     in chat_audit for 30 days (owner, 2026-12-15), with hourly limits and no bulk export.
//
// Off, nothing here runs: team_log bodies are dropped unread, team_q's
// "log" is ignored, the welcome carries no notice and no notice goes out,
// and the commands refuse. The app learns nothing new: it logs only after
// a notice it was sent, and the bot drops what it sends while off.

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

const (
	// chatNotice is the welcome's notice level that says Abe can read the chat.
	chatNotice = 2
	// chatLogDays is how long the reading log is kept (owner, 2026-12-10).
	chatLogDays = 30
	// chatAuditDays is how long the operator's audit is kept: 30 days, as the
	// reading log (owner, 2026-12-15, "cut to 30 days"), so the approved
	// reading-log sentence covers it.
	chatAuditDays = 30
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
	// chatWhoPerHour bounds lists with handles (--who), each at most
	// chatListMax lookups; chatWhoTimeout bounds one list's lookups.
	chatWhoPerHour = 30
	chatWhoTimeout = 8 * time.Second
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
	team["notice"] = chatNotice
	return mustJSON(map[string]any{"t": "text", "text": teamWelcome, "team": team})
}

// noteWelcomed records that account's welcome carries the notice, so no
// second one goes (unless that welcome is never sent: chatNotices).
func (t *Team) noteWelcomed(account proto.ID) error {
	_, err := t.db.Exec(`INSERT INTO chat_notice (account, key, at) VALUES (?, ?, ?) ON CONFLICT (account) DO NOTHING`,
		account.String(), "welcome-"+account.String(), t.ms())
	return err
}

// chatNotices queues the notice for known accounts that have not had it:
// those with a welcome row or that wrote, and those whose welcome with the
// notice was never sent (they wrote first, or it failed). At most
// chatNoticeBatch a pass; each account once.
func (t *Team) chatNotices() (int, error) {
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
	// AI is true when the answer shown was the model's own words (a cloud
	// answer the phone showed): it is kept as "ai", else "automatic".
	AI bool `json:"ai"`
}

// chatLogEntry is a team_log, checked.
type chatLogEntry struct {
	ID, Q, A, Place string
	At              int64 // unix ms
	AI              bool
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
	return chatLogEntry{ID: l.ID, Q: strings.TrimSpace(proto.Clean(*l.Q)), A: strings.TrimSpace(proto.Clean(*l.A)), Place: l.Place, At: at, AI: l.AI}, nil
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
	// The day's cap holds new questions; the answer to a question already kept
	// is always taken, so a kept question is never left without its answer.
	var kept int
	tx.QueryRow(`SELECT count(*) FROM chat_log WHERE account = ? AND qid = ? AND role = 'person'`, account, e.ID).Scan(&kept)
	if kept == 0 && t.overLogLimit(tx, account) {
		return skip("team_log: over the day's limit")
	}
	// The phone showed this answer (docs/privacy.md: "the answer shown"): it is
	// the only answer the log keeps; the bot never logs what it sends. One
	// shown again replaces the one before.
	if _, err := tx.Exec(`DELETE FROM chat_log WHERE account = ? AND qid = ? AND role IN ('ai', 'automatic')`, account, e.ID); err != nil {
		return t.fail(f, "team_log", err)
	}
	role := "automatic"
	if e.AI {
		role = "ai"
	}
	for _, r := range [][3]string{{"person", e.Q, ""}, {role, e.A, e.Place}} {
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
// notice); its answer joins it when the phone says it showed it (onLog). Eval questions
// are never kept.
func (t *Team) logQuestion(in *Incoming, q *teamQBody, eval bool) error {
	if eval || q.Log == nil || !*q.Log {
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
// past 30 days, the audit past 30 days and sent replies past a day go; with
// reading on, the next notices are queued.
func (t *Team) chatMaintain() error {
	if err := t.chatPrune(); err != nil {
		return err
	}
	_, err := t.chatNotices()
	return err
}

// chatPrune deletes what is past its time: the log past 30 days, the audit
// past 30 days, sent replies past a day. The maintenance pass runs it, and so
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
			what := map[string]string{"reply": "replies", "who": "lists with handles"}[action]
			if what == "" {
				what = action + "s"
			}
			return fmt.Errorf("%d %s in the last hour, the most allowed: try again later", perHour, what)
		}
	}
	_, err := tx.Exec(`INSERT INTO chat_audit (at, operator, account, action) VALUES (?, ?, ?, ?)`, t.ms(), operator, account, action)
	return err
}

func (t *Team) cmdChats(o *cliOut, c cliArgs) error {
	if len(c.pos) < 2 {
		return errors.New("chats list [--who] | show <account> | reply <account> --text <base64url> [--operator <name>]")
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
		return t.chatsList(o, operator, c.flags["who"] == "1")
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

// chatsList is metadata only: an id short enough to type, last activity,
// turns, whether a report exists; the newest chatListMax. With --who it
// also gives each account's handle, read from the server at once and kept
// nowhere (plain-team stores no handle), audited as "who" with its own
// hourly limit.
func (t *Team) chatsList(o *cliOut, operator string, who bool) error {
	// --who is checked before anything is counted: a lookup that cannot
	// start never uses one of the hour's 30.
	session := ""
	if who {
		if t.cfg.Server == "" {
			return errors.New("--who needs PLAIN_TEAM_SERVER (the service's own variable)")
		}
		st, err := loadStateDB(t.db, teamName)
		if err != nil {
			return err
		}
		if st.Session == "" {
			return errors.New("--who needs the bot's session: it has not signed in yet")
		}
		session = st.Session
	}
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := t.audit(tx, operator, "", "list", 0); err != nil {
		return err
	}
	if who {
		if err := t.audit(tx, operator, "", "who", chatWhoPerHour); err != nil {
			return err
		}
	}
	type row struct {
		account     string
		last, turns int64
		report      bool
	}
	rows, err := tx.Query(`SELECT account, max(created), count(*), EXISTS (SELECT 1 FROM reports r WHERE r.account = l.account)
		FROM chat_log l GROUP BY account ORDER BY max(created) DESC LIMIT ?`, chatListMax)
	if err != nil {
		return err
	}
	var listed []row
	for rows.Next() {
		var r row
		if err := rows.Scan(&r.account, &r.last, &r.turns, &r.report); err != nil {
			rows.Close()
			return err
		}
		listed = append(listed, r)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	ids, err := t.chatShortIDs(tx)
	if err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	var handles map[string]string
	if who {
		accounts := make([]string, len(listed))
		for i, r := range listed {
			accounts[i] = r.account
		}
		handles = t.lookupHandles(session, accounts)
	}
	list := []map[string]any{}
	var b strings.Builder
	for _, r := range listed {
		id := ids[r.account]
		item := map[string]any{"account": id, "last_at": msTime(r.last), "turns": r.turns, "report": r.report}
		shown := ""
		if who {
			if h, ok := handles[r.account]; ok && h != "" {
				item["handle"] = h
				shown = "\t@" + h
			} else {
				item["handle"] = nil
				shown = "\t-"
			}
		}
		list = append(list, item)
		fmt.Fprintf(&b, "%s%s\t%s\t%d turns\treport: %v\n", id, shown, msShow(r.last), r.turns, r.report)
	}
	o.emit(map[string]any{"ok": true, "chats": list}, b.String())
	return nil
}

// chatShortIDs gives every account with a kept chat the shortest start of
// its id, at least 8 characters, that no other kept chat shares, so the id
// list shows always names one chat (two accounts made in the same minute
// share their first 8).
func (t *Team) chatShortIDs(tx *sql.Tx) (map[string]string, error) {
	rows, err := tx.Query(`SELECT DISTINCT account FROM chat_log ORDER BY account`)
	if err != nil {
		return nil, err
	}
	var all []string
	for rows.Next() {
		var a string
		if err := rows.Scan(&a); err != nil {
			rows.Close()
			return nil, err
		}
		all = append(all, a)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	common := func(a, b string) int {
		n := 0
		for n < len(a) && n < len(b) && a[n] == b[n] {
			n++
		}
		return n
	}
	out := make(map[string]string, len(all))
	for i, a := range all {
		n := 0
		if i > 0 {
			n = common(a, all[i-1])
		}
		if i+1 < len(all) {
			n = max(n, common(a, all[i+1]))
		}
		out[a] = a[:min(len(a), max(8, n+1))]
	}
	return out, nil
}

// lookupHandles reads each account's handle from the server (its devices
// answer names it), with the bot's own session, at most 8 at a time and
// within chatWhoTimeout in all. An account it could not read, or one
// without a handle, is left out. Nothing is stored.
func (t *Team) lookupHandles(session string, accounts []string) map[string]string {
	c := &api.Client{Base: t.cfg.Server, Token: session, HTTP: &http.Client{Timeout: chatWhoTimeout}}
	ctx, cancel := context.WithTimeout(context.Background(), chatWhoTimeout)
	defer cancel()
	var mu sync.Mutex
	out := map[string]string{}
	sem := make(chan struct{}, 8)
	var wg sync.WaitGroup
	for _, a := range accounts {
		id, err := proto.ParseID(a)
		if err != nil {
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
			case <-ctx.Done():
				return
			}
			defer func() { <-sem }()
			d, err := c.Devices(ctx, id)
			if err != nil || d == nil || d.Deleted || d.AccountID != id || !reHandle.MatchString(d.Handle) {
				return
			}
			mu.Lock()
			out[a] = d.Handle
			mu.Unlock()
		}()
	}
	wg.Wait()
	return out
}

// reHandle is a handle as the server gives it: lowercase, no "@".
var reHandle = regexp.MustCompile(`^[a-z0-9._]{1,32}$`)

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
