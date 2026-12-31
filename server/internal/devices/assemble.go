package devices

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// Putting an upload's parts together (wire §9 "Parts").
const (
	assemblers = 2 // uploads at once
	// An attempt writes for assembleLease after its attempt_at, which it renews
	// while bytes move, and has assembleNote for its last words. Together below
	// finalizeAttemptAge: no attempt still writes when the next may start.
	assembleLease = 100 * time.Second
	assembleRenew = 15 * time.Second
	assembleNote  = 15 * time.Second
	// The most one attempt gets, however it moves. With assembleRun below the
	// 8 minutes after which the health check misses the job.
	assembleLimit = 5 * time.Minute
	// A run takes no further upload after this; the next run does.
	assembleRun = time.Minute
	// Read ahead per upload: the bound on its memory, and on its reads at once.
	assembleAheadBytes = 4 << 20
	assembleAheadParts = 64
	// Reads at once in the whole process: a share for each assembler, so an
	// upload whose reads stand still does not hold up the other.
	assembleReads = assemblers * assembleAheadParts
	// A read that failed is made once more, after this pause.
	assembleReadPause = 500 * time.Millisecond
)

// assembleSlots holds one token for each read of a part under way.
var assembleSlots = make(chan struct{}, assembleReads)

// AssemblyTimes are an attempt's lease, how often it is renewed and the most
// it gets; zero values take the defaults (tests lower them).
type AssemblyTimes struct{ Lease, Renew, Limit time.Duration }

func (t AssemblyTimes) orDefaults() AssemblyTimes {
	if t.Lease <= 0 {
		t.Lease = assembleLease
	}
	if t.Renew <= 0 {
		t.Renew = assembleRenew
	}
	if t.Limit <= 0 {
		t.Limit = assembleLimit
	}
	return t
}

var (
	errWholeHash = errors.New("attachments: the parts are not the reserved object")
	errPartLost  = errors.New("attachments: a stored part is missing or has other bytes")
)

type storedPart struct {
	Start, Length int64
	SHA256        []byte
}

// partReader reads the parts in order as one body. It checks each part's
// hash, and the whole's before it hands out the last part: a body with
// other bytes never ends, so the store never takes it.
type partReader struct {
	ctx   context.Context
	stop  context.CancelFunc
	wg    sync.WaitGroup // the reads under way
	get   func(ctx context.Context, p storedPart) ([]byte, error)
	parts []storedPart
	want  []byte
	moved func() // called when bytes were handed out

	mu    sync.Mutex // the HTTP client may still read after it has answered
	next  int        // the first part not asked for yet
	ahead []chan partBody
	held  int64 // bytes asked for and not yet handed out
	at    int   // the part cur is from
	cur   []byte
	sum   hash.Hash
	err   error
	lost  *storedPart
}

type partBody struct {
	body []byte
	err  error
}

func (r *partReader) fetch() {
	for r.next < len(r.parts) && len(r.ahead) < assembleAheadParts && (r.held == 0 || r.held+r.parts[r.next].Length <= assembleAheadBytes) {
		p, c := r.parts[r.next], make(chan partBody, 1)
		r.wg.Add(1)
		go func() {
			defer r.wg.Done()
			defer func() {
				if v := recover(); v != nil {
					c <- partBody{err: fmt.Errorf("attachments: get panic %T", v)}
				}
			}()
			body, err := r.get(r.ctx, p)
			c <- partBody{body, err}
		}()
		r.ahead = append(r.ahead, c)
		r.held += p.Length
		r.next++
	}
}

func (r *partReader) Read(p []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err == nil && len(r.cur) == 0 {
		r.err = r.load()
	}
	if r.err != nil {
		return 0, r.err
	}
	n := copy(p, r.cur)
	r.cur = r.cur[n:]
	r.moved()
	return n, nil
}

func (r *partReader) load() error {
	if r.at > 0 {
		r.held -= r.parts[r.at-1].Length
	}
	r.cur = nil
	if r.at == len(r.parts) {
		return io.EOF
	}
	r.fetch()
	part := r.parts[r.at]
	var got partBody
	select {
	case got = <-r.ahead[0]:
	case <-r.ctx.Done():
		return r.ctx.Err()
	}
	r.ahead = r.ahead[1:]
	if got.err != nil && !errors.Is(got.err, bucket.ErrNotFound) {
		return got.err
	}
	if sum := sha256.Sum256(got.body); got.err != nil || !bytes.Equal(sum[:], part.SHA256) {
		r.lost = &part
		return errPartLost
	}
	r.sum.Write(got.body)
	r.at++
	if r.at == len(r.parts) && !bytes.Equal(r.sum.Sum(nil), r.want) {
		return errWholeHash
	}
	r.cur = got.body
	return nil
}

