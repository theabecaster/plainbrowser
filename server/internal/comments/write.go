package comments

import (
	"bytes"
	"context"
	"encoding/json/jsontext"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/ratelimit"
)

// row is a comment as a write reads it under its lock.
type row struct {
	ID         ids.ID
	Host       string
	Parent     *ids.ID
	Account    *ids.ID
	State      string
	Body       *string
	LikeCount  int
	ReplyCount int
	Created    time.Time
	Expires    *time.Time
}

const rowSelect = `SELECT id, host, parent_id, account_id, state, body, like_count, reply_count, created_at, expires_at FROM comments`

func scanRow(r pgx.Row) (*row, error) {
	var c row
	err := r.Scan(&c.ID, &c.Host, &c.Parent, &c.Account, &c.State, &c.Body, &c.LikeCount, &c.ReplyCount, &c.Created, &c.Expires)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return &c, err
}

// lockWithRoot locks a comment in §11's order: its root first for a
// reply, then the comment. For a top-level comment root is the comment
// itself. Both are nil when the comment does not exist.
func lockWithRoot(ctx context.Context, tx pgx.Tx, id ids.ID) (c, root *row, err error) {
	var parent *ids.ID
	err = tx.QueryRow(ctx, `SELECT parent_id FROM comments WHERE id = $1`, id).Scan(&parent)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil, nil
	}
	if err != nil {
		return nil, nil, err
	}
	if parent != nil {
		if root, err = scanRow(tx.QueryRow(ctx, rowSelect+` WHERE id = $1 FOR UPDATE`, *parent)); err != nil {
			return nil, nil, err
		}
	}
	// A reply never changes its parent and goes with it, so the row read
	// above without a lock still names the right root.
	if c, err = scanRow(tx.QueryRow(ctx, rowSelect+` WHERE id = $1 FOR UPDATE`, id)); err != nil || c == nil {
		return nil, nil, err
	}
	if parent == nil {
		root = c
	}
	if root == nil {
		return nil, nil, nil
	}
	return c, root, nil
}

