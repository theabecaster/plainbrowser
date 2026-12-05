package auth

import (
	"context"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/webauthn"
)

// storeChallenge creates one challenge (auth §5.2): 32 random bytes with an
// opaque 16-byte id, 5 minutes. At most 20 unconsumed challenges per
// source address: one more evicts that address's oldest.
//
// The eviction and the insert run in one transaction under a per-address
// advisory lock, so concurrent begins cannot pass the cap together. q is
// a transaction, or the pool (a transaction is then made for it).
func (s *Service) storeChallenge(ctx context.Context, q db.Querier, id, challenge []byte, kind, purpose string, session *ids.ID, userID []byte, authVersion *int, addr []byte, now time.Time) error {
	if _, inTx := q.(pgx.Tx); !inTx {
		return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return s.storeChallenge(ctx, tx, id, challenge, kind, purpose, session, userID, authVersion, addr, now)
		})
	}
	h := sha(append([]byte("challenge-address\x00"), addr...))
	if _, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(binary.BigEndian.Uint64(h[:8]))); err != nil {
		return err
	}
	if _, err := q.Exec(ctx, `DELETE FROM auth_challenges WHERE id IN (
		SELECT id FROM auth_challenges WHERE address_key = $1 AND kind <> 'apple' AND expires_at > $2
		ORDER BY created_at DESC, id OFFSET $3)`, addr, now, maxChallengesAddr-1); err != nil {
		return err
	}
	_, err := q.Exec(ctx, `INSERT INTO auth_challenges (id, hash, kind, purpose, session_id, user_id, auth_version, address_key, created_at, expires_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`, id, sha(challenge), kind, purpose, session, userID, authVersion, addr, now, now.Add(challengeLife))
	return err
}

func credentialList(ctx context.Context, q db.Querier, account ids.ID) ([]B64, error) {
	rows, err := q.Query(ctx, `SELECT credential_id FROM passkeys WHERE account_id = $1 ORDER BY id`, account)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	out := make([]B64, 0, len(list))
	for _, c := range list {
		out = append(out, c)
	}
	return out, err
}

