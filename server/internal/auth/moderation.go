package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/effects"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The ban and its lifting (moderation 7.1, 7.6): owner commands, never a
// request.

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
	// HandleTag replaces Handle for an account banned after it deleted itself.
	HandleTag B64   `json:"handle_tag,omitempty"`
	Tags      []B64 `json:"tags"`
}

// lockForSanction takes 7.1's locks, all FOR UPDATE: the accounts rows of the
// account and its inviter in ascending id order (for a deleted account, its
// advisory lock), then its pending case, then its account_guard.
func lockForSanction(ctx context.Context, tx pgx.Tx, id ids.ID) (a *account, inviter *ids.ID, caseTags [][]byte, caseHandle *string, caseHandleTag []byte, hasCase bool, err error) {
	// The inviter is read without a lock, then both rows are locked in id order
	// and the inviter is checked again.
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
	if a == nil {
		// A deleted account has no row to lock, so its sanctions take its own
		// advisory lock to run one at a time. An id is never used again, so the
		// row cannot come back.
		if err = db.XactLock(ctx, tx, db.AdvisoryClassSanction, id.String()); err != nil {
			return nil, nil, nil, nil, nil, false, err
		}
		// Retention forgets a gone account's stamps and deletes its decisions
		// under the floors' lock. Taken here, in the accounts rows' place, as
		// Delete Account takes it.
		if err = modevents.LockFloor(ctx, tx); err != nil {
			return nil, nil, nil, nil, nil, false, err
		}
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
	if a == nil {
		// A deleted account's ban record is its tombstones: locked last, after
		// the guard, where the previous build's unban deletes them, so the two
		// run one after the other.
		if _, err = tx.Exec(ctx, `SELECT 1 FROM tombstones WHERE account_id = $1 FOR UPDATE`, id); err != nil {
			return nil, nil, nil, nil, nil, false, err
		}
	}
	return a, inviter, caseTags, caseHandle, caseHandleTag, hasCase, nil
}

// Evidence is the report a ban rests on, as the ban command read it.
type Evidence struct {
	ID, Reporter ids.ID
	Received     time.Time
}

// BanResult is what Ban did.
type BanResult struct {
	// Result is "banned", or "already banned" (nothing changed).
	Result string
	Rule   int
	Handle string
	// Event is the ban's decision, nil for a deleted account or a ban that
	// existed before.
	Event *modevents.Event
	// Rewrote: an "already banned" whose missing banned/ object was written
	// again.
	Rewrote bool
	// BucketChanged: the banned/ object was written, set even when the ban then
	// failed (the database rolled back; the object may stay).
	BucketChanged bool
}

// Ban bans an account (moderation 7.1) in one transaction, with its decision
// (E6) and its notices. Only the ban command calls it (ops/invariant_test.go).
// A repeat under the same rule changes nothing, except to write a missing
// banned/ object again; another rule is refused, as an unban comes first.
//
//   - report is the report the ban rests on, as the command read and checked
//     it, or nil.
//   - basis is what the ban was for ("messages", "comments", "account").
//   - rev is the revision of the account's last ban decision as read, nil when
//     it never had one.
//   - gen is the account's generation as read, nil when not given; a stale one
//     is refused under the account's lock.
//   - claim, when set, runs in the transaction once the account is locked and
//     checked, before anything changes, the bucket included.
//   - fence, when set, runs right before each bucket write, outside the
//     transaction: an error leaves the bucket untouched.
//   - log, when set, writes the audit row in the ban's own transaction, only
//     when it bans.
//   - after, when set, runs last in the transaction on every path that
//     succeeds, with the result so far.
func (s *Service) Ban(ctx context.Context, id ids.ID, rule int, report *Evidence, rev *int, gen *string, basis, by string,
	claim func(context.Context, pgx.Tx) error, fence func(context.Context) error,
	log func(context.Context, pgx.Tx) error, after func(context.Context, pgx.Tx, BanResult) error) (BanResult, error) {
	// docs/terms.md's rules: 1 to 9 everywhere, 10 and 11 in Site Comments.
	if rule < 1 || rule > 11 {
		return BanResult{}, errors.New("the rule is 1 to 11")
	}
	var res BanResult
	touched := false
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := s.ban(ctx, tx, &res, &touched, id, rule, report, rev, gen, basis, by, claim, fence, log); err != nil {
			return err
		}
		if after != nil {
			return after(ctx, tx, res)
		}
		return nil
	})
	res.BucketChanged = touched
	return res, err
}

