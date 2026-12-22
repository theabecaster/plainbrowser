package comments

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

var b64 = base64.RawURLEncoding.Strict()

// Author is a comment's author as the wire names it.
type Author struct {
	AccountID ids.ID `json:"account_id"`
	Handle    string `json:"handle"`
}

// Comment is a comment in an answer (§11). A "Deleted comment" has no
// author and no body.
type Comment struct {
	ID            ids.ID  `json:"id"`
	Author        *Author `json:"author,omitempty"`
	ParentID      *ids.ID `json:"parent_id,omitempty"`
	ReplyToHandle *string `json:"reply_to_handle,omitempty"`
	Body          *string `json:"body,omitempty"`
	CreatedAt     int64   `json:"created_at"`
	LikeCount     int     `json:"like_count"`
	ReplyCount    int     `json:"reply_count"`
	State         string  `json:"state"`
	// Mentions is set, an empty list included, only with the feature on
	// (mentions.go).
	Mentions *[]Mention `json:"mentions,omitempty"`
	// Hidden: the site's owner hid it (site.go). Set only for a build that
	// asked with site_tools.
	Hidden bool `json:"hidden,omitempty"`

	created time.Time // the stored time, for the cursor
}

// commentSelect reads a comment with its author's and its replied-to
// account's current handles. It needs the aliases c, a and rt.
const commentSelect = `SELECT c.id, c.parent_id, c.account_id, a.handle, rt.handle, c.body, c.created_at,
		c.like_count, c.reply_count, c.state
	FROM comments c
	LEFT JOIN accounts a ON a.id = c.account_id
	LEFT JOIN accounts rt ON rt.id = c.reply_to`

// The visibility rule (§11), one for every read route and the index. A
// top-level comment is live when its state is visible or deleted, it has
// not expired by the server's clock ($2) and its author is not banned. A
// reply is returned only when its own state is visible, its author is not
// banned and its root is live. The host and global switches are checked
// once a request, by threadOf.
const (
	liveRoot  = ` c.parent_id IS NULL AND c.state IN ('visible', 'deleted') AND c.expires_at > $2 AND a.banned_at IS NULL `
	liveReply = ` c.parent_id IS NOT NULL AND c.state = 'visible' AND a.banned_at IS NULL `
)

func scanComment(row pgx.Row) (*Comment, error) { return scanInto(row, &Comment{}) }

// scanInto scans commentSelect's columns, then any more.
func scanInto(row pgx.Row, c *Comment, more ...any) (*Comment, error) {
	var account *ids.ID
	var handle, replyTo, body *string
	if err := row.Scan(append([]any{&c.ID, &c.ParentID, &account, &handle, &replyTo, &body, &c.created,
		&c.LikeCount, &c.ReplyCount, &c.State}, more...)...); err != nil {
		return nil, err
	}
	c.CreatedAt = c.created.UnixMilli()
	if c.State != "deleted" {
		c.Body = body
		if account != nil && handle != nil {
			c.Author = &Author{AccountID: *account, Handle: *handle}
		}
		if c.ParentID != nil {
			c.ReplyToHandle = replyTo
		}
	}
	return c, nil
}

func collect(rows pgx.Rows, err error) ([]*Comment, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (*Comment, error) { return scanComment(r) })
}

// A cursor is opaque to the app: base64url of the last row's created_at
// (Unix microseconds, 8 bytes) and id.
func cursorOf(c *Comment) string {
	var b [24]byte
	binary.BigEndian.PutUint64(b[:8], uint64(c.created.UnixMicro()))
	copy(b[8:], c.ID[:])
	return b64.EncodeToString(b[:])
}

func parseCursor(s *string) (*time.Time, ids.ID, error) {
	if s == nil {
		return nil, ids.Nil, nil
	}
	b, err := b64.DecodeString(*s)
	if err != nil || len(b) != 24 {
		return nil, ids.Nil, httpx.ErrMalformed
	}
	t := time.UnixMicro(int64(binary.BigEndian.Uint64(b[:8]))).UTC()
	var id ids.ID
	copy(id[:], b[8:])
	return &t, id, nil
}

// page cuts a list read with one row too many to size, and returns the
// cursor of the next page when there is one.
func page(list []*Comment, size int) ([]*Comment, *string) {
	if len(list) <= size {
		if list == nil {
			list = []*Comment{}
		}
		return list, nil
	}
	list = list[:size]
	next := cursorOf(list[size-1])
	return list, &next
}