// HandlePasskeySignInBegin is POST /v1/auth/passkey/sign-in/begin.
func (s *Service) HandlePasskeySignInBegin(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Purpose string `json:"purpose"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	addr := s.addrKey(r)
	if err := s.hit(ctx, addr, limBeginMin, limBeginDay); err != nil {
		return err
	}
	now := s.now()
	allow := []B64{}
	var session *ids.ID
	switch req.Purpose {
	case "sign_in":
	case "reauth":
		sess, err := s.Authenticate(ctx, r, NeedBanOK)
		if err != nil {
			return err
		}
		session = &sess.ID
		if allow, err = credentialList(ctx, s.Pool, sess.Account); err != nil {
			return err
		}
	default:
		return errBadRequest
	}
	id, challenge := randomBytes(16), randomBytes(32)
	if err := s.storeChallenge(ctx, s.Pool, id, challenge, "passkey_get", req.Purpose, session, nil, nil, addr, now); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{
		"challenge_id": B64(id), "challenge": B64(challenge), "rp_id": s.Cfg.Passkey.RPID, "allow_credentials": allow,
	})
	return nil
}

// credentialKey is the rate-limit key of a credential id: a hash, so an
// unknown credential id is never stored.
func credentialKey(id []byte) []byte { return sha(append([]byte("cred\x00"), id...)) }

// credentialOutcome counts a refused passkey finish against the address
// and against the credential (auth §11: 10 failures an hour per
// credential, for both finish endpoints).
func (s *Service) credentialOutcome(ctx context.Context, r *http.Request, credKey []byte, err error) {
	var he *httpx.Error
	if errors.As(err, &he) && he.Status >= 400 && he.Status < 500 && he.Status != http.StatusTooManyRequests {
		s.finishFailed(ctx, r)
		s.fail(ctx, limCredFail, credKey)
	}
}

type storedPasskey struct {
	RowID   int64
	Account ids.ID
	COSE    []byte
	BE      bool
	UserID  []byte
}

// HandlePasskeySignInFinish is POST /v1/auth/passkey/sign-in/finish: the
// checks of auth §5.4 in order.
func (s *Service) HandlePasskeySignInFinish(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		ChallengeID       B64  `json:"challenge_id"`
		CredentialID      B64  `json:"credential_id"`
		ClientDataJSON    B64  `json:"client_data_json"`
		AuthenticatorData B64  `json:"authenticator_data"`
		Signature         B64  `json:"signature"`
		UserHandle        *B64 `json:"user_handle"`
	}
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	credKey := credentialKey(req.CredentialID)
	if err := s.check(ctx, limCredFail, credKey); err != nil {
		return err
	}
	out, err := s.passkeySignIn(ctx, r, req.ChallengeID, req.CredentialID, req.ClientDataJSON, req.AuthenticatorData, req.Signature, req.UserHandle)
	if err != nil {
		s.credentialOutcome(ctx, r, credKey, err)
		return err
	}
	if out == nil {
		noContent(w)
		return nil
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (s *Service) passkeySignIn(ctx context.Context, r *http.Request, challengeID, credID, clientData, authData, sig []byte, userHandle *B64) (*signedIn, error) {
	now := s.now()
	// 1. Sizes.
	if err := webauthn.CheckAssertionSizes(credID, clientData, authData, sig); err != nil {
		return nil, codeError(err)
	}
	// 2. The challenge is claimed, and the session rule holds.
	c, err := s.claimChallenge(ctx, challengeID, "passkey_get", now)
	if err != nil {
		return nil, err
	}
	if c == nil || (c.Purpose != "sign_in" && c.Purpose != "reauth") {
		return nil, e401("passkey_challenge")
	}
	var sess *Session
	if c.SessionID != nil {
		if sess, err = s.claimSession(ctx, r, c, NeedBanOK); err != nil {
			return nil, err
		}
		if sess == nil {
			return nil, e401("passkey_challenge")
		}
		// The attempt counts once the ceremony names its session, before
		// any verification.
		if c.Purpose == "reauth" {
			if err := s.hit(ctx, accountKey(sess.Account), limReauth); err != nil {
				return nil, err
			}
		}
	}
	// 3, 4. clientDataJSON and origin.
	var hash [32]byte
	copy(hash[:], c.Hash)
	if err := webauthn.CheckClientData(clientData, "webauthn.get", hash, s.Cfg.Passkey.Origin); err != nil {
		return nil, codeError(err)
	}
	// 5. The credential id is stored.
	var pk storedPasskey
	err = s.Pool.QueryRow(ctx, `SELECT p.id, p.account_id, p.cose_key, p.be, a.webauthn_user_id
		FROM passkeys p JOIN accounts a ON a.id = p.account_id WHERE p.credential_id = $1`, []byte(credID)).Scan(&pk.RowID, &pk.Account, &pk.COSE, &pk.BE, &pk.UserID)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, e401("passkey_unknown")
	}
	if err != nil {
		return nil, err
	}
	// 6. The user handle, or the session's account.
	if c.Purpose == "sign_in" {
		if userHandle == nil || subtle.ConstantTimeCompare(*userHandle, pk.UserID) != 1 {
			return nil, e401("passkey_mismatch")
		}
	} else {
		if pk.Account != sess.Account {
			return nil, e401("passkey_mismatch")
		}
		if userHandle != nil && len(*userHandle) > 0 && subtle.ConstantTimeCompare(*userHandle, pk.UserID) != 1 {
			return nil, e401("passkey_mismatch")
		}
	}
	// 6a, 7. Authenticator data, flags and the signature.
	a, err := webauthn.VerifyAssertion(s.Cfg.Passkey, pk.COSE, pk.BE, clientData, authData, sig)
	if err != nil {
		return nil, codeError(err)
	}
	var out *signedIn
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		out = nil
		acct, err := lockAccount(ctx, tx, pk.Account)
		if err != nil {
			return err
		}
		if acct == nil {
			return e401("passkey_unknown")
		}
		// 8. The counter, atomically; it also rechecks under the lock that
		// the credential still belongs to the account.
		tag, err := tx.Exec(ctx, `UPDATE passkeys SET sign_count = $2, bs = $3, last_used_at = $4
			WHERE id = $1 AND account_id = $5 AND ($2 > sign_count OR ($2 = 0 AND sign_count = 0))`,
			pk.RowID, int64(a.SignCount), a.BS, now, pk.Account)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			var exists bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM passkeys WHERE id = $1)`, pk.RowID).Scan(&exists); err != nil {
				return err
			}
			if !exists {
				return e401("passkey_unknown")
			}
			return e401("passkey_counter")
		}
		if c.Purpose == "reauth" {
			return grantReauth(ctx, tx, sess.ID, acct, now)
		}
		token, expires, err := s.newSession(ctx, tx, acct.ID, passkeyMethod(pk.RowID), now)
		if err != nil {
			return err
		}
		out = &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Account: acct.json()}
		return nil
	})
	return out, err
}