func banned(ctx context.Context, q db.Querier, account *ids.ID) (bool, error) {
	if account == nil {
		return false, nil
	}
	var b bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND banned_at IS NOT NULL)`, *account).Scan(&b)
	return b, err
}

// rootLive is the visibility rule for a locked top-level comment.
func rootLive(ctx context.Context, q db.Querier, root *row, now time.Time) (bool, error) {
	if root.Parent != nil || (root.State != "visible" && root.State != "deleted") || root.Expires == nil || !root.Expires.After(now) {
		return false, nil
	}
	b, err := banned(ctx, q, root.Account)
	return !b, err
}

// readableLocked is the visibility rule for a locked comment that a
// reader could act on: its root is live, and it is itself visible and its
// author not banned.
func readableLocked(ctx context.Context, q db.Querier, c, root *row, now time.Time) (bool, error) {
	if ok, err := rootLive(ctx, q, root, now); err != nil || !ok {
		return false, err
	}
	if c.State != "visible" {
		return false, nil
	}
	if c == root {
		return true, nil
	}
	b, err := banned(ctx, q, c.Account)
	return !b, err
}

// limit picks a limit by the account's age.
func limit(a *actor, young, older int) int {
	if a.New {
		return young
	}
	return older
}

// HandlePost is POST /v1/comments: a comment or a reply. The id the
// device chose is the retry key.
func (s *Service) HandlePost(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		ID       ids.ID  `json:"id"`
		Host     string  `json:"host"`
		ParentID *ids.ID `json:"parent_id"`
		ReplyTo  *ids.ID `json:"reply_to"`
		Body     string  `json:"body"`
		// Mentions of friends (mentions.go): kept raw and read only while
		// the feature is on, so with it off the member is ignored whatever
		// it holds, as before the feature.
		Mentions jsontext.Value `json:"mentions"`
	}
	if err := decode(w, r, &req); err != nil {
		return err
	}
	// Nothing about the comment is judged yet: a used id is answered
	// first, under the guard.
	body, bodyOK := CleanBody(req.Body)
	hash := contentHash(req.Host, req.ParentID, req.ReplyTo, body)
	links := ParseLinks(body)
	// A fault in the mentions is answered only for a new comment: a retry
	// of a stored one gets the stored comment, whatever it sends (§1.1).
	var mentions []mentionIn
	var mentionsErr error
	if bodyOK && len(req.Mentions) > 0 {
		mentions, mentionsErr = parseMentions(req.Body, body, req.Mentions)
	}
	var out *Comment
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		// The mentioned accounts first, before the guard (mentions.go).
		if err := lockMentioned(ctx, tx, mentions); err != nil {
			return err
		}
		me, err := s.enter(ctx, tx, sess, now)
		if err != nil {
			return err
		}
		// The id first: a retry after a lost answer gets the stored
		// comment, before any filter or limit could refuse it.
		var owner *ids.ID
		var stored []byte
		err = tx.QueryRow(ctx, `SELECT account_id, body_hash FROM comments WHERE id = $1`, req.ID).Scan(&owner, &stored)
		if err == nil {
			if owner == nil || *owner != sess.Account || !bodyOK || !bytes.Equal(stored, hash) {
				return errIDReused
			}
			if out, err = scanComment(tx.QueryRow(ctx, commentSelect+` WHERE c.id = $1`, req.ID)); err != nil {
				return err
			}
			return s.attachMentions(ctx, tx, out)
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if mentionsErr != nil {
			return mentionsErr
		}
		// An id a moderation decision still names (its comment expired or
		// was deleted) is never a new comment's: the decision, its appeal
		// and the operator's commands would act on the new one.
		var named bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM mod_events WHERE comment_id = $1)`, req.ID).Scan(&named); err != nil {
			return err
		}
		if named {
			return errIDReused
		}
		// A new comment: its shape.
		if !ValidKey(req.Host) {
			return errBadHost
		}
		if _, v7 := req.ID.V7Time(); !v7 || !bodyOK || (req.ReplyTo != nil && req.ParentID == nil) {
			return httpx.ErrMalformed
		}
		// The switches, read without a lock.
		mode, err := modeOf(ctx, tx, req.Host, now)
		if err != nil {
			return err
		}
		if err := writable(mode); err != nil {
			return err
		}
		// Filters. The word filter's refusals are counted (after the
		// rollback, below), and an account past the day's limit is
		// refused before the filter runs, so a list cannot be read out
		// by probing it word by word.
		if err := ratelimit.Check(ctx, tx, now, limBlockedText, idKey(sess.Account)); err != nil {
			return err
		}
		if s.blockedWord(body) {
			return errBlockedText
		}
		if len(links) > 0 && me.New {
			return errLinksNotAllowed
		}
		if len(links) > maxLinks {
			return errTooManyLinks
		}
		for _, l := range links {
			if s.blockedLink(l.URL) {
				return errBlockedLink
			}
		}
		var dup bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comments WHERE account_id = $1 AND host = $2
			AND created_at > $3 AND body = $4)`, sess.Account, req.Host, now.Add(-duplicateSpan), body).Scan(&dup); err != nil {
			return err
		}
		if dup {
			return errDuplicate
		}
		// Limits: the account's counters under its guard, then the
		// host-wide one, whose upsert serializes posts on the host.
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "comment_hour", limit(me, 5, 30), 1, ratelimit.Hour); err != nil {
			return err
		}
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "comment_day", limit(me, 20, 200), 1, ratelimit.Day); err != nil {
			return err
		}
		if err := ratelimit.CountScoped(ctx, tx, now, sess.Account, "comment_host_hour", req.Host, limit(me, 3, 10), 1, ratelimit.Hour); err != nil {
			return err
		}
		if mode == modeSlow {
			if err := ratelimit.CountScoped(ctx, tx, now, sess.Account, "comment_slow", req.Host, 1, 1, slowWindow); err != nil {
				return err
			}
		}
		if ok, wait, err := ratelimit.Take(ctx, tx, now, ids.Nil, "host_minute", req.Host, hostPerMinute, ratelimit.Minute); err != nil {
			return err
		} else if !ok {
			return hostBusy(wait)
		}
		var expires *time.Time
		if req.ParentID == nil {
			t := now.Add(lifeAfterReply)
			expires = &t
		} else {
			// The parent, locked: live, top-level and of this host.
			parent, err := scanRow(tx.QueryRow(ctx, rowSelect+` WHERE id = $1 FOR UPDATE`, *req.ParentID))
			if err != nil {
				return err
			}
			if parent != nil && parent.Parent != nil {
				return httpx.ErrMalformed // a reply names its top-level comment
			}
			if parent == nil || parent.Host != req.Host {
				return httpx.ErrNotFound
			}
			if live, err := rootLive(ctx, tx, parent, now); err != nil {
				return err
			} else if !live {
				return httpx.ErrNotFound
			}
			if req.ReplyTo != nil && (parent.Account == nil || *parent.Account != *req.ReplyTo) {
				// Else the author of a visible reply in this sub-thread.
				var in bool
				if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comments WHERE parent_id = $1 AND account_id = $2 AND state = 'visible')`,
					parent.ID, *req.ReplyTo).Scan(&in); err != nil {
					return err
				}
				if !in {
					return httpx.ErrMalformed
				}
			}
			// A reply extends the thread's life, up to the cap (§7).
			exp := now.Add(lifeAfterReply)
			if hardEnd := parent.Created.Add(lifeCap); hardEnd.Before(exp) {
				exp = hardEnd
			}
			if _, err := tx.Exec(ctx, `UPDATE comments SET reply_count = reply_count + 1, last_reply_at = $2, expires_at = $3 WHERE id = $1`,
				parent.ID, now, exp); err != nil {
				return err
			}
		}
		_, err = tx.Exec(ctx, `INSERT INTO comments (id, host, parent_id, reply_to, account_id, body, body_hash, state, author_tag,
				created_at, last_reply_at, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'visible', $8, $9, $9, $10)`,
			req.ID, req.Host, req.ParentID, req.ReplyTo, sess.Account, body, hash, AuthorTag(req.Host, sess.Account), now, expires)
		if err != nil {
			return err
		}
		if err := s.storeMentions(ctx, tx, now, req.ID, sess.Account, body, mentions); err != nil {
			return err
		}
		if out, err = scanComment(tx.QueryRow(ctx, commentSelect+` WHERE c.id = $1`, req.ID)); err != nil {
			return err
		}
		return s.attachMentions(ctx, tx, out)
	})
	if err != nil {
		if db.IsUnique(err, "comments_pkey") {
			return errIDReused // another account took the id meanwhile
		}
		if errors.Is(err, errBlockedText) {
			return s.countBlockedText(ctx, sess.Account)
		}
		return err
	}
	httpx.WriteJSON(w, http.StatusCreated, out)
	return nil
}

