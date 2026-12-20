package devices

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/ratelimit"
)

// Requests and blocks (wire §8) and moderation's limits on them (4.1).
const (
	// dmRequestMax: a DM request its recipient deleted this many times is not started again.
	// The sender's later messages reach no device of the recipient, as a block's do, and the
	// sender is not told (moderation 4.1, review M17). Writing first ends it: the recipient's
	// own message or Accept sets accepted(recipient, sender).
	dmRequestMax      = 3
	// requestControlMax: control bundles other than a retract that the sender of a DM request
	// may send in it per generation while it is one (audit A11). The app sends one, the profile
	// that goes with the request's message; one more covers a resend. A later one is refused
	// request_pending, which the app holds until the accept, as it holds a second message.
	requestControlMax = 2
	groupRequestLimit = 5
	newAccountAge     = 7 * 24 * time.Hour
	// mutedAlways is muted_until for "always": the largest wire integer.
	mutedAlways = httpx.MaxSafeInt
)

var (
	errNotAllowed     = httpx.E(http.StatusForbidden, "not_allowed", "the action is not allowed for this account")
	errRequestPending = httpx.E(http.StatusForbidden, "request_pending", "waiting for the request to be accepted")
	errAccountBanned  = httpx.E(http.StatusForbidden, "account_banned", "the account is banned")
)

// memberRow is one account's own state in a conversation.
type memberRow struct {
	State       string
	Muted       *int64
	Generation  *int64
	RequestedBy *ids.ID
}

func (m memberRow) mutedAt(now time.Time) bool { return m.Muted != nil && *m.Muted > now.UnixMilli() }

// memberRows reads every member's state.
func memberRows(ctx context.Context, q db.Querier, conv ids.ID) (map[ids.ID]memberRow, error) {
	rows, err := q.Query(ctx, `SELECT account_id, state, muted_until, generation, requested_by
		FROM conversation_members WHERE conversation_id = $1`, conv)
	if err != nil {
		return nil, err
	}
	out := map[ids.ID]memberRow{}
	var a ids.ID
	var m memberRow
	_, err = pgx.ForEachRow(rows, []any{&a, &m.State, &m.Muted, &m.Generation, &m.RequestedBy}, func() error {
		out[a] = m
		return nil
	})
	return out, err
}

// checkSanction is check 5 of wire §5: read under the actor's account_guard
// lock, which a ban takes too, so an action either commits before the ban
// or is refused (moderation 7.2).
func checkSanction(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	var banned bool
	err := tx.QueryRow(ctx, `SELECT banned_at IS NOT NULL FROM accounts WHERE id = $1`, account).Scan(&banned)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.ErrSessionInvalid
	}
	if err != nil {
		return err
	}
	if banned {
		return errAccountBanned
	}
	return nil
}

// blockedWith returns the accounts among others that blocked account or
// that account blocked. The caller holds lock 3 on all of them: a block
// takes both identities FOR UPDATE, so the answer holds until commit.
func blockedWith(ctx context.Context, q db.Querier, account ids.ID, others []ids.ID) (map[ids.ID]bool, error) {
	out := map[ids.ID]bool{}
	if len(others) == 0 {
		return out, nil
	}
	rows, err := q.Query(ctx, `SELECT blocked FROM blocks WHERE blocker = $1 AND blocked = ANY($2)
		UNION SELECT blocker FROM blocks WHERE blocked = $1 AND blocker = ANY($2)`, account, others)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	for _, a := range list {
		out[a] = true
	}
	return out, err
}

// blockedBetweenSQL is a boolean SQL expression: one of the two accounts
// blocked the other (wire §8).
func blockedBetweenSQL(a, b string) string {
	return "EXISTS (SELECT 1 FROM blocks k WHERE (k.blocker = " + a + " AND k.blocked = " + b + ") OR (k.blocker = " + b + " AND k.blocked = " + a + "))"
}

