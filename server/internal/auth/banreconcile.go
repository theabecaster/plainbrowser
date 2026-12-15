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
// write (docs/moderation-cli.md, "Known residual"), and each run of this job
// puts the object right from the database where the database holds the
// answer. Where it does not, the object is left as it is.
//
// The rule, per account:
//   - The account exists and is banned: its object exists, with the ban's
//     time (banned_at) and rule. A missing, unreadable or different one is
//     written again from the database, as rewriteBanObject builds it. Handle
//     and tags are not compared, so nothing churns.
//   - The account exists and is not banned: an object is stale and goes.
//   - The account is deleted and has tombstones (its ban: unban deletes them,
//     and a restore makes them equal to the objects): an object is left as it
//     is; a missing one is written from the tombstones, with the rule and time
//     of its latest ban sanction (the restore reads only a deleted account's
//     tags). With no ban sanction left there is nothing to write it from.
//   - The account is deleted and has no tombstones: nothing is ever written
//     (a sanction alone does not prove a ban stands: a restore and an unban
//     of a missing object record no unban). An object goes only when the
//     latest sanction (by insertion, the order the locked commands ran in) is
//     an unban whose time is after the object's ban: a stale write from before
//     that unban. Otherwise (no sanction, an object that does not parse, one
//     not older than the unban, as after a restore) the object may be the
//     ban's only record and stays.
//
// The run reads the database's side for every account at once and fetches
// only the objects that exist; an account whose object looks wrong then takes
// the ban's own locks (lockForSanction), decides again from what it reads
// under them, and changes the bucket before its commit, so it never races a
// ban or an unban under way.

// banReconcileBudget bounds one run: the job runner is one goroutine.
const banReconcileBudget = 10 * time.Minute

// banAction is what the reconcile does to one account's object.
type banAction int

const (
	banLeave banAction = iota
	banPut
	banDelete
	// banUnrecorded: a deleted account's ban (tombstones) whose object is
	// missing and whose ban sanction is gone; nothing to rebuild it from.
	banUnrecorded
)

// banState is the database's side of one account's ban.
type banState struct {
	exists   bool
	bannedAt *time.Time
	rule     int
	stones   int
	lastKind string // the latest sanction's kind, by insertion; "" for none
	lastAt   time.Time
}

// banObjectState is the bucket's side.
type banObjectState struct {
	present, parses bool
	at              int64
	rule            int
}

// decideBan is the rule above.
func decideBan(st banState, o banObjectState) banAction {
	switch {
	case st.exists && st.bannedAt == nil:
		if o.present {
			return banDelete
		}
		return banLeave
	case st.exists:
		if o.parses && o.at == st.bannedAt.UnixMilli() && o.rule == st.rule {
			return banLeave
		}
		return banPut
	case st.stones > 0:
		if o.present {
			return banLeave
		}
		return banPut
	default:
		if o.parses && st.lastKind == "unban" && st.lastAt.UnixMilli() > o.at {
			return banDelete
		}
		return banLeave
	}
}

// ReconcileBans makes every banned/ object agree with the database.
func (s *Service) ReconcileBans(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, banReconcileBudget)
	defer cancel()
	objects, err := s.Bucket.List(ctx, "banned/")
	if err != nil {
		return err
	}
	present := map[ids.ID]bool{}
	var candidates []ids.ID
	for _, o := range objects {
		if id, ok := bannedID(o.Key); ok && !present[id] {
			present[id] = true
			candidates = append(candidates, id)
		}
	}
	rows, err := s.Pool.Query(ctx, `SELECT id FROM accounts WHERE banned_at IS NOT NULL UNION SELECT account_id FROM tombstones`)
	if err != nil {
		return err
	}
	fromDB, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range fromDB {
		if !present[id] {
			candidates = append(candidates, id)
		}
	}
	states, err := readBanStates(ctx, s.Pool, candidates)
	if err != nil {
		return err
	}
	var errs []error
	written, deleted, unrecorded, bucketFailures := 0, 0, 0, 0
	for _, id := range candidates {
		if err := ctx.Err(); err != nil {
			errs = append(errs, err)
			break
		}
		o, err := s.readBanObject(ctx, id, present[id])
		if err == nil && decideBan(states[id], o) != banLeave {
			var act banAction
			if act, err = s.repairBan(ctx, id); err == nil {
				switch act {
				case banPut:
					written++
				case banDelete:
					deleted++
				case banUnrecorded:
					unrecorded++
				}
			}
		}
		if err != nil {
			errs = append(errs, err)
			if errors.Is(err, errUnavailable) || errors.Is(err, errBucket) {
				// A bucket that keeps failing ends the run: the next one
				// starts over.
				if bucketFailures++; bucketFailures >= 3 {
					break
				}
			}
			continue
		}
		bucketFailures = 0
	}
	if written+deleted+unrecorded > 0 {
		s.Log.Info("reconcile_bans", slog.Int("written", written), slog.Int("deleted", deleted), slog.Int("unrecorded", unrecorded))
	}
	return errors.Join(errs...)
}