// readable is the gate of replies, get and one: the host must be a key,
// and a thread that is off, opted out or globally off answers 403
// comments_off (read alone names the exact mode).
func (s *Service) readable(ctx context.Context, host string, tools bool) (*thread, error) {
	if !ValidKey(host) {
		return nil, errBadHost
	}
	t, err := threadOf(ctx, s.Pool, host, s.now())
	if err != nil {
		return nil, err
	}
	if hidden(t.Mode) {
		return nil, errCommentsOff
	}
	if !tools || !t.Hides {
		t.Claim = nil // a build from before the site's tools reads the whole thread
	}
	return t, nil
}

// HandleRead is POST /v1/comments/read: a page of a host's top-level
// comments, newest first, and on the first page the index of older ones.
// No session.
func (s *Service) HandleRead(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Host   string  `json:"host"`
		Cursor *string `json:"cursor"`
		Tools  bool    `json:"site_tools"`
	}
	if err := s.readBody(w, r, &req); err != nil {
		return err
	}
	if !ValidKey(req.Host) {
		return errBadHost
	}
	after, afterID, err := parseCursor(req.Cursor)
	if err != nil {
		return err
	}
	now := s.now()
	t, err := threadOf(ctx, s.Pool, req.Host, now)
	if err != nil {
		return err
	}
	if hidden(t.Mode) {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"mode": t.Mode})
		return nil
	}
	claim := t.Claim
	if !req.Tools || !t.Hides {
		claim = nil
	}
	list, err := listTop(ctx, s.Pool, claim, ` WHERE c.host = $1 AND`+liveRoot+`
		AND ($3::timestamptz IS NULL OR (c.created_at, c.id) < ($3, $4))`, `
		ORDER BY c.created_at DESC, c.id DESC LIMIT $5`, req.Host, now, after, afterID, pageSize+1)
	if err != nil {
		return err
	}
	list, next := page(list, pageSize)
	out := map[string]any{"mode": t.Mode, "comments": list}
	if req.Tools && req.Cursor == nil {
		// This server takes site claims: the app offers one only when told so.
		out["site_tools"] = true
	}
	shown := list
	if req.Tools && t.Claim != nil && req.Cursor == nil {
		if shown, err = s.siteMembers(ctx, req.Host, t, list, now, out); err != nil {
			return err
		}
	}
	if err := s.attachMentions(ctx, s.Pool, shown...); err != nil {
		return err
	}
	s.markMentions(out)
	if next != nil {
		out["next"] = *next
	}
	if req.Cursor == nil {
		// The index (§5): the next 1,000 older live comments that have an
		// author, as 20-byte records: the author's tag, then the id.
		index := []byte{}
		if next != nil {
			last := list[len(list)-1]
			sql, args := `SELECT c.author_tag, c.id FROM comments c LEFT JOIN accounts a ON a.id = c.account_id
				WHERE c.host = $1 AND`+liveRoot+` AND c.state = 'visible' AND c.author_tag IS NOT NULL
				AND (c.created_at, c.id) < ($3, $4)`, []any{req.Host, now, last.created, last.ID, indexSize}
			if claim != nil {
				sql, args = sql+` AND NOT `+hiddenBy(6), append(args, *claim)
			}
			rows, err := s.Pool.Query(ctx, sql+` ORDER BY c.created_at DESC, c.id DESC LIMIT $5`, args...)
			if err != nil {
				return err
			}
			var tag []byte
			var id ids.ID
			if _, err := pgx.ForEachRow(rows, []any{&tag, &id}, func() error {
				if len(tag) == 4 {
					index = append(append(index, tag...), id[:]...)
				}
				return nil
			}); err != nil {
				return err
			}
		}
		out["index"] = b64.EncodeToString(index)
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// threadSelect reads, in ONE statement and so from one snapshot, a live
// root and the readable replies under it. Reading the root's liveness and
// the replies in two statements would let an owner's hold of the root and
// restore of a held reply land between them, and return a reply that was
// never readable. $1 is the host, $2 the clock, $3 the id that names the
// root: rootOf says how.
func threadSelect(sel, rootOf, replies string) string {
	return `WITH root AS (SELECT c.id FROM comments c LEFT JOIN accounts a ON a.id = c.account_id
			WHERE c.host = $1 AND` + liveRoot + `AND c.id = ` + rootOf + `)
		` + sel + `
		WHERE c.id = (SELECT id FROM root)
		   OR (c.parent_id = (SELECT id FROM root) AND` + liveReply + replies + `)
		ORDER BY (c.parent_id IS NOT NULL), c.created_at, c.id`
}

// HandleReplies is POST /v1/comments/replies: a page of a sub-thread,
// oldest first. No session.
func (s *Service) HandleReplies(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Host     string  `json:"host"`
		ParentID ids.ID  `json:"parent_id"`
		Cursor   *string `json:"cursor"`
		Tools    bool    `json:"site_tools"`
	}
	if err := s.readBody(w, r, &req); err != nil {
		return err
	}
	t, err := s.readable(ctx, req.Host, req.Tools)
	if err != nil {
		return err
	}
	after, afterID, err := parseCursor(req.Cursor)
	if err != nil {
		return err
	}
	// The root comes first, then one reply more than a page.
	const later = ` AND ($4::timestamptz IS NULL OR (c.created_at, c.id) > ($4, $5))`
	args := []any{req.Host, s.now(), req.ParentID, after, afterID, replyPageSize + 2}
	var list []*Comment
	if t.Claim == nil {
		list, err = collect(s.Pool.Query(ctx, threadSelect(commentSelect, `$3`, later)+` LIMIT $6`, args...))
	} else {
		// Hidden replies stay out, except inside a comment that is itself
		// hidden: opened from the hidden list, it shows its whole sub-thread.
		list, err = collectSite(s.Pool.Query(ctx, threadSelect(siteSelect(7), `$3`,
			later+` AND (NOT `+hiddenBy(7)+` OR EXISTS (SELECT 1 FROM site_claim_hides r WHERE r.comment_id = $3 AND r.claim_id = $7))`)+` LIMIT $6`,
			append(args, *t.Claim)...))
	}
	if err != nil {
		return err
	}
	if len(list) == 0 || list[0].ID != req.ParentID {
		return httpx.ErrNotFound // the parent is not readable
	}
	list, next := page(list[1:], replyPageSize)
	if err := s.attachMentions(ctx, s.Pool, list...); err != nil {
		return err
	}
	out := map[string]any{"replies": list}
	if next != nil {
		out["next"] = *next
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// HandleGet is POST /v1/comments/get: the friends lookup (§5). Exactly 8
// distinct ids, so the request's shape says nothing; the answer is the
// live top-level comments of the host among them. No session.
func (s *Service) HandleGet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Host  string   `json:"host"`
		IDs   []ids.ID `json:"ids"`
		Tools bool     `json:"site_tools"`
	}
	if err := s.readBody(w, r, &req); err != nil {
		return err
	}
	if len(req.IDs) != getIDs {
		return httpx.ErrMalformed
	}
	seen := map[ids.ID]bool{}
	for _, id := range req.IDs {
		if seen[id] {
			return httpx.ErrMalformed
		}
		seen[id] = true
	}
	t, err := s.readable(ctx, req.Host, req.Tools)
	if err != nil {
		return err
	}
	list, err := listTop(ctx, s.Pool, t.Claim, ` WHERE c.host = $1 AND`+liveRoot+` AND c.id = ANY($3)`, `
		ORDER BY c.created_at DESC, c.id DESC`, req.Host, s.now(), req.IDs)
	if err != nil {
		return err
	}
	if list == nil {
		list = []*Comment{}
	}
	if err := s.attachMentions(ctx, s.Pool, list...); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"comments": list})
	return nil
}

