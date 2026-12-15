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
//     time (banned_at) and rule, and holds every tombstone tag of the account
//     (a restore makes the tombstones equal to the object's tags, so a tag
//     missing from the object would be lost at the next restore). A missing,
//     unreadable or different one is written again from the database: its
//     time, rule and handle, and as tags its tombstones with its sign-in
//     methods' tags (a restore can bring back a ban's tombstones without the
//     method a tag came from). Extra tags and the handle are not compared, so
//     nothing churns.
//   - The account exists and is not banned: an object is stale and goes.
//   - The account is deleted and has tombstones (its ban: unban deletes them,
//     and a restore makes them equal to the objects): an object that holds
//     every tombstone tag is left as it is. One that lacks a tag gets the
//     missing tags added, its other fields kept. A missing or unreadable one
//     is written from the tombstones, with the rule and time of its last ban
//     sanction, or, with none left (a restore records none for a deleted
//     account), rule 0 and its oldest tombstone's time: the restore reads
//     only a deleted account's tags.
//   - The account is deleted and has no tombstones: the object, present or
//     missing, is left as it is. The database cannot tell: a ban with no
//     method to tag has no tombstones and its object may be its only record;
//     a sanction alone proves nothing (a restore and an unban of a missing
//     object record no unban, and a command's time is read before its lock,
//     so times can run out of order). plain-server status shows such an
//     object and the owner settles it.
//
// The tombstones themselves, per account whose ban the database records: a
// banned account's rows hold every tag of its sign-in methods (what its ban
// wrote), and a deleted account with tombstones holds every tag of its
// object (what its ban wrote, which a restore would rebuild). A missing row
// is written again, its other rows kept; nothing is ever removed. This
// brings back the rows the tag-only key lost before migration 0044: a
// second ban of a shared tag had no row of its own, so an unban of the
// first could lift its block (docs/feedback.md).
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
)

// banState is the database's side of one account's ban.
type banState struct {
	exists   bool
	bannedAt *time.Time
	rule     int
	tombs    [][]byte  // its tombstone tags, in tag order
	tombAt   time.Time // its oldest tombstone's time
}

// banObjectState is the bucket's side; obj is set when it parses.
type banObjectState struct {
	present bool
	obj     *BannedObject
}

// holdsTags reports whether the object holds every one of tags.
func (o banObjectState) holdsTags(tags [][]byte) bool {
	has := map[string]bool{}
	for _, t := range o.obj.Tags {
		has[string(t)] = true
	}
	for _, t := range tags {
		if !has[string(t)] {
			return false
		}
	}
	return true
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
		if o.obj != nil && o.obj.At == st.bannedAt.UnixMilli() && o.obj.Rule == st.rule && o.holdsTags(st.tombs) {
			return banLeave
		}
		return banPut
	case len(st.tombs) > 0:
		if o.obj != nil && o.holdsTags(st.tombs) {
			return banLeave
		}
		return banPut
	default:
		return banLeave
	}
}

// tombstoneTags is the account's tombstone tags, in tag order.
func tombstoneTags(ctx context.Context, q db.Querier, id ids.ID) ([][]byte, error) {
	rows, err := q.Query(ctx, `SELECT tag FROM tombstones WHERE account_id = $1 ORDER BY tag`, id)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[[]byte])
}

