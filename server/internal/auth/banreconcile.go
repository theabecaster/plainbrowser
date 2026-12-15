package auth

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The reconcile of the banned/ objects (the reconcile_bans job). Outside a
// restore the database is the truth about bans, as it is about deletions and
// removed methods (Reconcile): an attempt of ban, unban or appeals reverse
// that stalled after its fence can still land its PUT or DELETE after a later
// write (docs/moderation-cli.md, "Known residual"), and this job puts the
// object right from the database within the hour.
//
// The rule, per account:
//   - The account exists and is banned: its object exists, with the ban's
//     time (banned_at) and rule. A missing, unreadable or different one is
//     written again from the database, as rewriteBanObject builds it. Handle
//     and tags are not compared, so nothing churns.
//   - The account exists and is not banned: an object is stale and goes.
//   - The account is deleted and has tombstones (its ban): an object is left
//     as it is; a missing one is written from the tombstones and its latest
//     ban sanction (the restore reads only a deleted account's tags).
//   - The account is deleted and has no tombstones: with a ban as its latest
//     sanction (a ban with no method to tag), a missing object is written and
//     an existing one left. An object goes only when the latest sanction is an
//     unban newer than the object's ban: a stale write from before that
//     unban. Otherwise (no sanction at all, an object that does not parse, or
//     one newer than the unban, as after a restore) the object may be the ban's
//     only record and stays.
//
// Each account is checked first without locks; only when a change looks
// needed does it take the ban's own locks (lockForSanction), decide again and
// change the bucket before its commit, so it never races a ban or an unban
// under way.

// banAction is what the reconcile does to one account's object.
type banAction int

const (
	banLeave banAction = iota
	banPut
	banDelete
	// banUnrecorded: a deleted account's ban whose object is missing and
	// whose ban sanction is gone; nothing to rebuild it from.
	banUnrecorded
)

// ReconcileBans makes every banned/ object agree with the database.
func (s *Service) ReconcileBans(ctx context.Context) error {
	objects, err := s.Bucket.List(ctx, "banned/")
	if err != nil {
		return err
	}
	seen := map[ids.ID]bool{}
	var candidates []ids.ID
	add := func(id ids.ID) {
		if !seen[id] {
			seen[id] = true
			candidates = append(candidates, id)
		}
	}
	for _, o := range objects {
		if id, ok := bannedID(o.Key); ok {
			add(id)
		}
	}
	// A deleted account with a ban sanction is one too: a ban with no method
	// to tag has no tombstones, so its lost object is found only there.
	rows, err := s.Pool.Query(ctx, `SELECT id FROM accounts WHERE banned_at IS NOT NULL UNION SELECT account_id FROM tombstones
		UNION SELECT s.account_id FROM sanctions s WHERE s.kind = 'ban' AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = s.account_id)`)
	if err != nil {
		return err
	}
	fromDB, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range fromDB {
		add(id)
	}
	var errs []error
	written, deleted, unrecorded := 0, 0, 0
	for _, id := range candidates {
		if err := ctx.Err(); err != nil {
			errs = append(errs, err)
			break
		}
		act, err := s.reconcileBan(ctx, id)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		switch act {
		case banPut:
			written++
		case banDelete:
			deleted++
		case banUnrecorded:
			unrecorded++
		}
	}
	if written+deleted+unrecorded > 0 {
		s.Log.Info("reconcile_bans", slog.Int("written", written), slog.Int("deleted", deleted), slog.Int("unrecorded", unrecorded))
	}
	return errors.Join(errs...)
}

// reconcileBan puts one account's object right, and says what it did.
func (s *Service) reconcileBan(ctx context.Context, id ids.ID) (banAction, error) {
	act, _, err := s.planBanObject(ctx, s.Pool, nil, id)
	if err != nil || act == banLeave || act == banUnrecorded {
		return act, err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, _, _, _, _, _, err := lockForSanction(ctx, tx, id); err != nil {
			return err
		}
		var obj *BannedObject
		var err error
		if act, obj, err = s.planBanObject(ctx, tx, tx, id); err != nil {
			return err
		}
		bctx, cancel := context.WithTimeout(ctx, bucketTimeout)
		defer cancel()
		switch act {
		case banPut:
			return s.putObject(ctx, bannedKey(id), obj)
		case banDelete:
			if err := s.Bucket.Delete(bctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return err
			}
		}
		return nil
	})
	return act, err
}

