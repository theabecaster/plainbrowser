package comments

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// What a site's owner does to its thread (site-claim-design §3, §5.2): hide
// a comment, pin one. A hide moves a comment to the hidden list, which
// everyone can read; it never touches the comment's row, so its state, life,
// likes and stored counts go on as if it were not hidden. Every query names
// the claim that holds the host now, so a claim that ends undoes all of it
// with no write. No answer says who the owner is.

const (
	hiddenPageSize = 30
	hiddenCountCap = 1000
	siteActsHour   = 120 // L23
)

// hiddenBy is true when the claim in parameter p hid comment c.
func hiddenBy(p int) string {
	return fmt.Sprintf(`EXISTS (SELECT 1 FROM site_claim_hides h WHERE h.comment_id = c.id AND h.claim_id = $%d)`, p)
}

// siteSelect is commentSelect for a claimed host, the claim in parameter p,
// with two more columns: whether the comment is hidden, and how many of its
// readable replies are.
func siteSelect(p int) string {
	return `SELECT c.id, c.parent_id, c.account_id, a.handle, rt.handle, c.body, c.created_at,
		c.like_count, c.reply_count, c.state, ` + hiddenBy(p) + fmt.Sprintf(`,
		CASE WHEN c.reply_count = 0 THEN 0 ELSE (SELECT count(*) FROM site_claim_hides x JOIN comments y ON y.id = x.comment_id
			LEFT JOIN accounts b ON b.id = y.account_id
			WHERE x.claim_id = $%d AND x.root_id = c.id AND y.state = 'visible' AND b.banned_at IS NULL) END
	FROM comments c
	LEFT JOIN accounts a ON a.id = c.account_id
	LEFT JOIN accounts rt ON rt.id = c.reply_to`, p)
}

// collectSite collects siteSelect's rows. The count a reader is shown leaves
// hidden replies out, except on a hidden comment, whose sub-thread shows
// whole.
func collectSite(rows pgx.Rows, err error) ([]*Comment, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (*Comment, error) {
		c, replies := &Comment{}, 0
		if _, err := scanInto(r, c, &c.Hidden, &replies); err != nil {
			return nil, err
		}
		if !c.Hidden {
			c.ReplyCount = max(c.ReplyCount-replies, 0)
		}
		return c, nil
	})
}

// listTop reads top-level comments: the plain statement for a host nobody
// holds, and for a claimed one the same without the hidden comments.
func listTop(ctx context.Context, q db.Querier, claim *ids.ID, where, order string, args ...any) ([]*Comment, error) {
	if claim == nil {
		return collect(q.Query(ctx, commentSelect+where+order, args...))
	}
	p := len(args) + 1
	return collectSite(q.Query(ctx, siteSelect(p)+where+` AND NOT `+hiddenBy(p)+order, append(args, *claim)...))
}

// hiddenEntries is the hidden list's rule: a claim's ($3) hidden live
// top-level comments, and its hidden readable replies under live ones that
// are not hidden themselves. It needs h, c, a, r (the root) and ra.
const hiddenEntries = ` FROM site_claim_hides h JOIN comments c ON c.id = h.comment_id
		LEFT JOIN accounts a ON a.id = c.account_id
		JOIN comments r ON r.id = coalesce(c.parent_id, c.id)
		LEFT JOIN accounts ra ON ra.id = r.account_id
	WHERE h.claim_id = $3 AND c.host = $1 AND a.banned_at IS NULL
		AND r.state IN ('visible', 'deleted') AND r.expires_at > $2 AND ra.banned_at IS NULL
		AND (c.parent_id IS NULL OR (c.state = 'visible'
			AND NOT EXISTS (SELECT 1 FROM site_claim_hides rh WHERE rh.comment_id = c.parent_id AND rh.claim_id = $3)))`

func hiddenCount(ctx context.Context, q db.Querier, host string, claim ids.ID, now time.Time) (int, error) {
	var n int
	err := q.QueryRow(ctx, `SELECT count(*) FROM (SELECT 1`+hiddenEntries+fmt.Sprintf(` LIMIT %d) x`, hiddenCountCap), host, now, claim).Scan(&n)
	return n, err
}

