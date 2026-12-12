package devices

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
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

// replaceAllowed answers 429 rate_limited, with the wait until fewer than
// replacesPerDay replacements are left in the window, when the account
// replaced its key replacesPerDay times in the last 24 hours. Every
// replacement retires one key, so retired_account_keys is the count. Review
// accounts are exempt: every reviewer's fresh phone starts fresh, several in
// a day. Runs in the replacing transaction, under the account lock, so two
// replacements at once cannot both pass the last slot.
//
// Owner always gets one more (auth §7.8): at the limit, one
// more replacement in any 24 hours is allowed (extra is true) to a phone
// that sends the token of a session that had Messages set up and that the
// first replacement of the current run ended. A run is the replacements
// each less than ResetRunGap after the one before; its first is where a
// takeover begins, so a session it ended was the account's before it. The
// phone that made that first replacement keeps its session and has no such
// token. A missing, wrong or spent proof gets the same refusal as none, after
// the same lookup.
func replaceAllowed(ctx context.Context, tx pgx.Tx, account ids.ID, ended []string, now time.Time) (extra bool, err error) {
	var review bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1 AND review)`,
		account).Scan(&review); err != nil {
		return false, err
	}
	if review {
		return false, nil
	}
	rows, err := tx.Query(ctx, `SELECT retired_at, extra FROM retired_account_keys
		WHERE account_id = $1 AND retired_at > $2 ORDER BY retired_at`, account, now.Add(-replaceWindow))
	if err != nil {
		return false, err
	}
	type replacement struct {
		at    time.Time
		extra bool
	}
	window, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (replacement, error) {
		var x replacement
		return x, r.Scan(&x.at, &x.extra)
	})
	if err != nil {
		return false, err
	}
	if len(window) < replacesPerDay {
		return false, nil
	}
	// A place frees once all but replacesPerDay-1 of the window age out.
	wait := window[len(window)-replacesPerDay].at.Add(replaceWindow).Sub(now)
	refused := httpx.RateLimited(max(1, int((wait+time.Second-1)/time.Second)))
	// The proof is checked whatever else decides, so a refusal runs the same
	// lookup whichever check refused it.
	proved, err := provesRunStart(ctx, tx, account, ended, now)
	if err != nil {
		return false, err
	}
	spent := false
	for _, x := range window {
		spent = spent || x.extra
	}
	if spent || len(window) > replacesPerDay || !proved {
		return false, refused
	}
	return true, nil
}

// maxProofs is how many tokens a Start Fresh may send (the phone's eight
// newest proofs, then its newest tokens not asked about yet); the rest are
// ignored.
const maxProofs = 16

// provesRunStart says whether one of the tokens belongs to a session that
// had Messages set up and that the first replacement of the account's
// current run ended. Every candidate is compared in constant time, all of
// them every time.
func provesRunStart(ctx context.Context, tx pgx.Tx, account ids.ID, ended []string, now time.Time) (bool, error) {
	var start *time.Time
	if err := tx.QueryRow(ctx, `SELECT max(retired_at) FROM (
			SELECT retired_at, lag(retired_at) OVER (ORDER BY retired_at) AS prev
			FROM retired_account_keys WHERE account_id = $1) r
		WHERE prev IS NULL OR retired_at - prev >= $2 * interval '1 second'`,
		account, int64(auth.ResetRunGap/time.Second)).Scan(&start); err != nil {
		return false, err
	}
	if start == nil {
		return false, nil
	}
	rows, err := tx.Query(ctx, `SELECT token_hash FROM ended_sessions
		WHERE account_id = $1 AND reason = $2 AND bound AND ended_at = $3 AND ended_at > $4`,
		account, auth.EndReplaced, *start, now.Add(-auth.BoundLife))
	if err != nil {
		return false, err
	}
	held, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	if err != nil {
		return false, err
	}
	if len(ended) > maxProofs {
		ended = ended[:maxProofs]
	}
	match := 0
	for _, text := range ended {
		raw, err := b64.DecodeString(text)
		if err != nil || len(raw) != 32 {
			continue
		}
		sum := sha256.Sum256(raw)
		for _, h := range held {
			match |= subtle.ConstantTimeCompare(sum[:], h)
		}
	}
	return match == 1, nil
}
