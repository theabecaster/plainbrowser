package comments

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/effects"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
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
	// This build's own move: its decision keeps the reports it rests on
	// (KeepReports), so 0031's comments_kept, which keeps the previous
	// build's, passes it (the mark is local to the transaction, and put
	// back right after).
	if _, err := tx.Exec(ctx, `SELECT set_config('plain.own_move', 'on', true)`); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `UPDATE comments SET state = $2 WHERE id = $1`, c.ID, state)
	if _, err2 := tx.Exec(ctx, `SELECT set_config('plain.own_move', 'off', true)`); err == nil {
		err = err2
	}
	if err != nil {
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
	_, err = tx.Exec(ctx, `UPDATE comments SET reply_count = greatest(reply_count + $2, 0) WHERE id = $1`, root.ID, delta)
	return err
}

// closeReports closes the comment's open reports with outcome and gives
// each reporter its quiet "Report reviewed" entry (design §11 step 5). It
// returns the reports it closed: the ones the decision rests on.
func closeReports(ctx context.Context, tx pgx.Tx, comment ids.ID, outcome string, now time.Time) ([]ids.ID, error) {
	rows, err := tx.Query(ctx, `UPDATE comment_reports SET state = 'closed', outcome = $2, closed_at = $3 WHERE comment_id = $1 AND state = 'open'
		RETURNING id, reporter, created_at, host`, comment, outcome, now)
	if err != nil {
		return nil, err
	}
	type closed struct {
		id, reporter ids.ID
		at           time.Time
		host         string
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (closed, error) {
		var c closed
		return c, r.Scan(&c.id, &c.reporter, &c.at, &c.host)
	})
	if err != nil {
		return nil, err
	}
	effects.Closed(ctx, tx, len(list))
	var out []ids.ID
	for _, c := range list {
		host := c.host
		if err := modevents.ReportOutcome(ctx, tx, modevents.ReportComment, c.reporter, c.id, c.at, &host, outcome != "no_action", now); err != nil {
			return nil, err
		}
		out = append(out, c.id)
	}
	return out, nil
}

// HoldRule is the automatic hold (moderation §5.5): a visible comment is
// held once Reporters counted accounts have an open report of it. A
// reporter counts when its account is active, not banned, at least MinAge
// old when it reported, and not blocked by the comment's author (a
// person the author blocked is in a quarrel with them, not a neutral
// reader). At most PerDay automatic holds a UTC day. Reporters 0: off.
type HoldRule struct {
	Reporters int
	MinAge    time.Duration
	PerDay    int
}

// AutoHoldCommand is the ops_log command of an automatic hold. Its note is
// the comment id, then why.
const AutoHoldCommand = "comments auto-hold"

// counted is the rule's test of one open report r (with its reporter's
// account a) of a comment whose author is c.account_id.
const counted = ` r.state = 'open' AND a.state = 'active' AND a.banned_at IS NULL
	AND a.created_at <= r.created_at - $2::interval
	AND NOT EXISTS (SELECT 1 FROM blocks b WHERE b.blocker = c.account_id AND b.blocked = r.reporter) `

func interval(d time.Duration) string { return fmt.Sprintf("%d seconds", int64(d/time.Second)) }

// countedReporters counts the reporters of a comment the rule counts.
func countedReporters(ctx context.Context, q db.Querier, c *row, minAge time.Duration) (int, error) {
	var n int
	err := q.QueryRow(ctx, `SELECT count(DISTINCT r.reporter) FROM comment_reports r JOIN accounts a ON a.id = r.reporter
		JOIN comments c ON c.id = r.comment_id WHERE r.comment_id = $1 AND`+counted, c.ID, interval(minAge)).Scan(&n)
	return n, err
}

// AutoHoldDue lists the visible comments the rule's count of reporters
// reached, oldest report first: the candidates for AutoHold (the alert
// job's sweep). Reports the rule does not count never fill the list.
func AutoHoldDue(ctx context.Context, q db.Querier, rule HoldRule) ([]ids.ID, error) {
	if rule.Reporters < 2 {
		return nil, nil
	}
	rows, err := q.Query(ctx, `SELECT r.comment_id FROM comment_reports r JOIN accounts a ON a.id = r.reporter
		JOIN comments c ON c.id = r.comment_id WHERE c.state = 'visible' AND`+counted+`
		GROUP BY r.comment_id HAVING count(DISTINCT r.reporter) >= $1
		ORDER BY min(r.created_at), r.comment_id LIMIT 100`, rule.Reporters, interval(rule.MinAge))
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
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
