package comments

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The operator's moves on one comment, each with its event in the same
// transaction (docs/research/mod-notices-design.md §5, §8). Every move
// says what the operator believes the target is (Target): a comment whose
// author is not that account, or whose decision is not at that revision,
// changes nothing.

// Target is what the operator read before acting.
type Target struct {
	// Account is the comment's author; nil means "none" (the author's
	// account is gone).
	Account *ids.ID
	// Rev is the revision of the comment's active decision, or with none
	// active its last decision's (comments show's target_rev); nil when the
	// operator saw none.
	Rev *int
	// Incarnation is the comment as the operator read it (comments show's
	// incarnation); nil when not given. An author can delete a comment and
	// post again under the same id: a hold, removal or restore given the token
	// never acts on another comment than the one read (lead, 2026-12-11).
	Incarnation *string
	// By is who decides (PLAIN_OPERATOR), recorded on the event.
	By  string
	Now time.Time
	// Log, when set, writes the command's audit rows in the move's own
	// transaction, so a change is never committed without them.
	Log func(ctx context.Context, tx pgx.Tx) error
	// Moved, when set, does the same for Hold, Remove, Restore and
	// Unsilence, from what the move did. A move that changed nothing
	// ("already held") writes none.
	Moved func(ctx context.Context, tx pgx.Tx, res *Result) error
	// Unmoved, when set, runs in the transaction of a move that changed
	// nothing ("already held"), last.
	Unmoved func(ctx context.Context, tx pgx.Tx, res *Result) error
}

func (t Target) log(ctx context.Context, tx pgx.Tx) error {
	if t.Log == nil {
		return nil
	}
	return t.Log(ctx, tx)
}

// Incarnation is a comment's token in comments show, opaque to the
// operator: "this comment in this state" (the lead, 2026-12-11). It joins
// the number the database gave the comment when it was inserted (0031's
// comment_incarnations, by either build; no other comment under any id has
// it; for a comment from before that migration, its time of posting, which
// no numbered comment shares) and the comment's stamp (0031's
// target_stamps: every change of the comment or of one of its decisions,
// by either build, retention included, sets it to a new value of one
// sequence, in the changing transaction; 0 before the first). The stamp's
// row stays while the comment does, so a token read before any change
// never matches one read after it, whatever the change was (the lead's
// ruling after reviews 97 and 99; reviews 89, 96-1, 97-1, 99-4).
func Incarnation(ctx context.Context, q db.Querier, id ids.ID) (string, error) {
	var t IncarnationParts
	var created time.Time
	err := q.QueryRow(ctx, `SELECT created_at, `+IncarnationSQL+` FROM comments c WHERE c.id = $1`, id).Scan(append([]any{&created}, t.Dest()...)...)
	if err != nil {
		return "", err
	}
	return t.Token(created), nil
}

// IncarnationSQL is a comment's token columns (IncarnationParts' order),
// for a statement that reads the comment row (alias c) with them: comments
// show prints the token of the very comment, in the very state, it prints
// (review 92-1).
const IncarnationSQL = `(SELECT ci.n FROM comment_incarnations ci WHERE ci.comment_id = c.id),
	coalesce((SELECT s.stamp FROM target_stamps s WHERE s.target = 'c:' || c.id), 0)`

// IncarnationParts are IncarnationSQL's columns: the incarnation number
// (nil: a comment from before 0031) and the stamp.
type IncarnationParts struct {
	N     *int64
	Stamp int64
}

// Dest is the parts' scan destinations, in IncarnationSQL's order.
func (p *IncarnationParts) Dest() []any {
	return []any{&p.N, &p.Stamp}
}

// Token is the parts' opaque token, with the comment's time of posting.
func (p IncarnationParts) Token(created time.Time) string {
	head := "t" + strconv.FormatInt(created.UnixMicro(), 36)
	if p.N != nil {
		head = "n" + strconv.FormatInt(*p.N, 36)
	}
	return head + "." + strconv.FormatInt(p.Stamp, 36)
}

// checkIncarnation refuses a move given the token of another comment than
// the one under the id now. Read under the comment's lock.
func checkIncarnation(ctx context.Context, tx pgx.Tx, c *row, t Target) error {
	if t.Incarnation == nil {
		return nil
	}
	now, err := Incarnation(ctx, tx, c.ID)
	if err != nil {
		return err
	}
	if *t.Incarnation != now {
		return errors.New("refused: the comment is not the one you read (it changed, or was posted again under its id, since); read it again with comments show. Nothing changed")
	}
	return nil
}

