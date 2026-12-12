package devices

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/ratelimit"
)

// Use Another Device: the sealed key relay of
// docs/research/key-recovery-design.md §4.4 and §4.5. The server stores and
// passes on bytes it cannot open: the account key's seed sealed by the old
// device to the new device's one-time X25519 key, with a 32-byte secret
// that only travelled through the camera as the HPKE PSK.

const (
	joinLife        = 10 * time.Minute
	joinsPerSession = 2 // the code on screen and the one it just replaced
	joinEncLen      = 32
	joinBlobMax     = 512
	joinBlobMin     = 16
)

var (
	limJoinStart = ratelimit.Rule{Bucket: "join_start", Limit: 20, Window: time.Hour}
	limJoinPoll  = ratelimit.Rule{Bucket: "join_poll", Limit: 40, Window: time.Minute}
	limJoinRead  = ratelimit.Rule{Bucket: "join_read", Limit: 60, Window: time.Hour}
	limJoinSend  = ratelimit.Rule{Bucket: "join_send", Limit: 10, Window: time.Hour}
	limJoinEnd   = ratelimit.Rule{Bucket: "join_end", Limit: 60, Window: time.Hour}
	limJoinLive  = ratelimit.Rule{Bucket: "join_live", Limit: 120, Window: time.Hour}
	limJoinState = ratelimit.Rule{Bucket: "join_status", Limit: 120, Window: time.Hour}
	limJoinAble  = ratelimit.Rule{Bucket: "join_capable", Limit: 30, Window: time.Hour}

	errJoinUnavailable = httpx.E(http.StatusForbidden, "join_unavailable", "this account cannot let devices in by a code")
	errJoinUsed        = httpx.E(http.StatusConflict, "join_used", "this code was already used")
)

// Kinds of the new device (the code's byte and the commit's).
const (
	joinKindPhone = 1
	joinKindPad   = 2
)

// cond keeps only joins whose registering session is still a live, unbound
// sign-in ($3 is now).
const cond = `AND EXISTS (SELECT 1 FROM sessions s WHERE s.id = device_joins.session_id
	AND s.device_id IS NULL AND s.expires_at > $3)`

func sessionKey(prefix string, id ids.ID) []byte { return append([]byte(prefix+"\x00"), id[:]...) }