// ban is Ban's transaction.
func (s *Service) ban(ctx context.Context, tx pgx.Tx, resp *BanResult, touched *bool, id ids.ID, rule int, report *Evidence, rev *int, gen *string,
	basis, by string, claim func(context.Context, pgx.Tx) error, fence func(context.Context) error, log func(context.Context, pgx.Tx) error) error {
	var res BanResult
	defer func() { *resp = res }()
	{
		now := s.now()
		res = BanResult{Result: "banned", Rule: rule}
		a, inviter, caseTags, caseHandle, caseHandleTag, hasCase, err := lockForSanction(ctx, tx, id)
		if err != nil {
			return err
		}
		// Checked under the account's lock before any path, a repeat included.
		if err := modevents.CheckGeneration(ctx, tx, id, gen); err != nil {
			return err
		}
		if claim != nil {
			if err := claim(ctx, tx); err != nil {
				return err
			}
		}
		// 2. The tombstone tags, under those locks.
		var tags [][]byte
		var handleTag []byte
		handle := ""
		switch {
		case a != nil:
			if a.Handle != nil {
				handle = *a.Handle
			}
			res.Handle = handle
			if a.Banned {
				// A repeat: no second record, nobody is told twice. Only a
				// missing object is written again.
				res.Result, res.Rule = "already banned", a.BanRule
				if a.BanRule != rule {
					return fmt.Errorf("refused: already banned under rule %d; unban first to change the rule. Nothing changed", a.BanRule)
				}
				wrote, did, err := s.rewriteBanObject(ctx, tx, a, handle, fence)
				res.Rewrote = wrote
				if did {
					*touched = true
				}
				return err
			}
			// An account banned before names its last ban decision's revision,
			// so a delayed ban never bans it again after an unban it did not
			// see.
			last, err := modevents.BanRev(ctx, tx, id)
			if err != nil {
				return err
			}
			if err := modevents.CheckNew(last, rev); err != nil {
				return err
			}
			if tags, _, err = s.methodTags(ctx, tx, id); err != nil {
				return err
			}
		case hasCase:
			// A ban from before Delete Account, or one a restore brought back,
			// may hold a tag the case lacks, and a restore rebuilds the
			// tombstones from the object written below.
			stones, err := tombstoneTags(ctx, tx, id)
			if err != nil {
				return err
			}
			for _, t := range unionTags(caseTags, stones) {
				tags = append(tags, t)
			}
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
			body, err := s.Bucket.Get(gctx, bannedKey(id))
			if err != nil {
				if errors.Is(err, bucket.ErrNotFound) {
					return ErrNothingToBan
				}
				return fmt.Errorf("the bucket did not answer; run status: %w", err)
			}
			// The rule is the standing ban's (its object, the account's only
			// record), not the one asked for.
			var obj BannedObject
			if json.Unmarshal(body, &obj) == nil && obj.Rule >= 1 {
				res.Rule = obj.Rule
			}
			res.Result = "already banned"
			return nil
		}
		var reportID *ids.ID
		if report != nil {
			reportID = &report.ID
		}
		// 3. The ban.
		for _, t := range tags {
			if _, err := tx.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (tag, account_id) DO NOTHING`, t, id, now); err != nil {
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
			if err := BanTeamGreeting(ctx, tx, s.Cfg.TeamAccount, id, now); err != nil {
				return err
			}
			// Its open streams close (auth §7.3).
			if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', id::text) FROM sessions WHERE account_id = $1`, id); err != nil {
				return err
			}
		}
		if s.BanStep != nil {
			if err := s.BanStep(ctx, tx, id, false); err != nil {
				return err
			}
		}
		if a != nil {
			// modevents' lock order: the comments (the ban's step), then the
			// report, then the decisions. An active ban decision on an account
			// that is not banned is not its ban (a previous build lifted it):
			// the ban waits for the backfill.
			if report != nil {
				if err := modevents.KeepReports(ctx, tx, modevents.ReportKindOf(basis), []ids.ID{report.ID}, now); err != nil {
					return err
				}
			}
			if stale, err := modevents.ActiveBan(ctx, tx, id); err != nil {
				return err
			} else if stale != nil {
				return modevents.ErrMoved
			}
		}
		// The report, locked now, must be the one the command checked: not
		// purged since, nor purged and sent again under its id. Otherwise
		// nothing is written, the object included.
		if report != nil {
			same, err := modevents.ReportIs(ctx, tx, modevents.ReportKindOf(basis), report.ID, report.Reporter, report.Received)
			if err != nil {
				return err
			}
			if !same {
				return errors.New("refused: the report is gone or changed since it was read (read it again). Nothing changed")
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM pending_cases WHERE account_id = $1`, id); err != nil {
			return err
		}
		var reportKind *string
		if report != nil {
			k := modevents.ReportKindOf(basis)
			reportKind = &k
		}
		if _, err := tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, report_id, report_kind, at) VALUES ($1, 'ban', $2, $3, $4, $5)`,
			id, rule, reportID, reportKind, now); err != nil {
			return err
		}
		if a != nil { // a deleted account: the record, nobody to tell
			if res.Event, err = modevents.RecordBan(ctx, tx, modevents.NewBan{Account: id, Rule: rule, Basis: basis, By: by, Report: reportID, Now: now}); err != nil {
				return err
			}
		}
		//   4. The deletion-list object, before the commit and after every other change, so a write checked against a dry run is refused before the bucket changes. A failure rolls the ban back; a crash after it leaves an object that ban (a repeat) or unban settles.
		obj := BannedObject{V: 1, AccountID: id, At: now.UnixMilli(), Rule: rule, Handle: handle, HandleTag: handleTag, Tags: []B64{}}
		for _, t := range tags {
			obj.Tags = append(obj.Tags, t)
		}
		if _, err := bucketStep(ctx, tx, effects.BucketPut, fence, touched, func() error {
			if err := s.putObject(ctx, bannedKey(id), obj); err != nil {
				return errors.New("the bucket did not confirm the write; nothing changed in the database. The write may have landed: run status")
			}
			return nil
		}); err != nil {
			return err
		}
		if log != nil {
			return log(ctx, tx)
		}
		return nil
	}
}

