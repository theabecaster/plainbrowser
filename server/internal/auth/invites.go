package auth

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// NormalizeInvite applies auth §6.3: remove spaces and '-', uppercase
// ASCII, map I and L to 1 and O to 0, refuse U and anything outside
// Crockford's alphabet, refuse a length other than 12. It returns the 12
// normalised characters (vector V8).
func NormalizeInvite(code string) (string, bool) {
	var sb strings.Builder
	for i := 0; i < len(code); i++ {
		c := code[i]
		switch {
		case c == ' ' || c == '-':
			continue
		case c >= 'a' && c <= 'z':
			c -= 'a' - 'A'
		}
		switch c {
		case 'I', 'L':
			c = '1'
		case 'O':
			c = '0'
		}
		if !strings.ContainsRune("0123456789ABCDEFGHJKMNPQRSTVWXYZ", rune(c)) {
			return "", false
		}
		sb.WriteByte(c)
		if sb.Len() > 12 {
			return "", false
		}
	}
	if sb.Len() != 12 {
		return "", false
	}
	return sb.String(), true
}

// InviteHash is the stored value: SHA-256 of the 12 normalised bytes.
func InviteHash(normalised string) []byte { return sha([]byte(normalised)) }

const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

// MintInvite creates a code from 60 random bits with a 7-day life
// (moderation §8). inviter nil is an owner-minted code. It returns the id
// and the code, which is stored only as a hash.
func MintInvite(ctx context.Context, q db.Querier, inviter *ids.ID, now time.Time) (id []byte, code string, err error) {
	raw := randomBytes(8)
	var bits uint64
	for _, b := range raw {
		bits = bits<<8 | uint64(b)
	}
	var sb strings.Builder
	for i := 0; i < 12; i++ {
		sb.WriteByte(crockford[bits>>(59-5*uint(i))&31])
	}
	code = sb.String()
	id = randomBytes(16)
	_, err = q.Exec(ctx, `INSERT INTO invites (id, code_hash, inviter, created_at, expires_at)
		VALUES ($1, $2, $3, $4, $5)`, id, InviteHash(code), inviter, now, now.Add(7*24*time.Hour))
	return id, code, err
}

type gate struct {
	on    bool
	away  bool
	count int
	max   int
}

// readGate reads the counter and the settings. With lock it takes them in
// auth §6.6's order: the counter FOR UPDATE (1), the settings FOR SHARE (2).
func readGate(ctx context.Context, q db.Querier, now time.Time, lock bool) (gate, error) {
	var g gate
	var away *time.Time
	forUpdate, forShare := "", ""
	if lock {
		forUpdate, forShare = " FOR UPDATE", " FOR SHARE"
	}
	// The counter row serializes creations (lock 1). The cap counts the
	// accounts with a handle (M20): one that stops at the handle step
	// holds no place, so a run of such sign-ups cannot fill it.
	if _, err := q.Exec(ctx, `SELECT 1 FROM account_counter`+forUpdate); err != nil {
		return g, err
	}
	if err := q.QueryRow(ctx, `SELECT count(*) FROM accounts WHERE state = 'active'`).Scan(&g.count); err != nil {
		return g, err
	}
	if err := q.QueryRow(ctx, `SELECT invite_gate, away_until, max_accounts FROM settings`+forShare).Scan(&g.on, &away, &g.max); err != nil {
		return g, err
	}
	g.away = away != nil && now.Before(*away)
	return g, nil
}

// closed reports the conditions that answer invite_required whatever the
// code: the cap, and the away switch while the gate is on.
func (g gate) closed() bool { return g.count >= g.max || (g.on && g.away) }

// redeemInvite is "redemption at commit" (auth §6.3): inside the account
// transaction, after the counter and settings locks, it locks the inviter
// (3) and the invite (4) and rechecks everything. challenge is the passkey
// challenge that reserved the code, or nil on the Apple path (the code
// must then be unreserved). It returns the inviter.
func redeemInvite(ctx context.Context, tx pgx.Tx, codeHash, challenge []byte, newAccount ids.ID, now time.Time) (*ids.ID, error) {
	// The inviter is read first without a lock, then locked in order, then
	// the invite row is locked and compared again.
	var inviter *ids.ID
	err := tx.QueryRow(ctx, `SELECT inviter FROM invites WHERE code_hash = $1`, codeHash).Scan(&inviter)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errInviteInvalid
	}
	if err != nil {
		return nil, err
	}
	if inviter != nil {
		a, err := lockAccount(ctx, tx, *inviter)
		if err != nil {
			return nil, err
		}
		if a == nil || a.InviteHold || a.Banned {
			return nil, errInviteInvalid
		}
	}
	var (
		id            []byte
		lockedInviter *ids.ID
		expires       time.Time
		used, revoked *time.Time
		reservedUntil *time.Time
		reservedBy    []byte
	)
	err = tx.QueryRow(ctx, `SELECT id, inviter, expires_at, used_at, revoked_at, reserved_until, reserved_challenge
		FROM invites WHERE code_hash = $1 FOR UPDATE`, codeHash).Scan(&id, &lockedInviter, &expires, &used, &revoked, &reservedUntil, &reservedBy)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errInviteInvalid
	}
	if err != nil {
		return nil, err
	}
	if (inviter == nil) != (lockedInviter == nil) || (inviter != nil && *inviter != *lockedInviter) {
		return nil, errInviteInvalid
	}
	if used != nil || revoked != nil || !expires.After(now) {
		return nil, errInviteInvalid
	}
	reserved := reservedUntil != nil && reservedUntil.After(now)
	if challenge != nil {
		if !reserved || string(reservedBy) != string(challenge) {
			return nil, errInviteInvalid
		}
	} else if reserved {
		return nil, errInviteInvalid
	}
	if _, err := tx.Exec(ctx, `UPDATE invites SET used_at = $2, used_by = $3, reserved_until = NULL, reserved_challenge = NULL
		WHERE id = $1`, id, now, newAccount); err != nil {
		return nil, err
	}
	return inviter, nil
}