// close ends the reader and its reads. It returns what stopped it, nil when
// it had reached the end.
func (r *partReader) close() (error, *storedPart) {
	r.stop()
	r.mu.Lock()
	err, lost := r.err, r.lost
	if r.err == nil {
		r.err = context.Canceled
	}
	r.mu.Unlock()
	r.wg.Wait()
	if errors.Is(err, io.EOF) {
		err = nil
	}
	return err, lost
}

// Assemble is the assemble job (operations 8.1): it writes each upload whose
// parts are all in as its final object, a few at once, each at most once a
// run. An attempt is fenced like a finalize; one that a stop cut off starts
// again at once, one that died after finalizeAttemptAge. While one upload
// takes long, the other assembler looks for new ones, for assembleRun.
func (s *Service) Assemble(ctx context.Context) error {
	var mu sync.Mutex
	tried := []ids.ID{}
	var failed error
	var wg sync.WaitGroup
	busy, done, until := 0, make(chan struct{}, 1), time.Now().Add(assembleRun)
	for range assemblers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for ctx.Err() == nil && time.Now().Before(until) {
				mu.Lock()
				u, attempt, err := s.claimAssembly(ctx, tried)
				if u != nil {
					tried = append(tried, u.ID)
					busy++
				}
				failed = errors.Join(failed, err)
				others := busy > 0
				mu.Unlock()
				if u != nil {
					err = s.assembleOne(ctx, u, attempt)
					mu.Lock()
					failed = errors.Join(failed, err)
					busy--
					mu.Unlock()
					select {
					case done <- struct{}{}:
					default: // nobody waits
					}
					continue
				}
				if err != nil || !others {
					return
				}
				select {
				case <-ctx.Done():
				case <-done:
				case <-time.After(time.Second):
				}
			}
		}()
	}
	wg.Wait()
	return failed
}

// claimAssembly takes the next whole upload. None starts after its end; one
// that runs then may finish.
func (s *Service) claimAssembly(ctx context.Context, tried []ids.ID) (*upload, ids.ID, error) {
	attempt := ids.NewV4()
	conn, err := s.Pool.Acquire(ctx)
	if err != nil {
		return nil, attempt, err
	}
	defer conn.Release()
	now := s.now() // after the wait for the connection; the statement waits for no row
	var u upload
	// state is the one from before the claim: finalizing for a retry.
	err = conn.QueryRow(ctx, `UPDATE attachments a SET state = 'finalizing', attempt = $1, attempt_at = $2
		FROM (SELECT id, state FROM attachments WHERE parts_unit IS NOT NULL AND parts_gone_at IS NULL AND parts_bytes = size AND ends_at > $2
			AND (state = 'reserved' OR state = 'finalizing' AND (attempt_at IS NULL OR attempt_at <= $3)) AND id <> ALL($4)
			ORDER BY last_part_at LIMIT 1 FOR UPDATE SKIP LOCKED) was
		WHERE a.id = was.id
		RETURNING a.id, a.size, a.sha256, a.staging_key, was.state`, attempt, now, now.Add(-finalizeAttemptAge), tried).
		Scan(&u.ID, &u.Size, &u.SHA256, &u.Staging, &u.State)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, attempt, nil
	}
	if err != nil {
		return nil, attempt, err
	}
	return &u, attempt, nil
}

