package devices

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Read positions, unread, mute and the visible signal (wire §7).
const (
	visibleTTL     = 15 * time.Second
	unreadItemLife = 30 * 24 * time.Hour
)

var errBadSeq = bad("bad_seq")

// HandleRead is POST /v1/conversations/{id}/read {"seq": s}. The server
// keeps the maximum per (device, conversation) and a separate monotonic
// account_read; counting rows at or below it go, and the account's other
// streams get a read event.
func (s *Service) HandleRead(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		Seq *int64 `json:"seq"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	if req.Seq == nil || *req.Seq < 0 || *req.Seq > httpx.MaxSafeInt {
		return httpx.ErrMalformed
	}
	var read int64
	err := s.memberTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, m memberRow, now time.Time) error {
		if *req.Seq > c.LastSeq {
			return errBadSeq
		}
		if _, err := tx.Exec(ctx, `INSERT INTO device_reads (device_id, conversation_id, seq) VALUES ($1, $2, $3)
			ON CONFLICT (device_id, conversation_id) DO UPDATE SET seq = greatest(device_reads.seq, $3)`, *sess.Device, c.ID, *req.Seq); err != nil {
			return err
		}
		var before int64
		err := tx.QueryRow(ctx, `SELECT seq FROM account_reads WHERE account_id = $1 AND conversation_id = $2 FOR UPDATE`, sess.Account, c.ID).Scan(&before)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		read = before
		if *req.Seq <= before {
			return nil // a stale read changes nothing
		}
		read = *req.Seq
		if _, err := tx.Exec(ctx, `INSERT INTO account_reads (account_id, conversation_id, seq) VALUES ($1, $2, $3)
			ON CONFLICT (account_id, conversation_id) DO UPDATE SET seq = $3`, sess.Account, c.ID, read); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM unread_items WHERE account_id = $1 AND conversation_id = $2 AND seq <= $3`, sess.Account, c.ID, read); err != nil {
			return err
		}
		// The account's other open streams, and its push rows.
		others, err := devicesOf(ctx, tx, sess.Account, sess.Device)
		if err != nil {
			return err
		}
		events := make([]ephemeral, 0, len(others))
		for _, d := range others {
			events = append(events, ephemeral{device: d, name: "read", data: map[string]any{"conversation_id": c.ID, "seq": read}})
		}
		if err := publish(ctx, tx, events); err != nil {
			return err
		}
		return s.pushRead(ctx, tx, sess, c, read, now)
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"seq": read})
	return nil
}

// unreadConversation is one entry of GET /v1/unread.
type unreadConversation struct {
	ID      ids.ID `json:"id"`
	LastSeq int64  `json:"last_seq"`
	Pings   int64  `json:"pings"`
	ReadSeq int64  `json:"read_seq"`
	Unread  int64  `json:"unread"`
}

// unreadOf is the account's unread summary from one snapshot: per
// conversation the rows with seq above its account_read, and last_seq, the
// highest seq the count covered.
func unreadOf(ctx context.Context, q db.Querier, account ids.ID) (badge int64, list []unreadConversation, err error) {
	rows, err := q.Query(ctx, `SELECT u.conversation_id, c.last_seq, count(*) FILTER (WHERE u.ping), coalesce(r.seq, 0), count(*)
		FROM unread_items u
		JOIN conversations c ON c.id = u.conversation_id
		LEFT JOIN account_reads r ON r.account_id = u.account_id AND r.conversation_id = u.conversation_id
		WHERE u.account_id = $1 AND u.seq > coalesce(r.seq, 0)
		GROUP BY u.conversation_id, c.last_seq, r.seq ORDER BY u.conversation_id`, account)
	if err != nil {
		return 0, nil, err
	}
	list = []unreadConversation{}
	var c unreadConversation
	_, err = pgx.ForEachRow(rows, []any{&c.ID, &c.LastSeq, &c.Pings, &c.ReadSeq, &c.Unread}, func() error {
		list = append(list, c)
		badge += c.Unread
		return nil
	})
	return badge, list, err
}

// accountRead is one entry of GET /v1/unread's reads: the account's read
// position in one conversation it is a member of.
type accountRead struct {
	ID  ids.ID `json:"id"`
	Seq int64  `json:"seq"`
}