// rewriteBanObject writes a standing ban's banned/ object again when it is
// missing. An object that exists is left as it is. wrote: the object is
// missing, so the repair writes it (a dry run says so and leaves the bucket
// alone); did: its write was tried and may have landed.
func (s *Service) rewriteBanObject(ctx context.Context, tx pgx.Tx, a *account, handle string, fence func(context.Context) error) (wrote, did bool, err error) {
	gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
	defer cancel()
	_, err = s.Bucket.Get(gctx, bannedKey(a.ID))
	// A resume of a marked claim writes it again even when it is there: an
	// attempt may have written it before its database failed.
	if err == nil && !effects.RepeatBucket(ctx) {
		return false, false, nil
	}
	if err != nil && !errors.Is(err, bucket.ErrNotFound) {
		return false, false, fmt.Errorf("the bucket did not answer; run status: %w", err)
	}
	var at time.Time
	if err := tx.QueryRow(ctx, `SELECT banned_at FROM accounts WHERE id = $1`, a.ID).Scan(&at); err != nil {
		return false, false, err
	}
	// A restore rebuilds the tombstones from the object, and can bring one back
	// without the method it came from: both sets of tags go in.
	stones, err := tombstoneTags(ctx, tx, a.ID)
	if err != nil {
		return false, false, err
	}
	methods, _, err := s.methodTags(ctx, tx, a.ID)
	if err != nil {
		return false, false, err
	}
	obj := BannedObject{V: 1, AccountID: a.ID, At: at.UnixMilli(), Rule: a.BanRule, Handle: handle, Tags: unionTags(stones, methods)}
	did, err = bucketStep(ctx, tx, effects.BucketPut, fence, &did, func() error {
		if err := s.putObject(ctx, bannedKey(a.ID), obj); err != nil {
			return errors.New("the bucket did not confirm the write; run status")
		}
		return nil
	})
	return err == nil || did, did, err
}

// Unbanning is what the operator believes and asks (design §5).
type Unbanning struct {
	// Rev is the revision of the ban's decision the operator read; nil when
	// they saw none.
	Rev *int
	// Event, when set, must be the account's active ban decision.
	Event *ids.ID
	// Mistake retracts the decision when nothing told the person yet.
	Mistake bool
	// RequireAppeal refuses unless an appeal of the decision waits
	// (appeals reverse answers one).
	RequireAppeal bool
	// Note is the operator's note with the answer of a waiting appeal.
	Note *string
	// Generation is the account's generation as read, nil when not given: a
	// stale one is refused under the account's lock.
	Generation *string
	By         string
	// Claim, when set, runs in the transaction once the account is locked and
	// checked, before anything changes, the bucket included.
	Claim func(ctx context.Context, tx pgx.Tx) error
	// Fence, when set, runs right before each bucket change, outside the
	// transaction: an error leaves the bucket untouched.
	Fence func(ctx context.Context) error
	// Log, when set, writes the audit rows in the unban's own transaction,
	// whenever it unbans; note is the result's Note.
	Log func(ctx context.Context, tx pgx.Tx, note string) error
	// After, when set, runs last in the transaction on every path that
	// succeeds, with the result so far.
	After func(ctx context.Context, tx pgx.Tx, res UnbanResult) error
}

