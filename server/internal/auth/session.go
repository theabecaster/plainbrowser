package auth

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Session is an authenticated request's session (auth §7).
type Session struct {
	ID          ids.ID
	Account     ids.ID
	Device      *ids.ID // nil: unbound
	AuthMethod  string
	State       string // the account's state
	Banned      bool
	BanRule     int
	ExpiresAt   time.Time
	TokenHash   []byte
	AuthVersion int
}

// Bound reports whether the session is bound to a device.
func (s *Session) Bound() bool { return s.Device != nil }

// bearer returns SHA-256 of the 32 token bytes of the Authorization
// header, or nil when the header is missing or not a 43-character
// base64url token.
func bearer(r *http.Request) []byte {
	h := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if !strings.HasPrefix(h, prefix) {
		return nil
	}
	tok := h[len(prefix):]
	if len(tok) != 43 {
		return nil
	}
	raw, err := b64.DecodeString(tok)
	if err != nil || len(raw) != 32 {
		return nil
	}
	return sha(raw)
}

// Need says which sessions an endpoint serves (auth §7.2, §7.3).
type Need struct {
	Unbound bool // an unbound session may call it
	Pending bool // an account in pending_handle may call it
	Banned  bool // a banned account may call it
}

// The endpoint classes.
var (
	// NeedAccount: account, handle, methods, sign-out, delete, enrollment.
	NeedAccount = Need{Unbound: true, Pending: true}
	// NeedBanOK: the endpoints a banned account still reaches (§7.3).
	NeedBanOK = Need{Unbound: true, Pending: true, Banned: true}
	// NeedEnroll: the protocol's enrollment endpoints and own-list reads.
	NeedEnroll = Need{Unbound: true}
	// NeedBound: everything else.
	NeedBound = Need{}
)

// Authenticate finds the request's session with one query (auth §7.3): by
// token hash, joined to its account, with expires_at > now. It slides a
// bound session's expiry when last_seen_at is over 24 hours old. No cache:
// a revocation takes effect on the next request.
func (s *Service) Authenticate(ctx context.Context, r *http.Request, need Need) (*Session, error) {
	hash := bearer(r)
	if hash == nil {
		return nil, errSessionInvalid
	}
	return s.authenticateHash(ctx, hash, need)
}

func (s *Service) authenticateHash(ctx context.Context, hash []byte, need Need) (*Session, error) {
	now := s.now()
	sess := &Session{TokenHash: hash}
	var lastSeen time.Time
	err := s.Pool.QueryRow(ctx, `SELECT s.id, s.account_id, s.device_id, s.auth_method, s.last_seen_at,
			s.expires_at, a.state, a.banned_at IS NOT NULL, coalesce(a.ban_rule, 0), a.auth_version
		FROM sessions s JOIN accounts a ON a.id = s.account_id
		WHERE s.token_hash = $1 AND s.expires_at > $2`, hash, now).Scan(&sess.ID, &sess.Account,
		&sess.Device, &sess.AuthMethod, &lastSeen, &sess.ExpiresAt, &sess.State, &sess.Banned,
		&sess.BanRule, &sess.AuthVersion)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, s.endedSession(ctx, hash, now)
	}
	if err != nil {
		return nil, err
	}
	// An agents' session lives only while the server holds the hash it was
	// made under, for its account (agent.go); checked before anything, its
	// expiry included, moves.
	if (sess.AuthMethod == "agent" || strings.HasPrefix(sess.AuthMethod, agentMethodPrefix)) && !s.agentSessionLive(sess.AuthMethod, sess.Account) {
		return nil, errSessionInvalid
	}
	if now.Sub(lastSeen) > slideAfter {
		// A bound session slides to 90 days; an unbound one keeps its 24
		// hours from creation and only records the use.
		if sess.Bound() {
			exp := now.Add(boundLife)
			tag, err := s.Pool.Exec(ctx, `UPDATE sessions SET last_seen_at = $2, expires_at = $3
				WHERE id = $1 AND last_seen_at < $4`, sess.ID, now, exp, now.Add(-slideAfter))
			if err != nil {
				return nil, err
			}
			if tag.RowsAffected() == 1 {
				sess.ExpiresAt = exp
			}
		}
	}
	if sess.Banned && !need.Banned {
		return nil, errAccountBanned
	}
	if sess.State == "pending_handle" && !need.Pending {
		return nil, errHandleRequired
	}
	if !sess.Bound() && !need.Unbound {
		return nil, errDeviceRequired
	}
	return sess, nil
}

