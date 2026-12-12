package comments

import (
	"cmp"
	"context"
	"encoding/json/jsontext"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// Mentions of friends (docs/research/comment-mentions-design.md §1). A
// comment's words hold "@handle"; beside them the server keeps, per
// mentioned account, the range of those words and the name the writer's
// phone showed. Every reader sees the name as a mention. Only friends can
// be mentioned; anyone mentioned can remove their mention, and finds every
// comment that shows their name in one list (HandleNames).

const (
	maxMentions        = 5  // a comment to more people is a broadcast
	mentionNameScalars = 64 // the profile name's limit (protocol §9)
)

// Mention is a mention in an answer: the account, its current handle (for
// the person card), the range of the words "@handle" in the body in UTF-16
// code units, and the name the writer's phone showed (absent: the friend
// has no name, readers show the handle).
type Mention struct {
	AccountID ids.ID  `json:"account_id"`
	Handle    string  `json:"handle"`
	S         int     `json:"s"`
	L         int     `json:"l"`
	Name      *string `json:"name,omitempty"`
}

// mentionIn is a mention as a post names it.
type mentionIn struct {
	AccountID ids.ID  `json:"account_id"`
	S         int     `json:"s"`
	L         int     `json:"l"`
	Name      *string `json:"name"`
}

// parseMentions reads a post's raw mentions member (absent means none; the
// caller skips parseMentions when no member was sent) and applies §1.1's
// structural rules: anything other than a JSON list, null included, is 400
// malformed (Codex round 46, item 5). raw is the text the post sent and body
// the text as it is stored: CleanBody only trims white space at the ends, so
// each range moves by what the leading trim took. It returns the mentions,
// moved, in order of their start. A fault is 400 malformed: an honest client
// never sends one.
func parseMentions(raw, body string, member jsontext.Value) ([]mentionIn, error) {
	if member.Kind() != '[' {
		return nil, httpx.ErrMalformed
	}
	// s and l are required numbers: absent or null is malformed, never a
	// zero that would pass as a mention at the body's start (Codex round
	// 43, item 2).
	var wire []struct {
		AccountID ids.ID  `json:"account_id"`
		S         *int    `json:"s"`
		L         *int    `json:"l"`
		Name      *string `json:"name"`
	}
	if err := httpx.DecodeJSON(member, &wire); err != nil {
		return nil, httpx.ErrMalformed
	}
	in := make([]mentionIn, 0, len(wire))
	for _, m := range wire {
		if m.S == nil || m.L == nil {
			return nil, httpx.ErrMalformed
		}
		in = append(in, mentionIn{AccountID: m.AccountID, S: *m.S, L: *m.L, Name: m.Name})
	}
	if len(in) == 0 {
		return nil, nil
	}
	if len(in) > maxMentions {
		return nil, httpx.ErrMalformed
	}
	rawUnits := utf16LenOf(raw)
	lead := utf16LenOf(raw[:len(raw)-len(strings.TrimLeftFunc(raw, unicode.IsSpace))])
	units := utf16.Encode([]rune(body))
	list := slices.Clone(in)
	for i, m := range list {
		// Bounds on the numbers as sent, before any arithmetic, so no sum
		// can overflow.
		if m.S < lead || m.L < 2 || m.S > rawUnits || m.L > rawUnits-m.S {
			return nil, httpx.ErrMalformed
		}
		list[i].S = m.S - lead
	}
	slices.SortFunc(list, func(a, b mentionIn) int { return cmp.Compare(a.S, b.S) })
	seen := map[ids.ID]bool{}
	end := 0
	for i, m := range list {
		if m.AccountID == ids.Nil || seen[m.AccountID] || m.S < end || m.L > len(units)-m.S || units[m.S] != '@' {
			return nil, httpx.ErrMalformed
		}
		// A name that breaks a name rule is dropped, never a fault: the name
		// is the friend's choice, and an honest client cannot always tell
		// (a name the server reads as a link). The handle shows instead.
		if m.Name != nil && !mentionNameOK(*m.Name) {
			list[i].Name = nil
		}
		seen[m.AccountID] = true
		end = m.S + m.L
	}
	return list, nil
}

// mentionNameOK: 1 to 64 scalars, no white space at either end, one line
// (no line feed, line separator or paragraph separator), no forbidden
// character, no link.
func mentionNameOK(name string) bool {
	if name == "" || !utf8.ValidString(name) || utf8.RuneCountInString(name) > mentionNameScalars ||
		strings.TrimFunc(name, unicode.IsSpace) != name {
		return false
	}
	for _, r := range name {
		if r == '\n' || r == '\u2028' || r == '\u2029' || forbiddenRune(r) {
			return false
		}
	}
	return len(ParseLinks(name)) == 0
}

// limMentionNameDropped bounds how far a writer can probe the word filter
// through names (§1.1): drops of filtered names a UTC day. Once full, every
// name of the writer's mentions is dropped without asking the filter until
// the day ends, so the answer stops depending on the filter. It never
// refuses a post: the name is the friend's choice, not the writer's words.
var limMentionNameDropped = ratelimit.Rule{Bucket: "mention_name_dropped", Limit: 10, Window: 24 * time.Hour}

// filterMentionNames drops each name the word filter refuses, counting the
// drops on their own counter in the post's transaction; past its limit it
// drops every name. The writer's blocked_text limit is never charged.
func (s *Service) filterMentionNames(ctx context.Context, tx pgx.Tx, now time.Time, account ids.ID, list []mentionIn) ([]mentionIn, error) {
	out := slices.Clone(list)
	named := false
	for _, m := range out {
		named = named || m.Name != nil
	}
	if !named {
		return out, nil
	}
	dropAll := func() []mentionIn {
		for i := range out {
			out[i].Name = nil
		}
		return out
	}
	used, err := ratelimit.Current(ctx, tx, now, limMentionNameDropped, idKey(account))
	if err != nil {
		return nil, err
	}
	for i, m := range out {
		// Once the counter is full, no name reaches the filter.
		if used >= limMentionNameDropped.Limit {
			return dropAll(), nil
		}
		if m.Name == nil || !s.blockedWord(*m.Name) {
			continue
		}
		out[i].Name = nil
		err := ratelimit.Reserve(ctx, tx, now, limMentionNameDropped, idKey(account))
		var limited *httpx.Error
		switch {
		case errors.As(err, &limited):
			return dropAll(), nil // the counter filled meanwhile
		case err != nil:
			return nil, err
		}
		used++
	}
	return out, nil
}

// lockMentioned locks the mentioned accounts' rows FOR SHARE, in ascending
// id order, before the author's guard (as a report locks the reported
// account): Delete Account and a ban take them FOR UPDATE, so a mention is
// stored either before a deletion, which then removes it, or after, when
// the account is no longer a friend.
func lockMentioned(ctx context.Context, tx pgx.Tx, list []mentionIn) error {
	if len(list) == 0 {
		return nil
	}
	accounts := make([]ids.ID, len(list))
	for i, m := range list {
		accounts[i] = m.AccountID
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = ANY($1) ORDER BY id FOR SHARE`, accounts)
	return err
}

// handleUnit: a character that continues a handle before its "@" (protocol
// §8: letters, digits, '.' and '_').
func handleUnitBefore(u uint16) bool {
	return u < 0x80 && (unicode.IsLetter(rune(u)) || unicode.IsDigit(rune(u)) || u == '.' || u == '_')
}

// handleUnitAfter: a character that would continue the handle after it
// (protocol §8: letters, digits and '_'; a '.' continues it only when a
// handle character follows, so "@robin." ends the handle but
// "@robin.garcia" is another handle).
func handleUnitAfter(u uint16) bool {
	return u < 0x80 && (unicode.IsLetter(rune(u)) || unicode.IsDigit(rune(u)) || u == '_')
}

// continuesHandle: the units from i on continue a handle that ends at i.
func continuesHandle(units []uint16, i int) bool {
	if i >= len(units) {
		return false
	}
	if units[i] == '.' {
		return i+1 < len(units) && handleUnitAfter(units[i+1])
	}
	return handleUnitAfter(units[i])
}

// storeMentions keeps each mention that is eligible (§1.1): the account is
// active, not banned, not the author, a friend of the author (each
// accepted the other, both in an accepted DM, no block either way), and
// the range spells "@" and
// its current handle at a handle's boundaries, outside every link. One
// that is not is dropped and the comment keeps its words. The caller holds
// the accounts' locks (lockMentioned).
//
// Names are filtered only on the eligible mentions, so a mention that is
// dropped anyway never asks the filter or spends the writer's counter.
func (s *Service) storeMentions(ctx context.Context, tx pgx.Tx, now time.Time, comment, author ids.ID, body string, list []mentionIn) error {
	if len(list) == 0 {
		return nil
	}
	units := utf16.Encode([]rune(body))
	links := ParseLinks(body)
	var eligible []mentionIn
	for _, m := range list {
		var handle string
		err := tx.QueryRow(ctx, `SELECT a.handle FROM accounts a
			WHERE a.id = $1 AND a.id <> $2 AND a.state = 'active' AND a.banned_at IS NULL
			AND EXISTS (SELECT 1 FROM accepted WHERE a = $2 AND b = $1)
			AND EXISTS (SELECT 1 FROM accepted WHERE a = $1 AND b = $2)
			AND EXISTS (SELECT 1 FROM conversations d
				JOIN conversation_members x ON x.conversation_id = d.id AND x.account_id = $1 AND x.state = 'accepted'
				JOIN conversation_members y ON y.conversation_id = d.id AND y.account_id = $2 AND y.state = 'accepted'
				WHERE d.kind = 'dm')
			AND NOT EXISTS (SELECT 1 FROM blocks WHERE (blocker = $1 AND blocked = $2) OR (blocker = $2 AND blocked = $1))`,
			m.AccountID, author).Scan(&handle)
		if errors.Is(err, pgx.ErrNoRows) {
			continue
		}
		if err != nil {
			return err
		}
		if !spellsHandle(units, m.S, m.L, handle) || insideLink(links, m.S, m.L) {
			continue
		}
		eligible = append(eligible, m)
	}
	kept, err := s.filterMentionNames(ctx, tx, now, author, eligible)
	if err != nil {
		return err
	}
	for _, m := range kept {
		if _, err := tx.Exec(ctx, `INSERT INTO comment_mentions (comment_id, account_id, s, l, name) VALUES ($1, $2, $3, $4, $5)`,
			comment, m.AccountID, m.S, m.L, m.Name); err != nil {
			return err
		}
	}
	return nil
}

// spellsHandle: units[s:s+l] is "@" and handle, ASCII letters' case
// ignored and nothing else folded (no Unicode look-alike such as U+017F
// for "s"), with no handle character just before it and nothing that
// continues a handle just after it.
func spellsHandle(units []uint16, s, l int, handle string) bool {
	want := "@" + handle
	if l != len(want) {
		return false
	}
	for i := range l {
		u, w := units[s+i], uint16(want[i])
		if u >= 0x80 || w >= 0x80 || asciiLower(u) != asciiLower(w) {
			return false
		}
	}
	if s > 0 && handleUnitBefore(units[s-1]) {
		return false
	}
	return !continuesHandle(units, s+l)
}

func asciiLower(u uint16) uint16 {
	if 'A' <= u && u <= 'Z' {
		return u + 'a' - 'A'
	}
	return u
}

func insideLink(links []Link, s, l int) bool {
	for _, k := range links {
		if s < k.Start+k.Length && k.Start < s+l {
			return true
		}
	}
	return false
}

// attachMentions fills each comment's mentions: the rows of comments that
// show a body, minus those whose account is gone or banned, or with a block
// either way between the comment's author and the account.
//
// The comments were read in an earlier statement, so this one checks again,
// in its own snapshot, that each comment is still shown (visible, its
// author and its thread's root author not banned, the root not
// expired) and is the same comment (matching id and created_at, so a
// replacement posted under a reused id never attaches its mentions to an
// earlier read; Codex round 44, item 5): a name is published only when, at
// one moment, both the comment and the mention were readable. A comment
// hidden or replaced in between keeps its words with no mentions in this
// answer.
func (s *Service) attachMentions(ctx context.Context, q db.Querier, list ...*Comment) error {
	var want []ids.ID
	var times []time.Time
	byID := map[ids.ID]*Comment{}
	for _, c := range list {
		if c == nil {
			continue
		}
		empty := []Mention{}
		c.Mentions = &empty
		if c.Body != nil && c.Author != nil {
			if _, dup := byID[c.ID]; !dup {
				want = append(want, c.ID)
				times = append(times, c.created)
				byID[c.ID] = c
			}
		}
	}
	if len(want) == 0 {
		return nil
	}
	rows, err := q.Query(ctx, `SELECT m.comment_id, m.account_id, a.handle, m.s, m.l, m.name
		FROM unnest($1::uuid[], $2::timestamptz[]) AS w(id, created_at)
		JOIN comments c ON c.id = w.id AND c.created_at = w.created_at
		JOIN comment_mentions m ON m.comment_id = c.id
		JOIN accounts a ON a.id = m.account_id
		JOIN accounts au ON au.id = c.account_id
		JOIN comments r ON r.id = coalesce(c.parent_id, c.id)
		LEFT JOIN accounts ra ON ra.id = r.account_id
		WHERE a.state = 'active' AND a.banned_at IS NULL
		AND c.state = 'visible' AND c.body IS NOT NULL AND au.banned_at IS NULL
		AND r.state IN ('visible', 'deleted') AND r.expires_at > $3 AND ra.banned_at IS NULL
		AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.blocker = c.account_id AND b.blocked = m.account_id)
			OR (b.blocker = m.account_id AND b.blocked = c.account_id))
		ORDER BY m.comment_id, m.s`, want, times, s.now())
	if err != nil {
		return err
	}
	var comment ids.ID
	var m Mention
	_, err = pgx.ForEachRow(rows, []any{&comment, &m.AccountID, &m.Handle, &m.S, &m.L, &m.Name}, func() error {
		if c := byID[comment]; c != nil {
			*c.Mentions = append(*c.Mentions, m)
		}
		m = Mention{}
		return nil
	})
	return err
}

// mentionsCopy is a report's snapshot of a comment's mentions (§4): every
// stored row, shown or hidden, with the handle the account had then, so a
// spoofed name keeps the account it targeted after the row goes. Nil when
// the comment has none.
func mentionsCopy(ctx context.Context, tx pgx.Tx, comment ids.ID) ([]byte, error) {
	var out []byte
	err := tx.QueryRow(ctx, `SELECT jsonb_agg(jsonb_build_object('account_id', m.account_id, 'handle', a.handle,
			's', m.s, 'l', m.l, 'name', m.name) ORDER BY m.s)::text
		FROM comment_mentions m LEFT JOIN accounts a ON a.id = m.account_id WHERE m.comment_id = $1`, comment).Scan(&out)
	return out, err
}

// DropMentionsBetween deletes the mentions between two accounts, both
// ways: a block removes them for good (§1.2), and so does an unblock, which
// catches a mention a post stored while the block was committing (reads
// hid it in between). The block's transaction calls it.
func DropMentionsBetween(ctx context.Context, tx pgx.Tx, a, b ids.ID) error {
	_, err := tx.Exec(ctx, `DELETE FROM comment_mentions m USING comments c
		WHERE c.id = m.comment_id AND ((c.account_id = $1 AND m.account_id = $2) OR (c.account_id = $2 AND m.account_id = $1))`, a, b)
	return err
}

// dropClearedMentions deletes a comment's mentions when its text goes (a
// "Deleted comment", one its author cleared): no name stays without the
// words it stood for.
func dropClearedMentions(ctx context.Context, tx pgx.Tx, comment *ids.ID) error {
	_, err := tx.Exec(ctx, `DELETE FROM comment_mentions WHERE comment_id = $1`, *comment)
	return err
}

// HandleRemoveMention is DELETE /v1/comments/{id}/mention: Remove My Name
// (§1.4). The signed-in account's mention in the comment goes, for good.
// It works in every mode and for a banned account; it
// answers 204 whether or not there was one, so it tells nobody which
// comments mention whom.
func (s *Service) HandleRemoveMention(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	// Own-name removal works on an unbound session (fresh install, enrollment refused) (Codex
	// round 45, item 2).
	sess, err := s.Auth.Authenticate(ctx, r, auth.Need{Banned: true, Unbound: true})
	if err != nil {
		return err
	}
	if err := noBody(w, r); err != nil {
		return err
	}
	id, err := pathID(r)
	if err != nil {
		return err
	}
	if _, err := s.Pool.Exec(ctx, `DELETE FROM comment_mentions WHERE comment_id = $1 AND account_id = $2`, id, sess.Account); err != nil {
		return err
	}
	noContent(w)
	return nil
}

// namesPageSize is how many rows one page of GET /v1/comments/mentions holds.
const namesPageSize = 50

// NameRow is one comment that shows the session's account's name, as the
// Passport's "Your Name in Comments" lists it (§1.4a): the comment, its
// site, who wrote it (the public handle) and when. Never a body, a page
// address or a name.
type NameRow struct {
	CommentID    ids.ID `json:"comment_id"`
	Host         string `json:"host"`
	AuthorHandle string `json:"author_handle"`
	CreatedAt    int64  `json:"created_at"`
}

// namesShown is the list's rule: exactly the mentions a reader of the
// thread sees now (attachMentions), for the account $1, read at $2. The
// account's own ban does not hide its rows from itself.
const namesShown = `FROM comment_mentions m
		JOIN comments c ON c.id = m.comment_id
		JOIN accounts au ON au.id = c.account_id
		JOIN comments r ON r.id = coalesce(c.parent_id, c.id)
		LEFT JOIN accounts ra ON ra.id = r.account_id
		WHERE m.account_id = $1
		AND c.state = 'visible' AND c.body IS NOT NULL AND au.banned_at IS NULL
		AND r.state IN ('visible', 'deleted') AND r.expires_at > $2 AND ra.banned_at IS NULL
		AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.blocker = c.account_id AND b.blocked = m.account_id)
			OR (b.blocker = m.account_id AND b.blocked = c.account_id))`

// HandleNames is GET /v1/comments/mentions: every comment that shows the
// session's account's name, newest first, 50 a page (§1.4a). The account is
// the session's only, so it lists nobody else's; a banned account can read
// it, as it can remove its name. Optional query cursor: the "cursor" of
// the page before. The first page also says how many there are ("count").
// Limited as the reads, per account.
func (s *Service) HandleNames(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	// Own-list reads work on an unbound session (fresh install, enrollment refused) (Codex
	// round 45, item 2).
	sess, err := s.Auth.Authenticate(ctx, r, auth.Need{Banned: true, Unbound: true})
	if err != nil {
		return err
	}
	if err := noBody(w, r); err != nil {
		return err
	}
	// A query that does not parse is malformed, never read as none (Codex
	// round 43, item 3).
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		return httpx.ErrMalformed
	}
	var cursor *string
	if v, has := q["cursor"]; has {
		if len(v) != 1 || len(q) != 1 {
			return httpx.ErrMalformed
		}
		cursor = &v[0]
	} else if len(q) != 0 {
		return httpx.ErrMalformed
	}
	after, afterID, err := parseCursor(cursor)
	if err != nil {
		return err
	}
	if ok, wait := s.reads.allow(idKey(sess.Account), s.now()); !ok {
		return httpx.RateLimited(wait)
	}
	type row struct {
		NameRow
		at time.Time
	}
	var list []row
	count := -1
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		now := s.now()
		rows, err := tx.Query(ctx, `SELECT c.id, c.host, au.handle, c.created_at `+namesShown+`
			AND ($3::timestamptz IS NULL OR (c.created_at, c.id) < ($3, $4))
			ORDER BY c.created_at DESC, c.id DESC LIMIT $5`, sess.Account, now, after, afterID, namesPageSize+1)
		if err != nil {
			return err
		}
		list, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (row, error) {
			var x row
			err := r.Scan(&x.CommentID, &x.Host, &x.AuthorHandle, &x.at)
			x.CreatedAt = x.at.UnixMilli()
			return x, err
		})
		if err != nil || cursor != nil {
			return err
		}
		return tx.QueryRow(ctx, `SELECT count(*)::int `+namesShown, sess.Account, now).Scan(&count)
	})
	if err != nil {
		return err
	}
	out := map[string]any{"cursor": nil}
	if len(list) > namesPageSize {
		list = list[:namesPageSize]
		last := list[len(list)-1]
		out["cursor"] = cursorOf(&Comment{ID: last.CommentID, created: last.at})
	}
	names := make([]NameRow, len(list))
	for i, x := range list {
		names[i] = x.NameRow
	}
	out["mentions"] = names
	if count >= 0 {
		out["count"] = count
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// HandleMine is GET /v1/comments/{id}/mine: whether this account's own
// comment still stands, {"present": bool}. A Delete whose answer was lost
// cannot be settled by a later refusal (a ban, a session error) or by a
// public read (a held comment reads as absent); this read can, and it works
// while banned (§2.2 step 5). Present: the row exists, is this account's,
// is not "deleted" and still has its words (a Delete of a held or removed
// comment keeps the row's state but clears the words); anything else,
// someone else's comment included, is false, so it tells nothing about
// other people's comments.
func (s *Service) HandleMine(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.Need{Banned: true})
	if err != nil {
		return err
	}
	id, err := pathID(r)
	if err != nil {
		return err
	}
	var present bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comments WHERE id = $1 AND account_id = $2 AND state <> 'deleted' AND body IS NOT NULL)`,
		id, sess.Account).Scan(&present); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"present": present})
	return nil
}

// markMentions adds "mentions": true to a thread's answer (read, one), so
// the field can offer mentions on a thread with no comment yet; the
// comments' own members say nothing there. An older server's answer lacks
// it, and the app offers no mentions there.
func (s *Service) markMentions(out map[string]any) map[string]any {
	out["mentions"] = true
	return out
}
