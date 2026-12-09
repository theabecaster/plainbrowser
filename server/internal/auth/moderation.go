package auth

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The ban and its lifting (moderation 7.1, 7.6). They are owner commands:
// plain-server calls them, never a request.

// ErrNothingToBan: the account is deleted and left no pending case.
var ErrNothingToBan = errors.New("nothing is left to ban: the account is deleted and has no pending case")

func bannedKey(account ids.ID) string { return "banned/" + account.String() + ".json" }

// BannedObject is the deletion-list object of a ban (operations 6.1).
type BannedObject struct {
	V         int    `json:"v"`
	AccountID ids.ID `json:"account_id"`
	At        int64  `json:"at"`
	Rule      int    `json:"rule"`
	Handle    string `json:"handle"`
	// HandleTag replaces Handle for an account banned after it deleted
	// itself: its pending case kept only the handle's keyed hash.
	HandleTag B64   `json:"handle_tag,omitempty"`
	Tags      []B64 `json:"tags"`
}

// lockForSanction takes 7.1's locks: the accounts rows of the account and
// of its inviter in ascending id order, then the account's pending case,
// then its account_guard, all FOR UPDATE.
func lockForSanction(ctx context.Context, tx pgx.Tx, id ids.ID) (a *account, inviter *ids.ID, caseTags [][]byte, caseHandle *string, caseHandleTag []byte, hasCase bool, err error) {
	// The inviter is read first without a lock, then both rows are locked
	// in id order and the inviter is checked again.
	for {
		var by *ids.ID
		err = tx.QueryRow(ctx, `SELECT invited_by FROM accounts WHERE id = $1`, id).Scan(&by)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return nil, nil, nil, nil, nil, false, err
		}
		rows := []ids.ID{id}
		if by != nil {
			rows = append(rows, *by)
		}
		sort.Slice(rows, func(i, j int) bool { return string(rows[i][:]) < string(rows[j][:]) })
		if _, err = tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = ANY($1) ORDER BY id FOR UPDATE`, rows); err != nil {
			return nil, nil, nil, nil, nil, false, err
		}
		var again *ids.ID
		err = tx.QueryRow(ctx, `SELECT invited_by FROM accounts WHERE id = $1`, id).Scan(&again)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return nil, nil, nil, nil, nil, false, err
		}
		if (again == nil) == (by == nil) && (by == nil || *again == *by) {
			inviter = by
			break
		}
	}
	if a, err = lockAccount(ctx, tx, id); err != nil {
		return nil, nil, nil, nil, nil, false, err
	}
	err = tx.QueryRow(ctx, `SELECT tags, handle, handle_tag FROM pending_cases WHERE account_id = $1 FOR UPDATE`, id).Scan(&caseTags, &caseHandle, &caseHandleTag)
	switch {
	case err == nil:
		hasCase = true
	case !errors.Is(err, pgx.ErrNoRows):
		return nil, nil, nil, nil, nil, false, err
	}
	if _, err = tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, id); err != nil {
		return nil, nil, nil, nil, nil, false, err
	}
	return a, inviter, caseTags, caseHandle, caseHandleTag, hasCase, nil
}

// Ban bans an account (moderation 7.1) in one transaction. It is
// idempotent: the object is the decision, and a rerun after a lost result
// answers "already banned". report is the report the ban rests on, or nil.
func (s *Service) Ban(ctx context.Context, id ids.ID, rule int, report *ids.ID) (string, error) {
	// docs/terms.md's rules: 1 to 9 everywhere, 10 and 11 in Site Comments.
	if rule < 1 || rule > 11 {
		return "", errors.New("the rule is 1 to 11")
	}
	result := "banned"
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		result = "banned"
		a, inviter, caseTags, caseHandle, caseHandleTag, hasCase, err := lockForSanction(ctx, tx, id)
		if err != nil {
			return err
		}
		// 2. The tombstone tags, under those locks.
		var tags [][]byte
		var handleTag []byte
		handle := ""
		switch {
		case a != nil:
			if tags, _, err = s.methodTags(ctx, tx, id); err != nil {
				return err
			}
			if a.Handle != nil {
				handle = *a.Handle
			}
			if a.Banned {
				result = "already banned"
			}
		case hasCase:
			tags = caseTags
			handleTag = caseHandleTag
			if caseHandle != nil && handleTag == nil {
				// A case the previous build wrote during a deploy: hashed now.
				handleTag = s.HandleTag(*caseHandle)
			}
		default:
			// Deleted, no pending case: banned before, or nothing to ban.
			var stones int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE account_id = $1`, id).Scan(&stones); err != nil {
				return err
			}
			if stones == 0 {
				return ErrNothingToBan
			}
			gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			defer cancel()
			if _, err := s.Bucket.Get(gctx, bannedKey(id)); err != nil {
				if errors.Is(err, bucket.ErrNotFound) {
					return ErrNothingToBan
				}
				return fmt.Errorf("the bucket did not answer; run status: %w", err)
			}
			result = "already banned"
			return nil
		}
		// 3. The deletion-list object, before the database changes.
		obj := BannedObject{V: 1, AccountID: id, At: now.UnixMilli(), Rule: rule, Handle: handle, HandleTag: handleTag, Tags: []B64{}}
		for _, t := range tags {
			obj.Tags = append(obj.Tags, t)
		}
		if err := s.putObject(ctx, bannedKey(id), obj); err != nil {
			return errors.New("the bucket did not confirm the write; nothing changed in the database. The write may have landed: run status")
		}
		// 4. The ban.
		for _, t := range tags {
			if _, err := tx.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (tag) DO NOTHING`, t, id, now); err != nil {
				return err
			}
		}
		if a != nil {
			if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = coalesce(banned_at, $2), ban_rule = $3, auth_version = auth_version + 1,
				invite_hold = true WHERE id = $1`, id, now, rule); err != nil {
				return err
			}
			if inviter != nil {
				if _, err := tx.Exec(ctx, `UPDATE accounts SET invite_hold = true WHERE id = $1`, *inviter); err != nil {
					return err
				}
			}
			if _, err := tx.Exec(ctx, `DELETE FROM push_jobs WHERE account_id = $1`, id); err != nil {
				return err
			}
			// Plain Team never greets a banned account (team.go).
			if err := CancelTeamGreeting(ctx, tx, s.Cfg.TeamAccount, id, now); err != nil {
				return err
			}
			// Its open streams close (auth §7.3).
			if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', id::text) FROM sessions WHERE account_id = $1`, id); err != nil {
				return err
			}
		}
		if s.BanStep != nil {
			if err := s.BanStep(ctx, tx, id, a != nil && a.Banned); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM pending_cases WHERE account_id = $1`, id); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', $2, $3, $4)`, id, rule, report, now)
		return err
	})
	return result, err
}