// isReview reports whether the account is a review account (its address
// is marked); review accounts never join by a code (§2: a reviewer's
// "other device" is another reviewer's phone).
func isReview(ctx context.Context, q db.Querier, account ids.ID) (bool, error) {
	var review bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1 AND review)`, account).Scan(&review)
	return review, err
}

// joinEvent tells the account's signed-in devices that a code is live or
// gone (§4.1), so their "Scan Code" row comes and goes with it.
func joinEvent(ctx context.Context, q db.Querier, account ids.ID, name string, data map[string]any) error {
	targets, err := devicesOf(ctx, q, account, nil)
	if err != nil {
		return err
	}
	events := make([]ephemeral, 0, len(targets))
	for _, d := range targets {
		events = append(events, ephemeral{device: d, name: name, data: data})
	}
	return publish(ctx, q, events)
}

func joinIDParam(r *http.Request) ([]byte, bool) {
	raw, err := b64.DecodeString(r.PathValue("join"))
	return raw, err == nil && len(raw) == 16
}

// HandleJoinStatus is GET /v1/account/joins/status: can_join for the card
// (§2). "ready": a device of the account that is not signed out can scan;
// "update": such devices exist but none runs a build that can; "none": no
// device is left, or a review account.
func (s *Service) HandleJoinStatus(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	if err := ratelimit.Hit(ctx, s.Pool, s.now(), limJoinState, sessionKey("join_status", sess.ID)); err != nil {
		return err
	}
	state := "none"
	review, err := isReview(ctx, s.Pool, sess.Account)
	if err != nil {
		return err
	}
	if !review {
		var exists, able bool
		if err := s.Pool.QueryRow(ctx, `SELECT count(*) > 0, coalesce(bool_or(supports_joins), false) FROM devices
			WHERE account_id = $1 AND in_list AND signed_out_at IS NULL`, sess.Account).Scan(&exists, &able); err != nil {
			return err
		}
		switch {
		case able:
			state = "ready"
		case exists:
			state = "update"
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"can_join": state})
	return nil
}

// HandleJoinStart is POST /v1/account/joins {join_id, kind, commit}: a new
// device (an unbound session with a handle) registers the code it shows. A
// session keeps at most two live joins; a third deletes the oldest.
func (s *Service) HandleJoinStart(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	if sess.Bound() {
		return httpx.ErrForbidden
	}
	var req struct {
		JoinID B64 `json:"join_id"`
		Kind   int `json:"kind"`
		Commit B64 `json:"commit"`
	}
	if err := httpx.Body(w, r, 1024, &req); err != nil {
		return err
	}
	if len(req.JoinID) != 16 || len(req.Commit) != 32 || (req.Kind != joinKindPhone && req.Kind != joinKindPad) {
		return httpx.ErrMalformed
	}
	now := s.now()
	if review, err := isReview(ctx, s.Pool, sess.Account); err != nil {
		return err
	} else if review {
		return errJoinUnavailable
	}
	if err := ratelimit.Hit(ctx, s.Pool, now, limJoinStart, sess.Account[:]); err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// Auth's account lock first (sign-out and Start Fresh end sessions
		// under it), then lock 3, exclusive (enrollment publishes under it):
		// a join is never registered for a session that just signed out,
		// enrolled or was ended, and two registrations of one session never
		// interleave. The same order as Start Fresh's.
		if ok, err := auth.LockAccount(ctx, tx, sess.Account); err != nil {
			return err
		} else if !ok {
			return httpx.ErrSessionInvalid
		}
		id, err := lockIdentity(ctx, tx, sess.Account, true)
		if err != nil {
			return err
		}
		if id == nil {
			return errJoinUnavailable // nothing to join yet: the account has no key
		}
		if id.Deleted {
			return httpx.ErrSessionInvalid
		}
		now := s.now()
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		// Older joins of this session beyond the one just replaced go, except one already
		// answered and still valid: its sealed key waits for this session to read it (a
		// renewal whose answer was lost must not take a delivered answer with it).
		rows, err := tx.Query(ctx, `DELETE FROM device_joins WHERE session_id = $1
			AND NOT (blob IS NOT NULL AND expires_at > $2) AND join_id NOT IN (
				SELECT join_id FROM device_joins WHERE session_id = $1 AND expires_at > $2 AND blob IS NULL
				ORDER BY created_at DESC LIMIT $3)
			RETURNING join_id, blob IS NULL AND expires_at > $2`, sess.ID, now, joinsPerSession-1)
		if err != nil {
			return err
		}
		type old struct {
			id   []byte
			live bool
		}
		dropped, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (old, error) {
			var o old
			return o, r.Scan(&o.id, &o.live)
		})
		if err != nil {
			return err
		}
		// Only a join the other devices still show needs its row taken away.
		var gone [][]byte
		for _, o := range dropped {
			if o.live {
				gone = append(gone, o.id)
			}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO device_joins (join_id, account_id, session_id, kind, commit, created_at, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7)`, []byte(req.JoinID), sess.Account, sess.ID, req.Kind, []byte(req.Commit), now, now.Add(joinLife)); err != nil {
			if db.IsUnique(err, "") {
				return httpx.E(http.StatusConflict, "join_exists", "this join id is taken")
			}
			return err
		}
		for _, id := range gone {
			if err := joinEvent(ctx, tx, sess.Account, "join_ended", map[string]any{"join_id": B64(id), "reason": "replaced"}); err != nil {
				return err
			}
		}
		return joinEvent(ctx, tx, sess.Account, "join", map[string]any{"join_id": req.JoinID, "kind": req.Kind,
			"expires_in_s": int(joinLife / time.Second)})
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusCreated, map[string]any{"expires_in_s": int(joinLife / time.Second)})
	return nil
}

