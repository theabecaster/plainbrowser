package auth

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The restore step's parts that auth owns (operations 7.4 steps 2 to 5).
// The deletion list is read from the bucket first; the database is then
// made equal to it inside the restore transaction.

// DeletionList is the deletion list as read from the bucket.
type DeletionList struct {
	Banned  []BannedObject
	Deleted []DeletedObject
	Removed []RemovedObject
}

// DeletedObject is a deleted/ object.
type DeletedObject struct {
	AccountID ids.ID `json:"account_id"`
	TokenHash *B64   `json:"token_hash"`
}

// RemovedObject is a removed/ object, from its key.
type RemovedObject struct {
	AccountID ids.ID
	Tag       []byte
}

// ReadDeletionList lists banned/, deleted/ and removed/ and reads the
// objects whose bodies the restore needs. Any failure fails the restore.
func (s *Service) ReadDeletionList(ctx context.Context) (*DeletionList, error) {
	out := &DeletionList{}
	objects, err := s.Bucket.List(ctx, "banned/")
	if err != nil {
		return nil, err
	}
	for _, o := range objects {
		raw, err := s.Bucket.Get(ctx, o.Key)
		if err != nil {
			return nil, err
		}
		var obj BannedObject
		if err := json.Unmarshal(raw, &obj); err != nil || bannedKey(obj.AccountID) != o.Key {
			return nil, fmt.Errorf("auth: banned object %q does not parse", o.Key)
		}
		out.Banned = append(out.Banned, obj)
	}
	if objects, err = s.Bucket.List(ctx, "deleted/"); err != nil {
		return nil, err
	}
	for _, o := range objects {
		raw, err := s.Bucket.Get(ctx, o.Key)
		if err != nil {
			return nil, err
		}
		var obj DeletedObject
		if err := json.Unmarshal(raw, &obj); err != nil || deletedKey(obj.AccountID) != o.Key {
			return nil, fmt.Errorf("auth: deleted object %q does not parse", o.Key)
		}
		out.Deleted = append(out.Deleted, obj)
	}
	if objects, err = s.Bucket.List(ctx, "removed/"); err != nil {
		return nil, err
	}
	for _, o := range objects {
		id, tag, ok := removedParts(o.Key)
		if !ok {
			if strings.HasSuffix(o.Key, ".json") {
				return nil, fmt.Errorf("auth: removed object %q does not parse", o.Key)
			}
			continue
		}
		out.Removed = append(out.Removed, RemovedObject{AccountID: id, Tag: tag})
	}
	return out, nil
}

