package auth

import (
	"context"
	"encoding/binary"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// HandleAppleNonce is POST /v1/auth/apple/nonce (auth §4.2).
func (s *Service) HandleAppleNonce(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Purpose string `json:"purpose"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	if err := s.hit(ctx, s.addrKey(r), limBeginMin, limBeginDay); err != nil {
		return err
	}
	now := s.now()
	var sessionID *ids.ID
	var authVersion *int
	switch req.Purpose {
	case "sign_in":
	case "reauth":
		sess, err := s.Authenticate(ctx, r, NeedBanOK)
		if err != nil {
			return err
		}
		sessionID = &sess.ID
	case "link":
		// Linking is a guarded action: the nonce consumes the
		// re-authentication and stores the account's auth_version, as
		// passkey register/begin does (auth §5.5).
		sess, err := s.Authenticate(ctx, r, NeedAccount)
		if err != nil {
			return err
		}
		if err := s.hit(ctx, accountKey(sess.Account), limMethodChange); err != nil {
			return err
		}
		v, err := s.spendReauthForLink(ctx, sess, now)
		if err != nil {
			return err
		}
		sessionID, authVersion = &sess.ID, &v
	default:
		return errBadRequest
	}
	raw := randomBytes(32)
	nonce := b64.EncodeToString(raw)
	hash := sha(raw)
	if _, err := s.Pool.Exec(ctx, `INSERT INTO auth_challenges (id, hash, kind, purpose, session_id, auth_version, address_key, created_at, expires_at)
		VALUES ($1, $1, 'apple', $2, $3, $4, $5, $6, $7)`, hash, req.Purpose, sessionID, authVersion, s.addrKey(r), now, now.Add(challengeLife)); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"nonce": nonce, "expires_in_s": int(challengeLife / time.Second)})
	return nil
}

// spendReauthForLink consumes the session's grant under the account lock
// and returns the account's auth_version.
func (s *Service) spendReauthForLink(ctx context.Context, sess *Session, now time.Time) (int, error) {
	var version int
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockAccount(ctx, tx, sess.Account)
		if err != nil {
			return err
		}
		if a == nil {
			return errSessionInvalid
		}
		if err := consumeReauth(ctx, tx, sess.ID, sess.Account, now); err != nil {
			return err
		}
		version = a.AuthVersion
		return nil
	})
	return version, err
}

type claimed struct {
	Purpose     string
	SessionID   *ids.ID
	UserID      []byte
	AuthVersion *int
	Hash        []byte
}

// claimChallenge spends a nonce or challenge in its own committed
// statement, before any verification (auth §4.2, §5.2, §6.6).
func (s *Service) claimChallenge(ctx context.Context, id []byte, kind string, now time.Time) (*claimed, error) {
	c := &claimed{}
	err := s.Pool.QueryRow(ctx, `DELETE FROM auth_challenges WHERE id = $1 AND kind = $2 AND expires_at > $3
		RETURNING purpose, session_id, user_id, auth_version, hash`, id, kind, now).Scan(&c.Purpose, &c.SessionID, &c.UserID, &c.AuthVersion, &c.Hash)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return c, err
}

// claimSession applies the session rule: a claim stored with a session id
// must be finished by that same live session.
func (s *Service) claimSession(ctx context.Context, r *http.Request, c *claimed, need Need) (*Session, error) {
	if c.SessionID == nil {
		return nil, nil
	}
	sess, err := s.Authenticate(ctx, r, need)
	if err != nil {
		var he *httpx.Error
		if errors.As(err, &he) && he.Code == "session_invalid" {
			return nil, nil // the caller answers its own challenge error
		}
		return nil, err
	}
	if sess.ID != *c.SessionID {
		return nil, nil
	}
	return sess, nil
}

type appleRequest struct {
	Purpose           string `json:"purpose"`
	Nonce             string `json:"nonce"`
	IdentityToken     string `json:"identity_token"`
	AuthorizationCode string `json:"authorization_code"`
	AllowCreate       *bool  `json:"allow_create"`
}

// HandleApple is POST /v1/auth/apple (auth §4, §5.5, §6.3).
func (s *Service) HandleApple(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req appleRequest
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	// A body without a nonce has nothing to claim. An empty identity token
	// is left to the verifier, after the nonce claim (auth §4.2, §4.3).
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	if len(req.AuthorizationCode) > 512 || req.Nonce == "" ||
		(req.Purpose != "sign_in" && req.Purpose != "reauth" && req.Purpose != "link") {
		s.finishFailed(ctx, r) // a refused finish counts, whatever the reason
		return errBadRequest
	}
	out, status, err := s.apple(ctx, r, &req)
	if err != nil {
		s.finishOutcome(ctx, r, err)
		return err
	}
	if out == nil {
		noContent(w)
		return nil
	}
	httpx.WriteJSON(w, status, out)
	return nil
}

func (s *Service) apple(ctx context.Context, r *http.Request, req *appleRequest) (*signedIn, int, error) {
	now := s.now()
	// The nonce is claimed first; no such live nonce is apple_nonce.
	raw, err := b64.DecodeString(req.Nonce)
	if err != nil || len(raw) != 32 {
		return nil, 0, e401("apple_nonce")
	}
	c, err := s.claimChallenge(ctx, sha(raw), "apple", now)
	if err != nil {
		return nil, 0, err
	}
	// The purpose comes from the claimed row; a body that disagrees with it
	// is presenting the nonce for something it was not issued for.
	if c == nil || c.Purpose != req.Purpose {
		return nil, 0, e401("apple_nonce")
	}
	var sess *Session
	if c.SessionID != nil {
		need := NeedAccount
		if c.Purpose == "reauth" {
			need = NeedBanOK
		}
		if sess, err = s.claimSession(ctx, r, c, need); err != nil {
			return nil, 0, err
		}
		if sess == nil {
			return nil, 0, e401("apple_nonce")
		}
		// The attempt counts once the ceremony names its session, before
		// any verification work.
		if c.Purpose == "reauth" {
			if err := s.hit(ctx, accountKey(sess.Account), limReauth); err != nil {
				return nil, 0, err
			}
		}
	}
	id, err := apple.VerifyIdentityToken(ctx, s.Keys, req.IdentityToken, s.Cfg.AppleAudiences, req.Nonce, now)
	if err != nil {
		return nil, 0, codeError(err)
	}
	switch c.Purpose {
	case "reauth":
		return nil, 0, s.appleReauth(ctx, sess, id, now)
	case "link":
		return nil, 0, s.appleLink(ctx, sess, c, id, req.AuthorizationCode, now)
	}
	allowCreate := req.AllowCreate == nil || *req.AllowCreate
	return s.appleSignIn(ctx, r, id, req.AuthorizationCode, allowCreate, now)
}

func (s *Service) appleSignIn(ctx context.Context, r *http.Request, id *apple.Identity, code string, allowCreate bool, now time.Time) (*signedIn, int, error) {
	known, err := s.subKnown(ctx, id.Sub)
	if err != nil {
		return nil, 0, err
	}
	if !known {
		if !allowCreate {
			return nil, 0, errNoAccount
		}
		if err := s.creationAllowed(ctx, s.addrKey(r)); err != nil {
			return nil, 0, err
		}
		if err := s.busy(ctx, s.Pool, id.Sub, now); err != nil {
			return nil, 0, err
		}
		g, err := readGate(ctx, s.Pool, now, false)
		if err != nil {
			return nil, 0, err
		}
		if g.on && !g.closed() {
			// One Apple sheet covers the normal case: the verified token and
			// the code wait in a ticket while the user types the invite.
			ticket := randomBytes(32)
			expires := now.Add(4 * time.Minute)
			if codeEnd := id.IssuedAt.Add(5 * time.Minute); codeEnd.Before(expires) {
				expires = codeEnd
			}
			if _, err := s.Pool.Exec(ctx, `INSERT INTO signup_tickets (hash, aud, sub, iat, nonce, code, expires_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7)`, sha(ticket), id.Audience, id.Sub, id.IssuedAt, id.Nonce, code, expires); err != nil {
				return nil, 0, err
			}
			return nil, 0, errInviteRequired.With("signup_ticket", b64.EncodeToString(ticket))
		}
		if g.closed() {
			return nil, 0, errInviteRequired
		}
	}
	out, err := s.appleAdopt(ctx, id.Sub, id.Audience, id.Nonce, id.IssuedAt, code, nil, s.addrKey(r), allowCreate, now)
	if err != nil {
		return nil, 0, err
	}
	if out.Created {
		return out, http.StatusCreated, nil
	}
	return out, http.StatusOK, nil
}

func (s *Service) subKnown(ctx context.Context, sub string) (bool, error) {
	var ok bool
	err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_identities WHERE sub = $1)`, sub).Scan(&ok)
	return ok, err
}