// sessionLive rechecks, inside a transaction that holds the account lock,
// that the session still exists and has not expired (auth §6.6).
func sessionLive(ctx context.Context, tx pgx.Tx, id ids.ID, now time.Time) (bool, error) {
	var ok bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM sessions WHERE id = $1 AND expires_at > $2)`, id, now).Scan(&ok)
	return ok, err
}

// newSession inserts an unbound session for account, which the caller has
// locked. At most 10 sessions per account: the 11th deletes the least
// recently used unbound one; if all are bound, session_limit (auth §7.2).
func (s *Service) newSession(ctx context.Context, tx pgx.Tx, account ids.ID, method string, now time.Time) (token string, expires time.Time, err error) {
	if _, err = s.endSessions(ctx, tx, account, now, `expires_at <= $2`, now); err != nil {
		return "", time.Time{}, err
	}
	var n int
	if err = tx.QueryRow(ctx, `SELECT count(*) FROM sessions WHERE account_id = $1`, account).Scan(&n); err != nil {
		return "", time.Time{}, err
	}
	for ; n >= maxSessions; n-- {
		var lru ids.ID
		err := tx.QueryRow(ctx, `SELECT id FROM sessions WHERE account_id = $1 AND device_id IS NULL
			ORDER BY last_seen_at, created_at, id LIMIT 1`, account).Scan(&lru)
		if errors.Is(err, pgx.ErrNoRows) {
			return "", time.Time{}, errSessionLimit
		}
		if err != nil {
			return "", time.Time{}, err
		}
		if _, err := s.endSessions(ctx, tx, account, now, `id = $2`, lru); err != nil {
			return "", time.Time{}, err
		}
	}
	raw := randomBytes(32)
	expires = now.Add(unboundLife)
	// A sign-in is itself a fresh proof of the account (auth §5.5): the new
	// session holds a re-authentication grant for its first 5 minutes, so a
	// new phone that must set Messages up again (protocol §6), or a Delete
	// Account right after signing in, does not ask for a second sign-in.
	// The agents' sessions get none (agent.go): nothing they do needs one,
	// and without one they can never link a sign-in method.
	grant := &now
	if strings.HasPrefix(method, agentMethodPrefix) {
		grant = nil
	}
	if _, err = tx.Exec(ctx, `INSERT INTO sessions (id, token_hash, account_id, auth_method, created_at, last_seen_at, expires_at,
			reauth_at, reauth_version)
		VALUES ($1, $2, $3, $4, $5, $5, $6, $7, CASE WHEN $7::timestamptz IS NULL THEN NULL ELSE (SELECT auth_version FROM accounts WHERE id = $3) END)`,
		ids.NewV4(), sha(raw), account, method, now, expires, grant); err != nil {
		return "", time.Time{}, err
	}
	return b64.EncodeToString(raw), expires, nil
}

// endSessions deletes the account's sessions matching where (a SQL
// condition over the sessions row; $1 is the account id, further
// parameters follow), in the caller's transaction. For each it sends
// NOTIFY session_revoked (auth §7.3) and, when it was bound, marks its
// device signed out (auth §7.5: a session's end is its device's end).
func (s *Service) endSessions(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time, where string, args ...any) (int, error) {
	params := append([]any{account}, args...)
	rows, err := tx.Query(ctx, `DELETE FROM sessions WHERE account_id = $1 AND (`+where+`) RETURNING id, device_id`, params...)
	if err != nil {
		return 0, err
	}
	type ended struct {
		id     ids.ID
		device *ids.ID
	}
	var gone []ended
	for rows.Next() {
		var e ended
		if err := rows.Scan(&e.id, &e.device); err != nil {
			rows.Close()
			return 0, err
		}
		gone = append(gone, e)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, err
	}
	var devices, sessions []ids.ID
	for _, e := range gone {
		sessions = append(sessions, e.id)
		if _, err := tx.Exec(ctx, `DELETE FROM auth_challenges WHERE session_id = $1`, e.id); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', $1)`, e.id.String()); err != nil {
			return 0, err
		}
		if e.device != nil {
			devices = append(devices, *e.device)
		}
	}
	if len(sessions) > 0 {
		if err := s.Hooks.SessionsEnded(ctx, tx, account, sessions); err != nil {
			return 0, err
		}
	}
	if len(devices) > 0 {
		if err := s.Hooks.DevicesSignedOut(ctx, tx, account, devices, now); err != nil {
			return 0, err
		}
	}
	return len(gone), nil
}

