package devices

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// Uploads in parts (wire §9 "Parts").
const (
	partsPrefix = "parts/"
	partUnitMin = 4 << 10 // 7 s at 5 kbit/s
	partMax     = 1 << 20 // held in memory; must arrive within ReadTimeout
	partsMax    = 2048    // per upload: its rows, and the objects read back
	// What one account may have unfinished: the storage budget counts an
	// upload's whole size from its reserve, whatever arrived.
	openUploadsMax     = 50
	openUploadBytesMax = 512 << 20
	// An unfinished upload ends partsLife after its reserve, and once no new
	// part came for partsNew (a direct upload's hour), or for partsIdle when
	// one byte in partsEarnShare, or partsEarnMost, is stored: a long hold on
	// the storage budget costs bytes, and a phone back too late loses no more.
	partsLife      = 7 * 24 * time.Hour
	partsNew       = time.Hour
	partsIdle      = 24 * time.Hour
	partsEarnShare = 8
	partsEarnMost  = 1 << 20
	// A claim outlives any request that made it: the write to the bucket and
	// the note of it end within partWriteTimeout.
	partClaimAge     = 2 * time.Minute
	partWriteTimeout = 45 * time.Second
	partsAtOnce      = 4 // per account
	// partMemory is what all part bodies on their way may hold, by their
	// announced length: an eighth of the smallest service Railway sells (512
	// MB), so it is safe whatever limit production's is set to. It is 16,384
	// parts of 4 KiB: a slow phone's part costs what it weighs, not a slot.
	partMemory = 64 << 20
	// Parts over partSmall hold at most partLargeMemory of it, so they never
	// crowd out a slow phone's small ones.
	partSmall       = 64 << 10
	partLargeMemory = 48 << 20
	clearPartsBatch = 50
	// Past partsLife and any cleanup of it.
	sweepPartsAge = 8 * 24 * time.Hour
)

var (
	limParts = ratelimit.Rule{Bucket: "attachment_parts", Limit: 2400, Window: time.Hour}

	errPartConflict = httpx.E(http.StatusConflict, "part_conflict", "the range overlaps another part, or holds other bytes")
	errAlreadyFinal = httpx.E(http.StatusConflict, "already_final", "the upload is finished")
	errPartRunning  = &httpx.Error{Status: http.StatusConflict, Code: "idempotency_in_progress", Message: "this range is being written", RetryAfter: 1}
	errPartMemory   = &httpx.Error{Status: http.StatusServiceUnavailable, Code: "unavailable", Message: "too many parts at once", RetryAfter: 5, Expected: true}
	errOpenUploads  = &httpx.Error{Status: http.StatusTooManyRequests, Code: "quota", Message: "too many unfinished uploads", RetryAfter: 3600}

	contentRange = regexp.MustCompile(`^bytes (0|[1-9][0-9]{0,11})-(0|[1-9][0-9]{0,11})/([1-9][0-9]{0,11})$`)
)

// partUnit is the grid of an upload's parts: every part starts on it and is
// a multiple of it long, but for the object's end. So whatever arrived, the
// gaps can be filled, and there are never more than partsMax parts.
func partUnit(size int64) int64 {
	unit := (size + partsMax - 1) / partsMax
	return max((unit+partUnitMin-1)/partUnitMin*partUnitMin, partUnitMin)
}

// partBodies bounds the part bodies in memory: how many an account has on
// their way, the bytes of all together, and those of the large ones.
type partBodies struct {
	mu    sync.Mutex
	held  int64
	large int64
	each  map[ids.ID]int
}

func (p *partBodies) take(account ids.ID, length int64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.each[account] >= partsAtOnce {
		return httpx.RateLimited(1)
	}
	large := largeBytes(length)
	if p.held+length > partMemory || large > 0 && p.large+large > partLargeMemory {
		return errPartMemory
	}
	if p.each == nil {
		p.each = map[ids.ID]int{}
	}
	p.held += length
	p.large += large
	p.each[account]++
	return nil
}