// hasAccepted reports accepted(a, b).
func hasAccepted(ctx context.Context, q db.Querier, a, b ids.ID) (bool, error) {
	var ok bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accepted WHERE a = $1 AND b = $2)`, a, b).Scan(&ok)
	return ok, err
}

func setAccepted(ctx context.Context, q db.Querier, a, b ids.ID, now time.Time) error {
	_, err := q.Exec(ctx, `INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, a, b, now)
	return err
}

// countDecline records that account left conv while its membership was
// still a request: one more group request it deleted from the account that
// asked. The caller holds the conversation and the account's locks.
func countDecline(ctx context.Context, tx pgx.Tx, conv, account ids.ID) error {
	var state string
	var by *ids.ID
	err := tx.QueryRow(ctx, `SELECT state, requested_by FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`,
		conv, account).Scan(&state, &by)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && (state != "request" || by == nil)) {
		return nil
	}
	if err != nil {
		return err
	}
	// A requester whose account is gone is not counted: nothing links to it.
	_, err = tx.Exec(ctx, `INSERT INTO group_declines (account_id, requester, n)
		SELECT $1, $2, 1 WHERE EXISTS (SELECT 1 FROM accounts WHERE id = $2)
		ON CONFLICT (account_id, requester) DO UPDATE SET n = group_declines.n + 1`, account, *by)
	return err
}

// countNewRequest counts one new request of the actor against moderation
// 4.1: 20 a day for an account under 7 days old, 50 for an older one. The
// caller holds the actor's account_guard.
func countNewRequest(ctx context.Context, tx pgx.Tx, actor ids.ID, n int, now time.Time) error {
	limit, err := byAge(ctx, tx, actor, now, 20, 50)
	if err != nil {
		return err
	}
	return ratelimit.Count(ctx, tx, now, actor, "new_request", limit, n, ratelimit.Day)
}

// byAge picks a limit by the account's age (moderation 4.1).
func byAge(ctx context.Context, q db.Querier, account ids.ID, now time.Time, newer, older int) (int, error) {
	var created time.Time
	if err := q.QueryRow(ctx, `SELECT created_at FROM accounts WHERE id = $1`, account).Scan(&created); err != nil {
		return 0, err
	}
	if now.Sub(created) < newAccountAge {
		return newer, nil
	}
	return older, nil
}

// devicesOf returns the account's devices that have a queue, except one.
func devicesOf(ctx context.Context, q db.Querier, account ids.ID, except *ids.ID) ([]ids.ID, error) {
	rows, err := q.Query(ctx, `SELECT device_id FROM device_queues WHERE account_id = $1 AND ($2::uuid IS NULL OR device_id <> $2)`, account, except)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// lockQueues takes lock 5 on every queue of the accounts, in device id
// order. A transaction that writes to several queues in more than one step,
// or changes queued rows in place, takes its whole set here first, so the
// global lock order holds.
func lockQueues(ctx context.Context, tx pgx.Tx, accounts ...ids.ID) error {
	_, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE account_id = ANY($1) ORDER BY device_id FOR UPDATE`, accounts)
	return err
}

// stateRow queues a conversation_state row with the account's current
// state to its devices, except one (the device that made the change).
func (s *Service) stateRow(ctx context.Context, tx pgx.Tx, conv, account ids.ID, except *ids.ID, now time.Time) error {
	var m memberRow
	err := tx.QueryRow(ctx, `SELECT state, muted_until, generation FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`,
		conv, account).Scan(&m.State, &m.Muted, &m.Generation)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	to, err := devicesOf(ctx, tx, account, except)
	if err != nil {
		return err
	}
	return s.Enqueue(ctx, tx, to, Row{Kind: "conversation_state", At: now, Conversation: &conv,
		Body: map[string]any{"state": m.State, "generation": m.Generation, "muted_until": m.Muted}})
}

// acceptRequest ends the account's request (or deleted request) in a
// conversation: accepted(account, requester), state accepted, a
// request_accepted row to the requester's devices in a DM, and the state
// row to the account's devices except one. The caller holds lock 2.
func (s *Service) acceptRequest(ctx context.Context, tx pgx.Tx, c *conversation, account ids.ID, m memberRow, except *ids.ID, now time.Time, proof *acceptProof) error {
	// Lock 5 once for both accounts' queues, before either row.
	both := []ids.ID{account}
	if m.RequestedBy != nil {
		both = append(both, *m.RequestedBy)
	}
	if err := lockQueues(ctx, tx, both...); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE conversation_members SET state = 'accepted' WHERE conversation_id = $1 AND account_id = $2`, c.ID, account); err != nil {
		return err
	}
	if m.RequestedBy != nil {
		if err := setAccepted(ctx, tx, account, *m.RequestedBy, now); err != nil {
			return err
		}
		// A deleted request's sender is told only when the accept is proved:
		// without a proof it hears nothing, as before.
		if c.Kind == "dm" && (m.State == "request" || proof != nil) {
			if err := s.acceptedRow(ctx, tx, c.ID, account, *m.RequestedBy, proof, now); err != nil {
				return err
			}
		}
	}
	return s.stateRow(ctx, tx, c.ID, account, except, now)
}