// busy answers apple_busy while a due revocation exists for a sub with no
// identity, and moves that row's due_at to now (auth §4.5).
func (s *Service) busy(ctx context.Context, q db.Querier, sub string, now time.Time) error {
	tag, err := q.Exec(ctx, `UPDATE apple_revocations SET due_at = $2, state = 'due'
		WHERE sub = $1 AND (state = 'due' OR due_at <= $2)
		  AND NOT EXISTS (SELECT 1 FROM apple_identities WHERE sub = $1)`, sub, now)
	if err != nil {
		return err
	}
	if tag.RowsAffected() > 0 {
		if s.WakeRevocations != nil {
			s.WakeRevocations()
		}
		return errAppleBusy()
	}
	return nil
}

// withSubLock runs fn while holding the session-level advisory lock of one
// Apple subject on a dedicated pooled connection (auth §4.5), so an
// exchange with its adoption and a revocation for one sub never overlap.
//
// fn gets that connection and does all its database work on it, so one
// Apple operation never needs a second connection from the pool: a small
// pool cannot deadlock on it.
func (s *Service) withSubLock(ctx context.Context, sub string, fn func(conn *pgxpool.Conn) error) error {
	h := sha([]byte("apple-sub\x00" + s.Cfg.Env + "\x00" + sub))
	key := int64(binary.BigEndian.Uint64(h[:8]))
	conn, err := s.Pool.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock($1)`, key); err != nil {
		return err
	}
	defer func() {
		if _, err := conn.Exec(context.WithoutCancel(ctx), `SELECT pg_advisory_unlock($1)`, key); err != nil {
			// The lock dies with the connection: never return it locked.
			_ = conn.Conn().Close(context.WithoutCancel(ctx))
		}
	}()
	return fn(conn)
}

// exchange trades the code and checks the answer's id_token (auth §4.5).
// On success the refresh token is first written, committed, as a held
// revocation due in 10 minutes; the account transaction that adopts it
// deletes that row. It returns "" when the exchange failed.
func (s *Service) exchange(ctx context.Context, conn *pgxpool.Conn, sub, aud, nonce, code string, now time.Time) string {
	if code == "" {
		return ""
	}
	ex, err := s.Apple.ExchangeCode(ctx, aud, code)
	if err != nil {
		return ""
	}
	// Whatever the id_token says, the token exists now and must be tracked.
	if _, err := conn.Exec(context.WithoutCancel(ctx), `INSERT INTO apple_revocations (sub, client_id, token, state, due_at, created_at)
		VALUES ($1, $2, $3, 'held', $4, $5)`, sub, aud, ex.RefreshToken, now.Add(10*time.Minute), now); err != nil {
		s.Log.Error("apple held row write failed")
		return ""
	}
	if apple.VerifyExchangeToken(ctx, s.Keys, ex.IDToken, aud, sub, nonce, s.now()) != nil {
		return "" // the held row becomes due and is revoked
	}
	return ex.RefreshToken
}

// appleAdopt is the one path that turns a verified Apple subject into a
// session: under the per-sub lock it exchanges the code, then signs in to
// the subject's account or creates one. inviteHash is the redeemed code on
// the signup path.
func (s *Service) appleAdopt(ctx context.Context, sub, aud, nonce string, iat time.Time, code string, inviteHash, addrKey []byte, allowCreate bool, now time.Time) (*signedIn, error) {
	var out *signedIn
	err := s.withSubLock(ctx, sub, func(conn *pgxpool.Conn) error {
		// Under the lock: a subject whose identity is gone and whose old
		// token still waits for revocation must wait (auth §4.5). Checked
		// here, not only before the lock, so a removal that committed in
		// between is seen.
		if err := s.busy(ctx, conn, sub, now); err != nil {
			return err
		}
		refresh := s.exchange(ctx, conn, sub, aud, nonce, code, now)
		for attempt := 0; ; attempt++ {
			err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
				var err error
				out, err = s.appleAdoptTx(ctx, tx, sub, aud, iat, refresh, inviteHash, addrKey, allowCreate, now)
				return err
			})
			// Two first sign-ins racing: the loser retries once as a
			// sign-in to the account that won (auth §6.2).
			if err != nil && attempt == 0 && db.IsUnique(err, "apple_identities_sub_key") {
				continue
			}
			return err
		}
	})
	return out, err
}

func (s *Service) appleAdoptTx(ctx context.Context, tx pgx.Tx, sub, aud string, iat time.Time, refresh string, inviteHash, addrKey []byte, allowCreate bool, now time.Time) (*signedIn, error) {
	var accountID ids.ID
	err := tx.QueryRow(ctx, `SELECT account_id FROM apple_identities WHERE sub = $1`, sub).Scan(&accountID)
	switch {
	case err == nil:
		a, err := lockAccount(ctx, tx, accountID)
		if err != nil {
			return nil, err
		}
		// Recheck under the lock: a deletion or removal may have won.
		var still bool
		if a != nil {
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_identities WHERE sub = $1 AND account_id = $2)`, sub, accountID).Scan(&still); err != nil {
				return nil, err
			}
		}
		if !still {
			return nil, e401("apple_token") // the user starts again with a fresh sheet
		}
		if refresh != "" {
			// The newer token replaces the stored one; the older is dropped.
			if _, err := tx.Exec(ctx, `UPDATE apple_identities SET refresh_token = $2, client_id = $3 WHERE account_id = $1`, accountID, refresh, aud); err != nil {
				return nil, err
			}
			if _, err := tx.Exec(ctx, `DELETE FROM apple_revocations WHERE sub = $1 AND state = 'held'`, sub); err != nil {
				return nil, err
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE apple_identities SET authorized_at = greatest(authorized_at, $2) WHERE account_id = $1`, accountID, iat); err != nil {
			return nil, err
		}
		token, expires, err := s.newSession(ctx, tx, accountID, "apple", now)
		if err != nil {
			return nil, err
		}
		return &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Account: a.json()}, nil
	case errors.Is(err, pgx.ErrNoRows):
	default:
		return nil, err
	}
	if !allowCreate {
		return nil, errNoAccount
	}
	// Creation needs the refresh token: Delete Account must be able to
	// revoke it (auth §4.5).
	if refresh == "" {
		return nil, errAppleUnavailable()
	}
	// A deletion or removal that committed since the check under the lock
	// left a due revocation: the new identity must wait for it.
	var due bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_revocations WHERE sub = $1 AND state = 'due')`, sub).Scan(&due); err != nil {
		return nil, err
	}
	if due {
		return nil, errAppleBusy()
	}
	return s.createAccount(ctx, tx, creation{
		inviteHash: inviteHash,
		addrKey:    addrKey,
		tag:        s.appleTag(sub),
		method: func(ctx context.Context, tx pgx.Tx, account ids.ID) (string, error) {
			if _, err := tx.Exec(ctx, `INSERT INTO apple_identities (account_id, sub, client_id, refresh_token, authorized_at, created_at)
				VALUES ($1, $2, $3, $4, $5, $6)`, account, sub, aud, refresh, iat, now); err != nil {
				return "", err
			}
			_, err := tx.Exec(ctx, `DELETE FROM apple_revocations WHERE sub = $1 AND state = 'held'`, sub)
			return "apple", err
		},
	}, now)
}