func (p *partBodies) free(account ids.ID, length int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.held -= length
	p.large -= largeBytes(length)
	if p.each[account]--; p.each[account] == 0 {
		delete(p.each, account)
	}
}

// largeBytes is what a part of this length takes of partLargeMemory.
func largeBytes(length int64) int64 {
	if length > partSmall {
		return length
	}
	return 0
}

// checkOpenUploads refuses a resumable reserve past what one account may
// have unfinished. The caller holds the account's guard.
func checkOpenUploads(ctx context.Context, tx pgx.Tx, account ids.ID, size int64) error {
	var n, held int64
	if err := tx.QueryRow(ctx, `SELECT count(*), coalesce(sum(size), 0)::bigint FROM attachments
		WHERE account_id = $1 AND parts_unit IS NOT NULL AND state IN ('reserved', 'finalizing')`, account).Scan(&n, &held); err != nil {
		return err
	}
	if n >= openUploadsMax || held+size > openUploadBytesMax {
		return errOpenUploads
	}
	return nil
}

// upload is an attachments row that arrives in parts.
type upload struct {
	ID      ids.ID
	Size    int64
	SHA256  []byte
	Staging string
	State   string
	Unit    int64
	Bytes   int64
	EndsAt  time.Time  // partsLife after the reserve; end() is the real one
	Attempt *time.Time // when the assembly that has it began
	// Reserved, and Last: when a new part last came, nil if none ever did.
	Reserved time.Time
	Last     *time.Time
}

// end is when the upload ends if no new part comes. A stored part never moves
// it earlier. RunAttachments has the same rule in SQL.
func (u *upload) end() time.Time {
	if u.whole() {
		return u.EndsAt
	}
	since, life := u.Reserved, partsNew
	if u.Last != nil {
		since = *u.Last
	}
	if u.Bytes*partsEarnShare >= u.Size || u.Bytes >= partsEarnMost {
		life = partsIdle
	}
	if at := since.Add(life); at.Before(u.EndsAt) {
		return at
	}
	return u.EndsAt
}

func (u *upload) prefix() string {
	return partsPrefix + strings.TrimPrefix(u.Staging, stagingPrefix) + "/"
}

// partKey names a part by its place and its bytes, so no write ever
// replaces another part's object.
func (u *upload) partKey(start int64, sum []byte) string {
	return fmt.Sprintf("%s%d-%x", u.prefix(), start, sum)
}

func (u *upload) whole() bool { return u.Bytes == u.Size }

// maxPart is the longest part the grid allows.
func (u *upload) maxPart() int64 { return partMax / u.Unit * u.Unit }

// open refuses an upload that has ended, whether or not the job has failed
// it yet. An assembly that runs at the end may finish.
func (u *upload) open(now time.Time) error {
	switch {
	case u.State == "failed":
		return errGone
	case u.State == "final", u.State == "finalizing" && u.Attempt != nil && now.Sub(*u.Attempt) < finalizeAttemptAge:
		return nil
	case !u.end().After(now):
		return errGone
	}
	return nil
}

// ownUpload reads the caller's own upload in parts; to any other device it
// does not exist. lock is "" or "FOR UPDATE".
func ownUpload(ctx context.Context, q db.Querier, sess *auth.Session, id ids.ID, lock string) (*upload, error) {
	u := upload{ID: id}
	err := q.QueryRow(ctx, `SELECT size, sha256, staging_key, state, parts_unit, parts_bytes, ends_at, attempt_at, reserved_at, last_part_at FROM attachments
		WHERE id = $1 AND account_id = $2 AND device_id = $3 AND parts_unit IS NOT NULL `+lock, id, sess.Account, *sess.Device).
		Scan(&u.Size, &u.SHA256, &u.Staging, &u.State, &u.Unit, &u.Bytes, &u.EndsAt, &u.Attempt, &u.Reserved, &u.Last)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, httpx.ErrNotFound
	}
	return &u, err
}