// Unban lifts a ban (moderation 7.6): the object goes first, then the
// database. It works for a deleted account too (only tombstones exist).
// The inviter's hold is not cleared.
func (s *Service) Unban(ctx context.Context, id ids.ID) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		a, _, _, _, _, _, err := lockForSanction(ctx, tx, id)
		if err != nil {
			return err
		}
		if s.UnbanStep != nil && a != nil && a.Banned {
			if err := s.UnbanStep(ctx, tx, id); err != nil {
				return err
			}
		}
		dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
		defer cancel()
		if err := s.Bucket.Delete(dctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
			return errors.New("the bucket did not confirm; nothing changed")
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, id); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, id, now)
		return err
	})
}

// ApplyBanObject makes the database equal to one banned/ object (the
// restore step, operations 7.4 step 2), inside the caller's transaction.
func (s *Service) ApplyBanObject(ctx context.Context, tx pgx.Tx, obj BannedObject, now time.Time) error {
	var was *time.Time
	var inviter *ids.ID
	err := tx.QueryRow(ctx, `SELECT banned_at, invited_by FROM accounts WHERE id = $1 FOR UPDATE`, obj.AccountID).Scan(&was, &inviter)
	exists := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	if exists {
		if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = coalesce(banned_at, $2), ban_rule = $3 WHERE id = $1`,
			obj.AccountID, time.UnixMilli(obj.At), obj.Rule); err != nil {
			return err
		}
		if was == nil {
			// It was not banned at the restore point: the rest of 7.1's step 4.
			if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1, invite_hold = true WHERE id = $1`, obj.AccountID); err != nil {
				return err
			}
			if inviter != nil {
				if _, err := tx.Exec(ctx, `UPDATE accounts SET invite_hold = true WHERE id = $1`, *inviter); err != nil {
					return err
				}
			}
			if _, err := tx.Exec(ctx, `DELETE FROM pending_cases WHERE account_id = $1`, obj.AccountID); err != nil {
				return err
			}
			if err := CancelTeamGreeting(ctx, tx, s.Cfg.TeamAccount, obj.AccountID, now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', $2, $3)`, obj.AccountID, obj.Rule, now); err != nil {
				return err
			}
		}
	}
	// The tombstones of that account become exactly the object's tags.
	if _, err := tx.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, obj.AccountID); err != nil {
		return err
	}
	for _, t := range obj.Tags {
		if _, err := tx.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (tag) DO UPDATE SET account_id = $2`,
			[]byte(t), obj.AccountID, now); err != nil {
			return err
		}
	}
	return nil
}