// UnbanResult is what Unban did.
type UnbanResult struct {
	// Result is "unbanned", "not banned" or "not banned; a leftover
	// banned/ object was removed".
	Result string
	Handle string
	Event  *modevents.Event
	// Note: "retracted: the person was never told" and the like.
	Note string
	// BucketChanged: the banned/ object was deleted, set even when the unban
	// then failed (the database rolled back; the object stays gone).
	BucketChanged bool
}

// Unban lifts a ban (moderation 7.6): the database's changes, then the object,
// before the commit. The ban's decision is reversed (E7, A3 for a waiting
// appeal; with Mistake and nothing told yet, retracted: E8). It works for a
// deleted account too (only tombstones exist). An account that is not banned
// changes nothing. The inviter's hold is not cleared.
func (s *Service) Unban(ctx context.Context, id ids.ID, u Unbanning) (UnbanResult, error) {
	var res UnbanResult
	touched := false
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := s.unban(ctx, tx, &res, &touched, id, u); err != nil {
			return err
		}
		if u.After != nil {
			return u.After(ctx, tx, res)
		}
		return nil
	})
	res.BucketChanged = touched
	return res, err
}

// unban is Unban's transaction.
func (s *Service) unban(ctx context.Context, tx pgx.Tx, resp *UnbanResult, touched *bool, id ids.ID, u Unbanning) error {
	var res UnbanResult
	defer func() { *resp = res }()
	{
		now := s.now()
		res = UnbanResult{Result: "unbanned"}
		a, _, _, _, _, _, err := lockForSanction(ctx, tx, id)
		if err != nil {
			return err
		}
		if err := modevents.CheckGeneration(ctx, tx, id, u.Generation); err != nil {
			return err
		}
		if u.Claim != nil {
			if err := u.Claim(ctx, tx); err != nil {
				return err
			}
		}
		if a != nil && a.Handle != nil {
			res.Handle = *a.Handle
		}
		banned := a != nil && a.Banned
		var stones int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE account_id = $1`, id).Scan(&stones); err != nil {
			return err
		}
		recorded := stones > 0
		if a == nil && !recorded {
			// A deleted account that had no sign-in method to tag has its
			// object as its only ban record.
			gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			_, err := s.Bucket.Get(gctx, bannedKey(id))
			cancel()
			if err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return fmt.Errorf("the bucket did not answer; run status: %w", err)
			}
			recorded = err == nil
		}
		if !banned && !recorded {
			if u.Event != nil || u.Rev != nil {
				return errors.New("refused: the account is not banned (read it again). Nothing changed")
			}
			res.Result = "not banned"
			gctx, cancel := context.WithTimeout(ctx, bucketTimeout)
			defer cancel()
			_, err := s.Bucket.Get(gctx, bannedKey(id))
			if err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return fmt.Errorf("the bucket did not answer; run status: %w", err)
			}
			// A resume of a marked claim removes it again even when it is gone:
			// an attempt may have removed it before its database failed.
			if err == nil || effects.RepeatBucket(ctx) {
				if _, err := bucketStep(ctx, tx, effects.BucketDelete, u.Fence, touched, func() error {
					if err := s.Bucket.Delete(gctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
						return errors.New("the bucket did not confirm; nothing changed")
					}
					return nil
				}); err != nil {
					return err
				}
				res.Result = "not banned; a leftover banned/ object was removed"
			}
			return nil
		}
		// modevents' lock order: the comments (the unban's step) before the
		// decision.
		if s.UnbanStep != nil && banned {
			if err := s.UnbanStep(ctx, tx, id); err != nil {
				return err
			}
		}
		var ev *modevents.Event
		if a != nil {
			// A decision that is not the account's ban now (a previous build
			// lifted and replaced it) never authorizes lifting the ban that
			// replaced it.
			if ev, err = modevents.ActiveBan(ctx, tx, id); err != nil {
				return err
			}
		}
		res.Event = ev
		if u.Event != nil && (ev == nil || ev.ID != *u.Event) {
			return errors.New("refused: that decision is not the account's standing ban (read it again). Nothing changed")
		}
		if err := modevents.CheckRev(ev, u.Rev); err != nil {
			return err
		}
		// Everything is checked before the object goes (design §6).
		if u.RequireAppeal {
			ap, err := modevents.AppealOf(ctx, tx, ev.ID, modevents.PhaseBan, true)
			if err != nil {
				return err
			}
			if ap == nil || ap.State != modevents.AppealWaiting {
				return modevents.ErrNoAppeal
			}
		}
		retract := false
		if u.Mistake && ev != nil {
			if retract, err = modevents.Retractable(ctx, tx, ev); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, id, now); err != nil {
			return err
		}
		switch {
		case ev == nil:
		case u.Mistake && retract:
			res.Note = "retracted: the person was never told"
			if err := modevents.Retract(ctx, tx, ev, now); err != nil {
				return err
			}
		default:
			if u.Mistake {
				res.Note = "already told: reversed, and the person is told"
			}
			if _, err = modevents.Reverse(ctx, tx, ev, modevents.Reversal{By: u.By, Note: u.Note, Now: now}); err != nil {
				return err
			}
		}
		// The object goes before the commit and after every other change, so a
		// write checked against a dry run is refused before the bucket changes.
		// A failure rolls the unban back.
		dctx, cancel := context.WithTimeout(ctx, bucketTimeout)
		defer cancel()
		if _, err := bucketStep(ctx, tx, effects.BucketDelete, u.Fence, touched, func() error {
			if err := s.Bucket.Delete(dctx, bannedKey(id)); err != nil && !errors.Is(err, bucket.ErrNotFound) {
				return errors.New("the bucket did not confirm; nothing changed")
			}
			return nil
		}); err != nil {
			return err
		}
		if u.Log != nil {
			return u.Log(ctx, tx, res.Note)
		}
		return nil
	}
}

// UpholdBan is A2 for a ban's appeal: the ban stands and the appeal is answered
// with code and note, which the caller checked. The account's row is locked
// first, then the decision. log, when set, writes the audit rows in the same
// transaction.
func (s *Service) UpholdBan(ctx context.Context, account, event ids.ID, rev int, code string, note *string, by string,
	log func(ctx context.Context, tx pgx.Tx) error) (*modevents.Event, string, error) {
	var ev *modevents.Event
	handle := ""
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		a, err := lockAccount(ctx, tx, account)
		if err != nil {
			return err
		}
		if a == nil {
			return errors.New("refused: the account is gone. Nothing changed")
		}
		if a.Handle != nil {
			handle = *a.Handle
		}
		if ev, err = modevents.Lock(ctx, tx, event); err != nil {
			return err
		}
		if ev == nil || ev.Kind != modevents.KindBan || ev.Account != account {
			return errors.New("refused: that decision is not a ban of the account given with --account. Nothing changed")
		}
		if ev.State != modevents.StateActive {
			return modevents.ErrNotActive
		}
		if err := modevents.CheckRev(ev, &rev); err != nil {
			return err
		}
		if err := modevents.Uphold(ctx, tx, ev, code, note, by, s.now()); err != nil {
			return err
		}
		if log != nil {
			return log(ctx, tx)
		}
		return nil
	})
	return ev, handle, err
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
		if was != nil && was.UnixMilli() != obj.At {
			// Banned at the restore point by another ban than the object's: the
			// object's stands, with its own time, so the backfill ends the old
			// ban's decision and gives this one its own. The same ban has the
			// same millisecond.
			if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = $2, ban_rule = $3 WHERE id = $1`,
				obj.AccountID, time.UnixMilli(obj.At), obj.Rule); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', $2, $3)`, obj.AccountID, obj.Rule, now); err != nil {
				return err
			}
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
			if err := BanTeamGreeting(ctx, tx, s.Cfg.TeamAccount, obj.AccountID, now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', $2, $3)`, obj.AccountID, obj.Rule, now); err != nil {
				return err
			}
		}
	}
	// The account's tombstones become exactly the object's tags. A tag another
	// ban holds too keeps that ban's row.
	if _, err := tx.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, obj.AccountID); err != nil {
		return err
	}
	for _, t := range obj.Tags {
		if _, err := tx.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (tag, account_id) DO NOTHING`,
			[]byte(t), obj.AccountID, now); err != nil {
			return err
		}
	}
	return nil
}

// bucketStep is every bucket change of a ban or an unban: reported to the
// command's effects first (a dry run stops here; a write that differs from its
// dry run is refused here), then its fence, then the change. touched and did
// are set once the change was tried: a failed one may have landed too.
func bucketStep(ctx context.Context, tx pgx.Tx, step string, fence func(context.Context) error, touched *bool, change func() error) (did bool, err error) {
	skip, err := effects.Bucket(ctx, tx, step)
	if err != nil || skip {
		return false, err
	}
	if err := runFence(ctx, fence); err != nil {
		return false, err
	}
	*touched = true
	return true, change()
}

// runFence runs a bucket change's fence, when there is one.
func runFence(ctx context.Context, fence func(context.Context) error) error {
	if fence == nil {
		return nil
	}
	return fence(ctx)
}