// acceptedRow queues request_accepted to the requester's devices, with the
// accepting device's statement when there is one (api §8). The caller holds
// lock 5 on the requester's queues.
func (s *Service) acceptedRow(ctx context.Context, tx pgx.Tx, conv, account, requester ids.ID, proof *acceptProof, now time.Time) error {
	to, err := devicesOf(ctx, tx, requester, nil)
	if err != nil {
		return err
	}
	body := map[string]any{"account_id": account}
	if proof != nil {
		body["proof"] = map[string]any{"ap": proof.AP, "sig": proof.Sig}
	}
	return s.Enqueue(ctx, tx, to, Row{Kind: "request_accepted", At: now, Conversation: &conv, Body: body})
}

// memberTx runs fn for a current member of the conversation under lock 2
// (FOR UPDATE) and the caller's lock 3 (FOR SHARE), after the session
// recheck. A non-member gets 404: the conversation's existence is private.
func (s *Service) memberTx(w http.ResponseWriter, r *http.Request, fn func(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, m memberRow, now time.Time) error) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		c, err := lockConversation(ctx, tx, conv)
		if err != nil {
			return err
		}
		if c == nil {
			return httpx.ErrNotFound
		}
		if err := lockIdentities(ctx, tx, []ids.ID{sess.Account}); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		var m memberRow
		err = tx.QueryRow(ctx, `SELECT state, muted_until, generation, requested_by FROM conversation_members
			WHERE conversation_id = $1 AND account_id = $2`, conv, sess.Account).Scan(&m.State, &m.Muted, &m.Generation, &m.RequestedBy)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrNotFound
		}
		if err != nil {
			return err
		}
		return fn(ctx, tx, sess, c, m, now)
	})
}