// limBlockedText is the probing limit (docs/research/private-tuning-design.md
// §2): an account's blocked_text refusals in a UTC day. Past it, posting
// answers 429 rate_limited until the next day, which the app shows as "You
// can post again in …". A person rarely trips the filter this often.
var limBlockedText = ratelimit.Rule{Bucket: "comment_blocked", Limit: 10, Window: 24 * time.Hour}

// countBlockedText counts a blocked_text refusal in its own committed
// statement, after the post's transaction rolled back (so it holds no second
// connection, as auth's failure counters), and independent of the request's
// cancellation. The count is a reservation (one statement looks and
// counts), so concurrent refusals never answer blocked_text more than the
// limit allows: past it, the refusal answers the limit's 429 instead. A
// refusal that cannot be counted answers a server error, never
// blocked_text: an uncounted refusal would be a free probe.
func (s *Service) countBlockedText(ctx context.Context, account ids.ID) error {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	err := ratelimit.Reserve(ctx, s.Pool, s.now(), limBlockedText, idKey(account))
	var limited *httpx.Error
	switch {
	case err == nil:
		return errBlockedText
	case errors.As(err, &limited):
		return limited
	default:
		s.Log.Error("blocked_text count failed", "bucket", limBlockedText.Bucket)
		return httpx.ErrInternal
	}
}