// parseRange reads "bytes a-b/size" as the part's start and length on u's grid.
func (u *upload) parseRange(header string) (start, length int64, err error) {
	m := contentRange.FindStringSubmatch(header)
	if m == nil {
		return 0, 0, httpx.ErrMalformed
	}
	start, _ = strconv.ParseInt(m[1], 10, 64)
	last, _ := strconv.ParseInt(m[2], 10, 64)
	size, _ := strconv.ParseInt(m[3], 10, 64)
	length = last - start + 1
	if size != u.Size || last >= size || length < 1 || length > u.maxPart() ||
		start%u.Unit != 0 || (length%u.Unit != 0 && last != size-1) {
		return 0, 0, httpx.ErrMalformed
	}
	return start, length, nil
}

func partAnswer(u *upload) map[string]any {
	return map[string]any{"received_bytes": u.Bytes, "complete": u.whole()}
}

// HandlePart is PUT /v1/attachments/{id}/parts: one range of the encrypted
// object. The range is claimed under the row's lock once the whole body is
// here, then written, then noted as stored.
func (s *Service) HandlePart(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	httpx.Quiet(r)
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limParts); err != nil {
		return err
	}
	// Everything that can be refused is, before the body is read.
	u, err := ownUpload(ctx, s.Pool, sess, id, "")
	if err != nil {
		return err
	}
	if err := u.open(s.now()); err != nil {
		return err
	}
	start, length, err := u.parseRange(r.Header.Get("Content-Range"))
	if err != nil {
		return err
	}
	if r.Header.Get("Content-Type") != "application/octet-stream" || (r.ContentLength >= 0 && r.ContentLength != length) {
		return httpx.ErrMalformed
	}
	if err := s.parts.take(sess.Account, length); err != nil {
		return err
	}
	defer s.parts.free(sess.Account, length)
	// Exactly the announced length is held, then one byte more is looked for.
	body, in := make([]byte, length), http.MaxBytesReader(w, r.Body, length)
	if _, err := io.ReadFull(in, body); err != nil {
		return httpx.ErrMalformed
	}
	if n, err := in.Read(make([]byte, 1)); n != 0 || !errors.Is(err, io.EOF) {
		return httpx.ErrMalformed
	}
	sum := sha256.Sum256(body)
	// From here a lost connection stops nothing: the part arrived.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), partWriteTimeout)
	defer cancel()
	claim := ids.NewV4()
	u, stored, err := s.claimPart(ctx, sess, id, start, length, sum[:], claim)
	if err != nil {
		return err
	}
	if !stored {
		key := u.partKey(start, sum[:])
		if err := s.Bucket.Put(ctx, key, body); err != nil {
			// The next try need not wait for the claim to grow old.
			_, _ = s.Pool.Exec(ctx, `DELETE FROM attachment_parts WHERE attachment_id = $1 AND start = $2 AND claim = $3 AND stored_at IS NULL`, id, start, claim)
			return err
		}
		if u, err = s.partStored(ctx, sess, id, start, length, claim); err != nil {
			if errors.Is(err, errGone) {
				_ = s.Bucket.Delete(ctx, key)
			}
			return err
		}
		if u.whole() && s.PartsWhole != nil {
			s.PartsWhole()
		}
	}
	httpx.WriteJSON(w, http.StatusOK, partAnswer(u))
	return nil
}