// holdAssembly is the lease of one attempt. work ends with it. Every Renew it
// is renewed if moved was called since, up to Limit; so an attempt that stands
// still ends at most Lease and Renew after its last byte. A renewal that finds
// the row ended, or with another attempt, ends work at once. end stops the
// renewals and says whether the row was lost that way.
func (s *Service) holdAssembly(ctx context.Context, id, attempt ids.ID) (work context.Context, moved func(), end func() (lost bool)) {
	t := s.Assembly.orDefaults()
	work, stop := context.WithTimeout(ctx, t.Limit)
	expiry := time.AfterFunc(t.Lease, stop)
	var fed, lost atomic.Bool
	done := make(chan struct{})
	go func() {
		defer close(done)
		tick := time.NewTicker(t.Renew)
		defer tick.Stop()
		for {
			select {
			case <-work.Done():
				return
			case <-tick.C:
			}
			if !fed.Swap(false) {
				continue
			}
			// Both from before the statement: the row never says less than the timer.
			now, until := s.now(), time.Now().Add(t.Lease)
			// attempt_at IS NOT NULL: a renewal overtaken by the attempt's end
			// does not hold up the next one.
			tag, err := s.Pool.Exec(work, `UPDATE attachments SET attempt_at = $3
				WHERE id = $1 AND state = 'finalizing' AND attempt = $2 AND attempt_at IS NOT NULL`, id, attempt, now)
			switch {
			case err != nil:
				fed.Store(true) // tried again while the lease lasts
			case tag.RowsAffected() == 0:
				lost.Store(true)
				stop()
				return
			default:
				expiry.Reset(time.Until(until))
			}
		}
	}()
	return work, func() { fed.Store(true) }, func() bool {
		stop()
		expiry.Stop()
		<-done
		return lost.Load()
	}
}

func (s *Service) assembleOne(ctx context.Context, u *upload, attempt ids.ID) (err error) {
	defer func() {
		if v := recover(); v != nil {
			err = fmt.Errorf("attachments: assemble panic %T", v)
		}
	}()
	work, moved, end := s.holdAssembly(ctx, u.ID, attempt)
	lost, err := s.writeWhole(work, u, moved)
	taken := end()
	// Whatever ended this attempt, the row is told, a stop of the server included.
	note, cancel := context.WithTimeout(context.WithoutCancel(ctx), assembleNote)
	defer cancel()
	switch {
	case err == nil:
		err = s.assembled(note, u, attempt)
	case errors.Is(err, errWholeHash):
		// The sender's parts are not what it reserved: no retry helps.
		_, err = s.Pool.Exec(note, `UPDATE attachments SET state = 'failed', failed_at = $3 WHERE id = $1 AND state = 'finalizing' AND attempt = $2`,
			u.ID, attempt, s.now())
	case lost != nil:
		s.Log.Error("attachments: a stored part is lost", slog.String("kind", "storage"))
		err = s.forgetPart(note, u.ID, attempt, lost)
	case taken:
		return nil // the upload ended, or another attempt has it: neither is this one's to tell
	}
	if err != nil {
		_, _ = s.Pool.Exec(note, `UPDATE attachments SET attempt_at = NULL WHERE id = $1 AND state = 'finalizing' AND attempt = $2`, u.ID, attempt)
	}
	return err
}

// writeWhole writes the final object; nil: it is there. lost is the part the
// bucket no longer holds, if that is why it failed.
func (s *Service) writeWhole(work context.Context, u *upload, moved func()) (lost *storedPart, err error) {
	defer func() {
		if v := recover(); v != nil {
			lost, err = nil, fmt.Errorf("attachments: assemble panic %T", v)
		}
	}()
	final := finalKey(u.ID)
	if u.State == "finalizing" {
		// An earlier attempt may have written the object and died before it
		// said so: then its parts are not needed again. Only the store's own
		// SHA-256 proves that.
		info, err := s.Bucket.Head(work, final)
		if err != nil && !errors.Is(err, bucket.ErrNotFound) {
			return nil, err
		}
		if err == nil && info.Size == u.Size && bytes.Equal(info.SHA256, u.SHA256) {
			return nil, nil
		}
	}
	rows, err := s.Pool.Query(work, `SELECT start, length, sha256 FROM attachment_parts WHERE attachment_id = $1 AND stored_at IS NOT NULL ORDER BY start`, u.ID)
	if err != nil {
		return nil, err
	}
	parts, err := pgx.CollectRows(rows, pgx.RowToStructByPos[storedPart])
	if err != nil {
		return nil, err
	}
	var end int64
	for _, p := range parts {
		if p.Start != end {
			return nil, errors.New("attachments: the parts have a gap")
		}
		end += p.Length
	}
	if end != u.Size {
		return nil, errors.New("attachments: the parts are not as long as the object")
	}
	reads, stop := context.WithCancel(work)
	body := &partReader{ctx: reads, stop: stop, parts: parts, want: u.SHA256, moved: moved, sum: sha256.New(), get: func(ctx context.Context, p storedPart) ([]byte, error) {
		return s.readPart(ctx, u.partKey(p.Start, p.SHA256))
	}}
	defer body.close()
	if putErr := s.Bucket.PutStream(work, final, u.Size, u.SHA256, body); putErr != nil {
		cause, lost := body.close()
		if errors.Is(cause, errWholeHash) || lost != nil {
			return lost, cause
		}
		return nil, putErr
	}
	want := attachment{Size: u.Size, SHA256: u.SHA256}
	info, err := s.Bucket.Head(work, final)
	if err != nil {
		return nil, err
	}
	if !want.matches(info) {
		return nil, errors.New("attachments: the final object differs from its parts")
	}
	return nil, nil
}