// HandlePasskeyRegisterBegin is POST /v1/auth/passkey/register/begin
// (auth §5.3, §6.3).
func (s *Service) HandlePasskeyRegisterBegin(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		Purpose    string `json:"purpose"`
		InviteCode string `json:"invite_code"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	if len(req.InviteCode) > 32 {
		return errBadRequest
	}
	addr := s.addrKey(r)
	if err := s.hit(ctx, addr, limBeginMin, limBeginDay); err != nil {
		return err
	}
	now := s.now()
	id, challenge := randomBytes(16), randomBytes(32)
	exclude := []B64{}
	var userID []byte
	switch req.Purpose {
	case "sign_up":
		userID = randomBytes(16)
		if err := s.creationAllowed(ctx, addr); err != nil {
			return err
		}
		g, err := readGate(ctx, s.Pool, now, false)
		if err != nil {
			return err
		}
		if g.closed() || (g.on && req.InviteCode == "") {
			return errInviteRequired
		}
		if !g.on {
			if err := s.storeChallenge(ctx, s.Pool, id, challenge, "passkey_create", "sign_up", nil, userID, nil, addr, now); err != nil {
				return err
			}
			break
		}
		// The code is validated and reserved before any passkey exists, so
		// a refused code never leaves an orphan passkey. Failures count
		// before any challenge exists.
		if err := s.inviteAttempt(ctx, addr, ""); err != nil {
			return err
		}
		normal, ok := NormalizeInvite(req.InviteCode)
		if !ok {
			s.inviteFailed(ctx, addr, "")
			return errInviteInvalid
		}
		err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if err := reserveInvite(ctx, tx, InviteHash(normal), id, now); err != nil {
				return err
			}
			return s.storeChallenge(ctx, tx, id, challenge, "passkey_create", "sign_up", nil, userID, nil, addr, now)
		})
		if err == errInviteInvalid {
			s.inviteFailed(ctx, addr, "")
		}
		if err != nil {
			return err
		}
	case "link":
		sess, err := s.Authenticate(ctx, r, NeedAccount)
		if err != nil {
			return err
		}
		if err := s.hit(ctx, accountKey(sess.Account), limMethodChange); err != nil {
			return err
		}
		// Begin consumes the re-authentication and stores auth_version.
		err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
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
			var n int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM passkeys WHERE account_id = $1`, a.ID).Scan(&n); err != nil {
				return err
			}
			if n >= maxPasskeys {
				return e409("passkey_limit")
			}
			userID = a.WebAuthnUserID
			if exclude, err = credentialList(ctx, tx, a.ID); err != nil {
				return err
			}
			return s.storeChallenge(ctx, tx, id, challenge, "passkey_create", "link", &sess.ID, userID, &a.AuthVersion, addr, now)
		})
		if err != nil {
			return err
		}
	default:
		return errBadRequest
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{
		"challenge_id": B64(id), "challenge": B64(challenge), "rp_id": s.Cfg.Passkey.RPID,
		"user_id": B64(userID), "user_name": "Plain", "exclude_credentials": exclude,
	})
	return nil
}

