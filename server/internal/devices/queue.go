package devices

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Queue limits (wire §6, §15).
const (
	queueDefaultPage = 200
	queueMaxPage     = 500
	queueRowLife     = 30 * 24 * time.Hour
	// The bytes a client may ask a page to stay within. Under 1 KiB hardly any row
	// fits, so every page would be one row.
	pageBytesMin = 1 << 10
	pageBytesMax = 1 << 20
	// retiredPrekeyLife: a retired prekey is listed until 31 days past its
	// not_after.
	retiredPrekeyLife = 31 * 24 * time.Hour
)

// QueueCaps is the most a queue kept long holds once its first row is older
// than queueRowLife; zero values mean the defaults.
type QueueCaps struct{ Rows, Bytes int64 }

// rowJSON renders a stored row as its wire object: the kind's members plus
// kind, q, at and, where the kind has them, conversation_id and seq.
func rowJSON(q int64, kind string, at time.Time, conversation *ids.ID, seq *int64, sender *ids.ID, body []byte) (json.RawMessage, error) {
	m := map[string]json.RawMessage{}
	if err := json.Unmarshal(body, &m); err != nil {
		return nil, err
	}
	put := func(k string, v any) {
		b, _ := json.Marshal(v)
		m[k] = b
	}
	put("kind", kind)
	put("q", q)
	put("at", at.UnixMilli())
	if conversation != nil {
		put("conversation_id", *conversation)
	}
	if seq != nil {
		put("seq", *seq)
	}
	if sender != nil {
		put("sender_account", *sender)
	}
	return json.Marshal(m)
}

// RetiredPrekey is one entry of retired_prekeys.
type RetiredPrekey struct {
	PrekeyID  B64   `json:"prekey_id"`
	Watermark int64 `json:"watermark"`
}

// Page is one snapshot of a device's queue.
type Page struct {
	Rows           []json.RawMessage `json:"rows"`
	Head           int64             `json:"head"`
	ExpiredThrough int64             `json:"expired_through"`
	RetiredPrekeys []RetiredPrekey   `json:"retired_prekeys"`
}

// fit cuts rows to those whose page stays within maxBytes, always keeping the
// first. empty is the page's size without rows; size is a row's in the page.
func fit[T any](rows []T, empty, maxBytes int64, size func(T) int64) []T {
	total := empty
	for i, row := range rows {
		if i > 0 {
			total++ // the comma
		}
		if total += size(row); i > 0 && total > maxBytes {
			return rows[:i]
		}
	}
	return rows
}

// errPageFull ends a read whose rows alone pass the page's bytes.
var errPageFull = errors.New("page full")

// pageBytes reads the optional bytes parameter, 0 when absent. Given empty or twice it is refused:
// the client would take a page of any size for the one it asked for.
func pageBytes(r *http.Request) (int64, bool) {
	v, given := r.URL.Query()["bytes"]
	if !given {
		return 0, true
	}
	if len(v) != 1 || v[0] == "" {
		return 0, false
	}
	return queryInt(r, "bytes", 0, pageBytesMin, pageBytesMax)
}

// jsonSize is v's size as httpx.WriteJSON sends it.
func jsonSize(v any) (int64, error) {
	b, err := json.Marshal(v)
	return int64(len(b)), err
}

// The stored size is read without the body and is below the row's size in the
// page, so this leaves out only rows the budget cannot hold. Postgres may have
// compressed a body: ReadQueue counts the real sizes.
const queueRowsWithin = `SELECT q, kind, at, conversation_id, seq, sender_account, body FROM (
		SELECT *, coalesce(sum(pg_column_size(body)) OVER (ORDER BY q ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS before
		FROM queue_rows WHERE device_id = $1 AND q > $2 ORDER BY q LIMIT $3) r
	WHERE before < $4 ORDER BY q`

// ReadQueue returns rows with number > after, ascending, at most limit and,
// with maxBytes > 0, no more than an answer of that size holds (at least one),
// with head, expired_through and the retired prekeys, all from one
// REPEATABLE READ snapshot (wire §6). ok is false when the device has no
// queue (signed out or removed).
func (s *Service) ReadQueue(ctx context.Context, device ids.ID, after, limit, maxBytes int64) (page Page, ok bool, err error) {
	now := s.now()
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		page = Page{Rows: []json.RawMessage{}, RetiredPrekeys: []RetiredPrekey{}}
		e := tx.QueryRow(ctx, `SELECT last_q, expired_through FROM device_queues WHERE device_id = $1`, device).Scan(&page.Head, &page.ExpiredThrough)
		if errors.Is(e, pgx.ErrNoRows) {
			ok = false
			return nil
		}
		if e != nil {
			return e
		}
		ok = true
		query, args := `SELECT q, kind, at, conversation_id, seq, sender_account, body FROM queue_rows
			WHERE device_id = $1 AND q > $2 ORDER BY q LIMIT $3`, []any{device, after, limit}
		if maxBytes > 0 {
			query, args = queueRowsWithin, append(args, maxBytes)
		}
		rows, e := tx.Query(ctx, query, args...)
		if e != nil {
			return e
		}
		var (
			q            int64
			kind         string
			at           time.Time
			conversation *ids.ID
			seq          *int64
			sender       *ids.ID
			body         []byte
			built        int64
		)
		if _, e = pgx.ForEachRow(rows, []any{&q, &kind, &at, &conversation, &seq, &sender, &body}, func() error {
			raw, e := rowJSON(q, kind, at, conversation, seq, sender, body)
			if e != nil {
				return e
			}
			if maxBytes > 0 {
				if built += int64(len(raw)); built > maxBytes && len(page.Rows) > 0 {
					return errPageFull
				}
			}
			page.Rows = append(page.Rows, raw)
			return nil
		}); e != nil && !errors.Is(e, errPageFull) {
			return e
		}
		rows, e = tx.Query(ctx, `SELECT prekey_id, coalesce(watermark, 0) FROM prekeys
			WHERE device_id = $1 AND retired_at IS NOT NULL AND not_after > $2 ORDER BY not_before`,
			device, now.Add(-retiredPrekeyLife).UnixMilli())
		if e != nil {
			return e
		}
		var id []byte
		var mark int64
		_, e = pgx.ForEachRow(rows, []any{&id, &mark}, func() error {
			page.RetiredPrekeys = append(page.RetiredPrekeys, RetiredPrekey{PrekeyID: append([]byte(nil), id...), Watermark: mark})
			return nil
		})
		if e != nil || maxBytes == 0 {
			return e
		}
		all := page.Rows
		page.Rows = all[:0]
		empty, e := jsonSize(page)
		page.Rows = fit(all, empty, maxBytes, func(r json.RawMessage) int64 { return int64(len(r)) })
		return e
	})
	return page, ok, err
}