// planBanObject decides by the rule above. With tx (the account locked) it
// also builds the object to write; without, it only decides.
func (s *Service) planBanObject(ctx context.Context, q db.Querier, tx pgx.Tx, id ids.ID) (banAction, *BannedObject, error) {
	var bannedAt *time.Time
	var rule *int
	var handle *string
	err := q.QueryRow(ctx, `SELECT banned_at, ban_rule, handle FROM accounts WHERE id = $1`, id).Scan(&bannedAt, &rule, &handle)
	exists := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return banLeave, nil, err
	}
	gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
	body, err := s.Bucket.Get(gctx, bannedKey(id))
	cancel()
	present := err == nil
	if err != nil && !errors.Is(err, bucket.ErrNotFound) {
		return banLeave, nil, err
	}
	var obj BannedObject
	parses := present && json.Unmarshal(body, &obj) == nil && obj.AccountID == id

	if exists {
		if bannedAt == nil {
			if present {
				return banDelete, nil, nil
			}
			return banLeave, nil, nil
		}
		r := 0
		if rule != nil {
			r = *rule
		}
		if parses && obj.At == bannedAt.UnixMilli() && obj.Rule == r {
			return banLeave, nil, nil
		}
		if tx == nil {
			return banPut, nil, nil
		}
		tags, _, err := s.methodTags(ctx, tx, id)
		if err != nil {
			return banLeave, nil, err
		}
		h := ""
		if handle != nil {
			h = *handle
		}
		out := &BannedObject{V: 1, AccountID: id, At: bannedAt.UnixMilli(), Rule: r, Handle: h, Tags: []B64{}}
		for _, t := range tags {
			out.Tags = append(out.Tags, t)
		}
		return banPut, out, nil
	}

	// A deleted account: its tombstones and its latest sanction.
	var stones int
	if err := q.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE account_id = $1`, id).Scan(&stones); err != nil {
		return banLeave, nil, err
	}
	var kind string
	var at time.Time
	err = q.QueryRow(ctx, `SELECT kind, at FROM sanctions WHERE account_id = $1 ORDER BY at DESC, id DESC LIMIT 1`, id).Scan(&kind, &at)
	hasSanction := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return banLeave, nil, err
	}
	banned := stones > 0 || (hasSanction && kind == "ban")
	if !banned {
		if present && parses && hasSanction && kind == "unban" && at.UnixMilli() > obj.At {
			return banDelete, nil, nil
		}
		return banLeave, nil, nil
	}
	if present {
		return banLeave, nil, nil
	}
	var banAt time.Time
	var banRule *int
	err = q.QueryRow(ctx, `SELECT rule, at FROM sanctions WHERE account_id = $1 AND kind = 'ban' ORDER BY at DESC, id DESC LIMIT 1`, id).Scan(&banRule, &banAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return banUnrecorded, nil, nil
	}
	if err != nil {
		return banLeave, nil, err
	}
	if tx == nil {
		return banPut, nil, nil
	}
	out := &BannedObject{V: 1, AccountID: id, At: banAt.UnixMilli(), Tags: []B64{}}
	if banRule != nil {
		out.Rule = *banRule
	}
	rows, err := tx.Query(ctx, `SELECT tag FROM tombstones WHERE account_id = $1 ORDER BY tag`, id)
	if err != nil {
		return banLeave, nil, err
	}
	tags, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	if err != nil {
		return banLeave, nil, err
	}
	for _, t := range tags {
		out.Tags = append(out.Tags, t)
	}
	return banPut, out, nil
}

// bannedID is the account a banned/ key names.
func bannedID(key string) (ids.ID, bool) {
	rest, ok := strings.CutPrefix(key, "banned/")
	if !ok {
		return ids.Nil, false
	}
	rest, ok = strings.CutSuffix(rest, ".json")
	if !ok {
		return ids.Nil, false
	}
	id, err := ids.Parse(rest)
	return id, err == nil && bannedKey(id) == key
}