// siteMembers adds a claimed host's members to the first page of read:
// claimed, hidden_count and the pinned comment, which also keeps its place in
// the list. It returns the comments whose mentions the answer needs.
func (s *Service) siteMembers(ctx context.Context, host string, t *thread, list []*Comment, now time.Time, out map[string]any) ([]*Comment, error) {
	if t.Claimed {
		out["claimed"] = true
	}
	if t.Hides {
		n, err := hiddenCount(ctx, s.Pool, host, *t.Claim, now)
		if err != nil {
			return nil, err
		}
		if n > 0 {
			out["hidden_count"] = n
		}
	}
	if t.Pinned == nil {
		return list, nil
	}
	for _, c := range list {
		if c.ID == *t.Pinned {
			if c.State == "visible" && t.PinnedAt != nil && c.created.Equal(*t.PinnedAt) {
				out["pinned"] = c
			}
			return list, nil
		}
	}
	pin, err := listTop(ctx, s.Pool, t.Claim, ` WHERE c.host = $1 AND`+liveRoot+` AND c.state = 'visible' AND c.id = $3 AND c.created_at = $4`, ``,
		host, now, *t.Pinned, t.PinnedAt)
	if err != nil || len(pin) == 0 {
		return list, err
	}
	out["pinned"] = pin[0]
	return append(append([]*Comment(nil), list...), pin[0]), nil
}

// hiddenEntry is one row of the hidden list: a comment, and for a reply the
// comment it is under.
type hiddenEntry struct {
	Comment *Comment `json:"comment"`
	Parent  *Comment `json:"parent,omitempty"`
}

