package auth

import (
	"context"
	"crypto/subtle"
	"errors"
	"net/http"
	"regexp"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Dev sign-in (docs/decisions.md, "Messages: dev sign-in"): an account
// without Apple or a passkey, for the simulator and for tests against the
// dev server. It exists only when the environment is "dev" AND a secret is
// configured (PLAIN_DEV_AUTH_SECRET); the route is not registered
// otherwise, and config refuses the variable in prod. The caller proves the
// secret; the name picks the account, so the same name signs in to the same
// account again.

var devName = regexp.MustCompile(`^[a-z0-9_]{1,40}$`)

// DevAuthEnabled reports whether POST /v1/auth/dev is served.
func (s *Service) DevAuthEnabled() bool {
	return s.Cfg.Env == "dev" && len(s.Cfg.DevAuthSecret) >= 32
}

type devRequest struct {
	Secret string `json:"secret"`
	Name   string `json:"name"`
}

// HandleDev is POST /v1/auth/dev: {"secret", "name"} -> SignedIn (201 when
// the account was created). The account's sign-in method is an
// apple_identities row whose sub is "dev:<name>" with no refresh token, so
// every later path (sessions, delete, moderation) treats it as an ordinary
// account. The invite gate and the "accounts created" limits do not apply:
// the secret is the gate.
func (s *Service) HandleDev(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	if !s.DevAuthEnabled() {
		return httpx.ErrNotFound
	}
	var req devRequest
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	if subtle.ConstantTimeCompare([]byte(req.Secret), []byte(s.Cfg.DevAuthSecret)) != 1 {
		s.finishFailed(ctx, r)
		return httpx.ErrNotFound // the same answer as a server without the route
	}
	if !devName.MatchString(req.Name) {
		return errBadRequest
	}
	sub := "dev:" + req.Name
	now := s.now()
	var out *signedIn
	for attempt := 0; ; attempt++ {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var err error
			out, err = s.devAdoptTx(ctx, tx, sub, now)
			return err
		})
		// Two first sign-ins racing: the loser signs in to the winner's account.
		if err != nil && attempt == 0 && db.IsUnique(err, "apple_identities_sub_key") {
			continue
		}
		if err != nil {
			return err
		}
		break
	}
	status := http.StatusOK
	if out.Created {
		status = http.StatusCreated
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, status, out)
	return nil
}

func (s *Service) devAdoptTx(ctx context.Context, tx pgx.Tx, sub string, now time.Time) (*signedIn, error) {
	var accountID ids.ID
	err := tx.QueryRow(ctx, `SELECT account_id FROM apple_identities WHERE sub = $1`, sub).Scan(&accountID)
	switch {
	case err == nil:
		a, err := lockAccount(ctx, tx, accountID)
		if err != nil {
			return nil, err
		}
		if a == nil {
			return nil, httpx.ErrNotFound
		}
		token, expires, err := s.newSession(ctx, tx, accountID, "apple", now)
		if err != nil {
			return nil, err
		}
		// The secret is the proof of the account, as a fresh Apple reauth is: a
		// reinstalled test device can replace its identity, and a test account can
		// be deleted, without a second step this route has no way to do.
		raw, err := b64.DecodeString(token)
		if err != nil {
			return nil, err
		}
		if _, err := tx.Exec(ctx, `UPDATE sessions SET reauth_at = $2, reauth_version = $3
			WHERE token_hash = $1 AND account_id = $4`, sha(raw), now, a.AuthVersion, accountID); err != nil {
			return nil, err
		}
		return &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Account: a.json()}, nil
	case errors.Is(err, pgx.ErrNoRows):
	default:
		return nil, err
	}
	return s.createAccount(ctx, tx, creation{
		dev: true,
		tag: s.appleTag(sub),
		method: func(ctx context.Context, tx pgx.Tx, account ids.ID) (string, error) {
			_, err := tx.Exec(ctx, `INSERT INTO apple_identities (account_id, sub, client_id, refresh_token, authorized_at, created_at)
				VALUES ($1, $2, 'dev', NULL, $3, $3)`, account, sub, now)
			return "apple", err
		},
	}, now)
}

// devOnly reports whether the account's only sign-in methods are dev
// sign-ins, on a server that serves the dev route. An account with Apple
// or a passkey too is not: those still re-authenticate.
func (s *Service) devOnly(ctx context.Context, tx pgx.Tx, account ids.ID) (bool, error) {
	if !s.DevAuthEnabled() {
		return false, nil
	}
	var dev, other int
	err := tx.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM apple_identities WHERE account_id = $1 AND client_id = 'dev' AND sub LIKE 'dev:%'),
		(SELECT count(*) FROM apple_identities WHERE account_id = $1 AND NOT (client_id = 'dev' AND sub LIKE 'dev:%')) +
		(SELECT count(*) FROM passkeys WHERE account_id = $1) +
		(SELECT count(*) FROM email_identities WHERE account_id = $1)`, account).Scan(&dev, &other)
	return dev > 0 && other == 0, err
}
