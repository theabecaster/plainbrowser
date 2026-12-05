package auth

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// HandleAppleNotice is POST /v1/auth/apple/notifications (auth §4.6): 200
// for any verified payload, 400 for one that fails verification.
func (s *Service) HandleAppleNotice(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	if err := s.hit(ctx, s.addrKey(r), limAppleNotices); err != nil {
		return err
	}
	raw, err := httpx.ReadBody(w, r, apple.MaxNotice)
	if err != nil {
		if err == httpx.ErrTooLarge {
			return err
		}
		return errBadRequest
	}
	var req struct {
		Payload string `json:"payload"`
	}
	if httpx.DecodeJSON(raw, &req) != nil || req.Payload == "" {
		return errBadRequest
	}
	n, err := apple.VerifyNotice(ctx, s.Keys, req.Payload, s.Cfg.AppleAudiences, s.now())
	if err != nil {
		if err == apple.ErrUnavailable {
			return errAppleUnavailable() // Apple retries
		}
		return errBadRequest
	}
	if err := s.applyNotice(ctx, n); err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{})
	return nil
}

// applyNotice applies one event under the account lock, with its jti in
// the same transaction: a seen jti does nothing, and a crash before commit
// leaves it unseen so Apple's retry applies it.
func (s *Service) applyNotice(ctx context.Context, n *apple.Notice) error {
	now := s.now()
	deleted := false
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		deleted = false
		isDelete := n.Type == "account-delete" || n.Type == "account-deleted"
		var accountID ids.ID
		err := tx.QueryRow(ctx, `SELECT account_id FROM apple_identities WHERE sub = $1`, n.Sub).Scan(&accountID)
		known := err == nil
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		var a *account
		var authorizedAt time.Time
		if known {
			// A delete may remove the account: it takes a deletion's lock
			// set (the counter first, auth §6.6).
			if isDelete {
				a, err = lockForDelete(ctx, tx, accountID)
			} else {
				a, err = lockAccount(ctx, tx, accountID)
			}
			if err != nil {
				return err
			}
			if a != nil {
				err = tx.QueryRow(ctx, `SELECT authorized_at FROM apple_identities WHERE account_id = $1 AND sub = $2`, accountID, n.Sub).Scan(&authorizedAt)
				if errors.Is(err, pgx.ErrNoRows) {
					a = nil
				} else if err != nil {
					return err
				}
			}
		}
		tag, err := tx.Exec(ctx, `INSERT INTO apple_notice_ids (jti, seen_at) VALUES ($1, $2) ON CONFLICT DO NOTHING`, n.JTI, now)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 || a == nil {
			return nil // a replay, or a sub this service does not know
		}
		// An event older than the identity's last authorization is stale:
		// an old consent-revoked cannot undo a later sign-in. Both times
		// are Apple's.
		if n.EventTime.Before(authorizedAt) {
			return nil
		}
		if n.Type != "consent-revoked" && !isDelete {
			return nil // email-disabled, email-enabled, unknown types
		}
		if isDelete {
			// A method removal: its removed/ object first. If Apple is the
			// account's only method nothing can ever sign in again, so the
			// account goes too: its deleted/ object is written now as well,
			// before anything is deleted, and the deletion runs while the
			// identity still exists, so moderation's preservation gets its
			// tag (auth §8 steps 0 and 1).
			if err := s.putRemoved(ctx, a.ID, s.appleTag(n.Sub), now); err != nil {
				return err
			}
			methods, err := methodCount(ctx, tx, a.ID)
			if err != nil {
				return err
			}
			if methods <= 1 {
				if err := s.putObject(ctx, deletedKey(a.ID), map[string]any{
					"v": 1, "account_id": a.ID, "at": now.UnixMilli(), "token_hash": nil}); err != nil {
					return err
				}
				// Apple already ended the authorization: nothing to revoke.
				if _, err := tx.Exec(ctx, `UPDATE apple_identities SET refresh_token = NULL WHERE account_id = $1`, a.ID); err != nil {
					return err
				}
				deleted = true
				return s.deleteAccountTx(ctx, tx, a, nil, now)
			}
			if err := s.dropAppleIdentity(ctx, tx, a.ID, false, now); err != nil {
				return err
			}
		} else if _, err := tx.Exec(ctx, `UPDATE apple_identities SET refresh_token = NULL WHERE account_id = $1`, a.ID); err != nil {
			// consent-revoked: Apple revoked the refresh token already.
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1 WHERE id = $1`, a.ID); err != nil {
			return err
		}
		_, err = s.endSessions(ctx, tx, a.ID, now, `auth_method = 'apple'`)
		return err
	})
	if err == nil && deleted {
		s.afterDelete()
	}
	return err
}
