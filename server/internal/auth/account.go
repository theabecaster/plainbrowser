package auth

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/handles"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

func (s *Service) readAccount(ctx context.Context, q db.Querier, id ids.ID) (*account, error) {
	a := &account{ID: id}
	err := q.QueryRow(ctx, `SELECT member_number, created_at, state, handle, auth_version, banned_at IS NOT NULL, coalesce(ban_rule, 0)
		FROM accounts WHERE id = $1`, id).Scan(&a.MemberNumber, &a.CreatedAt, &a.State, &a.Handle, &a.AuthVersion, &a.Banned, &a.BanRule)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errSessionInvalid
	}
	return a, err
}

// HandleAccount is GET /v1/account.
func (s *Service) HandleAccount(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.Authenticate(r.Context(), r, NeedBanOK)
	if err != nil {
		return err
	}
	a, err := s.readAccount(r.Context(), s.Pool, sess.Account)
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"account": a.json()})
	return nil
}

// HandleAccountStatus is moderation's GET /v1/account/status (7.4).
func (s *Service) HandleAccountStatus(w http.ResponseWriter, r *http.Request) error {
	sess, err := s.Authenticate(r.Context(), r, NeedBanOK)
	if err != nil {
		return err
	}
	if sess.Banned {
		// The rule and since (Unix milliseconds) from one read, so an unban or a new ban since
		// the session was read never mixes the two (7.4).
		var since *time.Time
		var rule *int
		if err := s.Pool.QueryRow(r.Context(), `SELECT banned_at, ban_rule FROM accounts WHERE id = $1`, sess.Account).Scan(&since, &rule); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if since != nil {
			n := 0
			if rule != nil {
				n = *rule
			}
			httpx.WriteJSON(w, http.StatusOK, map[string]any{"state": "banned", "rule": n, "since": since.UnixMilli()})
			return nil
		}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"state": "active"})
	return nil
}

// HandleMethods is GET /v1/auth/methods.
func (s *Service) HandleMethods(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	type passkey struct {
		ID         B64    `json:"id"`
		CreatedAt  int64  `json:"created_at"`
		LastUsedAt *int64 `json:"last_used_at"`
		Synced     bool   `json:"synced"`
	}
	out := struct {
		Apple    bool      `json:"apple"`
		Email    bool      `json:"email"`
		Passkeys []passkey `json:"passkeys"`
	}{Passkeys: []passkey{}}
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM apple_identities WHERE account_id = $1),
		EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1)`, sess.Account).Scan(&out.Apple, &out.Email); err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT credential_id, created_at, last_used_at, be FROM passkeys WHERE account_id = $1 ORDER BY id`, sess.Account)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var p passkey
		var created time.Time
		var used *time.Time
		if err := rows.Scan(&p.ID, &created, &used, &p.Synced); err != nil {
			return err
		}
		p.CreatedAt = created.UnixMilli()
		if used != nil {
			ms := used.UnixMilli()
			p.LastUsedAt = &ms
		}
		out.Passkeys = append(out.Passkeys, p)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// HandleSignOut is POST /v1/auth/sign-out (auth §7.4): 204 also when the
// session was already gone.
func (s *Service) HandleSignOut(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	hash := bearer(r)
	if hash != nil {
		now := s.now()
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var account ids.ID
			err := tx.QueryRow(ctx, `SELECT account_id FROM sessions WHERE token_hash = $1`, hash).Scan(&account)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
			if a, err := lockAccount(ctx, tx, account); err != nil || a == nil {
				return err
			}
			_, err = s.endSessions(ctx, tx, account, now, `token_hash = $2`, hash)
			return err
		})
		if err != nil {
			return err
		}
	}
	noContent(w)
	return nil
}

// handleTaken reports rule 8: held by another account, active or released
// less than 30 days ago.
func handleTaken(ctx context.Context, q db.Querier, handle string, account ids.ID, now time.Time) (bool, error) {
	var taken bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM handles WHERE handle = $1
		AND (active OR held_until IS NULL OR held_until > $3)
		AND (account_id IS NULL OR account_id <> $2))`, handle, account, now).Scan(&taken)
	return taken, err
}

// HandleHandleCheck is POST /v1/account/handle/check (auth §6.5).
func (s *Service) HandleHandleCheck(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	var req struct {
		Handle string `json:"handle"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	if len(req.Handle) > handles.MaxInput {
		return errBadRequest
	}
	if err := s.hit(ctx, accountKey(sess.Account), limHandleChkMin, limHandleChkDay); err != nil {
		return err
	}
	h, reason := handles.Normalize(req.Handle)
	if reason == "" {
		taken, err := handleTaken(ctx, s.Pool, h, sess.Account, s.now())
		if err != nil {
			return err
		}
		if taken {
			reason = handles.Taken
		}
	}
	if reason != "" {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"status": "unavailable", "reason": reason})
		return nil
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"status": "available"})
	return nil
}

