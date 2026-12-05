package comments

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The owner's moves (§10 "plain-server additions"). plain-server calls
// them, never a request. Each takes the comment's locks in §11's order.

// ErrNoComment: no comment has that id.
var ErrNoComment = errors.New("no such comment")

// move runs one state change on a locked comment.
func move(ctx context.Context, pool db.Beginner, id ids.ID, fn func(tx pgx.Tx, c, root *row) error) error {
	return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		c, root, err := lockWithRoot(ctx, tx, id)
		if err != nil {
			return err
		}
		if c == nil {
			return ErrNoComment
		}
		return fn(tx, c, root)
	})
}

// setState writes a state. reply_count counts the replies a reader can
// open (visible, by an author who is not banned), so a reply that stops or
// starts being visible moves its root's count, unless its author is
// banned: the ban moved the count, and the unban will move it back for
// the replies that are visible then.
func setState(ctx context.Context, tx pgx.Tx, c, root *row, state string) error {
	if _, err := tx.Exec(ctx, `UPDATE comments SET state = $2 WHERE id = $1`, c.ID, state); err != nil {
		return err
	}
	if c != root {
		// Read under the root's lock, which the ban's step also takes.
		if b, err := banned(ctx, tx, c.Account); err != nil || b {
			return err
		}
	}
	delta := 0
	if c != root && c.State == "visible" && state != "visible" {
		delta = -1
	}
	if c != root && c.State != "visible" && state == "visible" {
		delta = 1
	}
	if delta == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `UPDATE comments SET reply_count = greatest(reply_count + $2, 0) WHERE id = $1`, root.ID, delta)
	return err
}

func closeReports(ctx context.Context, tx pgx.Tx, comment ids.ID, outcome string, now time.Time) error {
	_, err := tx.Exec(ctx, `UPDATE comment_reports SET state = 'closed', outcome = $2, closed_at = $3 WHERE comment_id = $1 AND state = 'open'`,
		comment, outcome, now)
	return err
}

// Hold moves a visible comment to held: hidden from all, its sub-thread
// too, while the owner looks further.
func Hold(ctx context.Context, pool db.Beginner, id ids.ID) error {
	return move(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
		if c.State != "visible" {
			return errors.New("refused: only a visible comment can be held; this one is " + c.State)
		}
		return setState(ctx, tx, c, root, "held")
	})
}

// Remove moves a comment to removed, for good, and closes its reports.
func Remove(ctx context.Context, pool db.Beginner, id ids.ID, now time.Time) error {
	return move(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
		if err := setState(ctx, tx, c, root, "removed"); err != nil {
			return err
		}
		return closeReports(ctx, tx, c.ID, "removed", now)
	})
}

// Restore moves a held comment back to visible and closes its reports
// with no_action. Nothing moves a deleted or removed comment back.
func Restore(ctx context.Context, pool db.Beginner, id ids.ID, now time.Time) error {
	return move(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
		if c.State != "held" {
			return errors.New("refused: only a held comment can be restored; this one is " + c.State)
		}
		if err := setState(ctx, tx, c, root, "visible"); err != nil {
			return err
		}
		return closeReports(ctx, tx, c.ID, "no_action", now)
	})
}

// SetHost is the per-host switch: open, slow or off. A row exists only
// where the owner set one.
func SetHost(ctx context.Context, q db.Querier, host, state, reason string, now time.Time) error {
	if !ValidKey(host) {
		return errors.New("not a host key (lowercase, no www., no port): " + host)
	}
	switch state {
	case "open":
		_, err := q.Exec(ctx, `DELETE FROM comment_hosts WHERE host = $1`, host)
		return err
	case "slow", "off":
		var r *string
		if reason != "" {
			r = &reason
		}
		_, err := q.Exec(ctx, `INSERT INTO comment_hosts (host, state, reason, changed_at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (host) DO UPDATE SET state = $2, reason = $3, changed_at = $4`, host, state, r, now)
		return err
	}
	return errors.New("the state is open, slow or off")
}

// SetOptOut adds a host to, or removes it from, the global list of sites
// whose owners asked for Site Comments off. A listed host's comments are
// kept but hidden; removing it shows them again.
func SetOptOut(ctx context.Context, q db.Querier, host string, add bool, note string, now time.Time) error {
	if !ValidKey(host) {
		return errors.New("not a host key (lowercase, no www., no port): " + host)
	}
	if !add {
		_, err := q.Exec(ctx, `DELETE FROM comment_optouts WHERE host = $1`, host)
		return err
	}
	var n *string
	if note != "" {
		n = &note
	}
	_, err := q.Exec(ctx, `INSERT INTO comment_optouts (host, requested_at, note) VALUES ($1, $2, $3)
		ON CONFLICT (host) DO UPDATE SET note = coalesce($3, comment_optouts.note)`, host, now, n)
	return err
}

// SetMode is the global switch: on, read_only or off.
func SetMode(ctx context.Context, q db.Querier, mode string) error {
	if mode != "on" && mode != "read_only" && mode != "off" {
		return errors.New("the mode is on, read-only or off")
	}
	_, err := q.Exec(ctx, `UPDATE settings SET comments_mode = $1`, mode)
	return err
}
