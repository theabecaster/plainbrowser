package auth

import (
	"bytes"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ratelimit"
)

// The account's own profile (wire §4A, protocol §9A): one sealed blob per
// account. The server never opens it; it checks the size and the version
// byte, and orders writes by revision.
const (
	profileBodyLimit = 256 << 10
	profileBlobMin   = 1 + 16 + 12 + 16 // version, key_id, nonce, tag
	profileBlobMax   = 163840
	profileVersion   = 1
)

var (
	limProfileGet = ratelimit.Rule{Bucket: "profile_get", Limit: 120, Window: time.Hour}
	limProfilePut = ratelimit.Rule{Bucket: "profile_put", Limit: 30, Window: time.Hour}
)

// HandleProfileGet is GET /v1/account/profile. No blob stored answers
// revision 0 and null, never 404 (a 404 is a server without the route).
func (s *Service) HandleProfileGet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	if err := s.hit(ctx, accountKey(sess.Account), limProfileGet); err != nil {
		return err
	}
	var revision int64
	var blob []byte
	var at time.Time
	err = s.Pool.QueryRow(ctx, `SELECT revision, blob, updated_at FROM account_profiles WHERE account_id = $1`,
		sess.Account).Scan(&revision, &blob, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": 0, "blob": nil, "updated_at": nil})
		return nil
	}
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": revision, "blob": B64(blob), "updated_at": at.UnixMilli()})
	return nil
}

// HandleProfilePut is PUT /v1/account/profile: the blob replaces the stored
// one only when base is the current revision. A repeat of the write that
// made the current revision answers it again.
func (s *Service) HandleProfilePut(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Authenticate(ctx, r, NeedAccount)
	if err != nil {
		return err
	}
	var req struct {
		Base *int64 `json:"base"`
		Blob *B64   `json:"blob"`
	}
	raw, err := httpx.ReadBody(w, r, profileBodyLimit)
	if err != nil {
		if err == httpx.ErrTooLarge {
			return err
		}
		return errBadRequest
	}
	if len(raw) == 0 || httpx.DecodeJSON(raw, &req) != nil || req.Base == nil || req.Blob == nil {
		return errBadRequest
	}
	base, blob := *req.Base, []byte(*req.Blob)
	if base < 0 || base > httpx.MaxSafeInt-1 || len(blob) < profileBlobMin || len(blob) > profileBlobMax || blob[0] != profileVersion {
		return errBadRequest
	}
	if err := s.hit(ctx, accountKey(sess.Account), limProfilePut); err != nil {
		return err
	}
	now := s.now()
	var revision int64
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockAccount(ctx, tx, sess.Account)
		if err != nil {
			return err
		}
		if a == nil {
			return errSessionInvalid
		}
		// A ban that committed while this request waited for the lock.
		if a.Banned {
			return errAccountBanned
		}
		if live, err := sessionLive(ctx, tx, sess.ID, now); err != nil {
			return err
		} else if !live {
			return errSessionInvalid
		}
		var current int64
		var stored []byte
		err = tx.QueryRow(ctx, `SELECT revision, blob FROM account_profiles WHERE account_id = $1`, a.ID).Scan(&current, &stored)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if base != current {
			if base+1 == current && bytes.Equal(blob, stored) {
				revision = current // the write that made this revision, repeated
				return nil
			}
			return e409("revision_conflict").With("revision", current)
		}
		revision = current + 1
		if _, err := tx.Exec(ctx, `INSERT INTO account_profiles (account_id, revision, blob, updated_at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (account_id) DO UPDATE SET revision = excluded.revision, blob = excluded.blob, updated_at = excluded.updated_at`,
			a.ID, revision, blob, now); err != nil {
			return err
		}
		if s.ProfileStep != nil {
			return s.ProfileStep(ctx, tx, sess, revision)
		}
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": revision})
	return nil
}
