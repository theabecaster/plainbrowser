package devices

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Start Fresh (an account-key replacement, protocol §6) is limited per
// account (docs/research/key-recovery-design.md §7.1): someone holding only
// the email inbox cannot sign the owner's devices out and fill friends'
// chats with key-change rows again and again.
const (
	replacesPerDay = 3
	replaceWindow  = 24 * time.Hour
)

// replaceAllowed answers 429 rate_limited, with the wait until the oldest
// replacement in the window ages out, when the account replaced its key
// replacesPerDay times in the last 24 hours. Every replacement retires one
// key, so retired_account_keys is the count. Review accounts are exempt:
// every reviewer's fresh phone starts fresh, several in a day. Runs in the
// replacing transaction, under the account lock, so two replacements at
// once cannot both pass the last slot.
func replaceAllowed(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	var review bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1 AND review)`,
		account).Scan(&review); err != nil {
		return err
	}
	if review {
		return nil
	}
	var n int
	var oldest *time.Time
	if err := tx.QueryRow(ctx, `SELECT count(*), min(retired_at) FROM retired_account_keys
		WHERE account_id = $1 AND retired_at > $2`, account, now.Add(-replaceWindow)).Scan(&n, &oldest); err != nil {
		return err
	}
	if n < replacesPerDay || oldest == nil {
		return nil
	}
	wait := oldest.Add(replaceWindow).Sub(now)
	return httpx.RateLimited(max(1, int((wait+time.Second-1)/time.Second)))
}