// HandleSignup is POST /v1/auth/signup: the ticket and the invite code
// (auth §6.3, Apple path).
func (s *Service) HandleSignup(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Ticket B64    `json:"signup_ticket"`
		Code   string `json:"invite_code"`
	}
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	if len(req.Ticket) != 32 || len(req.Code) > 32 {
		s.finishFailed(ctx, r)
		return errBadRequest
	}
	now := s.now()
	addr := s.addrKey(r)
	// The ticket is single use: claimed and committed before anything else.
	var aud, sub, nonce, code string
	var iat time.Time
	err := s.Pool.QueryRow(ctx, `DELETE FROM signup_tickets WHERE hash = $1 AND expires_at > $2
		RETURNING aud, sub, iat, nonce, code`, sha(req.Ticket), now).Scan(&aud, &sub, &iat, &nonce, &code)
	if errors.Is(err, pgx.ErrNoRows) {
		s.finishFailed(ctx, r)
		return e401("apple_expired") // start again with the Apple sheet
	}
	// (Every later refusal is counted by finishOutcome or inviteFailed.)
	if err != nil {
		return err
	}
	if err := s.inviteAttempt(ctx, addr, sub); err != nil {
		return err
	}
	if err := s.creationAllowed(ctx, addr); err != nil {
		return err
	}
	normal, ok := NormalizeInvite(req.Code)
	if ok {
		// A cheap look before the exchange, so a mistyped code does not
		// spend the Apple code. The real check is at commit.
		var live bool
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM invites WHERE code_hash = $1 AND used_at IS NULL
			AND revoked_at IS NULL AND expires_at > $2 AND (reserved_until IS NULL OR reserved_until <= $2))`,
			InviteHash(normal), now).Scan(&live); err != nil {
			return err
		}
		ok = live
	}
	if !ok {
		s.inviteFailed(ctx, addr, sub)
		s.finishFailed(ctx, r)
		return errInviteInvalid
	}
	out, err := s.appleAdopt(ctx, sub, aud, nonce, iat, code, InviteHash(normal), addr, true, now)
	if err != nil {
		if err == errInviteInvalid {
			s.inviteFailed(ctx, addr, sub)
		}
		s.finishOutcome(ctx, r, err)
		return err
	}
	status := http.StatusOK
	if out.Created {
		status = http.StatusCreated
	}
	httpx.WriteJSON(w, status, out)
	return nil
}

// appleReauth marks the session re-authenticated when the token's sub is
// the account's Apple identity (auth §5.5).
func (s *Service) appleReauth(ctx context.Context, sess *Session, id *apple.Identity, now time.Time) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockAccount(ctx, tx, sess.Account)
		if err != nil {
			return err
		}
		if a == nil {
			return errSessionInvalid
		}
		// Recheck under the lock that the method still belongs to the account.
		tag, err := tx.Exec(ctx, `UPDATE apple_identities SET authorized_at = greatest(authorized_at, $3)
			WHERE account_id = $1 AND sub = $2`, sess.Account, id.Sub, id.IssuedAt)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return e401("apple_token")
		}
		return grantReauth(ctx, tx, sess.ID, a, now)
	})
}

// grantReauth sets reauth_at and reauth_version on the session that asked.
func grantReauth(ctx context.Context, tx pgx.Tx, session ids.ID, a *account, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE sessions SET reauth_at = $2, reauth_version = $3
		WHERE id = $1 AND account_id = $4 AND expires_at > $2`, session, now, a.AuthVersion, a.ID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errSessionInvalid
	}
	return nil
}