func pathID(r *http.Request) (ids.ID, error) {
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return id, httpx.ErrNotFound
	}
	return id, nil
}

// HandleDelete is DELETE /v1/comments/{id}: the author's delete (§7). It
// works in every mode; a repeat answers 204.
func (s *Service) HandleDelete(w http.ResponseWriter, r *http.Request) error {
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
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := s.enter(ctx, tx, sess, s.now()); err != nil {
			return err
		}
		c, root, err := lockWithRoot(ctx, tx, id)
		if err != nil || c == nil {
			return err // gone already
		}
		if c.Account == nil || *c.Account != sess.Account {
			if c.Account == nil && c.State == "deleted" {
				return nil
			}
			return httpx.ErrForbidden
		}
		return deleteOwn(ctx, tx, c, root, s.now())
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}

// deleteOwn is §7's delete rule for a comment its author deletes. The
// caller holds the root's and the comment's locks.
func deleteOwn(ctx context.Context, tx pgx.Tx, c, root *row, now time.Time) error {
	switch c.State {
	case "deleted":
		return nil
	case "held", "removed":
		// Its author no longer sees it. The text goes; the state stays
		// hidden for good, so a deletion never loosens moderation. The
		// report keeps its copy. Its decision closes (E9).
		if err := deleteHidden(ctx, tx, c, now); err != nil {
			return err
		}
		return dropClearedMentions(ctx, tx, &c.ID)
	}
	if c != root {
		// A visible reply goes.
		if _, err := tx.Exec(ctx, `DELETE FROM comments WHERE id = $1`, c.ID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE comments SET reply_count = greatest(reply_count - 1, 0) WHERE id = $1`, root.ID); err != nil {
			return err
		}
		// A "Deleted comment" that lost its last reply holds no place for
		// anyone: it goes too.
		_, err := tx.Exec(ctx, `DELETE FROM comments r WHERE r.id = $1 AND r.state = 'deleted'
			AND NOT EXISTS (SELECT 1 FROM comments x WHERE x.parent_id = r.id)`, root.ID)
		return err
	}
	// A visible top-level comment: without replies it goes; with replies
	// it stays as "Deleted comment", so its sub-thread keeps its place.
	var replies bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comments WHERE parent_id = $1)`, c.ID).Scan(&replies); err != nil {
		return err
	}
	if !replies {
		_, err := tx.Exec(ctx, `DELETE FROM comments WHERE id = $1`, c.ID)
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM comment_likes WHERE comment_id = $1`, c.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE comments SET state = 'deleted', body = NULL, like_count = 0 WHERE id = $1`, c.ID); err != nil {
		return err
	}
	return dropClearedMentions(ctx, tx, &c.ID)
}

// HandleLike is PUT /v1/comments/{id}/like. A repeat changes nothing.
func (s *Service) HandleLike(w http.ResponseWriter, r *http.Request) error {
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
	count := 0
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		me, err := s.enter(ctx, tx, sess, now)
		if err != nil {
			return err
		}
		c, root, err := lockWithRoot(ctx, tx, id)
		if err != nil {
			return err
		}
		if c == nil {
			return httpx.ErrNotFound
		}
		mode, err := modeOf(ctx, tx, c.Host, now)
		if err != nil {
			return err
		}
		if err := writable(mode); err != nil {
			return err
		}
		if ok, err := readableLocked(ctx, tx, c, root, now); err != nil {
			return err
		} else if !ok {
			return httpx.ErrNotFound
		}
		count = c.LikeCount
		tag, err := tx.Exec(ctx, `INSERT INTO comment_likes (comment_id, account_id, at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`,
			c.ID, sess.Account, now)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		// Only a like that changed the state counts toward the limit.
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "comment_like", limit(me, 60, 300), 1, ratelimit.Hour); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `UPDATE comments SET like_count = like_count + 1 WHERE id = $1 RETURNING like_count`, c.ID).Scan(&count)
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"like_count": count, "liked": true})
	return nil
}

