package auth

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/jobs"
)

// revokeBackoff is the retry schedule of auth §4.5: 1 min, 10 min, 1 h,
// 6 h, then every 24 h for 7 days, then the row is dropped.
func revokeBackoff(attempts int) (time.Duration, bool) {
	switch {
	case attempts <= 1:
		return time.Minute, true
	case attempts == 2:
		return 10 * time.Minute, true
	case attempts == 3:
		return time.Hour, true
	case attempts == 4:
		return 6 * time.Hour, true
	case attempts <= 11:
		return 24 * time.Hour, true
	}
	return 0, false
}

// RunRevocations processes the Apple revocation outbox once: every row
// whose due_at has passed, each under its subject's lock.
func (s *Service) RunRevocations(ctx context.Context) error {
	now := s.now()
	rows, err := s.Pool.Query(ctx, `SELECT id, sub FROM apple_revocations WHERE due_at <= $1 ORDER BY due_at, id LIMIT 100`, now)
	if err != nil {
		return err
	}
	type due struct {
		id  int64
		sub string
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (due, error) {
		var d due
		return d, r.Scan(&d.id, &d.sub)
	})
	if err != nil {
		return err
	}
	for _, d := range list {
		if err := s.revokeOne(ctx, d.id, d.sub); err != nil {
			return err
		}
	}
	return nil
}

func (s *Service) revokeOne(ctx context.Context, id int64, sub string) error {
	return s.withSubLock(ctx, sub, func(conn *pgxpool.Conn) error {
		now := s.now()
		var clientID, token string
		var attempts int
		var live bool
		// Read again under the lock: an adoption may have superseded it.
		err := conn.QueryRow(ctx, `SELECT client_id, token, attempts,
			EXISTS (SELECT 1 FROM apple_identities WHERE sub = $2)
			FROM apple_revocations WHERE id = $1 AND due_at <= $3`, id, sub, now).Scan(&clientID, &token, &attempts, &live)
		if err == pgx.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		if live {
			// A due row meets a live identity: revoking could end the live
			// authorization. Drop the row without calling Apple.
			_, err := conn.Exec(ctx, `DELETE FROM apple_revocations WHERE id = $1`, id)
			return err
		}
		if s.Apple.Revoke(ctx, clientID, token) == nil {
			_, err := conn.Exec(ctx, `DELETE FROM apple_revocations WHERE id = $1`, id)
			return err
		}
		attempts++
		wait, again := revokeBackoff(attempts)
		if !again {
			s.Log.Error("apple_revoke_gave_up") // no token, no sub
			_, err := conn.Exec(ctx, `DELETE FROM apple_revocations WHERE id = $1`, id)
			return err
		}
		_, err = conn.Exec(ctx, `UPDATE apple_revocations SET state = 'due', attempts = $2, due_at = $3 WHERE id = $1`, id, attempts, now.Add(wait))
		return err
	})
}

// ExpireAuth is the hourly expire_auth job (operations 5.4): expired
// sessions (each bound one ends its device), challenges, nonces, signup
// tickets, held handles, old Apple notice ids, and pending_handle accounts
// 30 days after creation.
func (s *Service) ExpireAuth(ctx context.Context) error {
	now := s.now()
	rows, err := s.Pool.Query(ctx, `SELECT DISTINCT account_id FROM sessions WHERE expires_at <= $1`, now)
	if err != nil {
		return err
	}
	accounts, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range accounts {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if a, err := lockAccount(ctx, tx, id); err != nil || a == nil {
				return err
			}
			_, err := s.endSessions(ctx, tx, id, now, `expires_at <= $2`, now)
			return err
		})
		if err != nil {
			return err
		}
	}
	for _, q := range []string{
		`DELETE FROM auth_challenges WHERE expires_at <= $1`,
		`DELETE FROM signup_tickets WHERE expires_at <= $1`,
		`DELETE FROM email_purpose_codes WHERE expires_at <= $1`,
		`DELETE FROM handles WHERE NOT active AND held_until <= $1`,
		`UPDATE invites SET reserved_until = NULL, reserved_challenge = NULL WHERE reserved_until <= $1`,
	} {
		if _, err := s.Pool.Exec(ctx, q, now); err != nil {
			return err
		}
	}
	if _, err := s.Pool.Exec(ctx, `DELETE FROM apple_notice_ids WHERE seen_at < $1`, now.Add(-31*24*time.Hour)); err != nil {
		return err
	}
	rows, err = s.Pool.Query(ctx, `SELECT id FROM accounts WHERE state = 'pending_handle' AND created_at <= $1`, now.Add(-pendingHandleLife))
	if err != nil {
		return err
	}
	pending, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range pending {
		if err := s.DeleteWithoutSession(ctx, id, true, nil, func(a *account) bool {
			return a.State == "pending_handle" && !a.CreatedAt.After(now.Add(-pendingHandleLife))
		}); err != nil {
			return err
		}
	}
	return nil
}