// consumeReauth spends the session's re-authentication grant (auth §5.5):
// fresh within 5 minutes and earned under the account's current
// auth_version. One grant allows one guarded action.
func consumeReauth(ctx context.Context, tx pgx.Tx, session, account ids.ID, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE sessions SET reauth_at = NULL, reauth_version = NULL
		WHERE id = $1 AND account_id = $2 AND expires_at > $3 AND reauth_at > $4
		  AND reauth_version = (SELECT auth_version FROM accounts WHERE id = $2)`,
		session, account, now, now.Add(-reauthLife))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errReauthRequired
	}
	return nil
}

// BindSession binds an unbound session to a device (auth §7.2), in the
// enrolling transaction. Zero rows means it is already bound. A bound
// session lives 90 days, sliding.
func BindSession(ctx context.Context, tx pgx.Tx, session, device ids.ID, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE sessions SET device_id = $2, last_seen_at = $3, expires_at = $4
		WHERE id = $1 AND device_id IS NULL AND expires_at > $3`, session, device, now, now.Add(boundLife))
	if err != nil {
		if db.IsUnique(err, "") {
			return errSessionBound // the device already has a session
		}
		return err
	}
	if tag.RowsAffected() != 1 {
		return errSessionBound
	}
	return nil
}

// passkeyMethod is a session's auth_method for a passkey row.
func passkeyMethod(rowID int64) string { return "passkey:" + strconv.FormatInt(rowID, 10) }

// The devices layer (wire §4) runs inside auth's rules through these.

// ConsumeReauth spends the session's re-authentication grant in tx, which
// holds the account lock (auth §5.5). No fresh grant: reauth_required.
func ConsumeReauth(ctx context.Context, tx pgx.Tx, session, account ids.ID, now time.Time) error {
	return consumeReauth(ctx, tx, session, account, now)
}

// LockAccount takes auth's account lock (auth §6.6) and reports whether
// the account exists.
func LockAccount(ctx context.Context, tx pgx.Tx, account ids.ID) (bool, error) {
	a, err := lockAccount(ctx, tx, account)
	return a != nil, err
}

// SessionStillLive rechecks a session under a transaction's locks (wire
// §3 "Recheck under the locks"): the row exists, has not expired, and is
// still bound to the device the request was authenticated with (nil:
// still unbound). Otherwise session_invalid.
func SessionStillLive(ctx context.Context, tx pgx.Tx, s *Session, now time.Time) error {
	var device *ids.ID
	err := tx.QueryRow(ctx, `SELECT device_id FROM sessions WHERE id = $1 AND expires_at > $2`, s.ID, now).Scan(&device)
	if errors.Is(err, pgx.ErrNoRows) {
		// Ended since the request was authenticated (a Start Fresh that committed first): the
		// phone learns why, and a reset proof's holder keeps it (§7.6, §7.8).
		answer, lookup := endedAnswer(ctx, tx, s.TokenHash, now)
		if lookup != nil {
			return lookup
		}
		return answer
	}
	if err != nil {
		return err
	}
	if (device == nil) != (s.Device == nil) || (device != nil && *device != *s.Device) {
		return errSessionInvalid
	}
	return nil
}

