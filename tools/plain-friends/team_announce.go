package main

// plain-team announce: one message from the team to everybody who has the
// Plain Team chat (docs/moderation-cli.md, "One message to everybody").
//
//   - Who: every account whose welcome was sent before --welcomed-before and
//     whose DM the bot still holds. Left out: a deleted account, one with no
//     device signed in, and the review accounts (known by their reserved
//     handles, read from the server as `chats list --who` does). A block is
//     never told to the blocked side, so the bot cannot count one: the server
//     drops the message for that person.
//   - Once: the outbox key is announce-<id>-<account>, written with the text's
//     hash and the audit row in one transaction. Its kind is its own, so
//     neither the day's prune of sent replies nor a deleted chat
//     (team_forget.go) frees the key.
//   - It is the owner's chat text (ownerChatBody) in the welcomes' lane, so an
//     answer someone waits for always goes first.
//   - Output, errors and the audit hold counts only: no account, no handle.

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

const (
	// kindAnnounce is the outbox kind of an announcement.
	kindAnnounce = "announce"
	// announceTimeout bounds the reads of every account from the server.
	announceTimeout = 2 * time.Minute
	// announceBlocked is said with the count: the bot is never told of a block.
	announceBlocked = "people who blocked Plain Team are counted but get nothing"
)