// unionTags is a and b without repeats, in a's order then b's.
func unionTags(a, b [][]byte) []B64 {
	out := []B64{}
	seen := map[string]bool{}
	for _, list := range [][][]byte{a, b} {
		for _, t := range list {
			if !seen[string(t)] {
				seen[string(t)] = true
				out = append(out, t)
			}
		}
	}
	return out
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
	written, deleted, stones, bucketFailures := 0, 0, 0, 0
	for _, id := range candidates {
		if err := ctx.Err(); err != nil {
			errs = append(errs, err)
			break
		}
		if st := states[id]; !st.exists && len(st.tombs) == 0 {
			continue // a deleted account with no tombstones: left as it is
		}
		o, err := s.readBanObject(ctx, id, present[id])
		var missing [][]byte
		if err == nil {
			missing, err = s.missingStones(ctx, s.Pool, id, states[id], o)
		}
		if err == nil && (decideBan(states[id], o) != banLeave || len(missing) > 0) {
			var act banAction
			var added int
			if act, added, err = s.repairBan(ctx, id); err == nil {
				stones += added
				switch act {
				case banPut:
					written++
				case banDelete:
					deleted++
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
	if written+deleted+stones > 0 {
		s.Log.Info("reconcile_bans", slog.Int("written", written), slog.Int("deleted", deleted), slog.Int("tombstones", stones))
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
	rows, err = q.Query(ctx, `SELECT account_id, tag, created_at FROM tombstones WHERE account_id = ANY($1) ORDER BY account_id, tag`, list)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id ids.ID
		var tag []byte
		var at time.Time
		if err := rows.Scan(&id, &tag, &at); err != nil {
			rows.Close()
			return nil, err
		}
		st := out[id]
		if len(st.tombs) == 0 || at.Before(st.tombAt) {
			st.tombAt = at
		}
		st.tombs = append(st.tombs, tag)
		out[id] = st
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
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
		o.obj = &obj
	}
	return o, nil
}

// repairBan decides again under the ban's locks, writes the tombstones the
// ban lacks, and changes the object before the commit; it says what it did
// to the object and how many tombstones it wrote.
func (s *Service) repairBan(ctx context.Context, id ids.ID) (banAction, int, error) {
	act, added := banLeave, 0
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		act, added = banLeave, 0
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
		missing, err := s.missingStones(ctx, tx, id, st, o)
		if err != nil {
			return err
		}
		if len(missing) > 0 {
			now := s.now()
			for _, t := range missing {
				if _, err := tx.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (tag, account_id) DO NOTHING`, t, id, now); err != nil {
					return err
				}
			}
			added = len(missing)
			// The object is then decided against every row, the new ones too.
			if st.tombs, err = tombstoneTags(ctx, tx, id); err != nil {
				return err
			}
		}
		switch act = decideBan(st, o); act {
		case banDelete:
			dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			defer cancel()
			if err := s.Bucket.Delete(dctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return errors.Join(errBucket, err)
			}
		case banPut:
			obj, err := s.buildBanObject(ctx, tx, id, st, o)
			if err != nil {
				return err
			}
			return s.putObject(ctx, bannedKey(id), obj)
		}
		return nil
	})
	return act, added, err
}

// missingStones are the tags the account's ban wrote that its tombstones
// lack (the rule above): a banned account's sign-in methods' tags, or a
// deleted account's object's tags while it has tombstones. Any other
// account has none.
func (s *Service) missingStones(ctx context.Context, q db.Querier, id ids.ID, st banState, o banObjectState) ([][]byte, error) {
	var want [][]byte
	switch {
	case st.exists && st.bannedAt != nil:
		tags, _, err := s.methodTags(ctx, q, id)
		if err != nil {
			return nil, err
		}
		want = tags
	case !st.exists && len(st.tombs) > 0 && o.obj != nil:
		for _, t := range o.obj.Tags {
			want = append(want, t)
		}
	}
	have := map[string]bool{}
	for _, t := range st.tombs {
		have[string(t)] = true
	}
	var out [][]byte
	for _, t := range want {
		if !have[string(t)] {
			have[string(t)] = true
			out = append(out, t)
		}
	}
	return out, nil
}

// buildBanObject is the object the database says a banned account has (o:
// the object read under the locks).
func (s *Service) buildBanObject(ctx context.Context, tx pgx.Tx, id ids.ID, st banState, o banObjectState) (*BannedObject, error) {
	if st.exists {
		obj := &BannedObject{V: 1, AccountID: id, At: st.bannedAt.UnixMilli(), Rule: st.rule}
		var handle *string
		if err := tx.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&handle); err != nil {
			return nil, err
		}
		if handle != nil {
			obj.Handle = *handle
		}
		methods, _, err := s.methodTags(ctx, tx, id)
		if err != nil {
			return nil, err
		}
		obj.Tags = unionTags(st.tombs, methods)
		return obj, nil
	}
	if o.obj != nil {
		// A deleted account's object missing a tombstone tag: the tags are
		// added, everything else it holds is kept.
		obj := *o.obj
		have := make([][]byte, 0, len(obj.Tags))
		for _, t := range obj.Tags {
			have = append(have, t)
		}
		obj.Tags = unionTags(have, st.tombs)
		return &obj, nil
	}
	obj := &BannedObject{V: 1, AccountID: id, At: st.tombAt.UnixMilli(), Tags: unionTags(st.tombs, nil)}
	var rule *int
	var at time.Time
	err := tx.QueryRow(ctx, `SELECT rule, at FROM sanctions WHERE account_id = $1 AND kind = 'ban' ORDER BY id DESC LIMIT 1`, id).Scan(&rule, &at)
	switch {
	case err == nil:
		obj.At = at.UnixMilli()
		if rule != nil {
			obj.Rule = *rule
		}
	case !errors.Is(err, pgx.ErrNoRows):
		return nil, err
	}
	return obj, nil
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