// appleLink links an Apple identity to the session's account (auth §5.5).
func (s *Service) appleLink(ctx context.Context, sess *Session, c *claimed, id *apple.Identity, code string, now time.Time) error {
	if known, err := s.subKnown(ctx, id.Sub); err != nil {
		return err
	} else if known {
		return e409("identity_in_use")
	}
	return s.withSubLock(ctx, id.Sub, func(conn *pgxpool.Conn) error {
		if err := s.busy(ctx, conn, id.Sub, now); err != nil {
			return err
		}
		refresh := s.exchange(ctx, conn, id.Sub, id.Audience, id.Nonce, code, now)
		if refresh == "" {
			return errAppleUnavailable()
		}
		err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			a, err := lockAccount(ctx, tx, sess.Account)
			if err != nil {
				return err
			}
			if a == nil {
				return errSessionInvalid
			}
			if live, err := sessionLive(ctx, tx, sess.ID, now); err != nil {
				return err
			} else if !live {
				return errSessionInvalid
			}
			if a.Banned {
				return errAccountBanned
			}
			if c.AuthVersion == nil || *c.AuthVersion != a.AuthVersion {
				return errReauthRequired
			}
			// An identity removed since the check under the subject lock
			// left a due revocation: the link must wait for it, as a new
			// account does (auth §4.5).
			var due bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_revocations WHERE sub = $1 AND state = 'due')`, id.Sub).Scan(&due); err != nil {
				return err
			}
			if due {
				return errAppleBusy()
			}
			if banned, err := tombstoned(ctx, tx, s.appleTag(id.Sub)); err != nil {
				return err
			} else if banned {
				return errAccountBanned
			}
			var has bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_identities WHERE account_id = $1)`, a.ID).Scan(&has); err != nil {
				return err
			}
			if has {
				return e409("apple_already_linked")
			}
			if _, err := tx.Exec(ctx, `INSERT INTO apple_identities (account_id, sub, client_id, refresh_token, authorized_at, created_at)
				VALUES ($1, $2, $3, $4, $5, $6)`, a.ID, id.Sub, id.Audience, refresh, id.IssuedAt, now); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, `DELETE FROM apple_revocations WHERE sub = $1 AND state = 'held'`, id.Sub)
			return err
		})
		if db.IsUnique(err, "apple_identities_sub_key") {
			return e409("identity_in_use")
		}
		return err
	})
}