// claimPart takes the range for claim. stored: the same part is in already,
// or the object is final and the bytes no longer matter.
func (s *Service) claimPart(ctx context.Context, sess *auth.Session, id ids.ID, start, length int64, sum []byte, claim ids.ID) (u *upload, stored bool, err error) {
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		stored = false
		if u, err = ownUpload(ctx, tx, sess, id, "FOR UPDATE"); err != nil {
			return err
		}
		now := s.now() // after the wait for the lock
		// The body took its time: the session may have ended meanwhile.
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		if err := u.open(now); err != nil {
			return err
		}
		if u.State == "final" {
			u.Bytes, stored = u.Size, true
			return nil
		}
		rows, err := tx.Query(ctx, `SELECT start, length, sha256, claimed_at, stored_at IS NOT NULL FROM attachment_parts
			WHERE attachment_id = $1 AND start < $2 AND start + length > $3`, id, start+length, start)
		if err != nil {
			return err
		}
		var at, n int64
		var have []byte
		var claimed time.Time
		var in, running, conflict bool
		if _, err := pgx.ForEachRow(rows, []any{&at, &n, &have, &claimed, &in}, func() error {
			switch {
			case in && at == start && n == length && bytes.Equal(have, sum):
				stored = true
			case in:
				conflict = true
			case now.Sub(claimed) < partClaimAge:
				running = true
			}
			return nil
		}); err != nil {
			return err
		}
		switch {
		case conflict:
			return errPartConflict
		case stored:
			return nil
		case running:
			return errPartRunning
		}
		// What is left are claims of requests that ended without a word; an
		// object one of them wrote goes with the prefix.
		if _, err := tx.Exec(ctx, `DELETE FROM attachment_parts WHERE attachment_id = $1 AND start < $2 AND start + length > $3`, id, start+length, start); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at) VALUES ($1, $2, $3, $4, $5, $6)`,
			id, start, length, sum, claim, now)
		return err
	})
	return u, stored, err
}

// partStored notes that the claimed part is in the bucket. An upload that
// ended meanwhile, by its state or by a deadline, is errGone, and the claim
// is dropped: no part brings it back.
func (s *Service) partStored(ctx context.Context, sess *auth.Session, id ids.ID, start, length int64, claim ids.ID) (*upload, error) {
	var u *upload
	var gone bool
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		gone = false
		var err error
		u, err = ownUpload(ctx, tx, sess, id, "FOR UPDATE")
		now := s.now() // after the wait for the lock
		if errors.Is(err, httpx.ErrNotFound) || err == nil && u.open(now) != nil {
			gone = true
			_, err := tx.Exec(ctx, `DELETE FROM attachment_parts WHERE attachment_id = $1 AND start = $2 AND claim = $3`, id, start, claim)
			return err
		} else if err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `UPDATE attachment_parts SET stored_at = $4 WHERE attachment_id = $1 AND start = $2 AND claim = $3 AND stored_at IS NULL`,
			id, start, claim, now)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return errPartRunning // another request took the claim over
		}
		u.Bytes += length
		_, err = tx.Exec(ctx, `UPDATE attachments SET parts_bytes = $2, last_part_at = $3 WHERE id = $1`, id, u.Bytes, now)
		return err
	})
	if err == nil && gone {
		err = errGone
	}
	return u, err
}

// HandleParts is GET /v1/attachments/{id}/parts: the ranges that arrived,
// joined, each as [first byte, end).
func (s *Service) HandleParts(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limParts); err != nil {
		return err
	}
	var u *upload
	var received [][2]int64
	// One snapshot: the ranges are the ones the row counts, whatever part
	// arrives between the two reads.
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		received = [][2]int64{}
		if u, err = ownUpload(ctx, tx, sess, id, ""); err != nil {
			return err
		}
		if err := u.open(s.now()); err != nil {
			return err
		}
		if u.State == "final" {
			u.Bytes = u.Size
		}
		if u.whole() {
			received = append(received, [2]int64{0, u.Size})
			return nil
		}
		rows, err := tx.Query(ctx, `SELECT start, start + length FROM attachment_parts WHERE attachment_id = $1 AND stored_at IS NOT NULL ORDER BY start`, id)
		if err != nil {
			return err
		}
		var from, to int64
		_, err = pgx.ForEachRow(rows, []any{&from, &to}, func() error {
			if n := len(received); n > 0 && received[n-1][1] == from {
				received[n-1][1] = to
			} else {
				received = append(received, [2]int64{from, to})
			}
			return nil
		})
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"attachment_id": id, "size": u.Size, "received": received, "complete": u.whole(),
		"final": u.State == "final", "unit": u.Unit, "max": u.maxPart(), "ends_at": u.end().UnixMilli()})
	return nil
}

// HandleGiveUp is DELETE /v1/attachments/{id}: the reserving device ends an
// unfinished upload in parts. Its bytes leave the day quota only when no part
// was stored, and the reservation never does, or reserving and giving up in
// turn would pass the quota.
func (s *Service) HandleGiveUp(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limParts); err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		u, err := ownUpload(ctx, tx, sess, id, "FOR UPDATE")
		if err != nil {
			return err
		}
		switch u.State {
		case "final":
			return errAlreadyFinal
		case "failed":
			return nil
		}
		now := s.now()
		if _, err := tx.Exec(ctx, `UPDATE attachments SET state = 'failed', failed_at = $2, counted = false WHERE id = $1`, id, now); err != nil {
			return err
		}
		if u.Last != nil {
			return nil
		}
		_, err = tx.Exec(ctx, `UPDATE upload_counters c SET bytes = greatest(c.bytes - a.size, 0) FROM attachments a
			WHERE a.id = $1 AND c.account_id = a.account_id AND c.day = (a.reserved_at AT TIME ZONE 'UTC')::date`, id)
		return err
	})
	if err != nil {
		return err
	}
	if s.PartsDone != nil {
		s.PartsDone()
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// ClearParts is the attachment_parts job (operations 8.1): what lies under
// the prefix of an upload that is final or failed goes, then its ranges. An
// upload with a part still being written waits for it. It runs beside the
// other jobs: one upload can hold partsMax objects.
func (s *Service) ClearParts(ctx context.Context) error {
	now := s.now()
	rows, err := s.Pool.Query(ctx, `SELECT id, staging_key FROM attachments a WHERE parts_unit IS NOT NULL AND parts_gone_at IS NULL
		AND state IN ('final', 'failed') AND NOT EXISTS (SELECT 1 FROM attachment_parts p
			WHERE p.attachment_id = a.id AND p.stored_at IS NULL AND p.claimed_at > $1)
		ORDER BY reserved_at LIMIT $2`, now.Add(-partClaimAge), clearPartsBatch)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (upload, error) {
		var u upload
		err := r.Scan(&u.ID, &u.Staging)
		return u, err
	})
	if err != nil {
		return err
	}
	var failed error
	for i := range list {
		if err := s.clearUpload(ctx, &list[i]); err != nil {
			failed = errors.Join(failed, err)
		}
	}
	return failed
}

func (s *Service) clearUpload(ctx context.Context, u *upload) error {
	objects, err := s.Bucket.List(ctx, u.prefix())
	if err != nil {
		return err
	}
	keys := make([]string, 0, len(objects))
	for _, o := range objects {
		keys = append(keys, o.Key)
	}
	if err := s.deleteKeys(ctx, keys); err != nil {
		return err
	}
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE attachments SET parts_gone_at = $2 WHERE id = $1`, u.ID, s.now()); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM attachment_parts WHERE attachment_id = $1`, u.ID)
		return err
	})
}

// sweepParts deletes part objects no upload can still want, whatever the
// database says, a page of the listing at a time.
func (s *Service) sweepParts(ctx context.Context, now time.Time) error {
	return s.Bucket.ListPages(ctx, partsPrefix, func(page []bucket.Object) error {
		var old []string
		for _, o := range page {
			if now.Sub(o.LastModified) > sweepPartsAge {
				old = append(old, o.Key)
			}
		}
		return s.deleteKeys(ctx, old)
	})
}
