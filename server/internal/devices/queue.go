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
	// retiredPrekeyLife: a retired prekey is listed until 31 days past its
	// not_after.
	retiredPrekeyLife = 31 * 24 * time.Hour
)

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

// ReadQueue returns rows with number > after, ascending, at most limit,
// with head, expired_through and the retired prekeys, all from one
// REPEATABLE READ snapshot (wire §6). ok is false when the device has no
// queue (signed out or removed).
func (s *Service) ReadQueue(ctx context.Context, device ids.ID, after, limit int64) (page Page, ok bool, err error) {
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
		rows, e := tx.Query(ctx, `SELECT q, kind, at, conversation_id, seq, sender_account, body FROM queue_rows
			WHERE device_id = $1 AND q > $2 ORDER BY q LIMIT $3`, device, after, limit)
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
		)
		if _, e = pgx.ForEachRow(rows, []any{&q, &kind, &at, &conversation, &seq, &sender, &body}, func() error {
			raw, e := rowJSON(q, kind, at, conversation, seq, sender, body)
			if e != nil {
				return e
			}
			page.Rows = append(page.Rows, raw)
			return nil
		}); e != nil {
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
		return e
	})
	return page, ok, err
}

// HandleQueue is GET /v1/queue?after=q&limit=n.
func (s *Service) HandleQueue(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.Auth.Authenticate(r.Context(), r, auth.NeedBound)
	if err != nil {
		return err
	}
	after, ok1 := queryInt(r, "after", 0, 0, httpx.MaxSafeInt)
	limit, ok2 := queryInt(r, "limit", queueDefaultPage, 1, queueMaxPage)
	if !ok1 || !ok2 {
		return httpx.ErrMalformed
	}
	page, ok, err := s.ReadQueue(r.Context(), *sess.Device, after, limit)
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