// HandleHandleSet is PUT /v1/account/handle (auth §6.5).
func (s *Service) HandleHandleSet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	var req struct {
		Handle string `json:"handle"`
	}
	if err := body(w, r, &req); err != nil {
		return err
	}
	if len(req.Handle) > handles.MaxInput {
		return errBadRequest
	}
	if err := s.hit(ctx, accountKey(sess.Account), limHandleSet); err != nil {
		return err
	}
	h, reason := handles.Normalize(req.Handle)
	switch reason {
	case "":
	case handles.Reserved:
		return e409("handle_reserved")
	default:
		return e409("handle_invalid").With("reason", reason)
	}
	now := s.now()
	var out *account
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// The first handle counts the account (M20): the counter (lock 1)
		// before the account (3). An account is pending only until its
		// first handle, so a state read before the lock can only be stale
		// towards active, never towards pending.
		var state string
		if err := tx.QueryRow(ctx, `SELECT state FROM accounts WHERE id = $1`, sess.Account).Scan(&state); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		counted := state == "pending_handle"
		if counted {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
				return err
			}
		}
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
		out = a
		if a.Handle != nil && *a.Handle == h {
			return nil // already set: safe to repeat
		}
		if a.State == "active" && a.HandleChangedAt != nil {
			if next := a.HandleChangedAt.Add(handleChangeEvery); now.Before(next) {
				retry := int(next.Sub(now)/time.Second) + 1
				return &httpx.Error{Status: http.StatusConflict, Code: "handle_change_too_soon",
					Message: "one handle change per 7 days", Details: map[string]any{"retry_after_s": retry}}
			}
		}
		// Free an expired hold, then take the handle: its own held handle
		// comes back, anything else live is taken. The primary key settles
		// a race.
		if _, err := tx.Exec(ctx, `DELETE FROM handles WHERE handle = $1 AND NOT active AND held_until <= $2`, h, now); err != nil {
			return err
		}
		if a.Handle != nil {
			if _, err := tx.Exec(ctx, `UPDATE handles SET active = false, held_until = $3 WHERE handle = $1 AND account_id = $2`,
				*a.Handle, a.ID, now.Add(handleHold)); err != nil {
				return err
			}
		}
		tag, err := tx.Exec(ctx, `INSERT INTO handles (handle, account_id, active) VALUES ($1, $2, true)
			ON CONFLICT (handle) DO UPDATE SET active = true, held_until = NULL
			WHERE handles.account_id = $2 AND NOT handles.active`, h, a.ID)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return e409("handle_taken")
		}
		// The first handle activates the account; a later one is a change.
		var changed *time.Time
		if a.State == "active" {
			changed = &now
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET handle = $2, state = 'active', handle_changed_at = coalesce($3, handle_changed_at)
			WHERE id = $1`, a.ID, h, changed); err != nil {
			return err
		}
		if counted && a.State == "pending_handle" {
			if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n + 1`); err != nil {
				return err
			}
		}
		a.Handle, a.State = &h, "active"
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"account": out.json()})
	return nil
}

// putObject writes a deletion-list object with the 3-second timeout
// (operations 6.2). Without a 2xx answer the caller rolls back and answers
// 503 unavailable.
func (s *Service) putObject(ctx context.Context, key string, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, bucketTimeout)
	defer cancel()
	if err := s.Bucket.Put(ctx, key, b); err != nil {
		return errUnavailable
	}
	return nil
}

func removedKey(account ids.ID, tag []byte) string {
	return "removed/" + account.String() + "/" + hex.EncodeToString(tag) + ".json"
}

func (s *Service) putRemoved(ctx context.Context, account ids.ID, tag []byte, now time.Time) error {
	return s.putObject(ctx, removedKey(account, tag), map[string]any{
		"v": 1, "account_id": account, "tag": B64(tag), "at": now.UnixMilli()})
}

