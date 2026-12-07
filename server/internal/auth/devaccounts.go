package auth

import (
	"crypto/subtle"
	"net/http"
	"strings"
	"time"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Dev accounts: list and delete real accounts, and release a deleted one's held username, on the dev server, so the
// owner can test sign-up from a clean slate (owner, 2026-12-05: "clear my
// account ... I want to be able to properly test it"). Served under the same
// condition as dev sign-in (the dev environment with its secret); prod never
// registers it. The test friends (dev: subs) are never listed or deleted.

type devAccountsRequest struct {
	Secret string `json:"secret"`
	Action string `json:"action"` // "list", "delete" or "release"
	ID     string `json:"id"`
	Handle string `json:"handle"`
}

type devAccount struct {
	ID        ids.ID    `json:"id"`
	CreatedAt time.Time `json:"created_at"`
	State     string    `json:"state"`
	Handle    *string   `json:"handle"`
	Methods   []string  `json:"methods"`
}

// HandleDevAccounts is POST /v1/dev/accounts.
func (s *Service) HandleDevAccounts(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	if !s.DevAuthEnabled() {
		return httpx.ErrNotFound
	}
	var req devAccountsRequest
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	if subtle.ConstantTimeCompare([]byte(req.Secret), []byte(s.Cfg.DevAuthSecret)) != 1 {
		s.finishFailed(ctx, r)
		return httpx.ErrNotFound
	}
	w.Header().Set("Cache-Control", "no-store")
	switch req.Action {
	case "list":
		rows, err := s.Pool.Query(ctx, `
			SELECT a.id, a.created_at, a.state, a.handle,
			       (ap.sub IS NOT NULL), (e.account_id IS NOT NULL), coalesce(ap.sub LIKE 'dev:%', false)
			FROM accounts a
			LEFT JOIN apple_identities ap ON ap.account_id = a.id
			LEFT JOIN email_identities e ON e.account_id = a.id
			ORDER BY a.created_at DESC LIMIT 50`)
		if err != nil {
			return err
		}
		defer rows.Close()
		out := []devAccount{}
		for rows.Next() {
			var a devAccount
			var apple, email, dev bool
			if err := rows.Scan(&a.ID, &a.CreatedAt, &a.State, &a.Handle, &apple, &email, &dev); err != nil {
				return err
			}
			if dev {
				continue
			}
			a.Methods = []string{}
			if apple {
				a.Methods = append(a.Methods, "apple")
			}
			if email {
				a.Methods = append(a.Methods, "email")
			}
			out = append(out, a)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"accounts": out})
		return nil
	case "delete":
		id, err := ids.Parse(req.ID)
		if err != nil {
			return errBadRequest
		}
		var sub *string
		_ = s.Pool.QueryRow(ctx, `SELECT sub FROM apple_identities WHERE account_id = $1`, id).Scan(&sub)
		if sub != nil && strings.HasPrefix(*sub, "dev:") {
			return errBadRequest // the test friends stay
		}
		if err := s.DeleteWithoutSession(ctx, id, true, nil, nil); err != nil {
			return err
		}
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"deleted": id})
		return nil
	case "release":
		// A deleted account's username is held so nobody can take it over (auth §6.5). On dev
		// that hold is only in the way of a clean sign-up test: free a held, unlinked one.
		handle := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(req.Handle), "@"))
		if handle == "" {
			return errBadRequest
		}
		tag, err := s.Pool.Exec(ctx, `DELETE FROM handles WHERE handle = $1 AND NOT active AND account_id IS NULL`, handle)
		if err != nil {
			return err
		}
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"released": tag.RowsAffected() == 1})
		return nil
	default:
		return errBadRequest
	}
}
