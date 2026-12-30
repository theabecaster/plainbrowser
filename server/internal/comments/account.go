package comments

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// What other layers' transactions do to comments. These take a transaction and
// no session, and import neither auth's nor the devices layer's code, so both
// can call them.

// lockTouched locks every comment an account-wide change writes: the comments
// the account wrote when written is set, the roots of its replies, the comments
// it liked and their roots. Top-level rows go first in ascending id, then
// replies in ascending id. It returns the roots.
func lockTouched(ctx context.Context, tx pgx.Tx, account ids.ID, written bool) ([]ids.ID, error) {
	rows, err := tx.Query(ctx, `SELECT id FROM comments WHERE parent_id IS NULL AND id IN (
			SELECT coalesce(c.parent_id, c.id) FROM comments c WHERE $2 AND c.account_id = $1
			UNION
			SELECT coalesce(c.parent_id, c.id) FROM comment_likes l JOIN comments c ON c.id = l.comment_id WHERE l.account_id = $1)
		ORDER BY id FOR UPDATE`, account, written)
	if err != nil {
		return nil, err
	}
	roots, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return nil, err
	}
	_, err = tx.Exec(ctx, `SELECT 1 FROM comments WHERE parent_id IS NOT NULL AND id IN (
			SELECT c.id FROM comments c WHERE $2 AND c.account_id = $1
			UNION
			SELECT l.comment_id FROM comment_likes l WHERE l.account_id = $1)
		ORDER BY id FOR UPDATE`, account, written)
	return roots, err
}

// removeLikes deletes the account's likes and lowers each count. The
// caller holds the comments' locks.
func removeLikes(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `UPDATE comments SET like_count = greatest(like_count - 1, 0)
		WHERE id IN (SELECT comment_id FROM comment_likes WHERE account_id = $1)`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `DELETE FROM comment_likes WHERE account_id = $1`, account)
	return err
}

// shiftReplyCounts adds delta to the reply_count of each root for every visible
// reply the account wrote. The caller holds the roots' locks.
func shiftReplyCounts(ctx context.Context, tx pgx.Tx, account ids.ID, delta int) error {
	_, err := tx.Exec(ctx, `UPDATE comments r SET reply_count = greatest(r.reply_count + $2 * x.n, 0)
		FROM (SELECT parent_id, count(*) AS n FROM comments WHERE account_id = $1 AND parent_id IS NOT NULL AND state = 'visible' GROUP BY parent_id) x
		WHERE r.id = x.parent_id`, account, delta)
	return err
}