// readPart reads one part within the process's bound. A read that failed is
// made once more: one of 2,048 must not cost the attempt.
func (s *Service) readPart(ctx context.Context, key string) ([]byte, error) {
	read := func() ([]byte, error) {
		select {
		case assembleSlots <- struct{}{}:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		defer func() { <-assembleSlots }()
		return s.Bucket.Get(ctx, key)
	}
	body, err := read()
	if err == nil || errors.Is(err, bucket.ErrNotFound) {
		return body, err
	}
	select {
	case <-time.After(assembleReadPause):
		return read()
	case <-ctx.Done():
		return nil, err
	}
}

// assembled makes the row final, the object being there. note is the
// context of assembleOne's last words.
func (s *Service) assembled(note context.Context, u *upload, attempt ids.ID) error {
	now := s.now()
	tag, err := s.Pool.Exec(note, `UPDATE attachments SET state = 'final', finalized_at = $3, expires_at = $4, staging_gone_at = $3
		WHERE id = $1 AND state = 'finalizing' AND attempt = $2`, u.ID, attempt, now, now.Add(attachmentLife))
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		// The upload ended meanwhile, or another attempt has it. Only in the
		// first case is the object nobody's.
		var live bool
		if err := s.Pool.QueryRow(note, `SELECT EXISTS (SELECT 1 FROM attachments WHERE id = $1 AND state <> 'failed')`, u.ID).Scan(&live); err != nil {
			return err
		}
		if !live {
			return s.Bucket.Delete(note, finalKey(u.ID))
		}
		return nil
	}
	if s.PartsDone != nil {
		s.PartsDone()
	}
	if err := s.tellReady(note, u.ID); err != nil {
		s.Log.Warn("attachments: attachment_ready not sent", slog.String("kind", "stream"))
	}
	return nil
}

// tellReady sends attachment_ready to the open streams of the devices that
// may download the object now (HandleDownload), but not across a block or
// into a deleted request. A hint only: whoever misses it asks later. One
// statement chooses and sends, so nothing waits in between; a block that
// commits while it runs may still see the event, as if sent just before.
func (s *Service) tellReady(ctx context.Context, id ids.ID) error {
	data, err := json.Marshal(map[string]any{"attachment_id": id})
	if err != nil {
		return err
	}
	_, err = s.Pool.Exec(ctx, `SELECT pg_notify($2, q.device_id::text || $3) FROM attachments a
		JOIN conversation_members m ON m.conversation_id = a.conversation_id AND m.state <> 'deleted'
		JOIN device_queues q ON q.account_id = m.account_id
		WHERE a.id = $1 AND a.state = 'final' AND NOT `+blockedBetweenSQL("a.account_id", "m.account_id"),
		id, chanEphemeral, " "+eventReady+" "+string(data))
	return err
}

// forgetPart takes back a part the bucket no longer holds, so the sender's
// next question shows the gap and it sends the range again. The upload counts
// as fed now: the sender needs time to hear of it.
func (s *Service) forgetPart(ctx context.Context, id, attempt ids.ID, p *storedPart) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE attachments SET state = 'reserved', attempt = NULL, attempt_at = NULL, parts_bytes = parts_bytes - $3, last_part_at = $4
			WHERE id = $1 AND state = 'finalizing' AND attempt = $2`, id, attempt, p.Length, s.now())
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		_, err = tx.Exec(ctx, `DELETE FROM attachment_parts WHERE attachment_id = $1 AND start = $2`, id, p.Start)
		return err
	})
}
