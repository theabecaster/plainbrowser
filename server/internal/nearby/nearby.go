// Package nearby is People Nearby (docs/research/nearby.md, wire §8A): a
// phone with the Passport's nearby view open broadcasts a random token over
// Wi-Fi (Bonjour) and publishes SHA-256 of it here with a sealed card. A phone that
// hears the token and is itself on the view asks for its owner.
//
// What the server learns is kept small: a token's hash, which account holds
// it for ten minutes, and a card it can't open (the key comes from the token,
// which never reaches the server). No resolution is stored or logged.
package nearby

import (
	"context"
	"encoding/base64"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

const (
	// Life is how long a published token resolves: the app rotates it every
	// few minutes, so a token heard once stops working soon after.
	Life = 10 * time.Minute
	// Keep is how long a row stays after it expired or ended, so its id
	// can't be published again by someone who heard the token.
	Keep = time.Hour
	// IDLen is SHA-256's size.
	IDLen = 32
	// CardMax bounds the sealed card: a name of 64 characters, a handle,
	// a fingerprint, the nonce and the tag fit with room.
	CardMax = 512
	// ResolveMax is the most ids one resolve asks for.
	ResolveMax = 16
	// PublishLimit is publishes an hour per account: one every 4 minutes
	// while the view is open, opened and closed many times.
	PublishLimit = 60
	// ResolveLimit is ids resolved an hour per account: a crowded room for
	// an hour, bounded against walking a list of heard tokens.
	ResolveLimit = 600
)

var b64 = base64.RawURLEncoding

// Service holds the nearby endpoints.
type Service struct {
	Pool  *pgxpool.Pool
	Clock clock.Clock
	Auth  *auth.Service
}

func (s *Service) now() time.Time { return s.Clock.Now() }

// guard takes the account's account_guard row, which ratelimit.Count needs.
func guard(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account)
	return err
}

func decode(s string, min, max int) ([]byte, bool) {
	raw, err := b64.DecodeString(s)
	if err != nil || len(raw) < min || len(raw) > max || b64.EncodeToString(raw) != s {
		return nil, false
	}
	return raw, true
}

// HandlePublish is PUT /v1/nearby: {"id", "card"}, both base64url. The id
// is the caller's for Life; an id another account holds, or held within
// Keep, is 409 exists. A repeat of the caller's own id renews it.
func (s *Service) HandlePublish(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var body struct {
		ID   string `json:"id"`
		Card string `json:"card"`
	}
	if err := httpx.Body(w, r, 4096, &body); err != nil {
		return err
	}
	id, ok := decode(body.ID, IDLen, IDLen)
	if !ok {
		return httpx.ErrMalformed
	}
	card, ok := decode(body.Card, 1, CardMax)
	if !ok {
		return httpx.ErrMalformed
	}
	now := s.now()
	expires := now.Add(Life)
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := guard(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "nearby_publish", PublishLimit, 1, ratelimit.Hour); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO nearby_presence (id, account_id, card, expires_at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (id) DO UPDATE SET card = EXCLUDED.card, expires_at = EXCLUDED.expires_at
			WHERE nearby_presence.account_id = EXCLUDED.account_id AND NOT nearby_presence.ended
				AND nearby_presence.expires_at > $5`,
			id, sess.Account, card, expires, now)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return httpx.E(http.StatusConflict, "exists", "id taken")
		}
		// One live token per account: an older one stops resolving now.
		_, err = tx.Exec(ctx, `UPDATE nearby_presence SET ended = true WHERE account_id = $1 AND id <> $2 AND NOT ended`, sess.Account, id)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"expires_at": expires.UnixMilli()})
	return nil
}

// HandleEnd is DELETE /v1/nearby/{id}: the view closed, or the id was never
// advertised. Only that id of the caller's ends, so a late end from an earlier
// session never ends a newer one. The row stays, ended, until the sweep. An id
// that is not the caller's changes nothing (still 204: nothing is learned).
func (s *Service) HandleEnd(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, ok := decode(r.PathValue("id"), IDLen, IDLen)
	if !ok {
		return httpx.ErrMalformed
	}
	if _, err := s.Pool.Exec(ctx, `UPDATE nearby_presence SET ended = true WHERE id = $1 AND account_id = $2 AND NOT ended`, id, sess.Account); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// HandleResolve is POST /v1/nearby/resolve: {"ids": [...]}, at most
// ResolveMax. Only a caller that is on the view itself (a live row) gets
// answers: anyone else is 403 not_allowed. An id answers only while live,
// for an account with an active handle, that is not the caller and that
// neither blocked the other. Unknown ids are left out, never named.
func (s *Service) HandleResolve(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var body struct {
		IDs []string `json:"ids"`
	}
	if err := httpx.Body(w, r, 4096, &body); err != nil {
		return err
	}
	if len(body.IDs) == 0 || len(body.IDs) > ResolveMax {
		return httpx.ErrMalformed
	}
	wanted := make([][]byte, 0, len(body.IDs))
	seen := map[string]bool{}
	for _, s := range body.IDs {
		id, ok := decode(s, IDLen, IDLen)
		if !ok {
			return httpx.ErrMalformed
		}
		if !seen[s] {
			seen[s] = true
			wanted = append(wanted, id)
		}
	}
	type person struct {
		ID      string `json:"id"`
		Account ids.ID `json:"account_id"`
		Handle  string `json:"handle"`
		Card    string `json:"card"`
	}
	people := []person{}
	now := s.now()
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		people = people[:0]
		if err := guard(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "nearby_resolve", ResolveLimit, len(wanted), ratelimit.Hour); err != nil {
			return err
		}
		var visible bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM nearby_presence WHERE account_id = $1 AND NOT ended AND expires_at > $2)`,
			sess.Account, now).Scan(&visible); err != nil {
			return err
		}
		if !visible {
			return httpx.E(http.StatusForbidden, "not_allowed", "not on the nearby view")
		}
		rows, err := tx.Query(ctx, `SELECT p.id, p.account_id, h.handle, p.card
			FROM nearby_presence p
			JOIN accounts a ON a.id = p.account_id
			JOIN handles h ON h.account_id = p.account_id AND h.active
			WHERE p.id = ANY($1) AND NOT p.ended AND p.expires_at > $2 AND p.account_id <> $3
				AND a.state = 'active' AND a.banned_at IS NULL
				AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.blocker = $3 AND b.blocked = p.account_id)
					OR (b.blocker = p.account_id AND b.blocked = $3))
			ORDER BY p.id`, wanted, now, sess.Account)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, card []byte
			var p person
			if err := rows.Scan(&id, &p.Account, &p.Handle, &card); err != nil {
				return err
			}
			p.ID, p.Card = b64.EncodeToString(id), b64.EncodeToString(card)
			people = append(people, p)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"people": people})
	return nil
}

// Expire sweeps rows that expired or ended over Keep ago.
func (s *Service) Expire(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM nearby_presence WHERE expires_at < $1`, s.now().Add(-Keep))
	return err
}
