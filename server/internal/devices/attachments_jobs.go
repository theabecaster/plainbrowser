package devices

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The cleanup of operations §8.
const (
	attachmentBatch           = 500
	attachmentDeleteWorkers   = 16
	attachmentBookkeepTimeout = 5 * time.Second
	staleReservation          = time.Hour
	staleAttempt              = 10 * time.Minute
	rowsKeptAfterGone         = 24 * time.Hour
	sweepFinalAge             = 31 * 24 * time.Hour
	sweepStagingAge           = 24 * time.Hour
	objectsWaitLimit          = time.Hour
	uploadCounterLife         = 7 * 24 * time.Hour
)

// gone deletes an object; "not found" is success (operations 8.3).
func (s *Service) gone(ctx context.Context, key string) bool {
	err := s.Bucket.Delete(ctx, key)
	return err == nil || errors.Is(err, bucket.ErrNotFound)
}

// deleteKeys deletes keys with bounded concurrency, cancelling on the first
// non-ErrNotFound error or ctx cancellation.
func (s *Service) deleteKeys(ctx context.Context, keys []string) error {
	if len(keys) == 0 {
		return nil
	}
	delCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	sem := make(chan struct{}, attachmentDeleteWorkers)
	var wg sync.WaitGroup
	var mu sync.Mutex
	var firstErr error
	for _, key := range keys {
		select {
		case <-delCtx.Done():
			wg.Wait()
			if firstErr != nil {
				return firstErr
			}
			return ctx.Err()
		case sem <- struct{}{}:
		}
		wg.Add(1)
		go func(k string) {
			defer wg.Done()
			defer func() { <-sem }()
			defer func() {
				if r := recover(); r != nil {
					mu.Lock()
					if firstErr == nil {
						firstErr = fmt.Errorf("attachments: delete panic %T", r)
						cancel()
					}
					mu.Unlock()
				}
			}()
			if err := s.Bucket.Delete(delCtx, k); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				mu.Lock()
				if firstErr == nil {
					firstErr = err
					cancel()
				}
				mu.Unlock()
			}
		}(key)
	}
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	return ctx.Err()
}