// HandleHidden is POST /v1/comments/hidden: a page of what the site's owner
// hid, newest comment first. Everyone may read it. No session.
func (s *Service) HandleHidden(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Host   string  `json:"host"`
		Cursor *string `json:"cursor"`
	}
	if err := s.readBody(w, r, &req); err != nil {
		return err
	}
	t, err := s.readable(ctx, req.Host, true)
	if err != nil {
		return err
	}
	after, afterID, err := parseCursor(req.Cursor)
	if err != nil {
		return err
	}
	out := map[string]any{"entries": []hiddenEntry{}}
	if t.Claim == nil {
		httpx.WriteJSON(w, http.StatusOK, out)
		return nil
	}
	now := s.now()
	list, err := collectSite(s.Pool.Query(ctx, siteSelect(3)+` WHERE c.id IN (SELECT c.id`+hiddenEntries+`)
		AND ($4::timestamptz IS NULL OR (c.created_at, c.id) < ($4, $5))
		ORDER BY c.created_at DESC, c.id DESC LIMIT $6`, req.Host, now, *t.Claim, after, afterID, hiddenPageSize+1))
	if err != nil {
		return err
	}
	list, next := page(list, hiddenPageSize)
	var roots []ids.ID
	for _, c := range list {
		if c.ParentID != nil {
			roots = append(roots, *c.ParentID)
		}
	}
	parents := map[ids.ID]*Comment{}
	all := list
	if len(roots) > 0 {
		got, err := listTop(ctx, s.Pool, t.Claim, ` WHERE c.host = $1 AND`+liveRoot+` AND c.id = ANY($3)`, ``, req.Host, now, roots)
		if err != nil {
			return err
		}
		for _, c := range got {
			parents[c.ID] = c
		}
		all = append(append([]*Comment(nil), list...), got...)
	}
	if err := s.attachMentions(ctx, s.Pool, all...); err != nil {
		return err
	}
	entries := []hiddenEntry{}
	for _, c := range list {
		e := hiddenEntry{Comment: c}
		if c.ParentID != nil {
			if e.Parent = parents[*c.ParentID]; e.Parent == nil {
				continue // its thread went, or was hidden, between the two reads
			}
		}
		entries = append(entries, e)
	}
	out["entries"] = entries
	if next != nil {
		out["next"] = *next
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// holds is the holder's claim on a host when this account may act now: the
// powers' clock is read here, in every use (§2.5). Anyone else is refused.
func holds(ctx context.Context, q db.Querier, host string, account ids.ID, now time.Time, lock string) (ids.ID, error) {
	var claim ids.ID
	err := q.QueryRow(ctx, `SELECT id FROM site_claims WHERE host = $1 AND account_id = $2 AND state = 'active'
		AND confirmed_until > $3 AND effects_until > $3`+lock, host, account, now).Scan(&claim)
	if errors.Is(err, pgx.ErrNoRows) {
		return claim, httpx.ErrForbidden
	}
	return claim, err
}

// siteAct runs one of the holder's acts on a comment: act changes the row
// under the locks and reports whether anything changed. Only a change is
// counted (L23) and logged.
func (s *Service) siteAct(w http.ResponseWriter, r *http.Request, action string,
	act func(ctx context.Context, tx pgx.Tx, claim ids.ID, c, root *row, now time.Time) (bool, error)) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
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
	n := 0
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		var host string
		err := tx.QueryRow(ctx, `SELECT host FROM comments WHERE id = $1`, id).Scan(&host)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrNotFound
		}
		if err != nil {
			return err
		}
		// Refused before any lock on the comment, and again under the
		// claim's: it may end in between.
		if _, err := holds(ctx, tx, host, sess.Account, now, ""); err != nil {
			return err
		}
		c, root, err := lockWithRoot(ctx, tx, id)
		if err != nil {
			return err
		}
		if c == nil {
			return httpx.ErrNotFound
		}
		claim, err := holds(ctx, tx, c.Host, sess.Account, now, " FOR UPDATE")
		if err != nil {
			return err
		}
		changed, err := act(ctx, tx, claim, c, root, now)
		if err != nil {
			return err
		}
		if changed {
			// The caller's own counter, under its guard.
			if err := ratelimit.CountScoped(ctx, tx, now, sess.Account, "claim_act", c.Host, siteActsHour, 1, ratelimit.Hour); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO site_claim_log (at, claim_id, host, actor, action, detail) VALUES ($1, $2, $3, $4, $5, $6)`,
				now, claim, c.Host, sess.Account, action, c.ID.String()); err != nil {
				return err
			}
		}
		n, err = hiddenCount(ctx, tx, c.Host, claim, now)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"hidden_count": n})
	return nil
}

// HandleHide is PUT /v1/comments/{id}/hide. It takes the pin off the comment
// it hides.
func (s *Service) HandleHide(w http.ResponseWriter, r *http.Request) error {
	return s.siteAct(w, r, "hid", func(ctx context.Context, tx pgx.Tx, claim ids.ID, c, root *row, now time.Time) (bool, error) {
		if ok, err := readableLocked(ctx, tx, c, root, now); err != nil {
			return false, err
		} else if !ok {
			return false, httpx.ErrNotFound
		}
		// A row left by a claim that ended is taken over.
		tag, err := tx.Exec(ctx, `INSERT INTO site_claim_hides (comment_id, claim_id, root_id, at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (comment_id) DO UPDATE SET claim_id = EXCLUDED.claim_id, at = EXCLUDED.at
			WHERE site_claim_hides.claim_id <> EXCLUDED.claim_id`, c.ID, claim, c.Parent, now)
		if err != nil || tag.RowsAffected() == 0 {
			return false, err
		}
		_, err = tx.Exec(ctx, `UPDATE site_claims SET pinned = NULL, pinned_at = NULL WHERE id = $1 AND pinned = $2`, claim, c.ID)
		return true, err
	})
}

// HandleUnhide is DELETE /v1/comments/{id}/hide. It works whatever the
// comment's state now is.
func (s *Service) HandleUnhide(w http.ResponseWriter, r *http.Request) error {
	return s.siteAct(w, r, "unhid", func(ctx context.Context, tx pgx.Tx, claim ids.ID, c, _ *row, _ time.Time) (bool, error) {
		tag, err := tx.Exec(ctx, `DELETE FROM site_claim_hides WHERE comment_id = $1 AND claim_id = $2`, c.ID, claim)
		return tag.RowsAffected() > 0, err
	})
}

// HandlePin is PUT /v1/comments/{id}/pin: one visible top-level comment that
// is not hidden. It replaces the last pin.
func (s *Service) HandlePin(w http.ResponseWriter, r *http.Request) error {
	return s.siteAct(w, r, "pinned", func(ctx context.Context, tx pgx.Tx, claim ids.ID, c, root *row, now time.Time) (bool, error) {
		ok, err := readableLocked(ctx, tx, c, root, now)
		if err != nil {
			return false, err
		}
		var hid bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM site_claim_hides WHERE comment_id = $1 AND claim_id = $2)`, c.ID, claim).Scan(&hid); err != nil {
			return false, err
		}
		if !ok || hid || c.Parent != nil {
			return false, httpx.ErrNotFound
		}
		tag, err := tx.Exec(ctx, `UPDATE site_claims SET pinned = $2, pinned_at = $3
			WHERE id = $1 AND (pinned, pinned_at) IS DISTINCT FROM ($2, $3)`, claim, c.ID, c.Created)
		return tag.RowsAffected() > 0, err
	})
}

// HandleUnpin is DELETE /v1/comments/{id}/pin.
func (s *Service) HandleUnpin(w http.ResponseWriter, r *http.Request) error {
	return s.siteAct(w, r, "unpinned", func(ctx context.Context, tx pgx.Tx, claim ids.ID, c, _ *row, _ time.Time) (bool, error) {
		tag, err := tx.Exec(ctx, `UPDATE site_claims SET pinned = NULL, pinned_at = NULL WHERE id = $1 AND pinned = $2`, claim, c.ID)
		return tag.RowsAffected() > 0, err
	})
}
