package auth

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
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
	// The "accounts created" limits (auth §11), in the creating
	// transaction: two creations cannot both pass a limit (the counter row
	// serializes them), and a creation that rolls back counts nothing. The
	// source's is counted here. The service's day counts only accounts that
	// got a handle (review N19: sign-ups that stop at the handle step never
	// close sign-up), so here it is only looked at; the handle step counts.
	if !c.dev {
		if err := ratelimit.HitAll(ctx, tx, now, c.addrKey, limCreatedAddr); err != nil {
			return nil, err
		}
		if err := s.creationsOpen(ctx, tx, now); err != nil {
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
	// Plain Team, everyone's first friend (team.go): at sign-up only.
	if err := s.befriendTeam(ctx, tx, id, now); err != nil {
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
// §11: 5 a day per address, 500 accounts with a handle a day for the whole
// service), before any expensive work. createAccount enforces them.
func (s *Service) creationAllowed(ctx context.Context, addrKey []byte) error {
	if err := s.check(ctx, limCreatedAddr, addrKey); err != nil {
		return err
	}
	return s.creationsOpen(ctx, s.Pool, s.now())
}

// errSignupsPaused: today's new accounts reached the service's daily limit.
// The client says "New accounts are paused for now. Try again tomorrow."
// (review N19), not a "too many tries" that blames the person.
func errSignupsPaused(retryAfterS int) *httpx.Error {
	return &httpx.Error{Status: http.StatusTooManyRequests, Code: "signups_paused",
		Message: "new accounts are paused until tomorrow", RetryAfter: max(1, retryAfterS)}
}

// creationsOpen refuses with signups_paused once today's accounts with a
// handle reached the service's daily limit.
func (s *Service) creationsOpen(ctx context.Context, q db.Querier, now time.Time) error {
	if err := ratelimit.Check(ctx, q, now, limCreatedAll, serviceKey); err != nil {
		var he *httpx.Error
		if errors.As(err, &he) && he.Code == "rate_limited" {
			s.Log.Error("daily account limit reached", slog.String("kind", "accounts_day"))
			return errSignupsPaused(he.RetryAfter)
		}
		return err
	}
	return nil
}

// countCreated counts an account's first handle against the service's
// daily limit, in the handle's transaction. It never refuses: the account
// passed the limit when it was made. A dev sign-in's account is not counted.
func (s *Service) countCreated(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	if dev, err := s.devOnly(ctx, tx, account); err != nil || dev {
		return err
	}
	return ratelimit.Add(ctx, tx, now, limCreatedAll, serviceKey)
}

// CreationsCheck reports "accounts_day" once today's accounts with a handle
// reach 80 % of the daily limit (review N19), so the owner hears before
// sign-up pauses.
func (s *Service) CreationsCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		n, err := ratelimit.Current(ctx, s.Pool, s.now(), limCreatedAll, serviceKey)
		if err == nil && n*5 >= limCreatedAll.Limit*4 {
			return []string{"accounts_day"}
		}
		return nil
	}
}