// HandleJoinDelete is DELETE /v1/account/joins/{join}?reason=cancelled|failed:
// the registering session ends its join (Cancel, leaving Plain, a blob that
// did not open).
func (s *Service) HandleJoinDelete(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	if sess.Bound() {
		return httpx.ErrForbidden
	}
	join, ok := joinIDParam(r)
	reason := r.URL.Query().Get("reason")
	if !ok || (reason != "cancelled" && reason != "failed") {
		return httpx.ErrMalformed
	}
	if err := ratelimit.Hit(ctx, s.Pool, s.now(), limJoinEnd, sessionKey("join_end", sess.ID)); err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM device_joins WHERE join_id = $1 AND session_id = $2`, join, sess.ID)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		return joinEvent(ctx, tx, sess.Account, "join_ended", map[string]any{"join_id": B64(join), "reason": reason})
	})
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// HandleJoinLive is GET /v1/account/joins/live: the account's live joins not
// yet answered, for a device that opens Plain after the event (§4.1).
func (s *Service) HandleJoinLive(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	now := s.now()
	if err := ratelimit.Hit(ctx, s.Pool, now, limJoinLive, sess.Account[:]); err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT join_id, kind, expires_at FROM device_joins
		WHERE account_id = $1 AND blob IS NULL AND expires_at > $2
		AND EXISTS (SELECT 1 FROM sessions s WHERE s.id = device_joins.session_id AND s.device_id IS NULL AND s.expires_at > $2)
		ORDER BY created_at`, sess.Account, now)
	if err != nil {
		return err
	}
	type live struct {
		JoinID     B64 `json:"join_id"`
		Kind       int `json:"kind"`
		ExpiresInS int `json:"expires_in_s"`
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (live, error) {
		var l live
		var at time.Time
		err := r.Scan((*[]byte)(&l.JoinID), &l.Kind, &at)
		l.ExpiresInS = max(1, int(at.Sub(now)/time.Second))
		return l, err
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"joins": list})
	return nil
}

// HandleJoinGet is GET /v1/account/joins/{join}: what a scanning device
// checks before it asks (§4.4 step 3). One 404 for expired, answered or
// another account's.
func (s *Service) HandleJoinGet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	join, ok := joinIDParam(r)
	if !ok {
		return httpx.ErrNotFound
	}
	now := s.now()
	if err := ratelimit.Hit(ctx, s.Pool, now, limJoinRead, sess.Account[:]); err != nil {
		return err
	}
	var kind int
	var commit []byte
	err = s.Pool.QueryRow(ctx, `SELECT kind, commit FROM device_joins
		WHERE join_id = $1 AND account_id = $2 AND blob IS NULL AND expires_at > $3
		`+cond, join, sess.Account, now).Scan(&kind, &commit)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.ErrNotFound
	}
	if err != nil {
		return err
	}
	atCap, err := s.atDeviceCap(ctx, sess.Account, now)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"kind": kind, "commit": B64(commit), "at_cap": atCap})
	return nil
}

// atDeviceCap applies ordinary enrollment's rule (protocol §5): signed-out
// entries are dropped and the oldest dormant one is evicted, so the account
// is full only when MaxDevices devices are live.
func (s *Service) atDeviceCap(ctx context.Context, account ids.ID, now time.Time) (bool, error) {
	devs, err := DevicesOf(ctx, s.Pool, account, now)
	if err != nil {
		return false, err
	}
	live := 0
	for _, d := range devs {
		if !d.Dormant && !d.SignedOut {
			live++
		}
	}
	return live >= protocol.MaxDevices, nil
}