// HandlePasskeyRegisterFinish is POST /v1/auth/passkey/register/finish: the
// checks of auth §5.3 in order.
func (s *Service) HandlePasskeyRegisterFinish(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req struct {
		ChallengeID       B64 `json:"challenge_id"`
		CredentialID      B64 `json:"credential_id"`
		ClientDataJSON    B64 `json:"client_data_json"`
		AttestationObject B64 `json:"attestation_object"`
	}
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	credKey := credentialKey(req.CredentialID)
	if err := s.check(ctx, limCredFail, credKey); err != nil {
		return err
	}
	out, err := s.passkeyRegister(ctx, r, req.ChallengeID, req.CredentialID, req.ClientDataJSON, req.AttestationObject)
	if err != nil {
		s.credentialOutcome(ctx, r, credKey, err)
		return err
	}
	if out == nil {
		noContent(w)
		return nil
	}
	httpx.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (s *Service) passkeyRegister(ctx context.Context, r *http.Request, challengeID, credID, clientData, attestation []byte) (*signedIn, error) {
	now := s.now()
	// 1. Sizes.
	if err := webauthn.CheckRegistrationSizes(credID, clientData, attestation); err != nil {
		return nil, codeError(err)
	}
	// 2. The challenge is claimed, and the session rule holds.
	c, err := s.claimChallenge(ctx, challengeID, "passkey_create", now)
	if err != nil {
		return nil, err
	}
	if c == nil || (c.Purpose != "sign_up" && c.Purpose != "link") {
		return nil, e401("passkey_challenge")
	}
	// From here the challenge is spent: a failure frees its invite.
	out, err := s.passkeyRegisterClaimed(ctx, r, c, challengeID, credID, clientData, attestation, now)
	if err != nil && c.Purpose == "sign_up" {
		s.releaseInvite(ctx, challengeID)
	}
	return out, err
}

func (s *Service) passkeyRegisterClaimed(ctx context.Context, r *http.Request, c *claimed, challengeID, credID, clientData, attestation []byte, now time.Time) (*signedIn, error) {
	var sess *Session
	var err error
	if c.SessionID != nil {
		if sess, err = s.claimSession(ctx, r, c, NeedAccount); err != nil {
			return nil, err
		}
		if sess == nil {
			return nil, e401("passkey_challenge")
		}
	}
	// 3 to 9.
	var hash [32]byte
	copy(hash[:], c.Hash)
	reg, err := webauthn.VerifyRegistration(s.Cfg.Passkey, hash, credID, clientData, attestation)
	if err != nil {
		return nil, codeError(err)
	}
	if reg.Fmt != "none" {
		s.Log.Info("passkey attestation format", "fmt", safeFmt(reg.Fmt))
	}
	// 10. The credential id is not stored for any account.
	var exists bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM passkeys WHERE credential_id = $1)`, reg.CredentialID).Scan(&exists); err != nil {
		return nil, err
	}
	if exists {
		return nil, e409("passkey_exists")
	}
	insert := func(ctx context.Context, tx pgx.Tx, account ids.ID) (string, error) {
		var rowID int64
		err := tx.QueryRow(ctx, `INSERT INTO passkeys (credential_id, account_id, cose_key, sign_count, be, bs, fmt, created_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING id`, reg.CredentialID, account, reg.COSEKey,
			int64(reg.SignCount), reg.BE, reg.BS, reg.Fmt, now).Scan(&rowID)
		return passkeyMethod(rowID), err
	}
	tag := s.passkeyTag(reg.CredentialID)
	var out *signedIn
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		out = nil
		if c.Purpose == "sign_up" {
			var inviteHash []byte
			err := tx.QueryRow(ctx, `SELECT code_hash FROM invites WHERE reserved_challenge = $1`, challengeID).Scan(&inviteHash)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return err
			}
			var err2 error
			out, err2 = s.createAccount(ctx, tx, creation{inviteHash: inviteHash, challenge: challengeID,
				addrKey: s.addrKey(r), tag: tag, userID: c.UserID, method: insert}, now)
			return err2
		}
		// Link: under the account lock, only if the session is the one that
		// asked and is live, and auth_version is unchanged.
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
		// 11. The tombstone check.
		if banned, err := tombstoned(ctx, tx, tag); err != nil {
			return err
		} else if banned {
			return errAccountBanned
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM passkeys WHERE account_id = $1`, a.ID).Scan(&n); err != nil {
			return err
		}
		if n >= maxPasskeys {
			return e409("passkey_limit")
		}
		_, err = insert(ctx, tx, a.ID)
		return err
	})
	if db.IsUnique(err, "passkeys_credential_id_key") {
		return nil, e409("passkey_exists")
	}
	if err == errInviteInvalid {
		s.inviteFailed(ctx, s.addrKey(r), "")
	}
	return out, err
}

// safeFmt keeps an attestation format loggable: short, ASCII letters,
// digits and dashes only.
func safeFmt(f string) string {
	out := make([]byte, 0, len(f))
	for i := 0; i < len(f) && i < 32; i++ {
		c := f[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' {
			out = append(out, c)
		}
	}
	return string(out)
}