// reserveInvite holds a valid code for a passkey challenge for 5 minutes
// (auth §6.3, passkey path). A code reserved by another live challenge is
// invite_invalid.
func reserveInvite(ctx context.Context, tx pgx.Tx, codeHash, challenge []byte, now time.Time) error {
	var inviter *ids.ID
	err := tx.QueryRow(ctx, `SELECT inviter FROM invites WHERE code_hash = $1`, codeHash).Scan(&inviter)
	if errors.Is(err, pgx.ErrNoRows) {
		return errInviteInvalid
	}
	if err != nil {
		return err
	}
	if inviter != nil {
		var bad bool
		err := tx.QueryRow(ctx, `SELECT invite_hold OR banned_at IS NOT NULL FROM accounts WHERE id = $1 FOR SHARE`, *inviter).Scan(&bad)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && bad) {
			return errInviteInvalid
		}
		if err != nil {
			return err
		}
	}
	tag, err := tx.Exec(ctx, `UPDATE invites SET reserved_until = $3, reserved_challenge = $2
		WHERE code_hash = $1 AND used_at IS NULL AND revoked_at IS NULL AND expires_at > $4
		  AND (reserved_until IS NULL OR reserved_until <= $4)`, codeHash, challenge, now.Add(challengeLife), now)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errInviteInvalid
	}
	return nil
}

// releaseInvite frees a reservation whose challenge was spent without a
// redemption.
func (s *Service) releaseInvite(ctx context.Context, challenge []byte) {
	_, _ = s.Pool.Exec(context.WithoutCancel(ctx), `UPDATE invites SET reserved_until = NULL, reserved_challenge = NULL
		WHERE reserved_challenge = $1`, challenge)
}

// inviteAttempt runs before any redeem attempt: the per-address (and
// per-subject) failure limits, and the 2-second delay once the service has
// counted 500 failures in the UTC day (auth §6.3, moderation §8).
func (s *Service) inviteAttempt(ctx context.Context, addrKey []byte, sub string) error {
	if sub != "" {
		if err := s.check(ctx, limInviteSub, sha([]byte("sub\x00"+sub))); err != nil {
			return err
		}
	}
	if err := s.check(ctx, limInviteAddr, addrKey); err != nil {
		return err
	}
	if s.check(ctx, limInviteDay, serviceKey) != nil {
		s.Sleep(ctx, redeemDelay)
	}
	return nil
}

// inviteFailed counts one failed code, committed on its own.
func (s *Service) inviteFailed(ctx context.Context, addrKey []byte, sub string) {
	if sub != "" {
		s.fail(ctx, limInviteSub, sha([]byte("sub\x00"+sub)))
	}
	s.fail(ctx, limInviteAddr, addrKey)
	s.fail(ctx, limInviteDay, serviceKey)
}

// HandleInvitePreview is POST /v1/invites/preview (wire §11, share-plain
// §6): the code travels in the body, so no invite code is ever in a
// request line. No session. It counts against the same per-address redeem
// attempt limits as a failed redemption, so it is no cheaper oracle than
// redeeming.
func (s *Service) HandleInvitePreview(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Code string `json:"code"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	if len(req.Code) > 64 {
		return errBadRequest
	}
	addr := s.addrKey(r)
	if err := s.inviteAttempt(ctx, addr, ""); err != nil {
		return err
	}
	s.inviteFailed(ctx, addr, "")
	normal, ok := NormalizeInvite(req.Code)
	if !ok {
		return httpx.ErrNotFound
	}
	now := s.now()
	var expires time.Time
	var used, revoked *time.Time
	var handle *string
	var blocked *bool
	err := s.Pool.QueryRow(ctx, `SELECT i.expires_at, i.used_at, i.revoked_at, a.handle, a.invite_hold OR a.banned_at IS NOT NULL
		FROM invites i LEFT JOIN accounts a ON a.id = i.inviter WHERE i.code_hash = $1`, InviteHash(normal)).Scan(&expires, &used, &revoked, &handle, &blocked)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.ErrNotFound
	}
	if err != nil {
		return err
	}
	state := "valid"
	switch {
	case used != nil:
		state = "used"
	case revoked != nil || !expires.After(now) || (blocked != nil && *blocked):
		state = "expired"
	}
	out := map[string]any{"state": state}
	if state == "valid" && handle != nil {
		out["inviter_handle"] = *handle
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// CapCheck reports "accounts_cap" once the accounts with a handle reach
// 90 % of max_accounts (M20), so the owner raises the cap or turns the
// invite gate on before sign-up closes for everyone.
func (s *Service) CapCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var n, limit int
		if err := s.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM accounts WHERE state = 'active'), (SELECT max_accounts FROM settings)`).Scan(&n, &limit); err != nil {
			return nil
		}
		if n*10 >= limit*9 {
			return []string{"accounts_cap"}
		}
		return nil
	}
}