// RunAttachments is the attachments job (operations 8.1), every 60
// seconds. Each step is its own pass over at most 500 rows; bucket calls
// are made outside any transaction.
func (s *Service) RunAttachments(ctx context.Context) error {
	now := s.now()
	// 1. Stale reservations: reserved, or finalizing with an attempt older
	// than 10 minutes, whose reservation is older than 1 hour; an upload in
	// parts at its own end (upload.end). Failed conditionally on the state and
	// attempt read, and the reservation leaves its upload counter once.
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE attachments a SET state = 'failed', failed_at = $1, counted = false
			FROM (SELECT id, counted AS was FROM attachments WHERE reserved_at < $2 AND (state = 'reserved'
				OR (state = 'finalizing' AND (attempt_at IS NULL OR attempt_at < $3)))
				AND (parts_unit IS NULL OR ends_at <= $1 OR parts_bytes < size AND coalesce(last_part_at, reserved_at) <=
					CASE WHEN parts_bytes * $6 >= size OR parts_bytes >= $7 THEN $5::timestamptz ELSE $8 END)
				ORDER BY reserved_at LIMIT $4 FOR UPDATE SKIP LOCKED) p
			WHERE a.id = p.id
			RETURNING a.account_id, a.size, a.reserved_at, p.was AND a.last_part_at IS NULL`, now, now.Add(-staleReservation), now.Add(-staleAttempt), attachmentBatch,
			now.Add(-partsIdle), int64(partsEarnShare), int64(partsEarnMost), now.Add(-partsNew))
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
			// Once, and never for parts that were stored: a repeated reserve
			// and give-up would pass the day quota.
			if counted {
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
	if len(list) > 0 {
		ok := make([]bool, len(list))
		stepCtx, stepCancel := context.WithCancel(ctx)
		sem := make(chan struct{}, attachmentDeleteWorkers)
		var wg sync.WaitGroup
		var mu sync.Mutex
		var panicErr error
	stagingLoop:
		for i, o := range list {
			select {
			case <-stepCtx.Done():
				break stagingLoop
			case sem <- struct{}{}:
			}
			wg.Add(1)
			go func(i int, key string) {
				defer wg.Done()
				defer func() { <-sem }()
				defer func() {
					if r := recover(); r != nil {
						mu.Lock()
						if panicErr == nil {
							panicErr = fmt.Errorf("attachments: delete panic %T", r)
							stepCancel()
						}
						mu.Unlock()
					}
				}()
				ok[i] = s.gone(stepCtx, key)
			}(i, o.staging)
		}
		wg.Wait()
		stepCancel()
		var doneIDs []ids.ID
		for i, o := range list {
			if ok[i] {
				doneIDs = append(doneIDs, o.id)
			}
		}
		if len(doneIDs) > 0 {
			wctx, wcancel := context.WithTimeout(context.WithoutCancel(ctx), attachmentBookkeepTimeout)
			_, err := s.Pool.Exec(wctx, `UPDATE attachments SET staging_gone_at = $2 WHERE id = ANY($1)`, doneIDs, now)
			wcancel()
			if err != nil {
				if panicErr != nil {
					return errors.Join(panicErr, err)
				}
				return err
			}
		}
		if panicErr != nil {
			return panicErr
		}
		if err := ctx.Err(); err != nil {
			return err
		}
	}
	// 4. Objects of failed rows: staging and final. Both gone marks the row;
	// anything else leaves it for the next pass. An upload in parts comes after
	// its parts (ClearParts), so the storage budget counts it until then, and
	// after an assembly its end overtook, which may still write the object.
	rows, err = s.Pool.Query(ctx, `SELECT id, staging_key FROM attachments WHERE state = 'failed' AND objects_gone_at IS NULL
		AND (parts_unit IS NULL OR parts_gone_at IS NOT NULL AND (attempt_at IS NULL OR attempt_at <= $2))
		ORDER BY failed_at LIMIT $1`, attachmentBatch, now.Add(-finalizeAttemptAge))
	if err != nil {
		return err
	}
	if list, err = collect(rows); err != nil {
		return err
	}
	if len(list) > 0 {
		ok := make([]bool, len(list))
		stepCtx, stepCancel := context.WithCancel(ctx)
		sem := make(chan struct{}, attachmentDeleteWorkers)
		var wg sync.WaitGroup
		var mu sync.Mutex
		var panicErr error
	failedLoop:
		for i, o := range list {
			select {
			case <-stepCtx.Done():
				break failedLoop
			case sem <- struct{}{}:
			}
			wg.Add(1)
			go func(i int, o object) {
				defer wg.Done()
				defer func() { <-sem }()
				defer func() {
					if r := recover(); r != nil {
						mu.Lock()
						if panicErr == nil {
							panicErr = fmt.Errorf("attachments: delete panic %T", r)
							stepCancel()
						}
						mu.Unlock()
					}
				}()
				a := s.gone(stepCtx, o.staging)
				b := s.gone(stepCtx, finalKey(o.id))
				ok[i] = a && b
			}(i, o)
		}
		wg.Wait()
		stepCancel()
		var doneIDs []ids.ID
		for i, o := range list {
			if ok[i] {
				doneIDs = append(doneIDs, o.id)
			}
		}
		if len(doneIDs) > 0 {
			wctx, wcancel := context.WithTimeout(context.WithoutCancel(ctx), attachmentBookkeepTimeout)
			_, err := s.Pool.Exec(wctx, `UPDATE attachments SET objects_gone_at = $2 WHERE id = ANY($1) AND state = 'failed'`, doneIDs, now)
			wcancel()
			if err != nil {
				if panicErr != nil {
					return errors.Join(panicErr, err)
				}
				return err
			}
		}
		if panicErr != nil {
			return panicErr
		}
		if err := ctx.Err(); err != nil {
			return err
		}
	}
	// 5. Rows whose objects went more than 24 hours ago.
	_, err = s.Pool.Exec(ctx, `DELETE FROM attachments WHERE id IN (SELECT id FROM attachments
		WHERE state = 'failed' AND objects_gone_at < $1 AND (parts_unit IS NULL OR parts_gone_at IS NOT NULL) LIMIT $2)`, now.Add(-rowsKeptAfterGone), attachmentBatch)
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
	stagingKeys := make([]string, 0, attachmentBatch)
	for _, o := range staging {
		if now.Sub(o.LastModified) > sweepStagingAge {
			stagingKeys = append(stagingKeys, o.Key)
			if len(stagingKeys) >= attachmentBatch {
				if err := s.deleteKeys(ctx, stagingKeys); err != nil {
					return err
				}
				stagingKeys = stagingKeys[:0]
			}
		}
	}
	if err := s.deleteKeys(ctx, stagingKeys); err != nil {
		return err
	}
	if err := s.sweepParts(ctx, now); err != nil {
		return err
	}
	finals, err := s.Bucket.List(ctx, finalPrefix)
	if err != nil {
		return err
	}
	type finalCandidate struct {
		key      string
		id       ids.ID
		hasValid bool
	}
	candidates := make([]finalCandidate, 0, attachmentBatch)
	parsedIDs := make([]ids.ID, 0, attachmentBatch)
	flushFinals := func() error {
		if len(candidates) == 0 {
			return nil
		}
		live := make(map[ids.ID]bool, len(parsedIDs))
		if len(parsedIDs) > 0 {
			rows, err := s.Pool.Query(ctx, `SELECT id FROM attachments WHERE id = ANY($1) AND state = 'final' AND expires_at > $2`,
				parsedIDs, now)
			if err != nil {
				return err
			}
			var id ids.ID
			if _, err := pgx.ForEachRow(rows, []any{&id}, func() error {
				live[id] = true
				return nil
			}); err != nil {
				return err
			}
		}
		finalKeys := make([]string, 0, len(candidates))
		for _, c := range candidates {
			// Unless a final row that has not expired names the object.
			if c.hasValid && live[c.id] {
				continue
			}
			finalKeys = append(finalKeys, c.key)
		}
		candidates = candidates[:0]
		parsedIDs = parsedIDs[:0]
		return s.deleteKeys(ctx, finalKeys)
	}
	for _, o := range finals {
		if now.Sub(o.LastModified) <= sweepFinalAge {
			continue
		}
		c := finalCandidate{key: o.Key}
		if id, err := ids.Parse(strings.TrimPrefix(o.Key, finalPrefix)); err == nil {
			c.id, c.hasValid = id, true
			parsedIDs = append(parsedIDs, id)
		}
		candidates = append(candidates, c)
		if len(candidates) >= attachmentBatch {
			if err := flushFinals(); err != nil {
				return err
			}
		}
	}
	return flushFinals()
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
		err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM attachments WHERE state = 'failed' AND failed_at < $1
			AND (objects_gone_at IS NULL OR parts_unit IS NOT NULL AND parts_gone_at IS NULL))`,
			s.now().Add(-objectsWaitLimit)).Scan(&waiting)
		if err == nil && waiting {
			return []string{"objects"}
		}
		return nil
	}
}