// errBucket marks a bucket read or delete that failed.
var errBucket = errors.New("auth: the bucket did not answer")

// readBanStates reads the database's side for every account in one pass.
func readBanStates(ctx context.Context, q db.Querier, list []ids.ID) (map[ids.ID]banState, error) {
	out := make(map[ids.ID]banState, len(list))
	rows, err := q.Query(ctx, `SELECT id, banned_at, coalesce(ban_rule, 0) FROM accounts WHERE id = ANY($1)`, list)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id ids.ID
		var st banState
		if err := rows.Scan(&id, &st.bannedAt, &st.rule); err != nil {
			rows.Close()
			return nil, err
		}
		st.exists = true
		out[id] = st
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows, err = q.Query(ctx, `SELECT account_id, count(*) FROM tombstones WHERE account_id = ANY($1) GROUP BY account_id`, list)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id ids.ID
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			rows.Close()
			return nil, err
		}
		st := out[id]
		st.stones = n
		out[id] = st
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows, err = q.Query(ctx, `SELECT DISTINCT ON (account_id) account_id, kind, at FROM sanctions WHERE account_id = ANY($1)
		ORDER BY account_id, id DESC`, list)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id ids.ID
		var kind string
		var at time.Time
		if err := rows.Scan(&id, &kind, &at); err != nil {
			rows.Close()
			return nil, err
		}
		st := out[id]
		st.lastKind, st.lastAt = kind, at
		out[id] = st
	}
	return out, rows.Err()
}

// readBanObject reads one account's object, when there is one.
func (s *Service) readBanObject(ctx context.Context, id ids.ID, present bool) (banObjectState, error) {
	if !present {
		return banObjectState{}, nil
	}
	gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
	body, err := s.Bucket.Get(gctx, bannedKey(id))
	cancel()
	if errors.Is(err, bucket.ErrNotFound) {
		return banObjectState{}, nil
	}
	if err != nil {
		return banObjectState{}, errors.Join(errBucket, err)
	}
	o := banObjectState{present: true}
	var obj BannedObject
	if json.Unmarshal(body, &obj) == nil && obj.AccountID == id {
		o.parses, o.at, o.rule = true, obj.At, obj.Rule
	}
	return o, nil
}

// repairBan decides again under the ban's locks and changes the object
// before the commit; it says what it did.
func (s *Service) repairBan(ctx context.Context, id ids.ID) (banAction, error) {
	act := banLeave
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		act = banLeave
		if _, _, _, _, _, _, err := lockForSanction(ctx, tx, id); err != nil {
			return err
		}
		states, err := readBanStates(ctx, tx, []ids.ID{id})
		if err != nil {
			return err
		}
		st := states[id]
		o, err := s.readBanObject(ctx, id, true)
		if err != nil {
			return err
		}
		switch act = decideBan(st, o); act {
		case banDelete:
			dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			defer cancel()
			if err := s.Bucket.Delete(dctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return errors.Join(errBucket, err)
			}
		case banPut:
			obj, ok, err := s.buildBanObject(ctx, tx, id, st)
			if err != nil {
				return err
			}
			if !ok {
				act = banUnrecorded
				return nil
			}
			return s.putObject(ctx, bannedKey(id), obj)
		}
		return nil
	})
	return act, err
}

// buildBanObject is the object the database says a banned account has; ok
// is false for a deleted account's ban with no ban sanction left.
func (s *Service) buildBanObject(ctx context.Context, tx pgx.Tx, id ids.ID, st banState) (*BannedObject, bool, error) {
	obj := &BannedObject{V: 1, AccountID: id, Tags: []B64{}}
	var tags [][]byte
	if st.exists {
		var handle *string
		if err := tx.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&handle); err != nil {
			return nil, false, err
		}
		if handle != nil {
			obj.Handle = *handle
		}
		obj.At, obj.Rule = st.bannedAt.UnixMilli(), st.rule
		var err error
		if tags, _, err = s.methodTags(ctx, tx, id); err != nil {
			return nil, false, err
		}
	} else {
		var rule *int
		var at time.Time
		err := tx.QueryRow(ctx, `SELECT rule, at FROM sanctions WHERE account_id = $1 AND kind = 'ban' ORDER BY id DESC LIMIT 1`, id).Scan(&rule, &at)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, false, nil
		}
		if err != nil {
			return nil, false, err
		}
		obj.At = at.UnixMilli()
		if rule != nil {
			obj.Rule = *rule
		}
		rows, err := tx.Query(ctx, `SELECT tag FROM tombstones WHERE account_id = $1 ORDER BY tag`, id)
		if err != nil {
			return nil, false, err
		}
		if tags, err = pgx.CollectRows(rows, pgx.RowTo[[]byte]); err != nil {
			return nil, false, err
		}
	}
	for _, t := range tags {
		obj.Tags = append(obj.Tags, t)
	}
	return obj, true, nil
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