// HandleOne is POST /v1/comments/one: one comment by id (a comment card
// opened from Messages), with its parent for a reply. A comment that is
// gone, hidden or a "Deleted comment" is 404. No session.
func (s *Service) HandleOne(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Host  string `json:"host"`
		ID    ids.ID `json:"id"`
		Tools bool   `json:"site_tools"`
	}
	if err := s.readBody(w, r, &req); err != nil {
		return err
	}
	t, err := s.readable(ctx, req.Host, req.Tools)
	if err != nil {
		return err
	}
	// The comment's root when live, and the comment itself when it is a
	// readable reply under it: one statement, one snapshot.
	const rootOf = `(SELECT coalesce(t.parent_id, t.id) FROM comments t WHERE t.id = $3 AND t.host = $1)`
	var list []*Comment
	if t.Claim == nil {
		list, err = collect(s.Pool.Query(ctx, threadSelect(commentSelect, rootOf, ` AND c.id = $3`), req.Host, s.now(), req.ID))
	} else {
		list, err = collectSite(s.Pool.Query(ctx, threadSelect(siteSelect(4), rootOf, ` AND c.id = $3`), req.Host, s.now(), req.ID, *t.Claim))
	}
	if err != nil {
		return err
	}
	if len(list) == 0 || list[0].ParentID != nil {
		return httpx.ErrNotFound
	}
	if err := s.attachMentions(ctx, s.Pool, list...); err != nil {
		return err
	}
	root := list[0]
	if root.ID == req.ID {
		if root.State != "visible" {
			return httpx.ErrNotFound
		}
		httpx.WriteJSON(w, http.StatusOK, s.markMentions(map[string]any{"comment": root}))
		return nil
	}
	if len(list) != 2 {
		return httpx.ErrNotFound
	}
	httpx.WriteJSON(w, http.StatusOK, s.markMentions(map[string]any{"comment": list[1], "parent": root}))
	return nil
}