// readsOf is every account_read of the account's current conversations, so a
// device that was away learns what its other devices read even where nothing
// is unread any more (a conversation the summary leaves out).
func readsOf(ctx context.Context, q db.Querier, account ids.ID) ([]accountRead, error) {
	rows, err := q.Query(ctx, `SELECT r.conversation_id, r.seq FROM account_reads r
		JOIN conversation_members m ON m.conversation_id = r.conversation_id AND m.account_id = r.account_id
		WHERE r.account_id = $1 ORDER BY r.conversation_id`, account)
	if err != nil {
		return nil, err
	}
	list := []accountRead{}
	var a accountRead
	_, err = pgx.ForEachRow(rows, []any{&a.ID, &a.Seq}, func() error {
		list = append(list, a)
		return nil
	})
	return list, err
}

// HandleUnread is GET /v1/unread.
func (s *Service) HandleUnread(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var badge int64
	var list []unreadConversation
	var reads []accountRead
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		if badge, list, err = unreadOf(ctx, tx, sess.Account); err != nil {
			return err
		}
		reads, err = readsOf(ctx, tx, sess.Account)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"badge": badge, "conversations": list, "reads": reads})
	return nil
}

// setMute stores the caller's mute and tells its other devices.
func (s *Service) setMute(w http.ResponseWriter, r *http.Request, until *int64) error {
	err := s.memberTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, m memberRow, now time.Time) error {
		if (m.Muted == nil) == (until == nil) && (until == nil || *m.Muted == *until) {
			return nil
		}
		// Lock 5 on the account's queues, then affected countdowns rows in
		// ascending key order (§13.5 "The start's fence"), before mutating
		// mute state.
		if err := lockQueues(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := lockTargetCountdownsForConversationAccounts(ctx, tx, c.ID, []ids.ID{sess.Account}); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE conversation_members SET muted_until = $3 WHERE conversation_id = $1 AND account_id = $2`,
			c.ID, sess.Account, until); err != nil {
			return err
		}
		return s.stateRow(ctx, tx, c.ID, sess.Account, sess.Device, now)
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}

// HandleMute is PUT /v1/conversations/{id}/mute with {"until": ms} or
// {"until": null} (always). muted_until is then that time, or for always
// the largest wire integer.
func (s *Service) HandleMute(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		Until json.RawMessage `json:"until"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	if len(req.Until) == 0 {
		return httpx.ErrMalformed // the member is required; null is a value
	}
	until := int64(mutedAlways)
	if string(req.Until) != "null" {
		if err := json.Unmarshal(req.Until, &until); err != nil || until < 1 || until > httpx.MaxSafeInt {
			return httpx.ErrMalformed
		}
	}
	return s.setMute(w, r, &until)
}

// HandleUnmute is DELETE /v1/conversations/{id}/mute.
func (s *Service) HandleUnmute(w http.ResponseWriter, r *http.Request) error {
	return s.setMute(w, r, nil)
}

// HandleVisible is POST /v1/conversations/{id}/visible: a 15-second signal
// that this device shows the conversation.
func (s *Service) HandleVisible(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	// Under the caller's lock 3, after the session recheck: nothing is
	// written for a session or an account that has ended.
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if err := lockIdentities(ctx, tx, []ids.ID{sess.Account}); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO visible (account_id, conversation_id, device_id, expires_at)
			SELECT $1, $2, $3, $4 WHERE EXISTS (SELECT 1 FROM conversation_members WHERE conversation_id = $2 AND account_id = $1)
			ON CONFLICT (account_id, conversation_id, device_id) DO UPDATE SET expires_at = $4`,
			sess.Account, conv, *sess.Device, now.Add(visibleTTL))
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return httpx.ErrNotFound
		}
		return nil
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}

// ExpireUnread deletes counting rows after 30 days (part of expire_keys).
func (s *Service) ExpireUnread(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM unread_items WHERE at < $1`, s.now().Add(-unreadItemLife))
	return err
}

// ExpireVisible deletes visible signals past their time (part of
// expire_push).
func (s *Service) ExpireVisible(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM visible WHERE expires_at < $1`, s.now())
	return err
}