func noContent(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

// acceptProof is the wire's {"ap", "sig"} (api §8).
type acceptProof struct {
	AP  B64 `json:"ap"`
	Sig B64 `json:"sig"`
}

// HandleAccept is POST /v1/conversations/{id}/accept: ends this account's
// request state. Safe to repeat. With {"proof": {"ap", "sig"}} (api §8,
// "Accept proofs") the accepting device's signed statement is checked,
// kept on the caller's membership and sent to the one who asked; the
// answer is then 200 {"proof": true}.
func (s *Service) HandleAccept(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		Proof *acceptProof `json:"proof"`
	}
	// Builds from before proofs send no body.
	b, err := httpx.ReadBody(w, r, httpx.DefaultBodyLimit)
	if err != nil {
		return err
	}
	if len(b) > 0 {
		if err := httpx.DecodeJSON(b, &req); err != nil {
			return err
		}
	}
	var ap *protocol.Accept
	if req.Proof != nil {
		if ap, err = protocol.ParseAccept(req.Proof.AP); err != nil || len(req.Proof.Sig) != 64 {
			return httpx.ErrMalformed
		}
	}
	err = s.memberTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, m memberRow, now time.Time) error {
		if ap == nil {
			if m.State != "request" {
				return nil
			}
			return s.acceptRequest(ctx, tx, c, sess.Account, m, sess.Device, now, nil)
		}
		if err := s.checkAcceptProof(ctx, tx, sess, c, ap, req.Proof, now); err != nil {
			return err
		}
		// Sent to the one who asked once per request: a repeat stores the
		// newer statement and queues nothing.
		var had []byte
		if err := tx.QueryRow(ctx, `SELECT accept_ap FROM conversation_members WHERE conversation_id = $1 AND account_id = $2`,
			c.ID, sess.Account).Scan(&had); err != nil {
			return err
		}
		fresh := true
		if old, err := protocol.ParseAccept(had); err == nil && old.RequestHash == ap.RequestHash {
			fresh = false
		}
		if _, err := tx.Exec(ctx, `UPDATE conversation_members SET accept_ap = $3, accept_sig = $4 WHERE conversation_id = $1 AND account_id = $2`,
			c.ID, sess.Account, []byte(req.Proof.AP), []byte(req.Proof.Sig)); err != nil {
			return err
		}
		if m.State != "accepted" {
			// The statement is the person's accept: a deleted request too.
			if m.RequestedBy == nil {
				m.RequestedBy = &ap.Requester
			}
			return s.acceptRequest(ctx, tx, c, sess.Account, m, sess.Device, now, req.Proof)
		}
		if !fresh {
			return nil
		}
		// Accepted before (a reply, an older build): the proof follows.
		if err := lockQueues(ctx, tx, ap.Requester); err != nil {
			return err
		}
		return s.acceptedRow(ctx, tx, c.ID, sess.Account, ap.Requester, req.Proof, now)
	})
	if err != nil {
		return err
	}
	if ap != nil {
		w.Header().Set("Cache-Control", "no-store")
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"proof": true})
		return nil
	}
	noContent(w)
	return nil
}

// checkAcceptProof runs the server's checks of protocol §10A on a statement
// the caller sent: this DM, its create commit, the caller's account and
// bound device as acceptor, the commit's actor as requester, a time within
// the skew, and the device's signature. The caller holds lock 2 and its own
// lock 3.
func (s *Service) checkAcceptProof(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, ap *protocol.Accept, p *acceptProof, now time.Time) error {
	if c.Kind != "dm" || ap.Conversation != c.ID || sess.Device == nil || ap.Acceptor != sess.Account || ap.Device != *sess.Device {
		return httpx.ErrMalformed
	}
	var commit, sig []byte
	if err := tx.QueryRow(ctx, `SELECT commit, sig FROM commits WHERE conversation_id = $1 AND version = 1`, c.ID).Scan(&commit, &sig); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrMalformed
		}
		return err
	}
	create, err := protocol.ParseCommit(commit)
	if err != nil || !protocol.CheckAccept(ap, create, protocol.CommitHash(commit, sig)) {
		return httpx.ErrMalformed
	}
	issued := time.UnixMilli(int64(ap.IssuedAt))
	if issued.After(now.Add(clockSkew)) || issued.Before(now.Add(-clockSkew)) {
		return errClockAhead
	}
	var key []byte
	err = tx.QueryRow(ctx, `SELECT device_key FROM devices WHERE device_id = $1 AND account_id = $2 AND in_list AND signed_out_at IS NULL`,
		*sess.Device, sess.Account).Scan(&key)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && len(key) != 32) {
		return errBadSignature
	}
	if err != nil {
		return err
	}
	if !protocol.VerifyAccept([32]byte(key), p.AP, p.Sig) {
		return errBadSignature
	}
	return nil
}