// moved runs a move's body under moveGuarded, then its audit rows
// (Target.Moved) in the same transaction when it changed something.
func (t Target) moved(ctx context.Context, pool db.Beginner, id ids.ID, res **Result, fn func(tx pgx.Tx, c, root *row) error) error {
	return moveGuarded(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
		if err := fn(tx, c, root); err != nil {
			return err
		}
		if *res != nil && strings.HasPrefix((*res).Note, "already held") {
			if t.Unmoved == nil {
				return nil
			}
			return t.Unmoved(ctx, tx, *res)
		}
		if t.Moved == nil || *res == nil {
			return nil
		}
		return t.Moved(ctx, tx, *res)
	})
}

// Result is what a move did, for the command's one line.
type Result struct {
	Comment ids.ID
	Host    string
	Author  *ids.ID
	Body    *string
	State   string // the comment's state after the move
	Event   *modevents.Event
	// Note says more in a few words: "already held", "retracted", "the
	// decision alone" and the like. Empty when the move is the plain one.
	Note string
}

func result(c *row, state string) *Result {
	return &Result{Comment: c.ID, Host: c.Host, Author: c.Account, Body: c.Body, State: state}
}

// moveGuarded runs one operator move under the lock order of package
// modevents: the comment's open reporters' account rows (their quiet
// entries are written when the move closes their reports; Delete Account
// takes an account row before any comment), then the author's guard (the
// lock a deletion of that account and the author's own writes also take),
// then the comment's root and the comment, then the comment's reports. The
// author and the reporters are read without a lock first; if either
// changed before the comment's lock (a new report locks the comment, so the
// set is fixed from there), the transaction starts over.
func moveGuarded(ctx context.Context, pool db.Beginner, id ids.ID, fn func(tx pgx.Tx, c, root *row) error) error {
	return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var author *ids.ID
		err := tx.QueryRow(ctx, `SELECT account_id FROM comments WHERE id = $1`, id).Scan(&author)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrNoComment
		}
		if err != nil {
			return err
		}
		reporters, err := collectIDs(tx.Query(ctx, `SELECT DISTINCT reporter FROM comment_reports WHERE comment_id = $1 AND state = 'open'
			ORDER BY reporter`, id))
		if err != nil {
			return err
		}
		if reporters == nil {
			reporters = []ids.ID{} // NOT (x = ANY(NULL)) would hide a new reporter
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = ANY($1) ORDER BY id FOR KEY SHARE`, reporters); err != nil {
			return err
		}
		if author != nil {
			if err := guard(ctx, tx, *author); err != nil {
				return err
			}
		}
		c, root, err := lockWithRoot(ctx, tx, id)
		if err != nil {
			return err
		}
		if c == nil {
			return ErrNoComment
		}
		if !sameAccount(c.Account, author) {
			return errStartOver
		}
		// A reporter who reported after the first read: its account row was
		// not taken, and taking it now, under the comment, could wait on its
		// Delete Account, which waits on this comment's root.
		var joined bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comment_reports WHERE comment_id = $1 AND state = 'open'
			AND NOT (reporter = ANY($2)))`, id, reporters).Scan(&joined); err != nil {
			return err
		}
		if joined {
			return errStartOver
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM comment_reports WHERE comment_id = $1 ORDER BY id FOR UPDATE`, id); err != nil {
			return err
		}
		return fn(tx, c, root)
	})
}

func sameAccount(a, b *ids.ID) bool {
	return (a == nil && b == nil) || (a != nil && b != nil && *a == *b)
}

// ErrWrongAccount: the comment's author is not the account the operator
// named.
var ErrWrongAccount = errors.New("refused: the comment's author is not the account given with --account (read it again). Nothing changed")

func checkAccount(c *row, t Target) error {
	if !sameAccount(c.Account, t.Account) {
		return ErrWrongAccount
	}
	return nil
}

// openReports lists the comment's open reports: the ones a hold rests on.
func openReports(ctx context.Context, tx pgx.Tx, comment ids.ID) ([]ids.ID, error) {
	rows, err := tx.Query(ctx, `SELECT id FROM comment_reports WHERE comment_id = $1 AND state = 'open' ORDER BY id`, comment)
	return collectIDs(rows, err)
}

func collectIDs(rows pgx.Rows, err error) ([]ids.ID, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// Hold moves a visible comment to held, hidden from all with its
// sub-thread, and records E1 (quiet: no toast, no push). Held already: it
// says so and changes nothing, so a repeat after a lost answer is safe.
func Hold(ctx context.Context, pool db.Beginner, id ids.ID, t Target) (*Result, error) {
	var res *Result
	err := t.moved(ctx, pool, id, &res, func(tx pgx.Tx, c, root *row) error {
		res = result(c, c.State)
		if err := checkAccount(c, t); err != nil {
			return err
		}
		if err := checkIncarnation(ctx, tx, c, t); err != nil {
			return err
		}
		ev, err := modevents.ActiveForComment(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		res.Event = ev
		if c.State == "held" {
			res.Note = "already held; nothing changed"
			return nil
		}
		if c.State != "visible" {
			return errors.New("refused: only a visible comment can be held; this one is " + c.State + ". Nothing changed")
		}
		if err := checkTarget(ctx, tx, c.ID, ev, t.Rev); err != nil {
			return err
		}
		if err := setState(ctx, tx, c, root, "held"); err != nil {
			return err
		}
		res.State = "held"
		if c.Account == nil {
			return nil
		}
		reports, err := openReports(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		res.Event, err = modevents.RecordComment(ctx, tx, modevents.NewComment{Account: *c.Account, Comment: c.ID, Host: c.Host,
			Body: c.Body, Phase: modevents.PhaseHidden, By: t.By, Reports: reports, Now: t.Now})
		return err
	})
	return res, err
}

// AutoHold holds a visible comment that the rule's count of reporters
// reached, records E1 with auto set and the counted reports as what it
// rests on, and writes why in ops_log, in one transaction under the
// author's guard and the comment's locks. It reports whether it held the
// comment. A comment that is not visible, or a day that used its holds,
// is left alone.
func AutoHold(ctx context.Context, pool db.Beginner, id ids.ID, rule HoldRule, now time.Time) (bool, error) {
	if rule.Reporters < 2 {
		return false, nil
	}
	held := false
	err := moveGuarded(ctx, pool, id, func(tx pgx.Tx, c, root *row) error {
		held = false
		if c.State != "visible" || c.Account == nil {
			return nil
		}
		rows, err := tx.Query(ctx, `SELECT DISTINCT ON (r.reporter) r.id FROM comment_reports r JOIN accounts a ON a.id = r.reporter
			JOIN comments c ON c.id = r.comment_id WHERE r.comment_id = $1 AND`+counted+` ORDER BY r.reporter, r.created_at`, c.ID, interval(rule.MinAge))
		reports, err := collectIDs(rows, err)
		if err != nil || len(reports) < rule.Reporters {
			return err
		}
		// The day's cap, counted from the log under a lock of its own, so
		// two holds at once cannot both take the last one.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('plain-auto-hold'))`); err != nil {
			return err
		}
		day := now.UTC().Truncate(24 * time.Hour)
		var today int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM ops_log WHERE command = $1 AND at >= $2`, AutoHoldCommand, day).Scan(&today); err != nil {
			return err
		}
		if rule.PerDay > 0 && today >= rule.PerDay {
			return nil
		}
		if err := setState(ctx, tx, c, root, "held"); err != nil {
			return err
		}
		if _, err := modevents.RecordComment(ctx, tx, modevents.NewComment{Account: *c.Account, Comment: c.ID, Host: c.Host,
			Body: c.Body, Phase: modevents.PhaseHidden, Auto: len(reports) >= modevents.AutoReporters, By: "auto", Reports: reports, Now: now}); err != nil {
			return err
		}
		why := fmt.Sprintf("%s: %d reporters (accounts %d+ days old, active, not banned, not blocked by the author)",
			c.ID, len(reports), int(rule.MinAge/(24*time.Hour)))
		// The author named only while the account exists; the log lock last,
		// as the operator's log rows do (modevents.LockLogShared).
		if err := modevents.LockLogShared(ctx, tx, *c.Account); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO ops_log (at, command, account_id, note)
			VALUES ($1, $2, (SELECT a.id FROM accounts a WHERE a.id = $3), $4)`, now, AutoHoldCommand, *c.Account, why); err != nil {
			return err
		}
		held = true
		return nil
	})
	if errors.Is(err, ErrNoComment) {
		return false, nil
	}
	return held, err
}