// RestoreIdentities runs operations 7.4 steps 2 to 5 inside the restore
// transaction: bans, deletions, removed sign-in methods, then every
// session and single-use value goes.
func (s *Service) RestoreIdentities(ctx context.Context, tx pgx.Tx, list *DeletionList, now time.Time) error {
	// 2. Bans. The objects are the truth.
	keep := make([]ids.ID, 0, len(list.Banned))
	for _, obj := range list.Banned {
		if err := s.ApplyBanObject(ctx, tx, obj, now); err != nil {
			return err
		}
		keep = append(keep, obj.AccountID)
	}
	// Every ban and tombstone with no object is cleared: an unban made
	// after the restore point.
	if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE banned_at IS NOT NULL AND NOT (id = ANY($1))`, keep); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM tombstones WHERE NOT (account_id = ANY($1))`, keep); err != nil {
		return err
	}
	// 3. Deletions.
	remove := func(id ids.ID, tokenHash []byte) error {
		a, err := lockForDelete(ctx, tx, id)
		if err != nil || a == nil {
			return err
		}
		return s.deleteAccountTx(ctx, tx, a, tokenHash, now)
	}
	for _, obj := range list.Deleted {
		var hash []byte
		if obj.TokenHash != nil {
			hash = *obj.TokenHash
		}
		if err := remove(obj.AccountID, hash); err != nil {
			return err
		}
		// Every object gets its row, also one whose account this database
		// never had, so a repeat of Delete Account still confirms.
		if _, err := tx.Exec(ctx, `INSERT INTO deletion_list (account_id, deleted_at, token_hash) VALUES ($1, $2, $3)
			ON CONFLICT (account_id) DO UPDATE SET token_hash = $3`, obj.AccountID, now, hash); err != nil {
			return err
		}
	}
	// The moderation decisions follow the restored accounts and bans
	// (design §6): missing ban decisions are added, decisions of bans
	// lifted after the restore point are reversed, those of accounts that
	// are gone go.
	if _, err := modevents.Backfill(ctx, tx, now); err != nil {
		return err
	}
	// 4. Removed sign-in methods.
	for _, obj := range list.Removed {
		var sub string
		err := tx.QueryRow(ctx, `SELECT sub FROM apple_identities WHERE account_id = $1`, obj.AccountID).Scan(&sub)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		changed := false
		if err == nil && bytes.Equal(s.appleTag(sub), obj.Tag) {
			if err := s.dropAppleIdentity(ctx, tx, obj.AccountID, true, now); err != nil {
				return err
			}
			changed = true
		}
		rows, err := tx.Query(ctx, `SELECT id, credential_id FROM passkeys WHERE account_id = $1`, obj.AccountID)
		if err != nil {
			return err
		}
		type key struct {
			id   int64
			cred []byte
		}
		keys, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (key, error) {
			var k key
			return k, r.Scan(&k.id, &k.cred)
		})
		if err != nil {
			return err
		}
		var email string
		err = tx.QueryRow(ctx, `SELECT email FROM email_identities WHERE account_id = $1`, obj.AccountID).Scan(&email)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if err == nil && bytes.Equal(s.emailTag(email), obj.Tag) {
			if _, err := tx.Exec(ctx, `DELETE FROM email_identities WHERE account_id = $1`, obj.AccountID); err != nil {
				return err
			}
			changed = true
		}
		for _, k := range keys {
			if bytes.Equal(s.passkeyTag(k.cred), obj.Tag) {
				if _, err := tx.Exec(ctx, `DELETE FROM passkeys WHERE id = $1`, k.id); err != nil {
					return err
				}
				changed = true
			}
		}
		if !changed {
			continue
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1 WHERE id = $1`, obj.AccountID); err != nil {
			return err
		}
		// An account left with no method is deleted: nothing could ever
		// sign in to it.
		var methods int
		if err := tx.QueryRow(ctx, `SELECT (SELECT count(*) FROM apple_identities WHERE account_id = $1)
			+ (SELECT count(*) FROM passkeys WHERE account_id = $1)
			+ (SELECT count(*) FROM email_identities WHERE account_id = $1)`, obj.AccountID).Scan(&methods); err != nil {
			return err
		}
		if methods == 0 {
			if err := remove(obj.AccountID, nil); err != nil {
				return err
			}
		}
	}
	// The assertions: no listed id has an account row; no listed tag a method.
	ids1 := make([]ids.ID, 0, len(list.Deleted))
	for _, obj := range list.Deleted {
		ids1 = append(ids1, obj.AccountID)
	}
	var left int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM accounts WHERE id = ANY($1)`, ids1).Scan(&left); err != nil {
		return err
	}
	if left != 0 {
		return errors.New("auth: a deleted account survived the restore step")
	}
	for _, obj := range list.Removed {
		tags, _, err := s.methodTags(ctx, tx, obj.AccountID)
		if err != nil {
			return err
		}
		for _, t := range tags {
			if bytes.Equal(t, obj.Tag) {
				return errors.New("auth: a removed sign-in method survived the restore step")
			}
		}
	}
	// 5. Sign everyone out: a session or single-use value revoked or spent
	// after the restore point must not work again.
	for _, q := range []string{
		`DELETE FROM auth_challenges`,
		`DELETE FROM sessions`,
		`DELETE FROM signup_tickets`,
		`DELETE FROM email_purpose_codes`,
		`UPDATE invites SET reserved_until = NULL, reserved_challenge = NULL WHERE reserved_challenge IS NOT NULL`,
		`DELETE FROM idempotency_keys`,
		// A Start Fresh notice from before the restore point is never sent
		// (again) days later.
		`DELETE FROM start_fresh_mail`,
	} {
		if _, err := tx.Exec(ctx, q); err != nil {
			return err
		}
	}
	return nil
}