// MoveSession rebinds a bound session to a new device id in the
// transaction that ends its old device (auth §7.2: account-key
// replacement, and an enrollment whose list removes the session's own
// device).
func MoveSession(ctx context.Context, tx pgx.Tx, session, device ids.ID, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE sessions SET device_id = $2, last_seen_at = $3, expires_at = $4
		WHERE id = $1 AND device_id IS NOT NULL AND expires_at > $3`, session, device, now, now.Add(boundLife))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errSessionInvalid
	}
	return nil
}

// Why a session ended, for the phone that still holds it (auth §7.6).
const (
	EndReplaced = "device_replaced"
	EndRemoved  = "device_removed"
	EndDeleted  = "account_deleted"
)

// endedSession is the answer for a token no session holds: session_invalid,
// with the reason when another phone or a deletion ended it (auth §7.6).
//
// "proof": true, with "account", tells the phone to keep the token (auth §7.8): its session had Messages set up and was ended by the first Start
// Fresh of a run, so it can later ask for the one more Start Fresh a day.
func (s *Service) endedSession(ctx context.Context, hash []byte, now time.Time) error {
	answer, err := endedAnswer(ctx, s.Pool, hash, now)
	if err != nil {
		// A lookup that failed says nothing about the token: the phone keeps it and asks again,
		// where a bare session_invalid would read as a token that is no proof (review rx-adv4).
		s.Log.Error("ended session lookup", "err", err)
		return httpx.ErrUnavailable
	}
	return answer
}

// endedAnswer is endedSession's answer, read through q (the pool, or a
// transaction that found the session gone under its locks). err reports a
// failed lookup; the answer is then a bare session_invalid.
func endedAnswer(ctx context.Context, q db.Querier, hash []byte, now time.Time) (*httpx.Error, error) {
	var reason string
	var proof bool
	var account *ids.ID
	var ended time.Time
	err := q.QueryRow(ctx, `SELECT e.reason, e.account_id, e.ended_at, e.reason = $2 AND e.bound AND EXISTS (
			SELECT 1 FROM retired_account_keys r WHERE r.account_id = e.account_id AND r.retired_at = e.ended_at
				AND NOT EXISTS (SELECT 1 FROM retired_account_keys p WHERE p.account_id = r.account_id
					AND p.retired_at < r.retired_at AND p.retired_at > r.retired_at - $3 * interval '1 second'))
		FROM ended_sessions e WHERE e.token_hash = $1 AND e.ended_at > $4`,
		hash, EndReplaced, int64(ResetRunGap/time.Second), now.Add(-boundLife)).Scan(&reason, &account, &ended, &proof)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			err = nil
		}
		return errSessionInvalid, err
	}
	// The account rides along: a phone that kept the token only as a pending sign-out (or a
	// reinstall's old session) may no longer know whose it was. So does when the session ended:
	// the phone keeps its newest proofs by this time, a fact of the token that no step on the
	// phone can renew (auth §7.8).
	if proof && account != nil {
		return errSessionInvalid.With("reason", reason).With("proof", true).With("account", account.String()).
			With("ended_ms", ended.UnixMilli()), nil
	}
	return errSessionInvalid.With("reason", reason), nil
}

// ResetRunGap ends a run of Start Freshes (auth §7.8): one
// that comes this long after the one before starts a new run.
const ResetRunGap = 24 * time.Hour

// BoundLife is how long a bound session and its ended_sessions row live
// (auth §7.2, §7.7, §7.8), the same lifetime SweepEnded uses.
const BoundLife = boundLife

// recordEnded keeps the reason for each ended session's token (auth §7.7).
// account is the sessions' account while it still exists (a device-list
// change), so a later deletion can reach a phone that shows "Sign in again"
// (review N15); nil for a deletion's own rows, which keep no account id.
// bound says, per hash, whether its session had Messages set up (bound to a
// device); nil means none did.
func recordEnded(ctx context.Context, tx pgx.Tx, hashes [][]byte, bound []bool, reason string, account *ids.ID, now time.Time) error {
	if len(hashes) == 0 || reason == "" {
		return nil
	}
	if bound == nil {
		bound = make([]bool, len(hashes))
	}
	_, err := tx.Exec(ctx, `INSERT INTO ended_sessions (token_hash, reason, ended_at, account_id, bound)
		SELECT h, $2, $3, $4, b FROM unnest($1::bytea[], $5::boolean[]) AS t (h, b)
		ON CONFLICT (token_hash) DO UPDATE SET reason = excluded.reason, ended_at = excluded.ended_at,
			account_id = excluded.account_id, bound = excluded.bound`, hashes, reason, now, account, bound)
	return err
}

// endedAccountDeleted turns the account's earlier ended sessions into
// account_deleted, from the deletion's own time, and forgets the account id
// (review N15): a phone still holding such a token erases what it holds at
// its next check, and no row links a token to the deleted account.
func endedAccountDeleted(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	_, err := tx.Exec(ctx, `UPDATE ended_sessions SET reason = $2, ended_at = $3, account_id = NULL
		WHERE account_id = $1`, account, EndDeleted, now)
	return err
}

// SweepEnded removes reasons older than the longest session life.
func (s *Service) SweepEnded(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM ended_sessions WHERE ended_at < $1`, s.now().Add(-boundLife))
	return err
}