// ExpireChallenges is the 10-minute sweep of auth §5.2.
func (s *Service) ExpireChallenges(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM auth_challenges WHERE expires_at <= $1`, s.now())
	return err
}

// Reconcile is the reconcile half of finish_deletes (operations 5.1): an
// account whose deleted/ object exists but whose row still does is
// deleted; a removed/ object whose method the account still has is
// deleted (outside a restore the database is the truth about methods).
func (s *Service) Reconcile(ctx context.Context) error {
	objects, err := s.Bucket.List(ctx, "deleted/")
	if err != nil {
		return err
	}
	for _, o := range objects {
		id, ok := deletedID(o)
		if !ok {
			continue
		}
		var exists bool
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1)`, id).Scan(&exists); err != nil {
			return err
		}
		if !exists {
			continue
		}
		var doc struct {
			TokenHash *B64 `json:"token_hash"`
		}
		var hash []byte
		if body, err := s.Bucket.Get(ctx, o.Key); err == nil {
			if jsonUnmarshal(body, &doc) == nil && doc.TokenHash != nil {
				hash = *doc.TokenHash
			}
		}
		if err := s.DeleteWithoutSession(ctx, id, false, hash, nil); err != nil {
			return err
		}
	}
	objects, err = s.Bucket.List(ctx, "removed/")
	if err != nil {
		return err
	}
	for _, o := range objects {
		id, tag, ok := removedParts(o.Key)
		if !ok {
			continue
		}
		var stale bool
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			stale = false
			a, err := lockAccount(ctx, tx, id)
			if err != nil || a == nil {
				return err
			}
			tags, _, err := s.methodTags(ctx, tx, id)
			if err != nil {
				return err
			}
			for _, t := range tags {
				if string(t) == string(tag) {
					stale = true
				}
			}
			if stale {
				// Under the account lock, so no removal of this method can
				// be writing the object at the same time.
				// Bounded like every bucket call made under a lock.
				dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
				defer cancel()
				return s.Bucket.Delete(dctx, o.Key)
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}

func deletedID(o bucket.Object) (ids.ID, bool) {
	const prefix, suffix = "deleted/", ".json"
	k := o.Key
	if len(k) != len(prefix)+36+len(suffix) || k[:len(prefix)] != prefix || k[len(k)-len(suffix):] != suffix {
		return ids.Nil, false
	}
	id, err := ids.Parse(k[len(prefix) : len(prefix)+36])
	return id, err == nil
}

// deletionListLife is the deletion list's retention: 35 days (operations
// 6.3, 11).
const deletionListLife = 35 * 24 * time.Hour

// ExpireDeletionList removes deletion_list rows after 35 days (operations
// 5.4, expire_keys) and deleted/ and removed/ objects once their
// LastModified is more than 35 days old (operations 6.3, the sweep). The
// restore step refuses a database older than 34 days, so no restore can
// need an entry that has expired.
func (s *Service) ExpireDeletionList(ctx context.Context) error {
	now := s.now()
	if _, err := s.Pool.Exec(ctx, `DELETE FROM deletion_list WHERE deleted_at < $1`, now.Add(-deletionListLife)); err != nil {
		return err
	}
	for _, prefix := range []string{"deleted/", "removed/"} {
		objects, err := s.Bucket.List(ctx, prefix)
		if err != nil {
			return err
		}
		for _, o := range objects {
			if now.Sub(o.LastModified) <= deletionListLife {
				continue
			}
			dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			err := s.Bucket.Delete(dctx, o.Key)
			cancel()
			if err != nil {
				return err
			}
		}
	}
	return nil
}

// finishDeletes is the finish_deletes job: the reconcile, then the
// fan-out, so an account the reconcile deleted is notified in the same run.
// A failed reconcile (the bucket down) never holds the fan-out back.
func (s *Service) finishDeletes(ctx context.Context) error {
	err := s.Reconcile(ctx)
	if s.NotifyDeletes != nil {
		err = errors.Join(err, s.NotifyDeletes(ctx))
	}
	return err
}

// Jobs returns auth's jobs for the runner.
func (s *Service) Jobs() []jobs.Job {
	return []jobs.Job{
		{Name: "apple_revocations", Interval: time.Minute, Run: s.RunRevocations},
		{Name: "expire_challenges", Interval: 10 * time.Minute, Run: s.ExpireChallenges},
		{Name: "expire_auth", Interval: time.Hour, Run: s.ExpireAuth},
		{Name: "finish_deletes", Interval: 10 * time.Minute, Run: s.finishDeletes},
		{Name: "reconcile_bans", Interval: time.Hour, Run: s.ReconcileBans},
		{Name: "expire_deletion_list", Interval: 24 * time.Hour, Run: s.ExpireDeletionList},
	}
}