// reAnnounceID is an announcement's id. No "_", "%" or capitals: it is part of a key.
var reAnnounceID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,39}$`)

// reviewHandles are the reserved handles of App Review's accounts
// (server/internal/ops/review.go).
var reviewHandles = []string{reviewHandle, "plain.team"}

// announceSkips counts the accounts left out, by reason.
type announceSkips struct {
	Deleted   int `json:"deleted"`
	SignedOut int `json:"signed_out"`
	Review    int `json:"review"`
	NoChat    int `json:"no_chat"`
}

func (t *Team) cmdAnnounce(o *cliOut, c cliArgs) error {
	id, dry := c.flags["id"], c.flags["dry-run"] == "1"
	if len(c.pos) != 1 {
		return errors.New("announce --id <slug> --text <base64url> --welcomed-before <RFC3339> --dry-run | --expect <n> [--operator <name>]")
	}
	if !reAnnounceID.MatchString(id) {
		return errors.New("--id is 1 to 40 of a-z 0-9 -")
	}
	text, err := announceText(c.flags["text"])
	if err != nil {
		return err
	}
	before, err := time.Parse(time.RFC3339, c.flags["welcomed-before"])
	if err != nil {
		return errors.New("--welcomed-before must be a time like 2026-12-22T18:00:00Z")
	}
	if before.After(t.now()) {
		return errors.New("--welcomed-before is in the future")
	}
	expect := -1
	if raw, ok := c.flags["expect"]; ok {
		if expect, err = strconv.Atoi(raw); err != nil || expect < 0 {
			return errors.New("--expect must be a number")
		}
	}
	if !dry && expect < 0 {
		return errors.New("--expect <n> is required: the recipients --dry-run counts")
	}
	operator := c.flags["operator"]
	if operator == "" {
		operator = "-"
	} else if !reOperator.MatchString(operator) {
		return errors.New("--operator is 1 to 32 of A-Z a-z 0-9 . _ -")
	}
	sum := sha256.Sum256([]byte(text))
	hash := hex.EncodeToString(sum[:])
	if err := announceSameText(t.db, id, hash); err != nil {
		return err
	}

	welcomed, err := announceWelcomed(t.db, before)
	if err != nil {
		return err
	}
	to, skips, err := t.announceRecipients(welcomed)
	if err != nil {
		return err
	}
	if expect >= 0 && expect != len(to) {
		return fmt.Errorf("--expect says %d, but there are %d recipients: nothing was sent", expect, len(to))
	}

	queued := 0
	if !dry {
		if queued, err = t.announceQueue(id, hash, text, operator, before, welcomed, to); err != nil {
			return err
		}
	}
	accepted := !dry && t.replicated(time.Now())
	delivery, err := t.announceDelivery(id)
	if err != nil {
		return err
	}
	line := fmt.Sprintf("%d queued now", queued)
	switch {
	case dry:
		line = "dry run, nothing written"
	case !accepted:
		line += ", not yet in the replica: it goes once the replica has it; do not send it under another id"
	}
	o.emit(map[string]any{"ok": true, "id": id, "dry_run": dry, "recipients": len(to), "left_out": skips,
		"queued": queued, "accepted": accepted, "delivery": delivery, "note": announceBlocked},
		fmt.Sprintf("announce %s: %d recipients (%s)\n"+announceBlocked+"\nleft out: %d deleted, %d signed out, %d review, %d without a chat\ndelivery: %d pending, %d sent, %d skipped, %d failed\n",
			id, len(to), line, skips.Deleted, skips.SignedOut, skips.Review, skips.NoChat,
			delivery["pending"], delivery["sent"], delivery["skipped"], delivery["failed"]))
	return nil
}

// announceText is --text decoded. It goes out word for word, so a text the
// cleaning would change is refused.
func announceText(raw string) (string, error) {
	if raw == "" {
		return "", errors.New("--text <base64url> is required")
	}
	b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(raw, "="))
	if err != nil {
		return "", errors.New("--text must be base64url")
	}
	text := string(b)
	switch {
	case !utf8.Valid(b):
		return "", errors.New("--text is not valid UTF-8")
	case scalars(text) < 1 || scalars(text) > 4000:
		return "", errors.New("the text must be 1 to 4,000 characters")
	case strings.TrimSpace(proto.Clean(norm.NFC.String(text))) != text:
		return "", errors.New("the text has spaces around it or characters that would be removed")
	}
	return text, nil
}

func announceMeta(id string) string { return "announce-" + id }

type rowQuerier interface {
	QueryRow(string, ...any) *sql.Row
	Query(string, ...any) (*sql.Rows, error)
}

// announceSameText refuses an id already sent with another text.
func announceSameText(q rowQuerier, id, hash string) error {
	var had string
	err := q.QueryRow(`SELECT v FROM team_meta WHERE k = ?`, announceMeta(id)).Scan(&had)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		return nil
	case err != nil:
		return err
	case had != hash:
		return fmt.Errorf("%s was already sent with another text", id)
	}
	return nil
}

// announceWelcomed are the accounts whose welcome (or its notice, the same
// words sent to an account from before it) went out before the given time.
func announceWelcomed(q rowQuerier, before time.Time) ([]string, error) {
	rows, err := q.Query(`SELECT DISTINCT account FROM outbox WHERE kind IN ('welcome', ?) AND state = 'sent'
		AND done_at > 0 AND done_at < ? ORDER BY account`, kindNotice2, before.UnixMilli())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var a string
		if err := rows.Scan(&a); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

// announceRecipients leaves out who must not get it. An account the server
// does not answer for stops the command: it is never guessed.
func (t *Team) announceRecipients(welcomed []string) ([]string, announceSkips, error) {
	var skips announceSkips
	if t.cfg.Server == "" {
		return nil, skips, errors.New("announce needs PLAIN_TEAM_SERVER (the service's own variable)")
	}
	st, err := loadStateDB(t.db, teamName)
	if err != nil {
		return nil, skips, err
	}
	if st.Session == "" {
		return nil, skips, errors.New("announce needs the bot's session: it has not signed in yet")
	}
	client := &api.Client{Base: t.cfg.Server, Token: st.Session, HTTP: &http.Client{Timeout: sendTimeout}}
	ctx, cancel := context.WithTimeout(context.Background(), announceTimeout)
	defer cancel()
	var to []string
	unread := 0
	for _, a := range welcomed {
		id, err := proto.ParseID(a)
		if err != nil {
			return nil, skips, errors.New("the bot's file holds a welcome without an account id")
		}
		conv := st.Convs[proto.DMConversationID(st.AccountID, id)]
		if id == st.AccountID || conv == nil || conv.Head() == nil || !conv.Head().IsMember(id) {
			skips.NoChat++
			continue
		}
		d, err := client.Devices(ctx, id)
		switch {
		case err != nil || d.AccountID != id:
			unread++
		case d.Deleted:
			skips.Deleted++
		case slices.Contains(reviewHandles, d.Handle):
			skips.Review++
		case d.List == nil || !slices.ContainsFunc(d.Devices, func(e api.DeviceEntry) bool { return !e.SignedOut }):
			skips.SignedOut++
		default:
			to = append(to, a)
		}
	}
	if unread > 0 {
		return nil, skips, fmt.Errorf("the server did not answer for %d accounts: nothing was sent, try again", unread)
	}
	return to, skips, nil
}

// announceQueue writes the whole announcement in one transaction: the id's
// text, a row for each recipient without one, and the audit. It returns how
// many rows are new.
func (t *Team) announceQueue(id, hash, text, operator string, before time.Time, welcomed, to []string) (int, error) {
	tx, err := t.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	// Begin takes the database's write lock (openDB, _txlock=immediate): what
	// is read below cannot change before the commit.
	if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES (?, ?) ON CONFLICT (k) DO NOTHING`, announceMeta(id), hash); err != nil {
		return 0, err
	}
	if err := announceSameText(tx, id, hash); err != nil {
		return 0, err
	}
	now, err := announceWelcomed(tx, before)
	if err != nil {
		return 0, err
	}
	if !slices.Equal(now, welcomed) {
		return 0, errors.New("the accounts changed meanwhile: nothing was sent, run --dry-run again")
	}
	body, queued := ownerChatBody(text), 0
	for _, a := range to {
		res, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
			VALUES (?, ?, ?, '', ?, ?, ?, 'pending', ?, 0, ?) ON CONFLICT (key) DO NOTHING`,
			announceMeta(id)+"-"+a, proto.NewV7(t.now()).String(), a, kindAnnounce, laneGreet, body, t.ms(), time.Now().UnixMilli())
		if err != nil {
			return 0, err
		}
		if n, err := res.RowsAffected(); err != nil {
			return 0, err
		} else if n == 0 {
			continue
		}
		queued++
		// An owner turn, as `chats reply` keeps, but only where a chat is kept:
		// `chats show` stays complete and the assistant never contradicts it,
		// and nobody gets a kept chat from an announcement.
		if _, err := tx.Exec(`INSERT INTO chat_log (account, qid, role, text, place, at, created)
			SELECT ?, '', 'owner', ?, '', ?, ? WHERE EXISTS (SELECT 1 FROM chat_log WHERE account = ?)`,
			a, text, t.ms(), t.ms(), a); err != nil {
			return 0, err
		}
	}
	if err := t.audit(tx, operator, "", fmt.Sprintf("announce %s %d", id, queued), 0); err != nil {
		return 0, err
	}
	return queued, tx.Commit()
}

// announceDelivery counts the id's rows by state.
func (t *Team) announceDelivery(id string) (map[string]int, error) {
	out := map[string]int{"pending": 0, "sent": 0, "skipped": 0, "failed": 0}
	// The whole key is compared: one id never counts another that starts with it.
	rows, err := t.db.Query(`SELECT state, count(*) FROM outbox WHERE kind = ? AND key = ? || '-' || account GROUP BY state`,
		kindAnnounce, announceMeta(id))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var state string
		var n int
		if err := rows.Scan(&state, &n); err != nil {
			return nil, err
		}
		out[state] = n
	}
	return out, rows.Err()
}