// HandleRemoveApple is DELETE /v1/auth/methods/apple.
func (s *Service) HandleRemoveApple(w http.ResponseWriter, r *http.Request) error {
	return s.removeMethod(w, r, nil)
}

// HandleRemovePasskey is DELETE /v1/auth/methods/passkeys/{id}.
func (s *Service) HandleRemovePasskey(w http.ResponseWriter, r *http.Request) error {
	cred, err := b64.DecodeString(r.PathValue("id"))
	if err != nil || len(cred) < 1 || len(cred) > 1023 {
		return errBadRequest
	}
	return s.removeMethod(w, r, cred)
}

// removeMethod removes a sign-in method (auth §5.5): guarded, under the
// account lock, never the last one. The removed/ object is written after
// the grant is consumed and before the row goes.
func (s *Service) removeMethod(w http.ResponseWriter, r *http.Request, credentialID []byte) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	if err := s.hit(ctx, accountKey(sess.Account), limMethodChange); err != nil {
		return err
	}
	now := s.now()
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// The first handle counts the account (M20): the counter (lock 1)
		// before the account (3). An account is pending only until its
		// first handle, so a state read before the lock can only be stale
		// towards active, never towards pending.
		var state string
		if err := tx.QueryRow(ctx, `SELECT state FROM accounts WHERE id = $1`, sess.Account).Scan(&state); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		counted := state == "pending_handle"
		if counted {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
				return err
			}
		}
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
		if err := consumeReauth(ctx, tx, sess.ID, a.ID, now); err != nil {
			return err
		}
		var tag []byte
		var method string
		if credentialID == nil {
			var sub string
			err := tx.QueryRow(ctx, `SELECT sub FROM apple_identities WHERE account_id = $1`, a.ID).Scan(&sub)
			if errors.Is(err, pgx.ErrNoRows) {
				return httpx.ErrNotFound
			}
			if err != nil {
				return err
			}
			tag, method = s.appleTag(sub), "apple"
		} else {
			var rowID int64
			err := tx.QueryRow(ctx, `SELECT id FROM passkeys WHERE account_id = $1 AND credential_id = $2`, a.ID, credentialID).Scan(&rowID)
			if errors.Is(err, pgx.ErrNoRows) {
				return httpx.ErrNotFound
			}
			if err != nil {
				return err
			}
			tag, method = s.passkeyTag(credentialID), passkeyMethod(rowID)
		}
		if n, err := methodCount(ctx, tx, a.ID); err != nil {
			return err
		} else if n <= 1 {
			return e409("last_method")
		}
		if err := s.putRemoved(ctx, a.ID, tag, now); err != nil {
			return err
		}
		if credentialID == nil {
			if err := s.dropAppleIdentity(ctx, tx, a.ID, true, now); err != nil {
				return err
			}
		} else if _, err := tx.Exec(ctx, `DELETE FROM passkeys WHERE account_id = $1 AND credential_id = $2`, a.ID, credentialID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1 WHERE id = $1`, a.ID); err != nil {
			return err
		}
		// The removed method's sessions go with it, except the remover's.
		_, err = s.endSessions(ctx, tx, a.ID, now, `auth_method = $2 AND id <> $3`, method, sess.ID)
		return err
	})
	if err != nil {
		return err
	}
	if s.WakeRevocations != nil {
		s.WakeRevocations()
	}
	noContent(w)
	return nil
}

// dropAppleIdentity deletes the account's Apple identity. With revoke, its
// refresh token is queued for revocation (auth §4.5).
func (s *Service) dropAppleIdentity(ctx context.Context, tx pgx.Tx, account ids.ID, revoke bool, now time.Time) error {
	var sub, clientID string
	var token *string
	err := tx.QueryRow(ctx, `DELETE FROM apple_identities WHERE account_id = $1 RETURNING sub, client_id, refresh_token`, account).Scan(&sub, &clientID, &token)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if revoke && token != nil && *token != "" {
		if _, err := tx.Exec(ctx, `INSERT INTO apple_revocations (sub, client_id, token, state, due_at, created_at)
			VALUES ($1, $2, $3, 'due', $4, $4)`, sub, clientID, *token, now); err != nil {
			return err
		}
	}
	// Tickets and held tokens of this subject die with the identity.
	_, err = tx.Exec(ctx, `DELETE FROM signup_tickets WHERE sub = $1`, sub)
	return err
}
