package devices

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The cleanup of operations §8.
const (
	attachmentBatch   = 500
	staleReservation  = time.Hour
	staleAttempt      = 10 * time.Minute
	rowsKeptAfterGone = 24 * time.Hour
	sweepFinalAge     = 31 * 24 * time.Hour
	sweepStagingAge   = 24 * time.Hour
	objectsWaitLimit  = time.Hour
	uploadCounterLife = 7 * 24 * time.Hour
)

// gone deletes an object; "not found" is success (operations 8.3).
func (s *Service) gone(ctx context.Context, key string) bool {
	err := s.Bucket.Delete(ctx, key)
	return err == nil || errors.Is(err, bucket.ErrNotFound)
}

// RunAttachments is the attachments job (operations 8.1), every 60
// seconds. Each step is its own pass over at most 500 rows; bucket calls
// are made outside any transaction.
func (s *Service) RunAttachments(ctx context.Context) error {
	now := s.now()
	// 1. Stale reservations: reserved, or finalizing with an attempt older
	// than 10 minutes, whose reservation is older than 1 hour. Failed
	// conditionally on the state and attempt read, and the reservation
	// leaves its upload counter once.
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE attachments a SET state = 'failed', failed_at = $1, counted = false
			FROM (SELECT id, counted AS was FROM attachments WHERE reserved_at < $2 AND (state = 'reserved'
				OR (state = 'finalizing' AND (attempt_at IS NULL OR attempt_at < $3)))
				ORDER BY reserved_at LIMIT $4 FOR UPDATE SKIP LOCKED) p
			WHERE a.id = p.id
			RETURNING a.account_id, a.size, a.reserved_at, p.was`, now, now.Add(-staleReservation), now.Add(-staleAttempt), attachmentBatch)
		if err != nil {
			return err
		}
		type released struct {
			account *ids.ID
			size    int64
			at      time.Time
		}
		var list []released
		var r released
		var counted bool
		if _, err := pgx.ForEachRow(rows, []any{&r.account, &r.size, &r.at, &counted}, func() error {
			if counted { // once
				list = append(list, r)
			}
			return nil
		}); err != nil {
			return err
		}
		for _, r := range list {
			if r.account == nil {
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE upload_counters SET bytes = greatest(bytes - $3, 0), n = greatest(n - 1, 0)
				WHERE account_id = $1 AND day = $2`, *r.account, r.at.UTC().Truncate(24*time.Hour), r.size); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	// 2. Expiry: final rows 30 days after finalize.
	if _, err := s.Pool.Exec(ctx, `UPDATE attachments SET state = 'failed', failed_at = $1
		WHERE id IN (SELECT id FROM attachments WHERE state = 'final' AND finalized_at <= $2 ORDER BY finalized_at LIMIT $3)`,
		now, now.Add(-attachmentLife), attachmentBatch); err != nil {
		return err
	}
	// 3. Staging leftovers of final rows.
	rows, err := s.Pool.Query(ctx, `SELECT id, staging_key FROM attachments WHERE state = 'final' AND staging_gone_at IS NULL
		ORDER BY finalized_at LIMIT $1`, attachmentBatch)
	if err != nil {
		return err
	}
	type object struct {
		id      ids.ID
		staging string
	}
	collect := func(rows pgx.Rows) ([]object, error) {
		return pgx.CollectRows(rows, func(r pgx.CollectableRow) (object, error) {
			var o object
			err := r.Scan(&o.id, &o.staging)
			return o, err
		})
	}
	list, err := collect(rows)
	if err != nil {
		return err
	}
	for _, o := range list {
		if s.gone(ctx, o.staging) {
			if _, err := s.Pool.Exec(ctx, `UPDATE attachments SET staging_gone_at = $2 WHERE id = $1`, o.id, now); err != nil {
				return err
			}
		}
	}
	// 4. Objects of failed rows: staging and final. Both gone marks the row;
	// anything else leaves it for the next pass.
	rows, err = s.Pool.Query(ctx, `SELECT id, staging_key FROM attachments WHERE state = 'failed' AND objects_gone_at IS NULL
		ORDER BY failed_at LIMIT $1`, attachmentBatch)
	if err != nil {
		return err
	}
	if list, err = collect(rows); err != nil {
		return err
	}
	for _, o := range list {
		a, b := s.gone(ctx, o.staging), s.gone(ctx, finalKey(o.id))
		if a && b {
			if _, err := s.Pool.Exec(ctx, `UPDATE attachments SET objects_gone_at = $2 WHERE id = $1 AND state = 'failed'`, o.id, now); err != nil {
				return err
			}
		}
	}
	// 5. Rows whose objects went more than 24 hours ago.
	_, err = s.Pool.Exec(ctx, `DELETE FROM attachments WHERE id IN (SELECT id FROM attachments
		WHERE state = 'failed' AND objects_gone_at < $1 LIMIT $2)`, now.Add(-rowsKeptAfterGone), attachmentBatch)
	return err
}

// Sweep is the attachment part of the daily sweep job (operations 8.2): it
// lists the bucket and deletes by each object's LastModified. A database
// row can only make it keep an object, never delete one.
func (s *Service) Sweep(ctx context.Context) error {
	now := s.now()
	staging, err := s.Bucket.List(ctx, stagingPrefix)
	if err != nil {
		return err
	}
	for _, o := range staging {
		if now.Sub(o.LastModified) > sweepStagingAge {
			if err := s.Bucket.Delete(ctx, o.Key); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return err
			}
		}
	}
	finals, err := s.Bucket.List(ctx, finalPrefix)
	if err != nil {
		return err
	}
	for _, o := range finals {
		if now.Sub(o.LastModified) <= sweepFinalAge {
			continue
		}
		// Unless a final row that has not expired names the object.
		if id, err := ids.Parse(strings.TrimPrefix(o.Key, finalPrefix)); err == nil {
			var live bool
			if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM attachments WHERE id = $1 AND state = 'final' AND expires_at > $2)`,
				id, now).Scan(&live); err != nil {
				return err
			}
			if live {
				continue
			}
		}
		if err := s.Bucket.Delete(ctx, o.Key); err != nil && !errors.Is(err, bucket.ErrNotFound) {
			return err
		}
	}
	return nil
}

// ExpireUploadCounters deletes upload counters after 7 days (part of
// expire_keys).
func (s *Service) ExpireUploadCounters(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM upload_counters WHERE day < $1`, s.now().Add(-uploadCounterLife))
	return err
}

// ObjectsCheck reports "objects" while a failed attachment row has waited
// over 1 hour for its objects to go (operations 9.2).
func (s *Service) ObjectsCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var waiting bool
		err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM attachments WHERE state = 'failed' AND objects_gone_at IS NULL AND failed_at < $1)`,
			s.now().Add(-objectsWaitLimit)).Scan(&waiting)
		if err == nil && waiting {
			return []string{"objects"}
		}
		return nil
	}
}