// BanTx is the ban's step (moderation 7.1, after its locks). The banned
// account's likes go; an unban does not bring them back. Its comments stay,
// hidden by the visibility rule while the ban stands, so each root stops
// counting its replies: "1 Reply" must never open to nothing. already: the
// account was banned before this run, and the counts moved then.
func BanTx(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error {
	if _, err := lockTouched(ctx, tx, account, true); err != nil {
		return err
	}
	if err := removeLikes(ctx, tx, account); err != nil {
		return err
	}
	if already {
		return nil
	}
	return shiftReplyCounts(ctx, tx, account, -1)
}

// UnbanTx is the unban's step: the account's visible replies are readable
// again, so their roots count them again.
func UnbanTx(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := lockTouched(ctx, tx, account, true); err != nil {
		return err
	}
	return shiftReplyCounts(ctx, tx, account, 1)
}

// DeleteAccountTx is Delete Account's step (operations 5.1 step 2). The account
// row still exists and is locked by the caller. Likes and replies go; a root
// without replies goes; one with replies keeps its place without author or
// text. A deletion never makes a hidden sub-thread readable: a held or removed
// root becomes removed, and so does every root of an account that is banned
// when it deletes itself.
func DeleteAccountTx(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	var isBanned bool
	if err := tx.QueryRow(ctx, `SELECT coalesce((SELECT banned_at IS NOT NULL FROM accounts WHERE id = $1), false)`, account).Scan(&isBanned); err != nil {
		return err
	}
	roots, err := lockTouched(ctx, tx, account, true)
	if err != nil {
		return err
	}
	if err := removeLikes(ctx, tx, account); err != nil {
		return err
	}
	// Each visible reply lowers its root's count, unless the ban already did.
	if !isBanned {
		if err := shiftReplyCounts(ctx, tx, account, -1); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(ctx, `DELETE FROM comments WHERE account_id = $1 AND parent_id IS NOT NULL`, account); err != nil {
		return err
	}
	// Its roots: without replies they go.
	if _, err := tx.Exec(ctx, `DELETE FROM comments r WHERE r.account_id = $1 AND r.parent_id IS NULL
		AND NOT EXISTS (SELECT 1 FROM comments x WHERE x.parent_id = r.id)`, account); err != nil {
		return err
	}
	// No name stays without the words it stood for.
	if _, err := tx.Exec(ctx, `DELETE FROM comment_mentions WHERE comment_id IN (SELECT id FROM comments WHERE account_id = $1)`, account); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM comment_likes WHERE comment_id IN (SELECT id FROM comments WHERE account_id = $1)`, account); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE comments SET account_id = NULL, author_tag = NULL, body = NULL, like_count = 0,
		state = CASE WHEN $2 OR state IN ('held', 'removed') THEN 'removed' ELSE 'deleted' END
		WHERE account_id = $1`, account, isBanned); err != nil {
		return err
	}
	// A "Deleted comment" of someone else that lost its last reply goes too.
	if _, err = tx.Exec(ctx, `DELETE FROM comments r WHERE r.id = ANY($1) AND r.state = 'deleted'
		AND NOT EXISTS (SELECT 1 FROM comments x WHERE x.parent_id = r.id)`, roots); err != nil {
		return err
	}
	// Mentions of the account, in anyone's comment, go (mentions.go).
	_, err = tx.Exec(ctx, `DELETE FROM comment_mentions WHERE account_id = $1`, account)
	return err
}

// OpenReportNames reports whether an open comment report names the account as
// the reported comment's author (for auth §8's pending case and moderation
// 7.5).
func OpenReportNames(ctx context.Context, q db.Querier, account ids.ID) (bool, error) {
	var open bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comment_reports WHERE state = 'open' AND author = $1)`, account).Scan(&open)
	return open, err
}

// ExpireReports is comment reports' part of the daily expire_reports job
// (moderation 9): 90 days after receipt; a held one never; one released from
// hold 7 days after the release at the earliest; one a moderation decision
// rests on (report_holds) not while that row stays.
func ExpireReports(ctx context.Context, pool interface {
	db.Beginner
	db.Querier
}, now time.Time) error {
	return modevents.PurgeReports(ctx, pool, modevents.ReportTables[1], "created_at", now)
}

// expireBatch is how many threads one transaction of the job removes.
const expireBatch = 1000

// Expire is the daily expire_comments job: it removes top-level comments past
// expires_at, in batches, each locking roots then replies; the cascade removes
// replies and likes. Reports keep their copy.
func (s *Service) Expire(ctx context.Context) error {
	// At most 10,000 batches a run: the rest waits for the next day.
	for i := 0; i < 10000; i++ {
		n := 0
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `SELECT id FROM comments WHERE parent_id IS NULL AND expires_at < $1
				ORDER BY id LIMIT $2 FOR UPDATE`, s.now(), expireBatch)
			if err != nil {
				return err
			}
			roots, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
			if err != nil {
				return err
			}
			n = len(roots)
			if n == 0 {
				return nil
			}
			if _, err := tx.Exec(ctx, `SELECT 1 FROM comments WHERE parent_id = ANY($1) ORDER BY id FOR UPDATE`, roots); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, `DELETE FROM comments WHERE id = ANY($1)`, roots)
			return err
		})
		if err != nil {
			return err
		}
		if n < expireBatch {
			return nil
		}
	}
	return nil
}
