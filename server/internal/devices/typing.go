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
)

const (
	typingBodyLimit = 256 << 10
	typingEvery     = 3 * time.Second
)

// typingEnvelope is one ephemeral envelope. notify, when present, is
// "none": the only value the class allows (wire §13).
type typingEnvelope struct {
	DeviceID ids.ID  `json:"device_id"`
	PrekeyID B64     `json:"prekey_id"`
	Class    string  `json:"class"`
	Notify   *string `json:"notify"`
	Enc      B64     `json:"enc"`
	CT       B64     `json:"ct"`
}

type typingRequest struct {
	MembershipVersion uint64 `json:"membership_version"`
	// MembershipHash is optional: when present it must be the head's.
	MembershipHash *B64             `json:"membership_hash"`
	Envelopes      []typingEnvelope `json:"envelopes"`
}

// check is the shape check of a typing request.
func (t *typingRequest) check() error {
	if len(t.Envelopes) < 1 || len(t.Envelopes) > protocol.MaxEnvelopes || t.MembershipVersion < 1 || t.MembershipVersion > httpx.MaxSafeInt {
		return httpx.ErrMalformed
	}
	if t.MembershipHash != nil && len(*t.MembershipHash) != 32 {
		return httpx.ErrMalformed
	}
	seen := map[ids.ID]bool{}
	for _, e := range t.Envelopes {
		if len(e.PrekeyID) != 16 || len(e.Enc) != 32 || seen[e.DeviceID] {
			return httpx.ErrMalformed
		}
		seen[e.DeviceID] = true
		if _, known := protocol.ClassNames[e.Class]; !known {
			return httpx.ErrMalformed
		}
		if e.Notify != nil {
			if _, known := protocol.NotifyNames[*e.Notify]; !known {
				return httpx.ErrMalformed
			}
		}
		if e.Class != "ephemeral" || (e.Notify != nil && *e.Notify != "none") {
			return errBadClassNotify
		}
		if len(e.CT) != protocol.EphemeralCT {
			return errBadLength
		}
	}
	return nil
}

// The typing limit is 1 request per 3 s per device per conversation (wire
// §15), counted in typing_marks so it holds across processes.

// HandleTyping is POST /v1/conversations/{id}/typing (wire §10): ephemeral
// envelopes to the open streams of the addressed devices. Nothing is
// stored or retried.
func (s *Service) HandleTyping(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	var req typingRequest
	if err := httpx.Body(w, r, typingBodyLimit, &req); err != nil {
		return err
	}
	if err := req.check(); err != nil {
		return err
	}
	targets := make([]ids.ID, len(req.Envelopes))
	for i, e := range req.Envelopes {
		targets[i] = e.DeviceID
	}
	// One transaction checks and publishes: it holds the conversation
	// (lock 2, FOR SHARE) and every member's identity (lock 3, FOR SHARE),
	// so neither the membership nor any device named here can change
	// before the notifications commit (wire §3 "Recheck under the locks").
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		var version int64
		var head []byte
		err := tx.QueryRow(ctx, `SELECT membership_version, membership_hash FROM conversations WHERE id = $1 FOR SHARE`, conv).Scan(&version, &head)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrNotFound
		}
		if err != nil {
			return err
		}
		// The member and version checks of §5, check 6.
		members, err := membersOf(ctx, tx, conv)
		if err != nil {
			return err
		}
		accounts := memberIDs(members)
		isMember := false
		for _, a := range accounts {
			isMember = isMember || a == sess.Account
		}
		if !isMember {
			return errNotMember
		}
		if err := lockIdentities(ctx, tx, accounts); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		var senderLive bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices WHERE device_id = $1 AND account_id = $2 AND in_list AND signed_out_at IS NULL)`,
			*sess.Device, sess.Account).Scan(&senderLive); err != nil {
			return err
		}
		if !senderLive {
			return httpx.ErrSessionInvalid
		}
		if req.MembershipVersion != uint64(version) || (req.MembershipHash != nil && string(*req.MembershipHash) != string(head)) {
			return membershipStale(ctx, tx, &conversation{ID: conv, Version: uint64(version)}, req.MembershipVersion)
		}
		// A request is not a conversation yet (wire §8): nothing is relayed
		// from a member whose own state is not accepted, nor to one. The
		// answer is the same 202, so the sender learns nothing from it.
		states, err := memberRows(ctx, tx, conv)
		if err != nil {
			return err
		}
		senderAccepted := states[sess.Account].State == "accepted"
		// Every target is a current, non-revoked device of a current member.
		// Targets between blocked accounts are dropped.
		rows, err := tx.Query(ctx, `SELECT d.device_id, d.account_id, `+blockedBetweenSQL("d.account_id", "$3")+`
			FROM devices d JOIN conversation_members m ON m.conversation_id = $1 AND m.account_id = d.account_id
			WHERE d.device_id = ANY($2) AND d.in_list AND d.signed_out_at IS NULL`, conv, targets, sess.Account)
		if err != nil {
			return err
		}
		deliver := map[ids.ID]bool{}
		n := 0
		var d, owner ids.ID
		var blocked bool
		if _, err := pgx.ForEachRow(rows, []any{&d, &owner, &blocked}, func() error {
			n++
			if !blocked && senderAccepted && states[owner].State == "accepted" {
				deliver[d] = true
			}
			return nil
		}); err != nil {
			return err
		}
		if n != len(targets) {
			return httpx.ErrForbidden
		}
		// The limit, last: a refused request consumes nothing. The row lock
		// serializes two requests of one device; the later one always sees
		// the earlier one's mark, whichever read its clock first.
		var marked time.Time
		err = tx.QueryRow(ctx, `INSERT INTO typing_marks (device_id, conversation_id, at) VALUES ($1, $2, $3)
			ON CONFLICT (device_id, conversation_id) DO UPDATE SET at = $3
			WHERE typing_marks.at <= $4 RETURNING at`,
			*sess.Device, conv, now, now.Add(-typingEvery)).Scan(&marked)
		if errors.Is(err, pgx.ErrNoRows) {
			if err := tx.QueryRow(ctx, `SELECT at FROM typing_marks WHERE device_id = $1 AND conversation_id = $2`, *sess.Device, conv).Scan(&marked); err != nil {
				return err
			}
			wait := min(marked.Add(typingEvery).Sub(now), typingEvery)
			return httpx.RateLimited(int((wait + time.Second - 1) / time.Second))
		}
		if err != nil {
			return err
		}
		// One event per device: each carries that device's own envelope.
		events := make([]ephemeral, 0, len(deliver))
		for _, e := range req.Envelopes {
			if deliver[e.DeviceID] {
				events = append(events, ephemeral{device: e.DeviceID, name: "typing", data: map[string]any{
					"conversation_id": conv, "sender_account": sess.Account, "sender_device": *sess.Device,
					"prekey_id": e.PrekeyID, "enc": e.Enc, "ct": e.CT}})
			}
		}
		return publish(ctx, tx, events)
	})
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusAccepted)
	return nil
}

// ExpireTyping deletes old typing marks (part of expire_limits).
func (s *Service) ExpireTyping(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM typing_marks WHERE at < $1`, s.now().Add(-time.Minute))
	return err
}