// HandleJoinPut is PUT /v1/account/joins/{join} {enc, blob}: a signed-in
// device of the same account, in its current list, answers a live join
// once.
func (s *Service) HandleJoinPut(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	join, ok := joinIDParam(r)
	if !ok {
		return httpx.ErrNotFound
	}
	var req struct {
		Enc  B64 `json:"enc"`
		Blob B64 `json:"blob"`
	}
	if err := httpx.Body(w, r, 4096, &req); err != nil {
		return err
	}
	if len(req.Enc) != joinEncLen || len(req.Blob) < joinBlobMin || len(req.Blob) > joinBlobMax {
		return httpx.ErrMalformed
	}
	now := s.now()
	if err := ratelimit.Hit(ctx, s.Pool, now, limJoinSend, sess.Account[:]); err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// Lock 3 (shared): the list cannot change under the check.
		if _, err := lockIdentity(ctx, tx, sess.Account, false); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		var inList bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices WHERE device_id = $1 AND account_id = $2
			AND in_list AND signed_out_at IS NULL)`, *sess.Device, sess.Account).Scan(&inList); err != nil {
			return err
		}
		if !inList {
			return httpx.ErrForbidden
		}
		var written bool
		// The registering session must still be a live sign-in waiting to
		// enroll: a key is never sealed for a session that ended.
		err := tx.QueryRow(ctx, `SELECT blob IS NOT NULL FROM device_joins
			WHERE join_id = $1 AND account_id = $2 AND expires_at > $3
			`+cond+` FOR UPDATE OF device_joins`, join, sess.Account, now).Scan(&written)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrNotFound
		}
		if err != nil {
			return err
		}
		if written {
			return errJoinUsed
		}
		if _, err := tx.Exec(ctx, `UPDATE device_joins SET enc = $2, blob = $3 WHERE join_id = $1`,
			join, []byte(req.Enc), []byte(req.Blob)); err != nil {
			return err
		}
		return joinEvent(ctx, tx, sess.Account, "join_ended", map[string]any{"join_id": B64(join), "reason": "sent"})
	})
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// HandleJoinBlob is GET /v1/account/joins/mine/blob: the registering
// session reads its answered join. Reading does not consume it: a lost
// answer is read again until the session enrolls, cancels, or the join
// expires (§4.4 step 4).
func (s *Service) HandleJoinBlob(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	if sess.Bound() {
		return httpx.ErrForbidden
	}
	now := s.now()
	if err := ratelimit.Hit(ctx, s.Pool, now, limJoinPoll, sessionKey("join_poll", sess.ID)); err != nil {
		return err
	}
	var join, enc, blob []byte
	err = s.Pool.QueryRow(ctx, `SELECT join_id, enc, blob FROM device_joins
		WHERE session_id = $1 AND blob IS NOT NULL AND expires_at > $2 ORDER BY created_at DESC LIMIT 1`, sess.ID, now).Scan(&join, &enc, &blob)
	if errors.Is(err, pgx.ErrNoRows) {
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusNoContent)
		return nil
	}
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"join_id": B64(join), "enc": B64(enc), "blob": B64(blob)})
	return nil
}

// HandleJoinsCapable is PUT /v1/devices/me/joins: this device can scan a
// join code (a build with Use Another Device). Sent at every launch.
func (s *Service) HandleJoinsCapable(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	if err := ratelimit.Hit(ctx, s.Pool, s.now(), limJoinAble, sessionKey("join_capable", *sess.Device)); err != nil {
		return err
	}
	if _, err := s.Pool.Exec(ctx, `UPDATE devices SET supports_joins = true WHERE device_id = $1 AND NOT supports_joins`, *sess.Device); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// SessionsEnded implements auth.Hooks: a session's join codes end with it
// (Sign Out, an expiry, a replacement), and the other devices hear
// "cancelled", so their Scan Code rows go at once instead of at expiry.
func (s *Service) SessionsEnded(ctx context.Context, tx pgx.Tx, account ids.ID, sessions []ids.ID) error {
	for _, session := range sessions {
		if err := endJoinsOf(ctx, tx, account, session, "cancelled"); err != nil {
			return err
		}
	}
	return nil
}

// endSessionJoins deletes a session's joins when it enrolls, telling the
// other devices (their rows go).
func endSessionJoins(ctx context.Context, tx pgx.Tx, account, session ids.ID) error {
	return endJoinsOf(ctx, tx, account, session, "used")
}

func endJoinsOf(ctx context.Context, tx pgx.Tx, account, session ids.ID, reason string) error {
	rows, err := tx.Query(ctx, `DELETE FROM device_joins WHERE session_id = $1 RETURNING join_id`, session)
	if err != nil {
		return err
	}
	gone, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	if err != nil {
		return err
	}
	for _, id := range gone {
		if err := joinEvent(ctx, tx, account, "join_ended", map[string]any{"join_id": B64(id), "reason": reason}); err != nil {
			return err
		}
	}
	return nil
}

// ExpireJoins is the expire_joins job: rows past their 10 minutes go.
func (s *Service) ExpireJoins(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM device_joins WHERE expires_at <= $1`, s.now())
	return err
}
