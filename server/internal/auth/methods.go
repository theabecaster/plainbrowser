package auth

import (
	"context"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// Each kind of sign-in method has its own table. Nothing outside this file
// assumes which kinds exist: the "last method" rule, the deletion guard and the
// tombstone tags all go through methodCount and methodTags.

// methodCount counts the account's sign-in methods of every kind. The caller
// holds the account lock.
func methodCount(ctx context.Context, tx pgx.Tx, account ids.ID) (int, error) {
	var n int
	err := tx.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM apple_identities WHERE account_id = $1) +
		(SELECT count(*) FROM passkeys WHERE account_id = $1) +
		(SELECT count(*) FROM email_identities WHERE account_id = $1)`, account).Scan(&n)
	return n, err
}

// methodTags returns the tombstone tag (auth §6.3) of every method of the
// account, and its Apple subjects.
func (s *Service) methodTags(ctx context.Context, tx db.Querier, account ids.ID) (tags [][]byte, subs []string, err error) {
	rows, err := tx.Query(ctx, `SELECT sub FROM apple_identities WHERE account_id = $1`, account)
	if err != nil {
		return nil, nil, err
	}
	subs, err = pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, nil, err
	}
	for _, sub := range subs {
		tags = append(tags, s.appleTag(sub))
	}
	rows, err = tx.Query(ctx, `SELECT credential_id FROM passkeys WHERE account_id = $1 ORDER BY id`, account)
	if err != nil {
		return nil, nil, err
	}
	creds, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	if err != nil {
		return nil, nil, err
	}
	for _, c := range creds {
		tags = append(tags, s.passkeyTag(c))
	}
	rows, err = tx.Query(ctx, `SELECT email FROM email_identities WHERE account_id = $1`, account)
	if err != nil {
		return nil, nil, err
	}
	emails, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, nil, err
	}
	for _, e := range emails {
		tags = append(tags, s.emailTags(e)...)
	}
	return tags, subs, nil
}

// tombstoned reports whether tag belongs to a banned identity.
func tombstoned(ctx context.Context, tx pgx.Tx, tag []byte) (bool, error) {
	var ok bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM tombstones WHERE tag = $1)`, tag).Scan(&ok)
	return ok, err
}