// HandleDeleteRequest is DELETE /v1/conversations/{id}/request with
// {"generation": g}: DM requests only. It changes nothing unless the state
// is still request and g is current, so a delayed retry deletes neither a
// newer request nor an accepted conversation.
func (s *Service) HandleDeleteRequest(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		Generation *int64 `json:"generation"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	if req.Generation == nil || *req.Generation < 1 || *req.Generation > httpx.MaxSafeInt {
		return httpx.ErrMalformed
	}
	err := s.memberTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, m memberRow, now time.Time) error {
		if c.Kind != "dm" {
			return httpx.ErrMalformed // a group request is deleted with a leave commit
		}
		if m.State != "request" || m.Generation == nil || *m.Generation != *req.Generation {
			return nil
		}
		if _, err := tx.Exec(ctx, `UPDATE conversation_members SET state = 'deleted' WHERE conversation_id = $1 AND account_id = $2`, c.ID, sess.Account); err != nil {
			return err
		}
		// Lock 5 on its queues first: an acknowledgement holds a queue's
		// lock while it deletes rows.
		if err := lockQueues(ctx, tx, sess.Account); err != nil {
			return err
		}
		// Its envelope rows become void in place; structural rows stay.
		if _, err := tx.Exec(ctx, `UPDATE queue_rows SET kind = 'void', body = '{}'::jsonb, conversation_id = NULL, seq = NULL, sender_account = NULL
			WHERE kind = 'envelope' AND conversation_id = $1 AND device_id IN (SELECT device_id FROM devices WHERE account_id = $2)`,
			c.ID, sess.Account); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM unread_items WHERE conversation_id = $1 AND account_id = $2`, c.ID, sess.Account); err != nil {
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

// blockTx runs a block or unblock: both accounts' account_guard (lock 1)
// and account_identity (lock 3) FOR UPDATE, in id order. Every bundle holds
// its members' identities FOR SHARE and reads blocks under it, so a send
// either commits before the block (and its rows are voided by it) or sees
// it.
func (s *Service) blockTx(w http.ResponseWriter, r *http.Request, fn func(ctx context.Context, tx pgx.Tx, sess *auth.Session, other ids.ID, now time.Time) error) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	other, err := ids.Parse(r.PathValue("account_id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	if other == sess.Account {
		return httpx.ErrMalformed
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		pair := []ids.ID{sess.Account, other}
		sortIDs(pair)
		for _, a := range pair {
			if err := guard(ctx, tx, a); err != nil {
				return err
			}
		}
		for _, a := range pair {
			if _, err := lockIdentity(ctx, tx, a, true); err != nil {
				return err
			}
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		return fn(ctx, tx, sess, other, now)
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}

// HandleBlock is PUT /v1/blocks/{account_id}. A block stops content both
// ways: queued envelope rows between the two accounts become void, the
// blocker's counting rows for the blocked sender go, and the block is
// mirrored to the blocker's other devices. The blocked side is not told.
func (s *Service) HandleBlock(w http.ResponseWriter, r *http.Request) error {
	return s.blockTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, other ids.ID, now time.Time) error {
		var exists bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1)`, other).Scan(&exists); err != nil {
			return err
		}
		if !exists {
			return httpx.ErrNotFound
		}
		var already bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM blocks WHERE blocker = $1 AND blocked = $2)`, sess.Account, other).Scan(&already); err != nil {
			return err
		}
		if already {
			return nil // already blocked
		}
		// Lock 5 on both accounts' queues, then affected countdowns rows in
		// ascending key order (§13.5 "The start's fence"), before inserting
		// the block row.
		if err := lockQueues(ctx, tx, sess.Account, other); err != nil {
			return err
		}
		if err := lockTargetCountdownsBetweenAccounts(ctx, tx, sess.Account, other); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, sess.Account, other, now)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return nil // already blocked
		}
		// Site Comments mentions between the two go for good.
		if err := comments.DropMentionsBetween(ctx, tx, sess.Account, other); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE queue_rows SET kind = 'void', body = '{}'::jsonb, conversation_id = NULL, seq = NULL, sender_account = NULL
			WHERE kind = 'envelope' AND (
				(sender_account = $1 AND device_id IN (SELECT device_id FROM devices WHERE account_id = $2)) OR
				(sender_account = $2 AND device_id IN (SELECT device_id FROM devices WHERE account_id = $1)))`,
			sess.Account, other); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM unread_items WHERE account_id = $1 AND sender = $2`, sess.Account, other); err != nil {
			return err
		}
		if err := s.dropPushBetween(ctx, tx, sess.Account, other); err != nil {
			return err
		}
		// A block with Plain Team cancels its pending greeting (team.go).
		if err := s.teamBlock(ctx, tx, sess.Account, other, now); err != nil {
			return err
		}
		return s.blockRow(ctx, tx, sess, other, true, now)
	})
}