// EndDeviceSessions deletes the sessions bound to devices that a list
// removed (auth §7.5), except keep. The list removal already ended those
// devices, so no device hook runs. Each ended session is announced with
// NOTIFY session_revoked, and its reason is kept for its phone (§7.6).
func EndDeviceSessions(ctx context.Context, tx pgx.Tx, devices []ids.ID, keep ids.ID, reason string, now time.Time) error {
	if len(devices) == 0 {
		return nil
	}
	rows, err := tx.Query(ctx, `DELETE FROM sessions WHERE device_id = ANY($1) AND id <> $2 RETURNING id, token_hash, account_id`, devices, keep)
	if err != nil {
		return err
	}
	type ended struct {
		id      ids.ID
		hash    []byte
		account ids.ID
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (ended, error) {
		var e ended
		return e, r.Scan(&e.id, &e.hash, &e.account)
	})
	if err != nil {
		return err
	}
	gone := make([]ids.ID, 0, len(list))
	byAccount := map[ids.ID][][]byte{}
	for _, e := range list {
		gone = append(gone, e.id)
		byAccount[e.account] = append(byAccount[e.account], e.hash)
	}
	for account, hashes := range byAccount {
		// Every one was bound to a device the list removed.
		bound := make([]bool, len(hashes))
		for i := range bound {
			bound[i] = true
		}
		if err := recordEnded(ctx, tx, hashes, bound, reason, &account, now); err != nil {
			return err
		}
	}
	for _, id := range gone {
		if _, err := tx.Exec(ctx, `DELETE FROM auth_challenges WHERE session_id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', $1)`, id.String()); err != nil {
			return err
		}
	}
	return nil
}

// EndOtherSessions deletes every session of the account except keep, bound
// or not (an account-key replacement, docs/research/key-recovery-design.md
// §7.1). Bound sessions of the old list's devices are already gone with
// EndDeviceSessions; this reaches the rest, chiefly unbound sign-ins on
// other phones. Each is announced with NOTIFY session_revoked and keeps its
// reason for its phone (§7.6).
func EndOtherSessions(ctx context.Context, tx pgx.Tx, account, keep ids.ID, reason string, now time.Time) error {
	rows, err := tx.Query(ctx, `DELETE FROM sessions WHERE account_id = $1 AND id <> $2 RETURNING id, token_hash, device_id IS NOT NULL`, account, keep)
	if err != nil {
		return err
	}
	type ended struct {
		id    ids.ID
		hash  []byte
		bound bool
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (ended, error) {
		var e ended
		return e, r.Scan(&e.id, &e.hash, &e.bound)
	})
	if err != nil || len(list) == 0 {
		return err
	}
	hashes := make([][]byte, 0, len(list))
	bound := make([]bool, 0, len(list))
	for _, e := range list {
		hashes = append(hashes, e.hash)
		bound = append(bound, e.bound)
	}
	if err := recordEnded(ctx, tx, hashes, bound, reason, &account, now); err != nil {
		return err
	}
	for _, e := range list {
		if _, err := tx.Exec(ctx, `DELETE FROM auth_challenges WHERE session_id = $1`, e.id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', $1)`, e.id.String()); err != nil {
			return err
		}
	}
	return nil
}
