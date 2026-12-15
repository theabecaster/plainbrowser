package auth

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/ratelimit"
)

func deletedKey(account ids.ID) string { return "deleted/" + account.String() + ".json" }

// HandleDelete is POST /v1/account/delete (auth §8).
func (s *Service) HandleDelete(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	hash := bearer(r)
	if hash == nil {
		return errSessionInvalid
	}
	sess, err := s.authenticateHash(ctx, hash, NeedBanOK)
	if err != nil {
		var he *httpx.Error
		if errors.As(err, &he) && he.Code == "session_invalid" {
			// A repeat confirms: a dead token whose hash is in the deletion
			// list deleted its account.
			var done bool
			if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM deletion_list WHERE token_hash = $1)`, hash).Scan(&done); err != nil {
				return err
			}
			if done {
				httpx.WriteJSON(w, http.StatusOK, map[string]any{})
				return nil
			}
		}
		return err
	}
	// The limit counts only deletions that got past the re-check (review
	// N16): a refused or cancelled re-check, the usual first try, never
	// locks Delete. Past it, each attempt reserves one use before the bucket
	// write, in its own committed statement, so a rollback (the bucket, the
	// database) keeps it and concurrent attempts never pass the limit. A
	// deletion that commits leaves no account to limit. The check up front
	// refuses early.
	key := accountKey(sess.Account)
	if err := s.check(ctx, limDelete, key); err != nil {
		return err
	}
	now := s.now()
	reserved := false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockForDelete(ctx, tx, sess.Account)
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
		// Guarded while the account has a method to re-authenticate with. A
		// dev account's only method is its dev sign-in, whose secret is the
		// proof: on the dev server it deletes without a second step.
		if n, err := methodCount(ctx, tx, a.ID); err != nil {
			return err
		} else if dev, err := s.devOnly(ctx, tx, a.ID); err != nil {
			return err
		} else if n > 0 && !dev {
			if err := consumeReauth(ctx, tx, sess.ID, a.ID, now); err != nil {
				return err
			}
		}
		// Once per request: a retried transaction reuses its reservation.
		if !reserved {
			if err := ratelimit.Reserve(context.WithoutCancel(ctx), s.Pool, now, limDelete, key); err != nil {
				return err
			}
			reserved = true
		}
		// Step 0: the list entry, before anything is deleted.
		if err := s.putObject(ctx, deletedKey(a.ID), map[string]any{
			"v": 1, "account_id": a.ID, "at": now.UnixMilli(), "token_hash": B64(hash)}); err != nil {
			return err
		}
		return s.deleteAccountTx(ctx, tx, a, hash, now)
	})
	if err != nil {
		return err
	}
	s.afterDelete()
	httpx.WriteJSON(w, http.StatusOK, map[string]any{})
	return nil
}

// lockForDelete takes the locks of a deletion in auth §6.6's order: the
// account counter (1), then every account row the deletion writes, in
// ascending id order (3): the account itself and the accounts it invited,
// whose invited_by it clears. The set cannot grow in between: invited_by
// is set only at account creation, which waits on the counter.
func lockForDelete(ctx context.Context, tx pgx.Tx, id ids.ID) (*account, error) {
	if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `SELECT id FROM accounts WHERE id = $1 OR invited_by = $1 ORDER BY id FOR UPDATE`, id)
	if err != nil {
		return nil, err
	}
	if _, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID]); err != nil {
		return nil, err
	}
	a, err := lockAccount(ctx, tx, id)
	if err != nil {
		return nil, err
	}
	// The deletion deletes the account's decisions, which writes the
	// revision floor: its lock after the accounts rows, before anything
	// else (modevents' order, after 2).
	return a, modevents.LockFloor(ctx, tx)
}

func (s *Service) afterDelete() {
	if s.WakeRevocations != nil {
		s.WakeRevocations()
	}
	if s.WakeDeletes != nil {
		s.WakeDeletes()
	}
}

// deleteAccountTx is auth §8 steps 1 to 6. The caller holds the account
// counter and the account row FOR UPDATE and has written the deleted/
// object. tokenHash is nil for a deletion no session asked for.
func (s *Service) deleteAccountTx(ctx context.Context, tx pgx.Tx, a *account, tokenHash []byte, now time.Time) error {
	// 1. Moderation's preservation, before any identity row goes.
	tags, subs, err := s.methodTags(ctx, tx, a.ID)
	if err != nil {
		return err
	}
	var handleTag []byte
	if a.Handle != nil {
		handleTag = s.HandleTag(*a.Handle)
	}
	if err := s.Hooks.PreserveForReports(ctx, tx, a.ID, tags, handleTag, now); err != nil {
		return err
	}
	// 2. Apple identities: queue the refresh token, delete the identity.
	if err := s.dropAppleIdentity(ctx, tx, a.ID, true, now); err != nil {
		return err
	}
	for _, sub := range subs {
		if _, err := tx.Exec(ctx, `DELETE FROM signup_tickets WHERE sub = $1`, sub); err != nil {
			return err
		}
	}
	// 3. Passkeys, sessions (with their NOTIFY, challenges and nonces),
	// unused invites and their reservations, and the inviter links.
	if _, err := tx.Exec(ctx, `DELETE FROM passkeys WHERE account_id = $1`, a.ID); err != nil {
		return err
	}
	// The email address: kept only to sign in. A code still out is left to expire (at most 10
	// minutes): deleting it here would take its row lock after the account's, the reverse of
	// email/finish's order.
	if _, err := tx.Exec(ctx, `DELETE FROM email_identities WHERE account_id = $1`, a.ID); err != nil {
		return err
	}
	// The account's own profile blob (wire §4A).
	if _, err := tx.Exec(ctx, `DELETE FROM account_profiles WHERE account_id = $1`, a.ID); err != nil {
		return err
	}
	rows, err := tx.Query(ctx, `DELETE FROM sessions WHERE account_id = $1 RETURNING id, token_hash`, a.ID)
	if err != nil {
		return err
	}
	type ended struct {
		id   ids.ID
		hash []byte
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (ended, error) {
		var e ended
		return e, r.Scan(&e.id, &e.hash)
	})
	if err != nil {
		return err
	}
	sessions := make([]ids.ID, 0, len(list))
	hashes := make([][]byte, 0, len(list))
	for _, e := range list {
		sessions = append(sessions, e.id)
		hashes = append(hashes, e.hash)
	}
	// Every phone still signed in learns that the account is gone and
	// erases what it holds (auth §7.6, review M14).
	if err := recordEnded(ctx, tx, hashes, nil, EndDeleted, nil, now); err != nil {
		return err
	}
	// A phone another phone signed out earlier ("Sign in again") still holds
	// its old token: its next check learns of the deletion too (review N15).
	if err := endedAccountDeleted(ctx, tx, a.ID, now); err != nil {
		return err
	}
	for _, id := range sessions {
		if _, err := tx.Exec(ctx, `DELETE FROM auth_challenges WHERE session_id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', $1)`, id.String()); err != nil {
			return err
		}
	}
	// Its invites go, used ones too, and an invite it used forgets it: no
	// row links it to the people it invited or who invited it.
	if _, err := tx.Exec(ctx, `DELETE FROM invites WHERE inviter = $1`, a.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE invites SET used_by = NULL WHERE used_by = $1`, a.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE accounts SET invited_by = NULL WHERE invited_by = $1`, a.ID); err != nil {
		return err
	}
	// 4. The handle is held, unlinked: for good if banned, else 30 days.
	// Handles the account itself was still holding are freed on schedule.
	var hold *time.Time
	if !a.Banned {
		t := now.Add(handleHold)
		hold = &t
	}
	if _, err := tx.Exec(ctx, `UPDATE handles SET account_id = NULL, held_until = CASE WHEN active THEN $2 ELSE held_until END, active = false
		WHERE account_id = $1`, a.ID, hold); err != nil {
		return err
	}
	// 5. Operations' DeleteAccountData, then the deletion_list row.
	if err := s.Hooks.DeleteAccountData(ctx, tx, a.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM rate_counters WHERE account_id = $1`, a.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO deletion_list (account_id, deleted_at, token_hash) VALUES ($1, $2, $3)
		ON CONFLICT (account_id) DO NOTHING`, a.ID, now, tokenHash); err != nil {
		return err
	}
	// 6. The account row; the counter (already locked) drops by one.
	if _, err := tx.Exec(ctx, `DELETE FROM accounts WHERE id = $1`, a.ID); err != nil {
		return err
	}
	// Its moderation decisions and appeals go (design §9): a waiting appeal
	// ends unanswered. The ban record (tombstones, sanctions, the banned/
	// object) stays. After the row: a reporter's entry being written holds
	// the row (FOR KEY SHARE) until it commits, so this sees it.
	if err := modevents.DeleteAccount(ctx, tx, a.ID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n - 1`); err != nil {
		return err
	}
	// Last, its lock the deletion's last: the log's comment and appeal rows
	// no longer name the account, one written beside this one included.
	return modevents.ClearAccountLog(ctx, tx, a.ID)
}

// DeleteWithoutSession deletes an account no session asked to delete:
// Apple's account-delete notice, the 30-day pending_handle expiry and the
// reconcile. With writeObject it writes the deleted/ object first; the
// reconcile passes false because the object already exists. tokenHash is
// the hash from the object, if any.
func (s *Service) DeleteWithoutSession(ctx context.Context, id ids.ID, writeObject bool, tokenHash []byte, onlyIf func(*account) bool) error {
	now := s.now()
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockForDelete(ctx, tx, id)
		if err != nil || a == nil {
			return err
		}
		if onlyIf != nil && !onlyIf(a) {
			return nil
		}
		if writeObject {
			if err := s.putObject(ctx, deletedKey(a.ID), map[string]any{
				"v": 1, "account_id": a.ID, "at": now.UnixMilli(), "token_hash": nil}); err != nil {
				return err
			}
		}
		return s.deleteAccountTx(ctx, tx, a, tokenHash, now)
	})
	if err == nil {
		s.afterDelete()
	}
	return err
}
