package devices

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
)

// Invite minting (wire §11; policy: moderation §8).
const (
	inviteUnusedMax  = 3
	inviteWeekMax    = 3
	inviteMinAge     = 7 * 24 * time.Hour
	inviteMintWindow = 7 * 24 * time.Hour
)

var errInviteLimit = httpx.E(http.StatusConflict, "invite_limit", "no invite code can be minted now")

// HandleInviteMint is POST /v1/invites (idem): a member whose account is
// at least 7 days old may hold at most 3 unused, unexpired codes and mint
// 3 in any 7 days. An account in moderators has no limit. The limits are
// counted from the invites rows under auth's account lock.
func (s *Service) HandleInviteMint(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	raw, err := httpx.ReadBody(w, r, httpx.DefaultBodyLimit)
	if err != nil {
		return err
	}
	return s.idempotent(w, r, sess.Account, raw, func(ctx context.Context, tx pgx.Tx) (any, error) {
		now := s.now()
		// Auth's account lock (auth §6.6): a ban and an inviter hold take it.
		if ok, err := auth.LockAccount(ctx, tx, sess.Account); err != nil {
			return nil, err
		} else if !ok {
			return nil, httpx.ErrSessionInvalid
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return nil, err
		}
		var created time.Time
		var hold, banned, moderator bool
		if err := tx.QueryRow(ctx, `SELECT a.created_at, a.invite_hold, a.banned_at IS NOT NULL,
				EXISTS (SELECT 1 FROM moderators m WHERE m.account_id = a.id)
			FROM accounts a WHERE a.id = $1`, sess.Account).Scan(&created, &hold, &banned, &moderator); err != nil {
			return nil, err
		}
		if banned {
			return nil, errAccountBanned
		}
		if hold {
			return nil, errInviteLimit
		}
		if !moderator {
			if now.Sub(created) < inviteMinAge {
				return nil, errInviteLimit
			}
			var unused, week int
			if err := tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE used_at IS NULL AND revoked_at IS NULL AND expires_at > $2),
					count(*) FILTER (WHERE created_at > $3)
				FROM invites WHERE inviter = $1`, sess.Account, now, now.Add(-inviteMintWindow)).Scan(&unused, &week); err != nil {
				return nil, err
			}
			if unused >= inviteUnusedMax || week >= inviteWeekMax {
				return nil, errInviteLimit
			}
		}
		id, code, err := auth.MintInvite(ctx, tx, &sess.Account, now)
		if err != nil {
			return nil, err
		}
		// The code rides in the fragment, as the /join page and the app
		// read it: no server or edge log sees a fragment (share-plain §4).
		return map[string]any{"id": B64(id), "code": code, "url": s.JoinBase + "/join#" + code,
			"expires_at": now.Add(inviteMintWindow).UnixMilli()}, nil
	})
}

// HandleInvites is GET /v1/invites: this account's codes, by id. The code
// itself is returned only when it is minted.
func (s *Service) HandleInvites(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	now := s.now()
	rows, err := s.Pool.Query(ctx, `SELECT id, expires_at, used_at IS NOT NULL FROM invites
		WHERE inviter = $1 AND revoked_at IS NULL ORDER BY created_at, id`, sess.Account)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (map[string]any, error) {
		var id []byte
		var expires time.Time
		var used bool
		err := r.Scan(&id, &expires, &used)
		state := "valid"
		switch {
		case used:
			state = "used"
		case !expires.After(now):
			state = "expired"
		}
		return map[string]any{"id": B64(id), "expires_at": expires.UnixMilli(), "state": state}, err
	})
	if err != nil {
		return err
	}
	if list == nil {
		list = []map[string]any{}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"invites": list})
	return nil
}

// HandleInviteDelete is DELETE /v1/invites/{id}: the minter revokes a
// code. The row stays, so it still counts as minted in its 7 days.
func (s *Service) HandleInviteDelete(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := b64.DecodeString(r.PathValue("id"))
	if err != nil || len(id) != 16 {
		return httpx.ErrNotFound
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if ok, err := auth.LockAccount(ctx, tx, sess.Account); err != nil {
			return err
		} else if !ok {
			return httpx.ErrSessionInvalid
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		var used bool
		err := tx.QueryRow(ctx, `SELECT used_at IS NOT NULL FROM invites WHERE id = $1 AND inviter = $2 FOR UPDATE`, id, sess.Account).Scan(&used)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrNotFound
		}
		if err != nil || used {
			return err // a used code stays as it is
		}
		_, err = tx.Exec(ctx, `UPDATE invites SET revoked_at = coalesce(revoked_at, $2), reserved_until = NULL, reserved_challenge = NULL WHERE id = $1`, id, now)
		return err
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}