// HandleUnlike is DELETE /v1/comments/{id}/like. It has no visibility or
// mode check: an existing like can always be taken back.
func (s *Service) HandleUnlike(w http.ResponseWriter, r *http.Request) error {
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
	count := 0
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		c, _, err := lockWithRoot(ctx, tx, id)
		if err != nil {
			return err
		}
		if c == nil {
			return httpx.ErrNotFound
		}
		count = c.LikeCount
		tag, err := tx.Exec(ctx, `DELETE FROM comment_likes WHERE comment_id = $1 AND account_id = $2`, c.ID, sess.Account)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		// It counts toward the like limit, but the limit never refuses it.
		if err := ratelimit.AddScoped(ctx, tx, now, sess.Account, "comment_like", "", 1, ratelimit.Hour); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `UPDATE comments SET like_count = greatest(like_count - 1, 0) WHERE id = $1 RETURNING like_count`, c.ID).Scan(&count)
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"like_count": count, "liked": false})
	return nil
}

// HandleReport is POST /v1/comments/{id}/report (§10). One report per
// reporter per comment: a repeat, with any report_id, answers the first
// and changes nothing. One report never hides anything by itself; the
// automatic hold needs several (moderation §5.5). It works in every mode.
func (s *Service) HandleReport(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := pathID(r)
	if err != nil {
		return err
	}
	var req struct {
		ReportID ids.ID  `json:"report_id"`
		Category int     `json:"category"`
		Note     *string `json:"note"`
	}
	if err := decode(w, r, &req); err != nil {
		return err
	}
	if _, v7 := req.ReportID.V7Time(); !v7 || req.Category < 1 || req.Category > 5 || (req.Note != nil && !noteOK(*req.Note)) {
		return httpx.ErrMalformed
	}
	answer, stored := req.ReportID, false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		answer, stored = req.ReportID, false
		// Locks, as a Messages report takes them (moderation 5.2 step 3):
		// the reported account (FOR SHARE; Delete Account and a ban take it
		// FOR UPDATE) and its pending case, before the reporter's guard. So
		// a deletion either sees this report or finishes before it.
		var author *ids.ID
		err := tx.QueryRow(ctx, `SELECT account_id FROM comments WHERE id = $1`, id).Scan(&author)
		if errors.Is(err, pgx.ErrNoRows) {
			author = nil
		} else if err != nil {
			return err
		}
		if author != nil {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR SHARE`, *author); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `SELECT 1 FROM pending_cases WHERE account_id = $1 FOR SHARE`, *author); err != nil {
				return err
			}
		}
		if _, err := s.enter(ctx, tx, sess, now); err != nil {
			return err
		}
		// The first report of this comment by this reporter is the answer,
		// even after the comment itself is gone.
		err = tx.QueryRow(ctx, `SELECT id FROM comment_reports WHERE comment_id = $1 AND reporter = $2`, id, sess.Account).Scan(&answer)
		if err == nil {
			return nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		answer = req.ReportID
		c, err := scanRow(tx.QueryRow(ctx, rowSelect+` WHERE id = $1 FOR UPDATE`, id))
		if err != nil {
			return err
		}
		// A comment without text ("Deleted comment", or one its author
		// cleared) holds nothing to report.
		if c == nil || c.Body == nil || c.Account == nil {
			return httpx.ErrNotFound
		}
		if *c.Account == sess.Account {
			return httpx.ErrMalformed // not one's own
		}
		if author == nil || *author != *c.Account {
			// The row appeared after the locks were taken: start over.
			return errStartOver
		}
		// An id a purged report's entry, hold or keep still names is not a
		// new report's (modevents.ReportIDNamed).
		if named, err := modevents.ReportIDNamed(ctx, tx, modevents.ReportComment, req.ReportID); err != nil {
			return err
		} else if named {
			return errIDReused
		}
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "report", reportsPerDay, 1, ratelimit.Day); err != nil {
			return err
		}
		copied, err := mentionsCopy(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO comment_reports (id, comment_id, reporter, category, note, host, author, body_copy, mentions_copy, created_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`, req.ReportID, c.ID, sess.Account, req.Category, req.Note, c.Host, *c.Account, *c.Body, copied, now)
		if db.IsUnique(err, "comment_reports_pkey") {
			return errIDReused
		}
		stored = err == nil
		return err
	})
	if err != nil {
		return err
	}
	// After the commit: the automatic hold, the owner push and the alert
	// job's wake. A failure never fails the report; the alert job tries
	// the hold again within a minute.
	if stored {
		bg := context.WithoutCancel(ctx)
		hctx, cancel := context.WithTimeout(bg, 5*time.Second)
		if _, err := AutoHold(hctx, s.Pool, id, s.Hold, s.now()); err != nil {
			s.Log.Error("comment report", "kind", "auto_hold")
		}
		cancel()
		if s.OwnerPush != nil {
			if err := s.OwnerPush(bg); err != nil {
				s.Log.Error("comment report", "kind", "owner_push")
			}
		}
		if s.ReportStored != nil {
			s.ReportStored()
		}
	}
	httpx.WriteJSON(w, http.StatusAccepted, map[string]any{"report_id": answer, "status": "received"})
	return nil
}

