package comments

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/modevents"
)

// BackfillDecisions is the moderation decisions' backfill (`plain-server
// notices backfill` and the daily expire_mod_events job): every target
// modevents.FindTargets reads is decided again in its own transaction,
// under the locks the live paths take: a ban under its account's row, a
// comment under its moves' locks (moveGuarded). So it is safe beside unban,
// ban, the comment moves and Delete Account, at any time, and a second run
// changes nothing.
func BackfillDecisions(ctx context.Context, pool interface {
	db.Beginner
	db.Querier
}, now time.Time) (modevents.Counts, error) {
	var total modevents.Counts
	n, err := modevents.DeleteOrphans(ctx, pool)
	if err != nil {
		return total, err
	}
	total.Orphans = n
	t, err := modevents.FindTargets(ctx, pool, now)
	if err != nil {
		return total, err
	}
	for _, id := range t.Bans {
		var k modevents.Counts
		if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var err error
			k, err = modevents.BackfillBan(ctx, tx, id, now)
			return err
		}); err != nil {
			return total, err
		}
		total.Add(k)
	}
	for _, id := range t.Comments {
		var k modevents.Counts
		err := moveGuarded(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
			cm := modevents.Comment{ID: c.ID, Host: c.Host, Account: c.Account, Body: c.Body, State: c.State}
			if c.State == "visible" {
				ok, err := readableLocked(ctx, tx, c, root, now)
				if err != nil {
					return err
				}
				if ok {
					mode, err := modeOf(ctx, tx, c.Host)
					if err != nil {
						return err
					}
					ok = !hidden(mode)
				}
				cm.Readable = ok
			}
			var err error
			k, err = modevents.BackfillComment(ctx, tx, cm, now)
			return err
		})
		if errors.Is(err, ErrNoComment) {
			continue // gone since the read: nothing to decide
		}
		if err != nil {
			return total, err
		}
		total.Add(k)
	}
	reports, err := modevents.ReportEntryTargets(ctx, pool, now)
	if err != nil {
		return total, err
	}
	for _, r := range reports {
		var k modevents.Counts
		if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var err error
			k, err = modevents.BackfillReportEntry(ctx, tx, r, now)
			return err
		}); err != nil {
			return total, err
		}
		total.Add(k)
	}
	return total, nil
}