// HandleQueue is GET /v1/queue?after=q&limit=n&bytes=b.
func (s *Service) HandleQueue(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.Auth.Authenticate(r.Context(), r, auth.NeedBound)
	if err != nil {
		return err
	}
	after, ok1 := queryInt(r, "after", 0, 0, httpx.MaxSafeInt)
	limit, ok2 := queryInt(r, "limit", queueDefaultPage, 1, queueMaxPage)
	maxBytes, ok3 := pageBytes(r)
	if !ok1 || !ok2 || !ok3 {
		return httpx.ErrMalformed
	}
	page, ok, err := s.ReadQueue(r.Context(), *sess.Device, after, limit, maxBytes)
	if err != nil {
		return err
	}
	if !ok {
		return httpx.ErrSessionInvalid
	}
	httpx.WriteJSON(w, http.StatusOK, page)
	return nil
}

// HandleQueueRow is GET /v1/queue/rows/{q}: the one row, for the NSE's
// fetch hint. It does not acknowledge.
func (s *Service) HandleQueueRow(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	q, err := strconv.ParseInt(r.PathValue("q"), 10, 64)
	if err != nil || q < 1 || q > httpx.MaxSafeInt || strconv.FormatInt(q, 10) != r.PathValue("q") {
		return httpx.ErrNotFound
	}
	var (
		kind         string
		at           time.Time
		conversation *ids.ID
		seq          *int64
		sender       *ids.ID
		body         []byte
	)
	err = s.Pool.QueryRow(ctx, `SELECT kind, at, conversation_id, seq, sender_account, body FROM queue_rows WHERE device_id = $1 AND q = $2`,
		*sess.Device, q).Scan(&kind, &at, &conversation, &seq, &sender, &body)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.ErrNotFound // acknowledged or expired
	}
	if err != nil {
		return err
	}
	raw, err := rowJSON(q, kind, at, conversation, seq, sender, body)
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, raw)
	return nil
}

// HandleAck is POST /v1/queue/ack {"through": q}: deletes rows ≤ q. Lower
// than the stored value: no change. Above head: 400 ack_ahead.
func (s *Service) HandleAck(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Through *int64 `json:"through"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	if req.Through == nil {
		return httpx.ErrMalformed
	}
	var acked int64
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var head int64
		// Lock 5 on the device's own counter.
		err := tx.QueryRow(ctx, `SELECT last_q, acked_through FROM device_queues WHERE device_id = $1 FOR UPDATE`, *sess.Device).Scan(&head, &acked)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrSessionInvalid
		}
		if err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, s.now()); err != nil {
			return err
		}
		if *req.Through > head {
			return errAckAhead
		}
		if *req.Through <= acked {
			return nil
		}
		acked = *req.Through
		if _, err := tx.Exec(ctx, `DELETE FROM queue_rows WHERE device_id = $1 AND q <= $2`, *sess.Device, acked); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE device_queues SET acked_through = $2 WHERE device_id = $1`, *sess.Device, acked)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"acked_through": acked})
	return nil
}

// ExpireQueue is the expire_queue job (operations 5.4, wire §6 rule 4):
// unacknowledged rows are deleted 30 days after insert, and only as a
// contiguous prefix. expired_through becomes the largest x such that every
// unacknowledged row ≤ x is older than 30 days.
func (s *Service) ExpireQueue(ctx context.Context) error {
	cutoff := s.now().Add(-queueRowLife)
	rows, err := s.Pool.Query(ctx, `SELECT DISTINCT device_id FROM queue_rows WHERE at < $1`, cutoff)
	if err != nil {
		return err
	}
	devices, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, d := range devices {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var head int64
			err := tx.QueryRow(ctx, `SELECT last_q FROM device_queues WHERE device_id = $1 FOR UPDATE`, d).Scan(&head)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
			// The first row that is still young bounds the prefix.
			var firstYoung *int64
			if err := tx.QueryRow(ctx, `SELECT min(q) FROM queue_rows WHERE device_id = $1 AND at >= $2`, d, cutoff).Scan(&firstYoung); err != nil {
				return err
			}
			through := head
			if firstYoung != nil {
				through = *firstYoung - 1
			}
			tag, err := tx.Exec(ctx, `DELETE FROM queue_rows WHERE device_id = $1 AND q <= $2`, d, through)
			if err != nil || tag.RowsAffected() == 0 {
				return err
			}
			_, err = tx.Exec(ctx, `UPDATE device_queues SET expired_through = greatest(expired_through, $2) WHERE device_id = $1`, d, through)
			return err
		})
		if err != nil {
			return err
		}
	}
	return nil
}
