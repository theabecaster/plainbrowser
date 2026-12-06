package auth

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// creation describes one account creation (auth §6.2).
type creation struct {
	// inviteHash is the redeemed code's hash, nil when none was given.
	inviteHash []byte
	// challenge is the passkey challenge that reserved the code, nil on the
	// Apple path.
	challenge []byte
	// addrKey is the source address's key, for the "accounts created"
	// limits.
	addrKey []byte
	// tag is the new method's tombstone tag; also are more tags a ban
	// of another form of the same identifier left (an email's canonical
	// form, without its +tag).
	tag  []byte
	also [][]byte
	// userID is the WebAuthn user handle; nil makes a new one.
	userID []byte
	// method inserts the sign-in method row and returns the session's
	// auth_method.
	method func(ctx context.Context, tx pgx.Tx, account ids.ID) (string, error)
	// dev marks a dev sign-in's creation (dev.go): the caller proved the
	// environment's secret, so the invite gate and the "accounts created"
	// limits do not apply. The account cap and the tombstones still do.
	dev bool
}

// createAccount runs auth §6.2 inside tx: the gate and cap under the
// counter and settings locks, the invite, the tombstones, the account, its
// method and an unbound session.
func (s *Service) createAccount(ctx context.Context, tx pgx.Tx, c creation, now time.Time) (*signedIn, error) {
	g, err := readGate(ctx, tx, now, true)
	if err != nil {
		return nil, err
	}
	if g.closed() && !c.dev {
		return nil, errInviteRequired
	}
	id := ids.NewV4()
	var inviter *ids.ID
	if g.on && !c.dev {
		if c.inviteHash == nil {
			return nil, errInviteRequired
		}
		if inviter, err = redeemInvite(ctx, tx, c.inviteHash, c.challenge, id, now); err != nil {
			return nil, err
		}
	}
	// The "accounts created" limits (auth §11) are counted here, in the
	// creating transaction: two creations cannot both pass a limit (the
	// counter row serializes them), and a creation that rolls back counts
	// nothing.
	if !c.dev {
		if err := ratelimit.HitAll(ctx, tx, now, c.addrKey, limCreatedAddr); err != nil {
			return nil, err
		}
		if err := ratelimit.HitAll(ctx, tx, now, serviceKey, limCreatedAll); err != nil {
			return nil, err
		}
	}
	for _, tag := range append([][]byte{c.tag}, c.also...) {
		if banned, err := tombstoned(ctx, tx, tag); err != nil {
			return nil, err
		} else if banned {
			return nil, errAccountBanned
		}
	}
	userID := c.userID
	if userID == nil {
		userID = randomBytes(16)
	}
	a := &account{ID: id, CreatedAt: now, State: "pending_handle"}
	if err := tx.QueryRow(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id, invited_by)
		VALUES ($1, $2, 'pending_handle', $3, $4) RETURNING member_number`, id, now, userID, inviter).Scan(&a.MemberNumber); err != nil {
		return nil, err
	}
	method, err := c.method(ctx, tx, id)
	if err != nil {
		return nil, err
	}
	// The counter row is the creation lock and counts every account; the
	// cap itself counts accounts with a handle (readGate, M20).
	if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n + 1`); err != nil {
		return nil, err
	}
	token, expires, err := s.newSession(ctx, tx, id, method, now)
	if err != nil {
		return nil, err
	}
	return &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Created: true, Account: a.json()}, nil
}

// creationAllowed is the early look at the "accounts created" limits (auth
// §11: 5 a day per address, 50 a day for the whole service), before any
// expensive work. createAccount enforces them.
func (s *Service) creationAllowed(ctx context.Context, addrKey []byte) error {
	if err := s.check(ctx, limCreatedAddr, addrKey); err != nil {
		return err
	}
	return s.check(ctx, limCreatedAll, serviceKey)
}