// checkTarget checks the operator's --rev for a hold or a removal: the
// active decision's revision, or with none active, the comment's last
// decision's (none when it never had one): a delayed command never decides
// again after a restore it did not see. An active decision the comment
// moved past was refused when it was locked (modevents.ActiveForComment).
func checkTarget(ctx context.Context, tx pgx.Tx, comment ids.ID, ev *modevents.Event, rev *int) error {
	if ev != nil {
		return modevents.CheckRev(ev, rev)
	}
	last, err := modevents.CommentRev(ctx, tx, comment)
	if err != nil {
		return err
	}
	return modevents.CheckNew(last, rev)
}

// Silent is a silent removal's two requirements (design §3): rule 6 and
// the operator's written reason.
type Silent struct {
	Reason string
}

// Remove moves a visible or held comment to removed for good, closes its
// reports and records E2, or E3 for a held comment with an active hold
// decision (refused while an appeal of the hold waits: answer it). A
// comment already removed or deleted is refused, so a repeat changes
// nothing. silent, when set, is only for a visible comment with no
// decision, under rule 6 with a reason: the event is never listed.
func Remove(ctx context.Context, pool db.Beginner, id ids.ID, t Target, rule int, silent *Silent) (*Result, error) {
	var res *Result
	err := t.moved(ctx, pool, id, &res, func(tx pgx.Tx, c, root *row) error {
		res = result(c, c.State)
		if err := checkAccount(c, t); err != nil {
			return err
		}
		if err := checkIncarnation(ctx, tx, c, t); err != nil {
			return err
		}
		ev, err := modevents.ActiveForComment(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		res.Event = ev
		if c.State != "visible" && c.State != "held" {
			return errors.New("refused: the comment is already " + c.State + ". Nothing changed")
		}
		if err := checkTarget(ctx, tx, c.ID, ev, t.Rev); err != nil {
			return err
		}
		if silent != nil {
			switch {
			case rule != modevents.SilentRule || silent.Reason == "":
				return errors.New("refused: --silent is only for rule 6 (spam and scams) with --reason. Nothing changed")
			case c.State != "visible" || ev != nil:
				return errors.New("refused: --silent is only for a visible comment with no decision; its author may have seen this one. Nothing changed")
			}
		}
		if err := setState(ctx, tx, c, root, "removed"); err != nil {
			return err
		}
		res.State = "removed"
		reports, err := closeReports(ctx, tx, c.ID, "removed", t.Now)
		if err != nil {
			return err
		}
		if c.Account == nil {
			return nil
		}
		if ev != nil {
			return modevents.Remove(ctx, tx, ev, rule, t.By, reports, t.Now)
		}
		n := modevents.NewComment{Account: *c.Account, Comment: c.ID, Host: c.Host, Body: c.Body, Phase: modevents.PhaseRemoved,
			Rule: &rule, By: t.By, Reports: reports, Now: t.Now}
		if silent != nil {
			n.Silent, n.SilentReason = true, silent.Reason
		}
		res.Event, err = modevents.RecordComment(ctx, tx, n)
		return err
	})
	return res, err
}

// restorable says why a held or removed comment cannot be made visible
// again, or "".
func restorable(c *row) string {
	switch {
	case c.State != "held" && c.State != "removed":
		return "it is " + c.State
	case c.Account == nil:
		return "its author's account is gone"
	case c.Body == nil:
		return "its author deleted it"
	}
	return ""
}

// restoreLocked makes a held or removed comment visible, closes a hold's
// reports as no_action, and reports whether a reader can read it again
// (its root is live, its author not banned, its site's comments not off).
func restoreLocked(ctx context.Context, tx pgx.Tx, c, root *row, now time.Time) (bool, error) {
	from := c.State
	if err := setState(ctx, tx, c, root, "visible"); err != nil {
		return false, err
	}
	c.State = "visible"
	if from == "held" {
		if _, err := closeReports(ctx, tx, c.ID, "no_action", now); err != nil {
			return false, err
		}
	}
	ok, err := readableLocked(ctx, tx, c, root, now)
	if err != nil || !ok {
		return false, err
	}
	mode, err := modeOf(ctx, tx, c.Host)
	return err == nil && !hidden(mode), err
}

// Restore makes a held or removed comment visible again (E4, E5; A3 for a
// waiting appeal). With mistake, when nothing has told the person yet, the
// decision is retracted instead (E8): never listed, nothing sent. A
// comment with no decision (restricted before events, or aged out) is
// restored and nobody is told.
func Restore(ctx context.Context, pool db.Beginner, id ids.ID, t Target, mistake bool) (*Result, error) {
	var res *Result
	err := t.moved(ctx, pool, id, &res, func(tx pgx.Tx, c, root *row) error {
		res = result(c, c.State)
		if err := checkAccount(c, t); err != nil {
			return err
		}
		if err := checkIncarnation(ctx, tx, c, t); err != nil {
			return err
		}
		ev, err := modevents.ActiveForComment(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		res.Event = ev
		if why := restorable(c); why != "" {
			return errors.New("refused: the comment cannot be restored: " + why + ". Nothing changed")
		}
		if err := modevents.CheckRev(ev, t.Rev); err != nil {
			return err
		}
		restored, err := restoreLocked(ctx, tx, c, root, t.Now)
		if err != nil {
			return err
		}
		res.State = "visible"
		if ev == nil {
			res.Note = "no decision to undo; nobody is told"
			return nil
		}
		if mistake {
			ok, err := modevents.Retractable(ctx, tx, ev)
			if err != nil {
				return err
			}
			if ok {
				res.Note = "retracted: the person was never told"
				return modevents.Retract(ctx, tx, ev, t.Now)
			}
			res.Note = "already told: reversed, and the person is told"
		}
		_, err = modevents.Reverse(ctx, tx, ev, modevents.Reversal{Restored: &restored, By: t.By, Now: t.Now})
		return err
	})
	return res, err
}

// Unsilence is E10: a silent removal becomes an ordinary one, listed and
// appealable.
func Unsilence(ctx context.Context, pool db.Beginner, id ids.ID, t Target) (*Result, error) {
	var res *Result
	err := t.moved(ctx, pool, id, &res, func(tx pgx.Tx, c, root *row) error {
		res = result(c, c.State)
		if err := checkAccount(c, t); err != nil {
			return err
		}
		if err := checkIncarnation(ctx, tx, c, t); err != nil {
			return err
		}
		ev, err := modevents.ActiveForComment(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		res.Event = ev
		if ev == nil {
			return errors.New("refused: the comment has no active decision. Nothing changed")
		}
		if err := modevents.CheckRev(ev, t.Rev); err != nil {
			return err
		}
		reports, err := collectIDs(tx.Query(ctx, `SELECT id FROM comment_reports WHERE comment_id = $1 AND outcome = 'removed'`, c.ID))
		if err != nil {
			return err
		}
		return modevents.Unsilence(ctx, tx, ev, reports, t.Now)
	})
	return res, err
}

// onEvent runs fn on a comment event under design §6's locks: the
// comment's when its row exists (moveGuarded), else the account's guard
// alone; then the event row. It refuses an event of another account, one
// that is not active, and one its comment moved past (modevents.Lock).
func onEvent(ctx context.Context, pool db.Beginner, eventID ids.ID, t Target, fn func(tx pgx.Tx, ev *modevents.Event, c, root *row) error) error {
	var seen *modevents.Event
	if err := db.Tx(ctx, pool, pgx.TxOptions{AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		var err error
		seen, err = modevents.Get(ctx, tx, eventID)
		return err
	}); err != nil {
		return err
	}
	if seen == nil || seen.Kind != modevents.KindComment || seen.Comment == nil {
		return errors.New("no such comment decision")
	}
	locked := func(tx pgx.Tx, c, root *row) error {
		ev, err := modevents.Lock(ctx, tx, eventID)
		if err != nil {
			return err
		}
		if ev == nil {
			return errors.New("no such comment decision")
		}
		if t.Account == nil || ev.Account != *t.Account {
			return errors.New("refused: the decision belongs to another account than --account (read it again). Nothing changed")
		}
		if ev.State != modevents.StateActive {
			return modevents.ErrNotActive
		}
		if err := modevents.CheckRev(ev, t.Rev); err != nil {
			return err
		}
		return fn(tx, ev, c, root)
	}
	err := moveGuarded(ctx, pool, *seen.Comment, func(tx pgx.Tx, c, root *row) error { return locked(tx, c, root) })
	if !errors.Is(err, ErrNoComment) {
		return err
	}
	// The comment's row is gone (its thread expired): the decision stands
	// alone.
	return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// The account's row first (FOR SHARE, as a report takes it): an
		// account deleted meanwhile, or by the previous build, gets no guard
		// back; its decision goes with retention (review 114-1).
		var one int
		err := tx.QueryRow(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR SHARE`, seen.Account).Scan(&one)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrAccountGone
		}
		if err != nil {
			return err
		}
		if err := guard(ctx, tx, seen.Account); err != nil {
			return err
		}
		var exists bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM comments WHERE id = $1)`, *seen.Comment).Scan(&exists); err != nil {
			return err
		}
		if exists {
			return errStartOver
		}
		return locked(tx, nil, nil)
	})
}

// ErrAccountGone: the decision's account was deleted; nothing is done on
// its behalf (its decisions go with retention).
var ErrAccountGone = errors.New("refused: the account was deleted. Nothing changed")

// UpholdAppeal is A2 on a comment's decision. For a hidden comment it is
// the removal (E3, rule needed, no code or note): the comment is removed
// and its reports closed as removed. For a removed one the decision stands
// with code and note.
func UpholdAppeal(ctx context.Context, pool db.Beginner, eventID ids.ID, t Target, rule *int, code string, note *string) (*Result, error) {
	var res *Result
	err := onEvent(ctx, pool, eventID, t, func(tx pgx.Tx, ev *modevents.Event, c, root *row) error {
		res = &Result{Event: ev}
		if c != nil {
			res = result(c, c.State)
			res.Event = ev
		}
		if *ev.Phase == modevents.PhaseHidden {
			if rule == nil {
				return errors.New("refused: upholding a hidden comment's appeal removes it: --rule <1-11> is needed. Nothing changed")
			}
			if code != "" || note != nil {
				return errors.New("refused: upholding a hidden comment's appeal is its removal; the removal and its rule are the answer (no --answer or --note). Nothing changed")
			}
			var reports []ids.ID
			if c != nil && (c.State == "visible" || c.State == "held") {
				if err := setState(ctx, tx, c, root, "removed"); err != nil {
					return err
				}
				res.State = "removed"
				var err error
				if reports, err = closeReports(ctx, tx, c.ID, "removed", t.Now); err != nil {
					return err
				}
			}
			if err := modevents.UpholdHidden(ctx, tx, ev, *rule, t.By, reports, t.Now); err != nil {
				return err
			}
			return t.log(ctx, tx)
		}
		if rule != nil {
			return errors.New("refused: --rule is only for upholding a hidden comment's appeal. Nothing changed")
		}
		if code == "" {
			code = "kept"
		}
		if err := modevents.Uphold(ctx, tx, ev, code, note, t.By, t.Now); err != nil {
			return err
		}
		return t.log(ctx, tx)
	})
	return res, err
}

// ReverseDecision is A3 with E4 or E5, from appeals reverse: an appeal of
// the decision must wait. The comment comes back when it can; when it
// cannot (its thread expired), the decision alone is reversed and the
// person is told the comment is not back.
func ReverseDecision(ctx context.Context, pool db.Beginner, eventID ids.ID, t Target, note *string) (*Result, error) {
	var res *Result
	err := onEvent(ctx, pool, eventID, t, func(tx pgx.Tx, ev *modevents.Event, c, root *row) error {
		if ap, err := modevents.AppealOf(ctx, tx, ev.ID, ev.AppealPhase(), true); err != nil {
			return err
		} else if ap == nil || ap.State != modevents.AppealWaiting {
			return modevents.ErrNoAppeal
		}
		res = &Result{Event: ev, Note: "the decision alone: the comment cannot come back"}
		restored := false
		if c != nil {
			res = result(c, c.State)
			res.Event = ev
			if restorable(c) == "" {
				var err error
				if restored, err = restoreLocked(ctx, tx, c, root, t.Now); err != nil {
					return err
				}
				res.State = "visible"
			} else {
				res.Note = "the decision alone: the comment cannot come back (" + restorable(c) + ")"
			}
		}
		if _, err := modevents.Reverse(ctx, tx, ev, modevents.Reversal{Restored: &restored, By: t.By, Note: note, Now: t.Now}); err != nil {
			return err
		}
		return t.log(ctx, tx)
	})
	return res, err
}

// deleteHidden is E9: the author deletes a held or removed comment. The
// text goes, and its decision closes (quietly) with a waiting appeal
// withdrawn. The decision is read before the change, as every decision
// this build moves: the change counts, and the close notes the count.
// One the comment moved past before (a previous build) is left to the
// backfill, which closes it: the author's deletion goes on.
func deleteHidden(ctx context.Context, tx pgx.Tx, c *row, now time.Time) error {
	ev, err := modevents.ActiveForComment(ctx, tx, c.ID)
	if errors.Is(err, modevents.ErrMoved) {
		ev, err = nil, nil
	}
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE comments SET state = 'removed', body = NULL WHERE id = $1`, c.ID); err != nil {
		return err
	}
	if ev == nil {
		return nil
	}
	return modevents.Close(ctx, tx, ev, now)
}