// errStartOver makes db.Tx run the transaction again.
var errStartOver error = startOver{}

type startOver struct{}

func (startOver) Error() string    { return "comments: start over" }
func (startOver) SQLState() string { return "40001" }

// likedPageSize is how many ids one page of GET /v1/comments/liked holds.
const likedPageSize = 1000

// HandleLiked is GET /v1/comments/liked: the ids of the comments this
// account likes, newest like first, so the filled hearts follow the account
// to every phone (owner rule: user data belongs to the account). It names
// no host and the read routes stay without an account: the server learns
// nothing it does not already hold. Optional query cursor: the next of the
// page before.
func (s *Service) HandleLiked(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	if err := noBody(w, r); err != nil {
		return err
	}
	q := r.URL.Query()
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
	type like struct {
		id ids.ID
		at time.Time
	}
	var list []like
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := s.enter(ctx, tx, sess, s.now()); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT l.comment_id, l.at FROM comment_likes l JOIN comments c ON c.id = l.comment_id
			WHERE l.account_id = $1 AND c.state = 'visible'
			AND ($2::timestamptz IS NULL OR (l.at, l.comment_id) < ($2, $3))
			ORDER BY l.at DESC, l.comment_id DESC LIMIT $4`, sess.Account, after, afterID, likedPageSize+1)
		if err != nil {
			return err
		}
		list, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (like, error) {
			var l like
			return l, r.Scan(&l.id, &l.at)
		})
		return err
	})
	if err != nil {
		return err
	}
	out := map[string]any{}
	if len(list) > likedPageSize {
		list = list[:likedPageSize]
		next := cursorOf(&Comment{ID: list[len(list)-1].id, created: list[len(list)-1].at})
		out["next"] = next
	}
	liked := make([]string, len(list))
	for i, l := range list {
		liked[i] = l.id.String()
	}
	out["liked"] = liked
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// idKey is an account id as a rate_limits key.
func idKey(id ids.ID) []byte { return id[:] }