// HandleUnblock is DELETE /v1/blocks/{account_id}.
func (s *Service) HandleUnblock(w http.ResponseWriter, r *http.Request) error {
	return s.blockTx(w, r, func(ctx context.Context, tx pgx.Tx, sess *auth.Session, other ids.ID, now time.Time) error {
		tag, err := tx.Exec(ctx, `DELETE FROM blocks WHERE blocker = $1 AND blocked = $2`, sess.Account, other)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		// A mention a post stored while the block was committing was hidden
		// by reads since; it never comes back.
		if err := comments.DropMentionsBetween(ctx, tx, sess.Account, other); err != nil {
			return err
		}
		return s.blockRow(ctx, tx, sess, other, false, now)
	})
}

// blockRow mirrors a block or unblock to the account's other devices.
func (s *Service) blockRow(ctx context.Context, tx pgx.Tx, sess *auth.Session, other ids.ID, blocked bool, now time.Time) error {
	to, err := devicesOf(ctx, tx, sess.Account, sess.Device)
	if err != nil {
		return err
	}
	return s.Enqueue(ctx, tx, to, Row{Kind: "block", At: now, Body: map[string]any{"account_id": other, "blocked": blocked}})
}

// HandleFriends is GET /v1/friends: the accounts this account is friends with
// (wire §8 "Friends"). A friend is the other member of a DM in which both
// members' state is accepted and each accepted the other (accepted(a, b) and
// accepted(b, a)), with an active handle and a key not deleted. A chat
// deleted on a phone changes none of that, so a friend stays one on every
// phone of the account. Blocks are left in: the app's own list hides them.
func (s *Service) HandleFriends(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT o.account_id, h.handle
		FROM conversation_members me
		JOIN conversations c ON c.id = me.conversation_id AND c.kind = 'dm'
		JOIN conversation_members o ON o.conversation_id = c.id AND o.account_id <> me.account_id
		JOIN handles h ON h.account_id = o.account_id AND h.active
		WHERE me.account_id = $1 AND me.state = 'accepted' AND o.state = 'accepted'
		AND EXISTS (SELECT 1 FROM accepted WHERE a = $1 AND b = o.account_id)
		AND EXISTS (SELECT 1 FROM accepted WHERE a = o.account_id AND b = $1)
		AND NOT EXISTS (SELECT 1 FROM account_identity i WHERE i.account_id = o.account_id AND i.deleted_at IS NOT NULL)
		ORDER BY o.account_id`, sess.Account)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (map[string]any, error) {
		var account ids.ID
		var handle string
		err := r.Scan(&account, &handle)
		return map[string]any{"account_id": account, "handle": handle}, err
	})
	if err != nil {
		return err
	}
	if list == nil {
		list = []map[string]any{}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"friends": list})
	return nil
}

// HandleBlocks is GET /v1/blocks.
func (s *Service) HandleBlocks(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT blocked FROM blocks WHERE blocker = $1 ORDER BY blocked`, sess.Account)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	if list == nil {
		list = []ids.ID{}
	}
	// How many times the database was restored to an earlier point
	// (operations 7.4): the app takes this list as the account's truth, and
	// puts back the blocks it holds only when this moved since it last read
	// it (operations 7.5; review round 2, account minors).
	var restores int64
	if err := s.Pool.QueryRow(ctx, `SELECT coalesce(max(k), 0) FROM restores`).Scan(&restores); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"accounts": list, "restores": restores})
	return nil
}
