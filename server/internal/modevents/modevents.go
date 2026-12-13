// Package modevents records what moderation does to a person's comment or
// account (docs/research/mod-notices-design.md §6 to §9): one event per
// restriction, the person's appeals, the reports a decision rests on, and
// the push and email notices still to send. Every function runs inside the
// caller's transaction, after the caller took the action's own locks. It
// imports nothing above the database, so auth, comments and ops all call
// it.
//
// Locks: one order on every path that writes a decision, so no two
// transactions ever wait on each other in a cycle (Postgres would break
// the cycle by aborting one, and db.Tx would run it again):
//
//  1. account_counter (Delete Account only).
//  2. accounts rows, in ascending id order: the affected account (FOR
//     UPDATE: ban, unban, Delete Account, the notices routes, a ban's
//     backfill) and the account of every reporter whose quiet entry the
//     transaction writes (FOR KEY SHARE). A path that closes reports takes
//     its reporters' rows here, before anything below; comments' moves
//     check, once the comment is locked, that no reporter joined since, and
//     start over when one did.
//     Then the floors' lock (LockFloor), on every path that adds a row to
//     the revision floor (a decision deleted) or the stamp floor (a stamp
//     forgotten), before anything below (review 95-1).
//  3. pending_cases, then account_guard (the author's guard for comment
//     writes and moves).
//  4. The comment's root, then the comment.
//  5. Report rows (reports, comment_reports, ai_reports).
//  6. mod_events rows.
//  7. mod_appeals, report_holds, report_keeps, mod_outbox.
//
// A new event row is inserted after its report rows are written
// (KeepReports), so even a fresh decision keeps 5 before 6. The tests
// comments.TestReporterDeletionNeverDeadlocks and
// notices.TestBackfillWaitsForUnban run the paths that broke this order
// concurrently, many times, and fail on any deadlock.
package modevents

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/effects"
	"plainbrowser.com/server/internal/ids"
)

// The fixed numbers of design §7.
const (
	// AppealWindow is how long a decision can be appealed, from the first
	// time an app acknowledged showing it.
	AppealWindow = 90 * 24 * time.Hour
	// OutboxHold is how long a push or an email waits before it leaves, so
	// a mistake (--mistake) retracts it.
	OutboxHold = 10 * time.Minute
	// HoldLife caps how long a report is kept for a decision: 180 days
	// after the decision.
	HoldLife = 180 * 24 * time.Hour
)

// Kinds, phases and states.
const (
	KindComment = "comment"
	KindBan     = "ban"
	KindReport  = "report"

	PhaseHidden  = "hidden"
	PhaseRemoved = "removed"
	PhaseBan     = "ban" // an appeal's phase for a ban

	StateActive    = "active"
	StateReversed  = "reversed"
	StateRetracted = "retracted"
	StateClosed    = "closed"

	AppealWaiting   = "waiting"
	AppealUpheld    = "upheld"
	AppealReversed  = "reversed"
	AppealWithdrawn = "withdrawn"
)

// SilentRule is the one rule a silent removal may name (design §3: only
// deceptive bulk commercial spam, DSA Art. 17(2)).
const SilentRule = 6

// Errors a command reports to the operator. Nothing changed when one is
// returned.
var (
	ErrNotActive     = errors.New("refused: the decision is no longer active (reversed, retracted or closed). Nothing changed")
	ErrAppealWaiting = errors.New("refused: an appeal of this decision waits; answer it with appeals uphold or appeals reverse. Nothing changed")
	ErrNoAppeal      = errors.New("refused: no appeal of the current decision waits. Nothing changed")
	// ErrMoved: the target changed since this decision (Lock).
	ErrMoved = errors.New("refused: the target changed since this decision (a previous build changed it without a decision); run notices backfill, then read it again. Nothing changed")
)

// Event is one row of mod_events.
type Event struct {
	ID           ids.ID
	Account      ids.ID
	Kind         string
	Phase        *string
	Rule         *int
	Auto         bool
	Basis        *string
	At           time.Time
	Silent       bool
	SilentReason *string
	Source       *string
	Comment      *ids.ID
	Host         *string
	Body         *string
	State        string
	Restored     *bool
	ReversedAt   *time.Time
	DecidedBy    *string
	Rev          int
	ToastRev     int
	SeenRev      int
	// SeenBy is the session whose acknowledgment counted SeenRev seen: of
	// two phones that ask at once, only its toast shows.
	SeenBy      *ids.ID
	ShownAt     *time.Time
	AppealUntil *time.Time
	// ToldAt is when a push or an email of the decision was first tried:
	// from then on the person may have been told, and --mistake no longer
	// retracts. It outlives the outbox rows.
	ToldAt     *time.Time
	ChangedAt  time.Time
	Backfilled bool
	ReportID   *ids.ID
	Outcome    *string
}

// Columns are mod_events' columns in Scan's order.
const Columns = `id, account_id, kind, phase, rule, auto, basis, at, silent, silent_reason, source, comment_id, host, body, state,
	restored, reversed_at, decided_by, rev, toast_rev, seen_rev, shown_at, appeal_until, changed_at, backfilled, report_id, outcome, told_at, seen_by`

// Scan reads one event; nil without an error when there is no row. extra
// receives columns selected after Columns.
func Scan(row pgx.Row, extra ...any) (*Event, error) {
	var e Event
	dest := []any{&e.ID, &e.Account, &e.Kind, &e.Phase, &e.Rule, &e.Auto, &e.Basis, &e.At, &e.Silent, &e.SilentReason, &e.Source,
		&e.Comment, &e.Host, &e.Body, &e.State, &e.Restored, &e.ReversedAt, &e.DecidedBy, &e.Rev, &e.ToastRev, &e.SeenRev,
		&e.ShownAt, &e.AppealUntil, &e.ChangedAt, &e.Backfilled, &e.ReportID, &e.Outcome, &e.ToldAt, &e.SeenBy}
	err := row.Scan(append(dest, extra...)...)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &e, nil
}

// ScanAll reads every event of rows.
func ScanAll(rows pgx.Rows, err error) ([]*Event, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (*Event, error) { return Scan(r) })
}

// AppealPhase is the phase an appeal of the event's current decision has.
func (e *Event) AppealPhase() string {
	if e.Kind == KindBan {
		return PhaseBan
	}
	if e.Phase != nil {
		return *e.Phase
	}
	return ""
}

// Standing reports a restriction still in force: an active ban, or an
// active hold of a comment whose row still exists (the caller says).
func (e *Event) Standing(commentExists bool) bool {
	if e.State != StateActive {
		return false
	}
	return e.Kind == KindBan || (e.Kind == KindComment && e.Phase != nil && *e.Phase == PhaseHidden && commentExists)
}

// Get reads one event without a lock.
func Get(ctx context.Context, q db.Querier, id ids.ID) (*Event, error) {
	return Scan(q.QueryRow(ctx, `SELECT `+Columns+` FROM mod_events WHERE id = $1`, id))
}

// The one rule for a decision and its target (a comment, or an account's
// ban). Triggers count every change of a target in target_changes, in the
// changing transaction, whichever build writes it (0031): a comment's
// insert, delete, state, and whether it has text; an account's ban. A
// decision notes the count at each of its revisions (0032): this build
// changes the target first and the decision after, in one transaction. A
// decision describes its target while the two agree, or while the only
// change since is the comment row's deletion (its thread expired: the
// decision stands alone; an id taken again after it never agrees). A
// reversed ban never describes its target while the account is banned now
// (a deploy-overlap backfill reverses the old ban and makes the
// replacement at the same count). A
// count that moved on means the previous build changed the target without
// a decision during the deploy overlap; what it did does not matter. Every
// path that acts on a decision locks it through Lock, ActiveForComment or
// ActiveBan, which refuse such a decision with ErrMoved; the outbox
// (LockSend) drops its notices; the backfill decides again.
const currentSQL = `((e.changes_seen = coalesce(t.n, 0) OR coalesce(t.last = 'delete' AND e.changes_seen = t.n - 1, false))
	AND NOT (e.kind = 'ban' AND e.state = 'reversed' AND EXISTS (SELECT 1 FROM accounts acc WHERE acc.id = e.account_id AND acc.banned_at IS NOT NULL)))`

// fromTarget joins a decision (e) to its target's count (t).
const fromTarget = ` FROM mod_events e LEFT JOIN target_changes t
	ON t.target = CASE e.kind WHEN 'comment' THEN 'c:' || e.comment_id WHEN 'ban' THEN 'b:' || e.account_id END `

// lock locks one decision FOR UPDATE and says whether it is its target's.
func lock(ctx context.Context, tx pgx.Tx, where string, arg any) (*Event, bool, error) {
	var current bool
	ev, err := Scan(tx.QueryRow(ctx, `SELECT `+Columns+`, `+currentSQL+fromTarget+`WHERE `+where+` FOR UPDATE OF e`, arg), &current)
	return ev, current, err
}

func checked(ev *Event, current bool, err error) (*Event, error) {
	if err != nil || ev == nil {
		return ev, err
	}
	if !current {
		return nil, ErrMoved
	}
	return ev, nil
}

// Lock locks one event FOR UPDATE; ErrMoved when its target changed since.
func Lock(ctx context.Context, tx pgx.Tx, id ids.ID) (*Event, error) {
	return checked(lock(ctx, tx, `e.id = $1`, id))
}

// Current says, without a lock, whether a decision is still its target's
// (the rule Lock applies); false for one that does not exist.
func Current(ctx context.Context, q db.Querier, id ids.ID) (bool, error) {
	var current bool
	err := q.QueryRow(ctx, `SELECT `+currentSQL+fromTarget+`WHERE e.id = $1`, id).Scan(&current)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	return current, err
}

// CurrentAll says, without a lock, which of the given decisions are still
// their targets' (the rule Lock applies), in one query.
func CurrentAll(ctx context.Context, q db.Querier, list []ids.ID) (map[ids.ID]bool, error) {
	out := make(map[ids.ID]bool, len(list))
	if len(list) == 0 {
		return out, nil
	}
	rows, err := q.Query(ctx, `SELECT e.id, `+currentSQL+fromTarget+`WHERE e.id = ANY($1)`, list)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id ids.ID
		var current bool
		if err := rows.Scan(&id, &current); err != nil {
			return nil, err
		}
		out[id] = current
	}
	return out, rows.Err()
}

// LockSend locks one event for the outbox, which drops the notices of one
// whose target changed since (current false) instead of refusing.
func LockSend(ctx context.Context, tx pgx.Tx, id ids.ID) (ev *Event, current bool, err error) {
	return lock(ctx, tx, `e.id = $1`, id)
}

// ActiveForComment locks the active event of a comment, or returns nil;
// ErrMoved when the comment changed since it.
func ActiveForComment(ctx context.Context, tx pgx.Tx, comment ids.ID) (*Event, error) {
	return checked(lock(ctx, tx, activeComment, comment))
}

// ActiveBan locks the active ban event of an account, or returns nil;
// ErrMoved when the account's ban changed since it.
func ActiveBan(ctx context.Context, tx pgx.Tx, account ids.ID) (*Event, error) {
	return checked(lock(ctx, tx, activeBan, account))
}

const (
	activeComment = `e.comment_id = $1 AND e.kind = 'comment' AND e.state = 'active'`
	activeBan     = `e.account_id = $1 AND e.kind = 'ban' AND e.state = 'active'`
)

// adopt makes a decision its target's again: the backfill's word for one
// whose comment is gone, or whose change it cannot name, so the operator
// can answer it. Always as a new revision (reviews 67 and 69): while the
// decision was not its target's, every answer about it withheld something
// (a read showed no toast, an acknowledgment claimed none and started no
// window, the outbox dropped its push or email), and an app keeps what it
// read of a revision. A new revision is what every app takes over the
// facts it kept of the old one: unseen, with its toast when the old
// revision's was owed and never claimed (one claimed before stays seen and
// quiet), its window starting at the next claimed acknowledgment (one
// started before stands). Its notices go on with it: a row still waiting
// moves to the new revision, and one the outbox dropped (moved_on) is
// queued again (a dropped row reached nobody: one a device took ends as
// sent). The caller holds the decision's lock, which every send takes too.
func adopt(ctx context.Context, tx pgx.Tx, e *Event, now time.Time) error {
	owed := e.ToastRev == e.Rev && (e.SeenRev < e.Rev || e.SeenBy == nil)
	claimed := e.SeenRev >= e.Rev && e.SeenBy != nil
	old, rev := e.Rev, e.Rev+1
	if owed {
		e.ToastRev = rev
	}
	if claimed {
		e.SeenRev = rev
	}
	e.Rev, e.ChangedAt = rev, now
	told(ctx, tx, e)
	// The new revision notes the target's count (mod_events_changes_seen).
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET rev = $2, toast_rev = $3, seen_rev = $4, changed_at = $5 WHERE id = $1`,
		e.ID, e.Rev, e.ToastRev, e.SeenRev, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET rev = $3 WHERE event_id = $1 AND rev = $2 AND state = 'pending'`,
		e.ID, old, rev); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO mod_outbox (event_id, account_id, rev, channel, not_before, created_at)
		SELECT event_id, account_id, $3, channel, $4, $5 FROM mod_outbox
		WHERE event_id = $1 AND rev = $2 AND state = 'cancelled' AND outcome = 'moved_on'
		ON CONFLICT DO NOTHING`, e.ID, old, rev, now.Add(OutboxHold), now)
	return err
}

// CheckRev compares the operator's revision with the active decision's.
func CheckRev(ev *Event, rev *int) error {
	switch {
	case ev == nil && rev != nil:
		return errors.New("refused: there is no active decision now (read it again). Nothing changed")
	case ev != nil && rev == nil:
		return fmt.Errorf("refused: the decision is at revision %d; pass --rev %d after reading it. Nothing changed", ev.Rev, ev.Rev)
	case ev != nil && *rev != ev.Rev:
		return fmt.Errorf("refused: the decision is at revision %d, not %d (read it again). Nothing changed", ev.Rev, *rev)
	}
	return nil
}

// CleanText is design §7's rule for free text that reaches a person or a
// terminal (an appeal, the operator's note): line breaks become spaces;
// control and format characters (bidi controls among them) are dropped;
// white space at both ends goes. Invalid UTF-8 is dropped too.
func CleanText(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToValidUTF8(raw, "") {
		switch {
		case r == '\n' || r == '\r' || r == '\t' || r == '\v' || r == '\f' || r == 0x85 || r == 0x2028 || r == 0x2029:
			b.WriteByte(' ')
		case unicode.Is(unicode.Cc, r) || unicode.Is(unicode.Cf, r):
		default:
			b.WriteRune(r)
		}
	}
	return strings.TrimFunc(b.String(), unicode.IsSpace)
}

// Appeal is one row of mod_appeals.
type Appeal struct {
	Event      ids.ID
	Phase      string
	Account    ids.ID
	Text       string
	At         time.Time
	State      string
	AnsweredAt *time.Time
	Code       *string
	Note       *string
	By         *string
}

// AppealColumns are mod_appeals' columns in ScanAppeal's order.
const AppealColumns = `event_id, phase, account_id, text, at, state, answered_at, answer_code, answer_note, answered_by`

// ScanAppeal reads one appeal; nil without an error when there is none.
func ScanAppeal(row pgx.Row) (*Appeal, error) {
	var a Appeal
	err := row.Scan(&a.Event, &a.Phase, &a.Account, &a.Text, &a.At, &a.State, &a.AnsweredAt, &a.Code, &a.Note, &a.By)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &a, nil
}

// AppealOf reads the appeal of one decision (an event and a phase), with
// FOR UPDATE when lock is set.
func AppealOf(ctx context.Context, q db.Querier, event ids.ID, phase string, lock bool) (*Appeal, error) {
	sql := `SELECT ` + AppealColumns + ` FROM mod_appeals WHERE event_id = $1 AND phase = $2`
	if lock {
		sql += ` FOR UPDATE`
	}
	return ScanAppeal(q.QueryRow(ctx, sql, event, phase))
}

func strp(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// NewComment is what an operator's hold or removal, or the automatic
// hold, records (E1, E2): a new active event, and the reports it rests on.
type NewComment struct {
	Account      ids.ID
	Comment      ids.ID
	Host         string
	Body         *string
	Phase        string
	Rule         *int
	Auto         bool
	Silent       bool
	SilentReason string
	By           string
	Reports      []ids.ID
	Now          time.Time
}

// RecordComment inserts E1 or E2. A hold is quiet (no toast); a removal
// that is not silent deserves a toast. Neither sends a push or an email.
func RecordComment(ctx context.Context, tx pgx.Tx, a NewComment) (*Event, error) {
	if a.Phase != PhaseHidden && a.Phase != PhaseRemoved {
		return nil, errors.New("modevents: a comment event is hidden or removed")
	}
	if a.Silent && (a.Phase != PhaseRemoved || a.Rule == nil || *a.Rule != SilentRule || a.SilentReason == "") {
		return nil, errors.New("refused: --silent is only for a removal under rule 6 with --reason. Nothing changed")
	}
	source := "own"
	if len(a.Reports) > 0 {
		source = "report"
	}
	rev, err := nextRev(ctx, tx, `comment_id = $1 AND kind = 'comment'`, a.Comment)
	if err != nil {
		return nil, err
	}
	toast := 0
	if a.Phase == PhaseRemoved && !a.Silent {
		toast = rev
	}
	if !a.Silent {
		if err := KeepReports(ctx, tx, ReportComment, a.Reports, a.Now); err != nil {
			return nil, err
		}
	}
	e := &Event{ID: ids.NewV7(a.Now), Account: a.Account, Kind: KindComment, Phase: &a.Phase, Rule: a.Rule, Auto: a.Auto,
		At: a.Now, Silent: a.Silent, SilentReason: strp(a.SilentReason), Source: &source, Comment: &a.Comment, Host: &a.Host,
		Body: a.Body, State: StateActive, DecidedBy: strp(a.By), Rev: rev, ToastRev: toast, ChangedAt: a.Now}
	if err := insert(ctx, tx, e); err != nil {
		if db.IsUnique(err, "mod_events_comment_active") {
			return nil, errors.New("refused: the comment already has an active decision. Nothing changed")
		}
		return nil, err
	}
	if !a.Silent {
		if err := holdReports(ctx, tx, e.ID, ReportComment, a.Reports, a.Now); err != nil {
			return nil, err
		}
	}
	return e, nil
}

// nextRev is the first revision of a new decision on a target: one more
// than any earlier decision on it and than the floor of deleted ones
// (mod_floor), so revisions never repeat on one comment or one account's
// bans, and a command retried after a lost answer cannot match a newer
// decision with the revision it read of an older one. CommentRev and BanRev
// are a target's revision now: its last decision's; 0 when it has none
// (never had one, or retention deleted them). A change that makes a new decision on a target with an earlier one
// names it (CheckNew), so a delayed command never decides again after a
// reversal it did not see.
func CommentRev(ctx context.Context, q db.Querier, comment ids.ID) (int, error) {
	// The comment's own decisions only: once they are all gone it has none
	// to name (a new one still starts past the floor, nextRevQ).
	var n int
	err := q.QueryRow(ctx, `SELECT coalesce(max(rev), 0) FROM mod_events WHERE comment_id = $1 AND kind = 'comment'`, comment).Scan(&n)
	return n, err
}

func BanRev(ctx context.Context, q db.Querier, account ids.ID) (int, error) {
	// The account's own ban decisions only, as CommentRev.
	var n int
	err := q.QueryRow(ctx, `SELECT coalesce(max(rev), 0) FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, account).Scan(&n)
	return n, err
}

// Generation is an account's generation token (account history's
// generation, reviews 88-2 and 96, opaque to the operator: "this account in
// this state"): the account's whole id (review 99-1), whether its row
// exists (Delete Account changes it, review 97-2), and its stamp (0031's
// target_stamps 'b:<id>'), read in one statement (GenerationSQL). Every
// change of the account's ban (by either build, a deleted account's
// sanctions included) and of its ban decisions (retention included) sets
// the stamp to a new value of one sequence, in the changing transaction.
// When retention forgets the stamp (ForgetBanCounts, a gone account), the
// stamp floor takes a fresh value of the same sequence under the floor's
// lock, and an account with no stamp reads the floor. No value is ever
// given twice, so a later token equals an earlier one only when nothing
// changed the account's ban or its decisions between them, and a command
// read before any change is refused (CheckGeneration). This replaces the
// counts, revisions and floor the token was made of (reviews 91-1, 93-1,
// 95-1, 97-2, 99-4): a sequence needs no argument per path.
func Generation(ctx context.Context, q db.Querier, account ids.ID) (string, error) {
	var stamp string
	var exists bool
	if err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1::uuid), `+GenerationSQL, account).Scan(&exists, &stamp); err != nil {
		return "", err
	}
	return FormatGeneration(account, exists, stamp), nil
}

// GenerationSQL is a generation's column for the account $1, for a
// statement that reads the account's state with it (account history): the
// account's stamp ("s" and the value) or, with none, the stamp floor ("f"
// and the value). The two never share a value.
const GenerationSQL = `coalesce((SELECT 's' || stamp FROM target_stamps WHERE target = 'b:' || ($1::uuid)::text),
	'f' || coalesce((SELECT max(stamp) FROM stamp_floor), 0))`

// FormatGeneration is the opaque token of an account: its whole id, whether
// its row exists, and GenerationSQL's column.
func FormatGeneration(account ids.ID, exists bool, stamp string) string {
	state := "a"
	if !exists {
		state = "d"
	}
	return "g" + hex.EncodeToString(account[:]) + state + "." + stamp
}

// CheckGeneration refuses a command given another generation than the
// account's now; nil (no --generation) passes. The caller holds the
// account's row lock (every ban and unban takes it before its stamp moves,
// and ForgetBanCounts before it forgets one), so no change of the ban moves
// the token before the command commits; retention deletes a ban decision
// under that lock too (deleteDecisions). A deleted account has no row: its
// sanctions hold its advisory lock and the floors' lock instead, which
// retention holds while it forgets a gone account's stamps or deletes its
// decisions (review 110-2).
func CheckGeneration(ctx context.Context, q db.Querier, account ids.ID, gen *string) error {
	if gen == nil {
		return nil
	}
	now, err := Generation(ctx, q, account)
	if err != nil {
		return err
	}
	if *gen != now {
		return errors.New("refused: the account is not as you read it (its ban changed, or its records aged out, since); read it again with account history. Nothing changed")
	}
	return nil
}

// CheckNew is CheckRev for a change that makes a new decision (none is
// active): last is the target's revision (CommentRev, BanRev).
func CheckNew(last int, rev *int) error {
	switch {
	case last == 0 && rev != nil:
		return errors.New("refused: there is no active decision now (read it again). Nothing changed")
	case last > 0 && rev == nil:
		return fmt.Errorf("refused: an earlier decision on this ended at revision %d; pass --rev %d after reading it. Nothing changed", last, last)
	case last > 0 && *rev != last:
		return fmt.Errorf("refused: the last decision is at revision %d, not %d (read it again). Nothing changed", last, *rev)
	}
	return nil
}

func nextRev(ctx context.Context, tx pgx.Tx, where string, arg any) (int, error) {
	return nextRevQ(ctx, tx, where, arg)
}

func nextRevQ(ctx context.Context, tx db.Querier, where string, arg any) (int, error) {
	// Past the target's own decisions and past the floor (0032's
	// mod_floor), which names no target.
	var n int
	err := tx.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE `+where+`), 0),
		coalesce((SELECT max(rev) FROM mod_floor), 0)) + 1`, arg).Scan(&n)
	return n, err
}

func insert(ctx context.Context, tx pgx.Tx, e *Event) error {
	told(ctx, tx, e)
	_, err := tx.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, phase, rule, auto, basis, at, silent, silent_reason, source,
			comment_id, host, body, state, decided_by, rev, toast_rev, seen_rev, changed_at, report_id, outcome, backfilled, inferred)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, 0, $19, $20, $21, $22, $22)`,
		e.ID, e.Account, e.Kind, e.Phase, e.Rule, e.Auto, e.Basis, e.At, e.Silent, e.SilentReason, e.Source,
		e.Comment, e.Host, e.Body, e.State, e.DecidedBy, e.Rev, e.ToastRev, e.ChangedAt, e.ReportID, e.Outcome, e.Backfilled)
	return err
}

// told reports a change of the person's decision entry to the command's
// effects (package effects), from the event as the change leaves it, by
// the notices API's own rules (notices' listed and its toast): a silent or
// retracted decision is never listed (effects.EntryNone, no alert); a
// listed one alerts when its toast revision is its revision
// (effects.EntryShown), else it is quiet. Called once the change set e.
func told(ctx context.Context, tx pgx.Tx, e *Event) {
	switch {
	case e.Silent || e.State == StateRetracted:
		effects.Person(ctx, tx, e.Account, effects.EntryNone, false)
	case e.ToastRev > 0 && e.ToastRev == e.Rev:
		effects.Person(ctx, tx, e.Account, effects.EntryShown, true)
	default:
		effects.Person(ctx, tx, e.Account, effects.EntryQuiet, false)
	}
}

// holdReports records that the event's decision rests on the reports, all
// of one kind (ReportMessage or ReportComment). The caller ran KeepReports
// on them first (the lock order: report rows before event rows).
func holdReports(ctx context.Context, tx pgx.Tx, event ids.ID, kind string, reports []ids.ID, now time.Time) error {
	if len(reports) == 0 {
		return nil
	}
	t := reportTable(kind)
	if t == nil {
		return fmt.Errorf("modevents: no report kind %q", kind)
	}
	// Only reports that are there (KeepReports locked them): a hold never
	// names a report that is gone. A hold the decision already has (a
	// hidden comment's, now removed) runs from this step: its 180 days
	// start again, so a removal's appeal never outlives its evidence.
	_, err := tx.Exec(ctx, `INSERT INTO report_holds (kind, report_id, event_id, at) SELECT $4, x.`+t.ID+`, $2, $3 FROM `+t.Table+` x
		WHERE x.`+t.ID+` = ANY($1)
		ON CONFLICT (kind, report_id, event_id) DO UPDATE SET at = greatest(report_holds.at, EXCLUDED.at)`, reports, event, now, kind)
	return err
}

// ReportIDNamed says whether a record that outlives a report still names
// its id: a reporter's entry, a hold or a keep. A client picks a report's
// id; once the report is purged the id is free, and a new report under it
// would be the one an old entry, hold or command acts on, so intake refuses
// it while any of these lasts.
func ReportIDNamed(ctx context.Context, tx pgx.Tx, kind string, id ids.ID) (bool, error) {
	var named bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM mod_events WHERE kind = 'report' AND report_kind = $1 AND report_id = $2)
		OR EXISTS (SELECT 1 FROM report_holds WHERE kind = $1 AND report_id = $2)
		OR EXISTS (SELECT 1 FROM report_keeps WHERE kind = $1 AND report_id = $2)`, kind, id).Scan(&named)
	return named, err
}

// The kinds of report a decision can rest on: a Messages report (table
// reports) or a comment report (comment_reports). A client picks a
// report's id, so the same id can name one of each.
const (
	ReportMessage = "message"
	ReportComment = "comment"
)

// ReportKindOf is the kind of report a ban of that basis rests on:
// "messages" a Messages report, "comments" a comment report; "" for an
// account ban, which rests on none.
func ReportKindOf(basis string) string {
	switch basis {
	case "messages":
		return ReportMessage
	case "comments":
		return ReportComment
	}
	return ""
}

func reportTable(kind string) *ReportTable {
	for i := range ReportTables {
		if ReportTables[i].Kind == kind {
			return &ReportTables[i]
		}
	}
	return nil
}

// ReportTable is one table of reports a decision can rest on: its
// report_keeps kind and its id column.
type ReportTable struct{ Kind, Table, ID string }

// ReportIs locks a report (FOR KEY SHARE: retention's delete waits for the
// transaction) and says whether it is the one read before: there, from that
// reporter, received at that time. A client picks a report's id, so a
// report purged and sent again under it is another report.
func ReportIs(ctx context.Context, tx pgx.Tx, kind string, id, reporter ids.ID, received time.Time) (bool, error) {
	col := ""
	switch kind {
	case ReportMessage:
		col = "received_at"
	case ReportComment:
		col = "created_at"
	default:
		return false, fmt.Errorf("modevents: no report kind %q", kind)
	}
	t := reportTable(kind)
	var by ids.ID
	var at time.Time
	err := tx.QueryRow(ctx, `SELECT reporter, `+col+` FROM `+t.Table+` WHERE `+t.ID+` = $1 FOR KEY SHARE`, id).Scan(&by, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return by == reporter && at.Equal(received), nil
}

// ReportTables are the reports a decision can rest on. Their ids are
// unique only within their own table.
var ReportTables = []ReportTable{{ReportMessage, "reports", "report_id"}, {ReportComment, "comment_reports", "id"}}

// releaseGrace is how long both builds' expire_reports keep a report after
// its hold was released (moderation 9).
const releaseGrace = 7 * 24 * time.Hour

// KeepReports keeps the reports a decision made at decided rests on from
// every build's retention until the hold's cap, HoldLife after the
// decision. The current build skips a report with a report_holds row; the
// previous build, still running during a deploy, knows nothing of that
// table but skips a report released from a hold less than releaseGrace ago,
// so hold_released_at moves to releaseGrace before the cap (never earlier
// than it was). report_keeps remembers the value it had, or a release
// either build writes later (0031's report_kept trigger keeps the moved
// time in place); Expire puts it back once no decision rests on the
// report. It locks the report rows, so
// it runs before the decision's own row is written (the package's order).
func KeepReports(ctx context.Context, tx pgx.Tx, kind string, reports []ids.ID, decided time.Time) error {
	if len(reports) == 0 {
		return nil
	}
	t := reportTable(kind)
	if t == nil {
		return fmt.Errorf("modevents: no report kind %q", kind)
	}
	until := decided.Add(HoldLife - releaseGrace)
	rows, err := tx.Query(ctx, `SELECT `+t.ID+`, hold_released_at FROM `+t.Table+` WHERE `+t.ID+` = ANY($1) ORDER BY `+t.ID+` FOR UPDATE`, reports)
	if err != nil {
		return err
	}
	type found struct {
		id  ids.ID
		was *time.Time
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (found, error) {
		var f found
		return f, r.Scan(&f.id, &f.was)
	})
	if err != nil {
		return err
	}
	for _, f := range list {
		if _, err := tx.Exec(ctx, `INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until) VALUES ($1, $2, $3, $4)
			ON CONFLICT (kind, report_id) DO UPDATE SET kept_until = greatest(report_keeps.kept_until, EXCLUDED.kept_until)`,
			t.Kind, f.id, f.was, until); err != nil {
			return err
		}
		// The keep's own write: report_kept (0031) passes it unchanged.
		if _, err := tx.Exec(ctx, `SELECT set_config('plain.keep_write', 'on', true)`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE `+t.Table+` SET hold_released_at = $2 WHERE `+t.ID+` = $1
			AND (hold_released_at IS NULL OR hold_released_at < $2)`, f.id, until)
		if _, err2 := tx.Exec(ctx, `SELECT set_config('plain.keep_write', 'off', true)`); err == nil {
			err = err2
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func dropHolds(ctx context.Context, tx pgx.Tx, event ids.ID) error {
	_, err := tx.Exec(ctx, `DELETE FROM report_holds WHERE event_id = $1`, event)
	return err
}

// Remove is E3: a hidden comment's event becomes its removal, a new
// decision: its window starts again when it is shown. A waiting appeal of
// the hold refuses it (the caller answers the appeal instead).
func Remove(ctx context.Context, tx pgx.Tx, e *Event, rule int, by string, reports []ids.ID, now time.Time) error {
	if e.State != StateActive || e.Kind != KindComment || e.Phase == nil || *e.Phase != PhaseHidden {
		return errors.New("refused: only a hidden comment's decision becomes a removal. Nothing changed")
	}
	if ap, err := AppealOf(ctx, tx, e.ID, PhaseHidden, true); err != nil {
		return err
	} else if ap != nil && ap.State == AppealWaiting {
		return ErrAppealWaiting
	}
	return toRemoved(ctx, tx, e, rule, by, reports, now, now)
}

// toRemoved makes a hidden comment's decision its removal, decided at
// decided (now, or for a removal a previous build made, that removal's
// time); now is when this runs. The removal rests on the reports it
// closed and on every report the hold already rested on (a report closed
// on its own while the comment was held stays its evidence): each is kept
// and held from the removal, so the 180 days count from it.
func toRemoved(ctx context.Context, tx pgx.Tx, e *Event, rule int, by string, reports []ids.ID, decided, now time.Time) error {
	held, err := collectIDs(tx.Query(ctx, `SELECT report_id FROM report_holds WHERE event_id = $1 AND kind = $2 ORDER BY report_id`, e.ID, ReportComment))
	if err != nil {
		return err
	}
	reports = slices.Clone(reports)
	for _, id := range held {
		if !slices.Contains(reports, id) {
			reports = append(reports, id)
		}
	}
	if err := KeepReports(ctx, tx, ReportComment, reports, decided); err != nil {
		return err
	}
	phase := PhaseRemoved
	e.Phase, e.Rule, e.Rev, e.ShownAt, e.AppealUntil, e.ChangedAt = &phase, &rule, e.Rev+1, nil, nil, now
	e.ToastRev = e.Rev
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET phase = 'removed', rule = $2, rev = $3, toast_rev = $3, shown_at = NULL,
		appeal_until = NULL, changed_at = $4, decided_by = coalesce($5, decided_by),
		inferred = ($5::text IS NULL) WHERE id = $1`, e.ID, rule, e.Rev, now, strp(by)); err != nil {
		return err
	}
	return holdReports(ctx, tx, e.ID, ReportComment, reports, decided)
}

// Reversal is how a decision is undone (E4, E5, E7).
type Reversal struct {
	// Restored: for a comment, whether it is readable again. Nil for a ban.
	Restored *bool
	By       string
	// Note is the operator's note to the person, sent with the answer of a
	// waiting appeal (already checked by the caller).
	Note *string
	Now  time.Time
}

// Reverse is E4, E5 or E7, and A3 for a waiting appeal of the current
// decision, in the caller's transaction. A hold reversed without an appeal
// is quiet; every other reversal deserves a toast. A ban's reversal sends
// a push and an email; a comment's sends a push when it answers an appeal
// or undoes a removal the person was shown.
func Reverse(ctx context.Context, tx pgx.Tx, e *Event, r Reversal) (answered bool, err error) {
	if e.State != StateActive {
		return false, ErrNotActive
	}
	ap, err := AppealOf(ctx, tx, e.ID, e.AppealPhase(), true)
	if err != nil {
		return false, err
	}
	answered = ap != nil && ap.State == AppealWaiting
	quiet := e.Kind == KindComment && e.Phase != nil && *e.Phase == PhaseHidden && !answered
	e.State, e.Restored, e.ReversedAt, e.Rev, e.ChangedAt = StateReversed, r.Restored, &r.Now, e.Rev+1, r.Now
	if !quiet {
		e.ToastRev = e.Rev
	}
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'reversed', restored = $2, reversed_at = $3, rev = $4, toast_rev = $5,
		changed_at = $3 WHERE id = $1`, e.ID, r.Restored, r.Now, e.Rev, e.ToastRev); err != nil {
		return false, err
	}
	if answered {
		if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'reversed', answered_at = $3, answer_note = $4, answered_by = $5
			WHERE event_id = $1 AND phase = $2`, e.ID, ap.Phase, r.Now, r.Note, strp(r.By)); err != nil {
			return false, err
		}
	}
	if err := dropHolds(ctx, tx, e.ID); err != nil {
		return false, err
	}
	switch {
	case e.Kind == KindBan:
		err = queue(ctx, tx, e, true, r.Now)
	case answered || (e.Phase != nil && *e.Phase == PhaseRemoved && e.ShownAt != nil):
		err = queue(ctx, tx, e, false, r.Now)
	}
	return answered, err
}

// Retractable reports E8's condition: nothing has told the person yet. No
// app ever acknowledged a revision of the event, and no push or email of
// it has left.
func Retractable(ctx context.Context, q db.Querier, e *Event) (bool, error) {
	if e.State != StateActive || e.SeenRev > 0 || e.ShownAt != nil || e.ToldAt != nil || e.Silent {
		return false, nil
	}
	var sent bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM mod_outbox WHERE event_id = $1 AND (state = 'sent' OR tries > 0))`, e.ID).Scan(&sent)
	return !sent, err
}

// Retract is E8: the event is withdrawn as if it never was (never
// listed); its pending notices are cancelled. The caller has checked
// Retractable under the event's lock. Its revision still moves (no toast:
// nobody sees it), so a command read before the retraction is refused.
func Retract(ctx context.Context, tx pgx.Tx, e *Event, now time.Time) error {
	e.State, e.Rev, e.ChangedAt = StateRetracted, e.Rev+1, now
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'retracted', rev = $2, changed_at = $3 WHERE id = $1`, e.ID, e.Rev, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET done_at = $2,
			state = CASE WHEN cardinality(pushed_to) > 0 THEN 'sent' ELSE 'cancelled' END,
			outcome = CASE WHEN cardinality(pushed_to) > 0 THEN 'partial' ELSE 'retracted' END
		WHERE event_id = $1 AND state = 'pending'`, e.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'withdrawn', answered_at = $2 WHERE event_id = $1 AND state = 'waiting'`, e.ID, now); err != nil {
		return err
	}
	return dropHolds(ctx, tx, e.ID)
}

// Close is E9 (and A4): the author deleted the comment. Quiet: the person
// did it.
func Close(ctx context.Context, tx pgx.Tx, e *Event, now time.Time) error {
	if e.State != StateActive {
		return nil
	}
	e.State, e.Rev, e.ChangedAt = StateClosed, e.Rev+1, now
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'closed', rev = $2, changed_at = $3 WHERE id = $1`, e.ID, e.Rev, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'withdrawn', answered_at = $2 WHERE event_id = $1 AND state = 'waiting'`, e.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET done_at = $2,
			state = CASE WHEN cardinality(pushed_to) > 0 THEN 'sent' ELSE 'cancelled' END,
			outcome = CASE WHEN cardinality(pushed_to) > 0 THEN 'partial' ELSE 'closed' END
		WHERE event_id = $1 AND state = 'pending'`, e.ID, now); err != nil {
		return err
	}
	return dropHolds(ctx, tx, e.ID)
}

// Unsilence is E10: a silent removal becomes an ordinary one, listed and
// appealable, with a toast.
func Unsilence(ctx context.Context, tx pgx.Tx, e *Event, reports []ids.ID, now time.Time) error {
	if e.State != StateActive || !e.Silent {
		return errors.New("refused: only an active silent removal can be unsilenced. Nothing changed")
	}
	if err := KeepReports(ctx, tx, ReportComment, reports, now); err != nil {
		return err
	}
	e.Silent, e.Rev, e.ChangedAt = false, e.Rev+1, now
	e.ToastRev = e.Rev
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET silent = false, rev = $2, toast_rev = $2, changed_at = $3 WHERE id = $1`,
		e.ID, e.Rev, now); err != nil {
		return err
	}
	return holdReports(ctx, tx, e.ID, ReportComment, reports, now)
}

// NewBan is E6's record: what the ban was for (design §3: messages,
// comments or the account's use) and the report it rests on.
type NewBan struct {
	Account ids.ID
	Rule    int
	Basis   string
	By      string
	Report  *ids.ID
	Now     time.Time
}

// RecordBan inserts E6, with a push and an email.
func RecordBan(ctx context.Context, tx pgx.Tx, a NewBan) (*Event, error) {
	source := "own"
	if a.Report != nil {
		source = "report"
	}
	rule := a.Rule
	rev, err := nextRev(ctx, tx, `account_id = $1 AND kind = 'ban'`, a.Account)
	if err != nil {
		return nil, err
	}
	e := &Event{ID: ids.NewV7(a.Now), Account: a.Account, Kind: KindBan, Rule: &rule, Basis: strp(a.Basis), At: a.Now,
		Source: &source, State: StateActive, DecidedBy: strp(a.By), Rev: rev, ToastRev: rev, ChangedAt: a.Now}
	kind := ReportKindOf(a.Basis)
	if a.Report != nil {
		if kind == "" {
			return nil, errors.New("modevents: a ban on a report has a basis of messages or comments")
		}
		if err := KeepReports(ctx, tx, kind, []ids.ID{*a.Report}, a.Now); err != nil {
			return nil, err
		}
	}
	if err := insert(ctx, tx, e); err != nil {
		return nil, err
	}
	if a.Report != nil {
		if err := holdReports(ctx, tx, e.ID, kind, []ids.ID{*a.Report}, a.Now); err != nil {
			return nil, err
		}
	}
	return e, queue(ctx, tx, e, true, a.Now)
}

// repairStaleBan reverses an active ban decision that is not the account's
// ban now (a previous build lifted the ban, or lifted it and banned again,
// during a deploy), and answers its waiting appeal. The toast, the push and
// the email ("open again") go only when the account is open: a ban in force
// gets its own decision, and nobody is told the old one ended.
func repairStaleBan(ctx context.Context, tx pgx.Tx, e *Event, banned bool, now time.Time) error {
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'reversed', reversed_at = $2, rev = rev + 1,
		toast_rev = CASE WHEN $3 THEN toast_rev ELSE rev + 1 END, changed_at = $2
		WHERE id = $1`, e.ID, now, banned); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'reversed', answered_at = $2, answered_by = 'server' WHERE event_id = $1 AND state = 'waiting'`, e.ID, now); err != nil {
		return err
	}
	e.State, e.Rev = StateReversed, e.Rev+1
	if !banned {
		e.ToastRev = e.Rev
	}
	told(ctx, tx, e)
	if !banned {
		if err := queue(ctx, tx, e, true, now); err != nil {
			return err
		}
	}
	return dropHolds(ctx, tx, e.ID)
}

// The fixed answers of design §5.
var AnswerCodes = []string{"kept", "rule", "context"}

// Uphold is A2 for a removal or a ban: the decision stands, the appeal is
// answered with a fixed code and an optional note (checked by the caller),
// with a toast and a push; a ban's answer also goes by email.
func Uphold(ctx context.Context, tx pgx.Tx, e *Event, code string, note *string, by string, now time.Time) error {
	if e.State != StateActive {
		return ErrNotActive
	}
	if e.Kind == KindComment && (e.Phase == nil || *e.Phase != PhaseRemoved) {
		return errors.New("modevents: a hidden comment's appeal is upheld by its removal")
	}
	ap, err := AppealOf(ctx, tx, e.ID, e.AppealPhase(), true)
	if err != nil {
		return err
	}
	if ap == nil || ap.State != AppealWaiting {
		return ErrNoAppeal
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'upheld', answered_at = $3, answer_code = $4, answer_note = $5, answered_by = $6
		WHERE event_id = $1 AND phase = $2`, e.ID, ap.Phase, now, code, note, strp(by)); err != nil {
		return err
	}
	e.Rev, e.ChangedAt = e.Rev+1, now
	e.ToastRev = e.Rev
	told(ctx, tx, e)
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET rev = $2, toast_rev = $2, changed_at = $3 WHERE id = $1`, e.ID, e.Rev, now); err != nil {
		return err
	}
	return queue(ctx, tx, e, e.Kind == KindBan, now)
}

// UpholdHidden is A2 for a hidden comment: the hold's appeal is answered
// by the removal (E3), with no code or note; the removal is a new decision
// the person can appeal once more. A push tells them.
func UpholdHidden(ctx context.Context, tx pgx.Tx, e *Event, rule int, by string, reports []ids.ID, now time.Time) error {
	if e.State != StateActive {
		return ErrNotActive
	}
	if e.Kind != KindComment || e.Phase == nil || *e.Phase != PhaseHidden {
		return errors.New("modevents: not a hidden comment")
	}
	ap, err := AppealOf(ctx, tx, e.ID, PhaseHidden, true)
	if err != nil {
		return err
	}
	if ap == nil || ap.State != AppealWaiting {
		return ErrNoAppeal
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'upheld', answered_at = $2, answered_by = $3
		WHERE event_id = $1 AND phase = 'hidden'`, e.ID, now, strp(by)); err != nil {
		return err
	}
	if err := toRemoved(ctx, tx, e, rule, by, reports, now, now); err != nil {
		return err
	}
	return queue(ctx, tx, e, false, now)
}

// queue inserts the event's push (and email) for its current revision,
// held OutboxHold. A row of an older revision still pending is dropped by
// the sender, which sends only the current one.
func queue(ctx context.Context, tx pgx.Tx, e *Event, email bool, now time.Time) error {
	channels := []string{"push"}
	if email {
		channels = append(channels, "email")
	}
	for _, ch := range channels {
		if _, err := tx.Exec(ctx, `INSERT INTO mod_outbox (event_id, account_id, rev, channel, not_before, created_at)
			VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT DO NOTHING`, e.ID, e.Account, e.Rev, ch, now.Add(OutboxHold), now); err != nil {
			return err
		}
		// The row exists now (inserted, or there already).
		effects.Queued(ctx, tx, e.Account, ch)
	}
	return nil
}

// DeleteAccount is E11 and A5 for Delete Account: every event of the
// account goes, with its appeals, holds and pending notices (by the
// tables' cascade). The ban record (tombstones, sanctions, the banned/
// object) is not here and stays.
// logLock is the advisory lock class of an account's log rows: a comment
// or appeal row naming the account takes it shared, as the last lock of
// its transaction; Delete Account's clearing takes it exclusive, as the
// last lock of the deletion. Whichever commits first, the other sees it:
// a row written first is cleared, a row written after names nobody.
const logLock = 31031

// LockLogShared is the shared side, before a log row naming account.
func LockLogShared(ctx context.Context, q db.Querier, account ids.ID) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock_shared($1, hashtext($2::text))`, logLock, account)
	return err
}

// ClearAccountLog is Delete Account's last step: the operator's log of
// comment decisions and appeals keeps its ids and rules, never the account
// once it is gone (the privacy policy keeps only the log of bans with the
// account).
func ClearAccountLog(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1, hashtext($2::text))`, logLock, account); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE ops_log SET account_id = NULL WHERE account_id = $1 AND (command LIKE 'comments %' OR command LIKE 'appeals %')`, account); err != nil {
		return err
	}
	// A pending appeal answer's claim (ops op_account) forgets it too.
	_, err := tx.Exec(ctx, `UPDATE ops_log SET op_account = NULL WHERE op_account = $1 AND command LIKE 'appeals %'`, account)
	return err
}

func DeleteAccount(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `DELETE FROM mod_events WHERE account_id = $1`, account); err != nil {
		return err
	}
	// The Notices counters keyed by the account go too (design §9). Every
	// count of them is written under a lock on the account row, which the
	// deletion holds: one written before is seen here, one after is refused.
	_, err := tx.Exec(ctx, `DELETE FROM rate_limits WHERE key = $1 AND bucket = ANY($2)`, account[:], AccountRateBuckets)
	return err
}

// The rate_limits buckets the Notices routes key by account id
// (notices' limRead, limSeen and limAppealAccount).
const (
	BucketNoticesRead   = "notices_read"
	BucketNoticesSeen   = "notices_seen"
	BucketAppealAccount = "appeal_account"
)

// AccountRateBuckets are deleted with the account (DeleteAccount).
var AccountRateBuckets = []string{BucketNoticesRead, BucketNoticesSeen, BucketAppealAccount}

// ReportOutcome records the reporter's quiet entry for a closed report
// (design §11 step 5): "Report reviewed" with whether Plain acted. Never
// which action, never the reported person's outcome. A second close with
// another outcome changes the entry; the same outcome changes nothing. A
// reporter whose account is gone gets nothing.
// kind is the report's (ReportMessage or ReportComment): a Messages report
// and a comment report can share an id, and each has its own entry.
func ReportOutcome(ctx context.Context, tx pgx.Tx, kind string, reporter, report ids.ID, received time.Time, host *string, acted bool, now time.Time) error {
	_, err := ReportOutcomeWrote(ctx, tx, kind, reporter, report, received, host, acted, now)
	return err
}

// ReportOutcomeWrote is ReportOutcome, and says whether it wrote the entry
// (false: it was there as it should be, or none is due).
func ReportOutcomeWrote(ctx context.Context, tx pgx.Tx, kind string, reporter, report ids.ID, received time.Time, host *string, acted bool, now time.Time) (bool, error) {
	if reportTable(kind) == nil {
		return false, fmt.Errorf("modevents: no report kind %q", kind)
	}
	// An entry lives 90 days from its report's arrival (Expire): a report
	// closed later than that (one held longer) gets none.
	if !received.After(now.Add(-ReportEntryKeep)) {
		return false, nil
	}
	outcome := "no_action"
	if acted {
		outcome = "acted"
	}
	// The reporter's row, held against its Delete Account until this
	// commits (which deletes the account's decisions after the row).
	var one int
	if err := tx.QueryRow(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, reporter).Scan(&one); errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	} else if err != nil {
		return false, err
	}
	// The entry is the reporter's own (the key holds the account): an id
	// another reporter used before its report was purged never reaches
	// their entry. The same reporter reusing an id gets the new report's
	// site and date.
	tag, err := tx.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, at, host, state, rev, toast_rev, changed_at, report_id, report_kind, outcome)
		VALUES ($1, $2, 'report', $3, $4, 'closed', 1, 0, $5, $6, $8, $7)
		ON CONFLICT (report_kind, report_id, account_id) WHERE kind = 'report'
		DO UPDATE SET outcome = $7, at = $3, host = $4, rev = mod_events.rev + 1, changed_at = $5
		WHERE mod_events.outcome IS DISTINCT FROM $7 OR mod_events.at IS DISTINCT FROM $3 OR mod_events.host IS DISTINCT FROM $4`,
		ids.NewV7(now), reporter, received, host, now, report, outcome, kind)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() == 0 {
		return false, nil
	}
	effects.Reporter(ctx, tx, reporter)
	return true, nil
}

// Counts is what a backfill did.
type Counts struct {
	Bans, Hidden, Removed, Reversed, Orphans, Closed, HeldToRemoved int64
	// Alone: decisions of comments that are gone, taken as they stand
	// (BackfillAlone).
	Alone int64
	// ReportEntries: reporters' entries added or corrected for reports a
	// previous build closed during the deploy (ReportEntryTargets).
	ReportEntries int64
}

func (c Counts) String() string {
	return fmt.Sprintf("ban events added %d, hidden %d, removed %d; events reversed %d, closed %d; events of deleted accounts removed %d; holds that became removals %d; reporters' entries added or corrected %d; decisions of gone comments taken as they stand %d",
		c.Bans, c.Hidden, c.Removed, c.Reversed, c.Closed, c.Orphans, c.HeldToRemoved, c.ReportEntries, c.Alone)
}

// Add sums two counts.
func (c *Counts) Add(o Counts) {
	c.Bans += o.Bans
	c.Hidden += o.Hidden
	c.Removed += o.Removed
	c.Reversed += o.Reversed
	c.Orphans += o.Orphans
	c.Closed += o.Closed
	c.HeldToRemoved += o.HeldToRemoved
	c.ReportEntries += o.ReportEntries
	c.Alone += o.Alone
}

// ReportEntryTarget is a closed report whose reporter has no entry, or an
// entry whose outcome is not the report's.
type ReportEntryTarget struct {
	Kind string
	ID   ids.ID
}

// ReportEntryKeep is how long a reporter's entry lives, from its report's
// arrival, seen or not: never longer than the report it tells of (the
// privacy policy's 90 days). Expire's interval is the same.
const ReportEntryKeep = 90 * 24 * time.Hour

// ReportEntryTargets reads, without locks, the reports closed since this
// feature's migration (0032) whose reporter has no entry, or one that says
// another outcome: a previous build closed them (or closed one again with
// another outcome) during the deploy, and only this build writes entries. Only
// closes of the last 30 days: an entry retention removed (90 days after its
// close at the soonest) is never written again. Only reports that arrived
// in the last 90 days: an older one's entry would already be gone.
func ReportEntryTargets(ctx context.Context, q db.Querier, now time.Time) ([]ReportEntryTarget, error) {
	rows, err := q.Query(ctx, `WITH since AS (SELECT greatest(applied_at, $1::timestamptz - interval '30 days') AS t FROM schema_migrations WHERE name = 'mod_notices')
		SELECT 'message', r.report_id FROM reports r, since WHERE r.state = 'closed' AND r.closed_at >= since.t
			AND r.received_at > $1::timestamptz - interval '90 days'
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.kind = 'report' AND e.report_kind = 'message' AND e.report_id = r.report_id AND e.account_id = r.reporter
				AND e.outcome IS NOT DISTINCT FROM CASE WHEN r.outcome = 'no_action' THEN 'no_action' ELSE 'acted' END)
		UNION ALL SELECT 'comment', r.id FROM comment_reports r, since WHERE r.state = 'closed' AND r.closed_at >= since.t
			AND r.created_at > $1::timestamptz - interval '90 days'
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.kind = 'report' AND e.report_kind = 'comment' AND e.report_id = r.id AND e.account_id = r.reporter
				AND e.outcome IS NOT DISTINCT FROM CASE WHEN r.outcome = 'no_action' THEN 'no_action' ELSE 'acted' END)
		ORDER BY 1, 2`, now)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (ReportEntryTarget, error) {
		var t ReportEntryTarget
		return t, r.Scan(&t.Kind, &t.ID)
	})
}

// BackfillReportEntry gives one closed report's reporter its entry, or
// corrects an entry that says another outcome, in reports close's lock
// order: the reporter's account, the report, then the entry. A report gone,
// reopened or given its right entry since is left alone.
func BackfillReportEntry(ctx context.Context, tx pgx.Tx, t ReportEntryTarget, now time.Time) (Counts, error) {
	var c Counts
	table, col, received, host := "reports", "report_id", "received_at", "NULL::text"
	if t.Kind == ReportComment {
		table, col, received, host = "comment_reports", "id", "created_at", "host"
	}
	var reporter ids.ID
	err := tx.QueryRow(ctx, `SELECT reporter FROM `+table+` WHERE `+col+` = $1`, t.ID).Scan(&reporter)
	if errors.Is(err, pgx.ErrNoRows) {
		return c, nil
	}
	if err != nil {
		return c, err
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, reporter); err != nil {
		return c, err
	}
	var state string
	var outcome *string
	var at time.Time
	var where *string
	var by ids.ID
	err = tx.QueryRow(ctx, `SELECT state, outcome, reporter, `+received+`, `+host+` FROM `+table+` WHERE `+col+` = $1 FOR SHARE`, t.ID).
		Scan(&state, &outcome, &by, &at, &where)
	if errors.Is(err, pgx.ErrNoRows) {
		return c, nil
	}
	if err != nil {
		return c, err
	}
	if state != "closed" || outcome == nil || by != reporter || !at.After(now.Add(-ReportEntryKeep)) {
		return c, nil
	}
	acted := *outcome != "no_action"
	want := "no_action"
	if acted {
		want = "acted"
	}
	var right bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM mod_events WHERE kind = 'report' AND report_kind = $1 AND report_id = $2 AND account_id = $3 AND outcome = $4)`,
		t.Kind, t.ID, reporter, want).Scan(&right); err != nil || right {
		return c, err
	}
	if err := ReportOutcome(ctx, tx, t.Kind, reporter, t.ID, at, where, acted, now); err != nil {
		return c, err
	}
	c.ReportEntries++
	return c, nil
}

// The backfill (design §6) gives every standing restriction its decision
// and repairs what a previous build or a crash left: an active ban decision
// on an account that is not banned is reversed, a comment decision whose
// comment is visible again is reversed, one whose author deleted the
// comment is closed, a hold a previous build turned into a removal becomes
// the removal, and decisions of accounts that no longer exist go. It runs
// in steps: Targets reads, without locks, what may need a change; then each
// target is decided again in its own transaction under the locks the live
// paths take (BackfillBan: the account's row; BackfillComment: the
// author's guard, the root, the comment and its reports), from what is
// true under those locks. So it is safe at any time, beside unban, ban, the
// comment moves and Delete Account, and running it again changes nothing.
// A repair tells the person exactly as the live action would (Reverse's
// and UpholdHidden's notices), once: the decision it repairs is no longer
// in the state that would repair it again.

// Targets is what a backfill run looks at.
type Targets struct {
	// Bans are accounts whose ban and active ban decision disagree.
	Bans []ids.ID
	// Comments are comments whose state and active decision disagree, or
	// whose active decision is not theirs now.
	Comments []ids.ID
	// Alone are active comment decisions whose comment is gone and that are
	// not its now (the previous build changed it before its thread expired).
	Alone []ids.ID
}

// AutoReporters is how many people's reports an automatic hold needs
// before its notice says "after reports" (`auto`): with fewer, the people
// behind it are too few to stay unnamed (design §2), and the notice says a
// person will decide, which is true as well. PLAIN_AUTO_HOLD_REPORTERS may
// be 2; its holds then show as not automatic.
const AutoReporters = 3

// autoHoldReporters reads the number of reporters from an automatic
// hold's log note ("<comment id>: <n> reporters (...)"); 0 if it has none.
func autoHoldReporters(note string) int {
	_, rest, ok := strings.Cut(note, ": ")
	if !ok {
		return 0
	}
	n, _, ok := strings.Cut(rest, " reporters")
	if !ok {
		return 0
	}
	v, err := strconv.Atoi(n)
	if err != nil {
		return 0
	}
	return v
}

// BanDecisionGaps counts, for status, the banned accounts with no ban
// decision, and the active ban decisions that are not their account's ban
// as it stands: the account is not banned, or its ban changed since the
// decision (FindTargets' rule: the change count, the ban's time or rule).
func BanDecisionGaps(ctx context.Context, q db.Querier) (missing, stale int, err error) {
	err = q.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM accounts a WHERE a.banned_at IS NOT NULL
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active')),
		(SELECT count(*)`+fromTarget+`LEFT JOIN accounts a ON a.id = e.account_id
			WHERE e.kind = 'ban' AND e.state = 'active'
			AND (NOT `+currentSQL+` OR a.banned_at IS NULL OR e.at <> a.banned_at OR e.rule IS DISTINCT FROM a.ban_rule))`).Scan(&missing, &stale)
	return missing, stale, err
}

// floorLock is the floors' advisory lock (LockFloor): the revision floor
// (mod_floor) and the stamp floor (stamp_floor), one lock for both.
const floorLock = 31032

// LockFloor takes the floors' lock for the transaction. Every
// write that adds a floor row takes it first (compaction only deletes rows
// under the highest, which never moves the floor, and takes none; review
// 97-5) (after its accounts rows, before any
// decision or count row: the package's order, after 2), so writes of the floor
// run one at a time and each lands above every one before it: a generation
// read while one was uncommitted never comes back (review 95-1). 0032's
// trigger takes it too, for a path that did not.
func LockFloor(ctx context.Context, q db.Querier) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock($1, 0)`, floorLock)
	return err
}

// floorTx runs fn in a transaction that holds the floor's lock: q's own
// when it is one, a new one on the pool otherwise.
func floorTx(ctx context.Context, q db.Querier, fn func(q db.Querier) error) error {
	if tx, ok := q.(pgx.Tx); ok {
		if err := LockFloor(ctx, tx); err != nil {
			return err
		}
		return fn(tx)
	}
	pool, ok := q.(db.Beginner)
	if !ok {
		return errors.New("modevents: a floor write needs a pool or a transaction")
	}
	return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := LockFloor(ctx, tx); err != nil {
			return err
		}
		return fn(tx)
	})
}

// compactFloor keeps only the floor's highest row (it names no target);
// rows under it say nothing more. Expire runs it last.
const compactFloor = `DELETE FROM mod_floor WHERE rev < (SELECT max(rev) FROM mod_floor)`

// goneComments and goneAccounts are the targets whose count and stamp
// nothing can compare with any more (Expire): a comment gone that no
// decision names, an account gone.
const (
	goneComments = `SELECT t.target FROM (SELECT target FROM target_changes UNION SELECT target FROM target_stamps) t
		WHERE t.target LIKE 'c:%'
		AND NOT EXISTS (SELECT 1 FROM comments c WHERE c.id = substr(t.target, 3)::uuid)
		AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = substr(t.target, 3)::uuid)`
	goneAccounts = `SELECT t.target FROM (SELECT target FROM target_changes UNION SELECT target FROM target_stamps) t
		WHERE t.target LIKE 'b:%' AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = substr(t.target, 3)::uuid)`
)

// compactStampFloor is compactFloor for the stamp floor (0031's
// stamp_floor). Expire and ForgetBanCounts run it last.
const compactStampFloor = `DELETE FROM stamp_floor WHERE stamp < (SELECT max(stamp) FROM stamp_floor)`

// forgetStamps deletes the stamps the CTE "gone" names (a target per row)
// and, when it deleted any, gives the stamp floor a fresh value of the
// sequence: an account with no stamp reads the floor, so its token never
// comes back. The caller holds the floor's lock, so the value is drawn
// after every floor write before it committed, and the floor only rises.
// Its statement runs after the one that deletes the same targets' counts,
// never in one statement with it (PostgreSQL runs a statement's modifying
// CTEs in no set order): counts, then stamps, the order every write takes
// (0031's target_stamped stamps after the count), so the two never wait
// in a cycle (review 101-1).
const forgetStamps = ` s AS (DELETE FROM target_stamps WHERE target IN (SELECT target FROM gone) RETURNING 1)
	INSERT INTO stamp_floor (stamp) SELECT nextval('target_stamp') WHERE EXISTS (SELECT 1 FROM s)`

// ForgetBanCounts deletes the ban change count and the stamp of each
// account that is not banned and has no ban decision left (review 86):
// nothing compares with them, and they would tell that the account was
// banned once, past the retention of every record of it. Forgetting a
// stamp raises the stamp floor in the same transaction (a row naming
// nothing), so the account's generation never repeats one read before
// (review 91-1). Each under the account's row lock, which every ban and
// unban takes before it counts (0031), so a ban that comes meanwhile either
// finds the count gone and starts it again, or is seen by the checks here.
func ForgetBanCounts(ctx context.Context, pool interface {
	db.Beginner
	db.Querier
}) error {
	rows, err := pool.Query(ctx, `SELECT a.id FROM accounts a
		WHERE a.banned_at IS NULL AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.kind = 'ban' AND e.account_id = a.id)
			AND (EXISTS (SELECT 1 FROM target_changes t WHERE t.target = 'b:' || a.id)
				OR EXISTS (SELECT 1 FROM target_stamps s WHERE s.target = 'b:' || a.id))
		ORDER BY a.id LIMIT 1000`)
	accounts, err := collectIDs(rows, err)
	if err != nil {
		return err
	}
	for _, id := range accounts {
		if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var free bool
			err := tx.QueryRow(ctx, `SELECT banned_at IS NULL FROM accounts WHERE id = $1 FOR SHARE`, id).Scan(&free)
			if errors.Is(err, pgx.ErrNoRows) || (err == nil && !free) {
				return nil
			}
			if err != nil {
				return err
			}
			if err := LockFloor(ctx, tx); err != nil {
				return err
			}
			// Statements after the locks: they see a decision committed
			// before the lock was granted, and every floor row. The count,
			// then the stamp (forgetStamps).
			const gone = `WITH gone AS (SELECT $2::text AS target
					WHERE NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.kind = 'ban' AND e.account_id = $1))`
			if _, err := tx.Exec(ctx, gone+` DELETE FROM target_changes WHERE target IN (SELECT target FROM gone)`, id, "b:"+id.String()); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, gone+`,`+forgetStamps, id, "b:"+id.String())
			return err
		}); err != nil {
			return err
		}
	}
	// Each forgotten stamp added a floor row: the floor keeps its highest
	// (review 93-2).
	if len(accounts) == 0 {
		return nil
	}
	_, err = pool.Exec(ctx, compactStampFloor)
	return err
}

// FindTargets reads the targets, without locks. The removed comments are
// read with the log of removals once (a note is the comment's id), only for
// comments with no active decision.
func FindTargets(ctx context.Context, q db.Querier, now time.Time) (Targets, error) {
	var t Targets
	rows, err := q.Query(ctx, `SELECT a.id FROM accounts a WHERE a.banned_at IS NOT NULL
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active')
		UNION SELECT e.account_id`+fromTarget+`JOIN accounts a ON a.id = e.account_id
			WHERE e.kind = 'ban' AND e.state = 'active'
			AND (NOT `+currentSQL+` OR a.banned_at IS NULL OR e.at <> a.banned_at OR e.rule IS DISTINCT FROM a.ban_rule)
		ORDER BY 1`)
	if t.Bans, err = collectIDs(rows, err); err != nil {
		return t, err
	}
	rows, err = q.Query(ctx, `WITH removed AS MATERIALIZED (SELECT c.id FROM comments c JOIN accounts a ON a.id = c.account_id
				WHERE c.state = 'removed' AND c.body IS NOT NULL
				AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')),
			l AS (SELECT DISTINCT ON (x.note) x.note, x.at FROM ops_log x JOIN removed r ON x.note = r.id::text
				WHERE x.command = 'comments remove' ORDER BY x.note, x.at DESC, x.id DESC)
		SELECT c.id FROM comments c JOIN accounts a ON a.id = c.account_id WHERE c.state = 'held'
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')
		UNION SELECT r.id FROM removed r JOIN l ON l.note = r.id::text
			WHERE l.at > $1::timestamptz - interval '90 days'
			AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = r.id AND e.kind = 'comment' AND e.changed_at >= l.at)
		UNION SELECT e.comment_id`+fromTarget+`JOIN comments c ON c.id = e.comment_id
			WHERE e.kind = 'comment' AND e.state = 'active' AND (NOT `+currentSQL+` OR c.state = 'visible'
				OR (c.state IN ('removed', 'deleted') AND c.body IS NULL)
				OR (e.phase = 'hidden' AND c.state = 'removed'))
		ORDER BY 1`, now)
	if t.Comments, err = collectIDs(rows, err); err != nil {
		return t, err
	}
	rows, err = q.Query(ctx, `SELECT e.id`+fromTarget+`WHERE e.kind = 'comment' AND e.state = 'active' AND NOT `+currentSQL+`
			AND NOT EXISTS (SELECT 1 FROM comments c WHERE c.id = e.comment_id)
		ORDER BY 1`)
	t.Alone, err = collectIDs(rows, err)
	return t, err
}

func collectIDs(rows pgx.Rows, err error) ([]ids.ID, error) {
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// DeleteOrphans removes the decisions of accounts that no longer exist (a
// previous build's Delete Account). Nobody else writes them.
func DeleteOrphans(ctx context.Context, q db.Querier) (int64, error) {
	return deleteDecisions(ctx, q, `NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = e.account_id)`, time.Time{})
}

// decisionsWhere is the prefix of a retention statement deleteDecisions runs.
const decisionsWhere = `DELETE FROM mod_events e WHERE `

// deleteDecisions deletes the decisions cond names (a condition on
// mod_events e; $1 is now), one target at a time (review 108-3). A comment's
// or a ban's decision going moves its target's stamp (0032's
// mod_events_stamped), so each target's go in a transaction of its own,
// under the locks every writer of that target takes, in the package's
// order: the account's row (a ban) or its author's guard (a comment, as
// every comment move takes it), then the floors' lock (the deletion writes
// the revision floor), then the comment's row, then its decisions and their
// stamp. So it never holds one target's stamp while it waits for another's
// (comment expiry and Delete Account stamp several), nor waits for a
// target's lock while it holds its decision. Reporters' entries change no
// target: they go together, under the floors' lock. In a caller's
// transaction (the restore step, alone) every step runs in it.
func deleteDecisions(ctx context.Context, q db.Querier, cond string, now time.Time) (int64, error) {
	where := `$1::timestamptz IS NOT NULL AND (` + cond + `)`
	var n int64
	inTx := func(fn func(tx pgx.Tx) error) error {
		if tx, ok := q.(pgx.Tx); ok {
			return fn(tx)
		}
		pool, ok := q.(db.Beginner)
		if !ok {
			return errors.New("modevents: deleting decisions needs a pool or a transaction")
		}
		return db.Tx(ctx, pool, pgx.TxOptions{}, fn)
	}
	if err := inTx(func(tx pgx.Tx) error {
		if err := LockFloor(ctx, tx); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, decisionsWhere+`e.kind NOT IN ('comment', 'ban') AND `+where, now)
		n += tag.RowsAffected()
		return err
	}); err != nil {
		return n, err
	}
	type target struct {
		ban     bool
		account ids.ID
		comment *ids.ID
	}
	rows, err := q.Query(ctx, `SELECT DISTINCT e.kind = 'ban', e.account_id, CASE WHEN e.kind = 'comment' THEN e.comment_id END
		FROM mod_events e WHERE e.kind IN ('comment', 'ban') AND `+where+` ORDER BY 1, 2, 3`, now)
	if err != nil {
		return n, err
	}
	targets, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (target, error) {
		var t target
		return t, r.Scan(&t.ban, &t.account, &t.comment)
	})
	if err != nil {
		return n, err
	}
	for _, t := range targets {
		if !t.ban && t.comment == nil {
			continue
		}
		if err := inTx(func(tx pgx.Tx) error {
			match, arg := `e.kind = 'ban' AND e.account_id = $2`, any(t.account)
			// The account's row first, in the package's order (accounts
			// rows, then the floors' lock, then the guard), the order Delete
			// Account takes them in: retention never holds the guard while
			// it waits for the floor a deletion holds (review 110-1). A ban
			// takes it FOR UPDATE, as ban and unban do; a comment FOR SHARE,
			// as a comment's report does.
			lock := `SELECT 1 FROM accounts WHERE id = $1 FOR SHARE`
			if t.ban {
				lock = `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`
			}
			var one int
			err := tx.QueryRow(ctx, lock, t.account).Scan(&one)
			here := err == nil
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return err
			}
			if err := LockFloor(ctx, tx); err != nil {
				return err
			}
			if !t.ban && here {
				// The author's guard (comments' guard). Only while the
				// account is there, read under its lock: a deletion that
				// finished meanwhile gets no guard back (review 110).
				if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, t.account); err != nil {
					return err
				}
				if _, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, t.account); err != nil {
					return err
				}
			}
			if !t.ban {
				if _, err := tx.Exec(ctx, `SELECT 1 FROM comments WHERE id = $1 FOR UPDATE`, *t.comment); err != nil {
					return err
				}
				match, arg = `e.kind = 'comment' AND e.comment_id = $2`, any(*t.comment)
			}
			// A statement after the locks: the condition read again.
			tag, err := tx.Exec(ctx, decisionsWhere+match+` AND `+where, now, arg)
			n += tag.RowsAffected()
			return err
		}); err != nil {
			return n, err
		}
	}
	return n, nil
}

// BackfillBan decides one account's ban decision again. It takes the
// account's row FOR UPDATE first (as ban and unban do), so it reads the ban
// as it is and no unban or ban can change it until this commits.
func BackfillBan(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) (Counts, error) {
	var c Counts
	var banned *time.Time
	var rule *int
	err := tx.QueryRow(ctx, `SELECT banned_at, ban_rule FROM accounts WHERE id = $1 FOR UPDATE`, account).Scan(&banned, &rule)
	if errors.Is(err, pgx.ErrNoRows) {
		return c, nil // gone: its decisions went with it, or go with DeleteOrphans
	}
	if err != nil {
		return c, err
	}
	// The report its last ban rests on, read and kept before the decision's
	// row is touched (the package's order).
	// The ban's report is in the table its sanction names; one the previous
	// build wrote names none, and its id is looked for in both: when both
	// hold a report with it, both are kept (more evidence, never less). A
	// report counts only if it names the account and came before the ban: a
	// client picks report ids, so an id alone can name someone else's.
	var report *ids.ID
	var basis, source *string
	var kinds []string
	err = tx.QueryRow(ctx, `SELECT s.report_id,
			CASE s.report_kind WHEN 'message' THEN 'messages' WHEN 'comment' THEN 'comments' ELSE
				CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at)
						AND EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN NULL -- not known: no guess
					WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at) THEN 'messages'
					WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN 'comments' END END,
			CASE WHEN s.report_id IS NOT NULL THEN 'report' ELSE 'own' END,
			CASE WHEN s.report_kind IS NOT NULL THEN ARRAY[s.report_kind] ELSE array_remove(ARRAY[
				CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at) THEN 'message' END,
				CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN 'comment' END], NULL) END
		FROM sanctions s WHERE s.account_id = $1 AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1`, account).Scan(&report, &basis, &source, &kinds)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return c, err
	}
	var reports []ids.ID
	if banned != nil && report != nil && banned.After(now.Add(-HoldLife)) {
		reports = []ids.ID{*report}
		for _, kind := range kinds { // reports before comment_reports, as every path
			if err := KeepReports(ctx, tx, kind, reports, *banned); err != nil {
				return c, err
			}
		}
	}
	ev, current, err := lock(ctx, tx, activeBan, account)
	if err != nil {
		return c, err
	}
	if banned != nil && ev != nil && (!current || !ev.At.Equal(*banned) || ev.Rule == nil || rule == nil || *ev.Rule != *rule) {
		// The decision is not of the ban in force: a previous build lifted
		// it and banned again, or changed the rule. It ends as reversed,
		// quietly (the account is closed), and the ban now gets its own
		// decision below.
		c.Reversed++
		if err := repairStaleBan(ctx, tx, ev, true, now); err != nil {
			return c, err
		}
		ev = nil
	}
	switch {
	case banned == nil && ev != nil:
		c.Reversed++
		return c, repairStaleBan(ctx, tx, ev, false, now)
	case banned != nil && ev == nil && rule != nil:
		rev, err := nextRev(ctx, tx, `account_id = $1 AND kind = 'ban'`, account)
		if err != nil {
			return c, err
		}
		e := &Event{ID: ids.NewV7(now), Account: account, Kind: KindBan, Rule: rule, Basis: basis, At: *banned, Source: source,
			State: StateActive, Rev: rev, ChangedAt: now}
		if err := insertBackfilled(ctx, tx, e); err != nil {
			return c, err
		}
		c.Bans++
		for _, kind := range kinds {
			if err := holdReports(ctx, tx, e.ID, kind, reports, *banned); err != nil {
				return c, err
			}
		}
		return c, nil
	}
	return c, nil
}

// insertBackfilled inserts a decision the backfill found: unshown, without
// a toast (toast_rev 0), marked backfilled.
func insertBackfilled(ctx context.Context, tx pgx.Tx, e *Event) error {
	e.Backfilled, e.ToastRev = true, 0
	return insert(ctx, tx, e)
}

// Comment is a comment as its caller read it under the comment's lock.
type Comment struct {
	ID      ids.ID
	Host    string
	Account *ids.ID
	Body    *string
	State   string
	// Readable: a reader could read it if it were visible (its root is
	// live, its author not banned, its site's comments on). Recorded as
	// restored when a repair reverses its decision.
	Readable bool
}

// BackfillComment decides one comment's decision again. The caller holds
// the author's guard, the comment's root, the comment and its reports
// (comments' moves' locks); this takes the decision's row next. A decision
// that is not the comment's now (the previous build changed it) is decided
// from what the comment is: undone when it is visible, closed when its
// author deleted it, the removal when a hold was removed, and replaced by
// the hold in force when the comment is held again. Each tells the person
// as the live command would.
func BackfillComment(ctx context.Context, tx pgx.Tx, cm Comment, now time.Time) (Counts, error) {
	var c Counts
	ev, current, err := lock(ctx, tx, activeComment, cm.ID)
	if err != nil {
		return c, err
	}
	replaced := false
	if ev != nil {
		switch {
		case cm.State == "visible":
			// A previous build restored it: reversed as comments restore does,
			// with the same notices (a push when it answers an appeal or the
			// person was shown the removal).
			c.Reversed++
			restored := cm.Readable
			_, err := Reverse(ctx, tx, ev, Reversal{Restored: &restored, By: "server", Now: now})
			return c, err
		case (cm.State == "removed" || cm.State == "deleted") && cm.Body == nil:
			c.Closed++
			return c, Close(ctx, tx, ev, now)
		case cm.State == "removed" && ev.Phase != nil && *ev.Phase == PhaseHidden:
			// A hold a previous build removed: the removal, with that
			// removal's rule; a waiting appeal of the hold is answered by it,
			// with a push, as appeals uphold does.
			rule, removedAt, err := lastRemoval(ctx, tx, cm.ID)
			if err != nil {
				return c, err
			}
			if rule == nil {
				// No log row names the rule: left for the operator, who can
				// answer the hold's decision now (appeals uphold --rule).
				if current {
					return c, nil
				}
				return c, adopt(ctx, tx, ev, now)
			}
			// The removal is decided when that build made it, not now: its
			// evidence and its 180 days count from then, even a time a little
			// ahead of this clock (another machine's).
			decided := now
			if removedAt != nil {
				decided = *removedAt
			}
			reports, err := reportsOf(ctx, tx, cm.ID, decided, now)
			if err != nil {
				return c, err
			}
			c.HeldToRemoved++
			ap, err := AppealOf(ctx, tx, ev.ID, PhaseHidden, true)
			if err != nil {
				return c, err
			}
			if ap == nil || ap.State != AppealWaiting {
				return c, toRemoved(ctx, tx, ev, *rule, "", reports, decided, now)
			}
			if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'upheld', answered_at = $2, answered_by = 'server'
				WHERE event_id = $1 AND phase = 'hidden'`, ev.ID, now); err != nil {
				return c, err
			}
			if err := toRemoved(ctx, tx, ev, *rule, "", reports, decided, now); err != nil {
				return c, err
			}
			return c, queue(ctx, tx, ev, false, now)
		case current:
			return c, nil
		case cm.State == "held" || cm.State == "removed":
			// A previous build lifted the restriction and held or removed the
			// comment again: the decision was reversed then (as comments
			// restore does, with its notices), and the restriction in force is
			// a new decision with its own appeal, made below from that build's
			// log.
			c.Reversed++
			restored := false // not readable now: the restriction in force is the new decision
			if _, err := Reverse(ctx, tx, ev, Reversal{Restored: &restored, By: "server", Now: now}); err != nil {
				return c, err
			}
			ev, replaced = nil, true
		default:
			// Changed in a way no state shows: the decision is the comment's
			// again.
			return c, adopt(ctx, tx, ev, now)
		}
	}
	if ev != nil {
		return c, nil
	}
	if cm.Account == nil || cm.Body == nil {
		return c, nil
	}
	var exists bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1)`, *cm.Account).Scan(&exists); err != nil || !exists {
		return c, err
	}
	var source string
	if err := tx.QueryRow(ctx, `SELECT CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = $1) THEN 'report' ELSE 'own' END`,
		cm.ID).Scan(&source); err != nil {
		return c, err
	}
	host, body := cm.Host, *cm.Body
	e := &Event{Account: *cm.Account, Kind: KindComment, Source: &source, Comment: &cm.ID, Host: &host, Body: &body, State: StateActive, ChangedAt: now}
	switch cm.State {
	case "held":
		var cmd, note *string
		var at *time.Time
		err := tx.QueryRow(ctx, `SELECT l.command, l.at, l.note FROM ops_log l WHERE l.command IN ('comments hold', 'comments auto-hold')
			AND (l.note = $1 OR l.note LIKE $1 || ':%') ORDER BY l.at DESC, l.id DESC LIMIT 1`, cm.ID.String()).Scan(&cmd, &at, &note)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return c, err
		}
		phase := PhaseHidden
		e.Phase, e.At, e.Auto = &phase, now, cmd != nil && *cmd == "comments auto-hold" && note != nil && autoHoldReporters(*note) >= AutoReporters
		if at != nil {
			e.At = *at
		}
		c.Hidden++
	case "removed":
		rule, at, err := lastRemoval(ctx, tx, cm.ID)
		if err != nil || at == nil || !at.After(now.Add(-90*24*time.Hour)) {
			return c, err
		}
		// A decision changed since this removal already stands for it, unless
		// it is the one just reversed as replaced.
		var later bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND changed_at >= $2)`,
			cm.ID, *at).Scan(&later); err != nil || (later && !replaced) {
			return c, err
		}
		phase := PhaseRemoved
		e.Phase, e.Rule, e.At = &phase, rule, *at
		c.Removed++
	default:
		return c, nil
	}
	reports, err := reportsOf(ctx, tx, cm.ID, e.At, now)
	if err != nil {
		return c, err
	}
	// Held from the decision's own time, so the 180 days never start again.
	if err := KeepReports(ctx, tx, ReportComment, reports, e.At); err != nil {
		return c, err
	}
	if e.Rev, err = nextRev(ctx, tx, `comment_id = $1 AND kind = 'comment'`, cm.ID); err != nil {
		return c, err
	}
	e.ID = ids.NewV7(now)
	if err := insertBackfilled(ctx, tx, e); err != nil {
		return c, err
	}
	return c, holdReports(ctx, tx, e.ID, ReportComment, reports, e.At)
}

// BackfillAlone decides again an active decision whose comment is gone and
// that is not its comment's: a previous build changed the comment before
// its thread expired. Nothing is left to restore or remove, so the
// decision stands alone, as it is, for the operator to answer. The caller
// holds the account's guard and saw the comment row absent (a gone id is
// never taken again while a decision names it).
func BackfillAlone(ctx context.Context, tx pgx.Tx, event ids.ID, now time.Time) (Counts, error) {
	var c Counts
	ev, current, err := lock(ctx, tx, `e.id = $1`, event)
	if err != nil || ev == nil || current || ev.State != StateActive {
		return c, err
	}
	c.Alone++
	return c, adopt(ctx, tx, ev, now)
}

// lastRemoval is the rule and time of a comment's last removal in ops_log.
func lastRemoval(ctx context.Context, tx pgx.Tx, comment ids.ID) (*int, *time.Time, error) {
	var rule *int
	var at *time.Time
	err := tx.QueryRow(ctx, `SELECT x.rule, x.at FROM ops_log x WHERE x.command = 'comments remove' AND x.note = $1
		ORDER BY x.at DESC, x.id DESC LIMIT 1`, comment.String()).Scan(&rule, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil, nil
	}
	return rule, at, err
}

// reportsOf lists a comment's reports a backfilled decision made at at
// rests on: all of them, while the decision is under HoldLife old.
func reportsOf(ctx context.Context, tx pgx.Tx, comment ids.ID, at, now time.Time) ([]ids.ID, error) {
	if !at.After(now.Add(-HoldLife)) {
		return nil, nil
	}
	return collectIDs(tx.Query(ctx, `SELECT id FROM comment_reports WHERE comment_id = $1 ORDER BY id`, comment))
}

// ReadComment reads a comment for BackfillComment without a lock: for the
// restore step, which runs alone.
func ReadComment(ctx context.Context, q db.Querier, id ids.ID) (*Comment, error) {
	cm := Comment{ID: id, Readable: true}
	err := q.QueryRow(ctx, `SELECT host, account_id, body, state FROM comments WHERE id = $1`, id).Scan(&cm.Host, &cm.Account, &cm.Body, &cm.State)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return &cm, err
}

// Backfill runs every step in the caller's one transaction: for the restore
// step (operations 7.4), which runs while nothing else does. Live, use the
// step-by-step form (comments.BackfillDecisions), which locks each target
// as the live paths do.
func Backfill(ctx context.Context, tx pgx.Tx, now time.Time) (Counts, error) {
	var c Counts
	n, err := DeleteOrphans(ctx, tx)
	if err != nil {
		return c, err
	}
	c.Orphans = n
	t, err := FindTargets(ctx, tx, now)
	if err != nil {
		return c, err
	}
	for _, id := range t.Bans {
		k, err := BackfillBan(ctx, tx, id, now)
		if err != nil {
			return c, err
		}
		c.Add(k)
	}
	for _, id := range t.Comments {
		cm, err := ReadComment(ctx, tx, id)
		if err != nil {
			return c, err
		}
		if cm == nil {
			continue
		}
		k, err := BackfillComment(ctx, tx, *cm, now)
		if err != nil {
			return c, err
		}
		c.Add(k)
	}
	for _, id := range t.Alone {
		k, err := BackfillAlone(ctx, tx, id, now)
		if err != nil {
			return c, err
		}
		c.Add(k)
	}
	return c, nil
}

// Expire is the daily retention of design §9. An event goes when nothing
// keeps it: not while its restriction stands (an active ban, or an active
// hold of a comment that still exists), not while an appeal waits, not
// before its appeal window closed; then 90 days after its last change, or
// a year after it when no app acknowledged that change. A silent or
// retracted event goes 90 days after its last change. Events of accounts
// that no longer exist go (a deletion by a previous build). A report hold
// goes once its decision is no longer active, once the window closed and
// no appeal waits, and in any case 180 days after the decision; the report
// then gets its own release time back. Outbox
// rows go 7 days after they ended; a pending one that never could leave
// goes after 7 days too.
func Expire(ctx context.Context, q db.Querier, now time.Time) error {
	for _, s := range []string{
		`DELETE FROM mod_events e WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = e.account_id)`,
		// A Delete Account by a previous build left its comment and appeal
		// log rows naming the account: they lose it, as ClearAccountLog does.
		`UPDATE ops_log l SET account_id = NULL WHERE l.account_id IS NOT NULL AND (l.command LIKE 'comments %' OR l.command LIKE 'appeals %')
			AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = l.account_id)`,
		// So does a pending appeal answer's claim (op_account).
		`UPDATE ops_log l SET op_account = NULL WHERE l.op_account IS NOT NULL AND l.command LIKE 'appeals %'
			AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = l.op_account)`,
		// A reporter's entry goes with its report's own time: 90 days from
		// when the report arrived, seen or not.
		`DELETE FROM mod_events e WHERE e.kind = 'report' AND e.at <= $1::timestamptz - interval '90 days'`,
		// A silent decision goes 90 days after the action, whatever changed
		// it later (a restore); a retracted one 90 days after it was taken back.
		`DELETE FROM mod_events e WHERE ((e.silent AND e.at < $1::timestamptz - interval '90 days')
				OR (e.state = 'retracted' AND e.changed_at < $1::timestamptz - interval '90 days'))
			AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')`,
		`DELETE FROM mod_events e WHERE NOT e.silent AND e.state <> 'retracted'
			AND NOT (e.state = 'active' AND (e.kind = 'ban'
				OR (e.phase = 'hidden' AND EXISTS (SELECT 1 FROM comments c WHERE c.id = e.comment_id))))
			AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')
			AND (e.appeal_until IS NULL OR e.appeal_until < $1)
			AND ((e.seen_rev >= e.rev AND e.changed_at < $1::timestamptz - interval '90 days') OR e.changed_at < $1::timestamptz - interval '365 days')`,
		// A target's count and stamp go once nothing can compare with them:
		// its comment is gone and no decision names it, or its account is
		// gone (with its decisions). A comment's stay while its row does, so
		// its token (which also names the comment's incarnation) needs no
		// floor. The counts first, then the stamps, each its own statement
		// (forgetStamps: the order every write takes).
		`DELETE FROM target_changes WHERE target IN (` + goneComments + `)`,
		`DELETE FROM target_stamps WHERE target IN (` + goneComments + `)`,
		// A gone account's stamp raises the stamp floor as it goes, as
		// ForgetBanCounts does: its generation never repeats (review 93-1).
		`DELETE FROM target_changes WHERE target IN (` + goneAccounts + `)`,
		`WITH gone AS (` + goneAccounts + `),` + forgetStamps,
		compactFloor,
		compactStampFloor,
		`DELETE FROM mod_outbox WHERE (state <> 'pending' AND done_at < $1::timestamptz - interval '7 days') OR (state = 'pending' AND not_before < $1::timestamptz - interval '7 days')`,
	} {
		// Decisions go one target at a time, under its writers' locks
		// (deleteDecisions). A statement that forgets a stamp writes the
		// stamp floor: under the floors' lock, in a transaction of its own.
		run := func(q db.Querier) error {
			_, err := q.Exec(ctx, s, args(s, now)...)
			return err
		}
		var err error
		if cond, ok := strings.CutPrefix(s, decisionsWhere); ok {
			_, err = deleteDecisions(ctx, q, cond, now)
		} else if strings.Contains(s, "INSERT INTO stamp_floor") {
			err = floorTx(ctx, q, run)
		} else {
			err = run(q)
		}
		if err != nil {
			return err
		}
	}
	if err := expireHolds(ctx, q, now); err != nil {
		return err
	}
	return releaseKeeps(ctx, q, now)
}

// holdEnded is when a report hold goes: its decision is no longer active,
// or its appeal window closed with no appeal waiting, or 180 days passed.
const holdEnded = `(e.state <> 'active' OR h.at < $1::timestamptz - interval '180 days'
	OR (e.appeal_until IS NOT NULL AND e.appeal_until < $1
		AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')))`

// expireHolds deletes the report holds that ended. The decisions are read
// first; then each decision's row is locked, in its own transaction, and
// the end checked again in a new statement, so a decision that changed
// while the read ran (a removal that opens a new window) is seen as it is
// now and its holds kept. The decision row comes before its holds (the
// package's order); one row a transaction, so it never waits in a cycle
// with a path that locks several decisions (Delete Account).
func expireHolds(ctx context.Context, q db.Querier, now time.Time) error {
	pool, ok := q.(db.Beginner)
	if !ok {
		return errors.New("modevents: expireHolds needs a pool")
	}
	list, err := collectIDs(q.Query(ctx, `SELECT DISTINCT h.event_id FROM report_holds h JOIN mod_events e ON e.id = h.event_id
		WHERE `+holdEnded+` ORDER BY 1`, now))
	if err != nil {
		return err
	}
	for _, id := range list {
		if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM mod_events WHERE id = $1 FOR SHARE`, id); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `DELETE FROM report_holds h USING mod_events e WHERE h.event_id = e.id AND e.id = $2 AND `+holdEnded, now, id)
			return err
		}); err != nil {
			return err
		}
	}
	return nil
}

// restrictionWaits is true of a report (row x of t's table; since is a time
// parameter, HoldLife before now) that a restriction the previous build
// made during the deploy overlap rests on, while the backfill has not given
// it its decision (and that decision's hold) yet. 0031's sanctions_kept
// and comments_kept keep such a report in the restriction's own
// transaction; neither releaseKeeps nor PurgeReports lets it go before the
// backfill holds it (reviews 88-1, 96-2). A ban: the last sanction of a
// banned account names the report, a ban made after since, and no ban
// decision of that account made at or after the ban exists, nor one that
// is its target's now (every sanction moves the count, so a decision that
// is current was made after it: the backfill's of a ban the previous build
// repeated keeps the first ban's date, review 115-1) (the report matched as
// the backfill does: it names the banned account and came before the ban). A hold or removal: commentWaits.
func restrictionWaits(t ReportTable, since string) string {
	match := `s.account_id = ANY (x.reported) AND x.received_at <= s.at`
	if t.Kind == ReportComment {
		match = `(x.author IS NULL OR x.author = s.account_id) AND x.created_at <= s.at`
	}
	waits := ""
	if t.Kind == ReportComment {
		waits = commentWaits(`(`+since+` + interval '180 days')`) + ` OR `
	}
	return `(` + waits + `EXISTS (SELECT 1 FROM sanctions s JOIN accounts a ON a.id = s.account_id AND a.banned_at IS NOT NULL
		WHERE s.report_id = x.` + t.ID + ` AND s.kind = 'ban' AND (s.report_kind IS NULL OR s.report_kind = '` + t.Kind + `')
		AND ` + match + ` AND s.at > ` + since + `
		AND NOT EXISTS (SELECT 1 FROM sanctions l WHERE l.account_id = s.account_id AND (l.at > s.at OR (l.at = s.at AND l.id > s.id)))
		AND NOT EXISTS (SELECT 1` + fromTarget + `WHERE e.kind = 'ban' AND e.account_id = s.account_id
			AND (e.at >= s.at OR ` + currentSQL + `))))`
}

// commentWaits is true of a comment report (row x) whose comment is held or
// removed with its text and has no active decision that is its own, while
// the keep 0031's comments_kept made for that restriction lasts (now is the
// time parameter; waits_since: no decision of the comment since, review
// 97-3): a hold or removal the previous build made, which the backfill has
// not decided yet (review 96-2). A keep another decision made (a ban's) never
// waits. Bounded by the restriction's own 180 days from waits_since, never
// by the keep's end, which another decision may move (review 99-3), so a
// restriction the backfill never decides (its author gone, a removal past 90
// days) keeps its reports no longer than a decision would.
func commentWaits(now string) string {
	return `EXISTS (SELECT 1 FROM comments c WHERE c.id = x.comment_id AND c.state IN ('held', 'removed') AND c.body IS NOT NULL
		AND EXISTS (SELECT 1 FROM report_keeps kk WHERE kk.kind = 'comment' AND kk.report_id = x.id
			AND kk.waits_since + interval '180 days' > ` + now + `)
		AND NOT EXISTS (SELECT 1` + fromTarget + `WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active' AND ` + currentSQL + `))`
}

// releaseKeeps gives a report no decision rests on any more its own
// release time back (KeepReports), unless someone changed it since: both
// builds' retention then applies as before. A report a restriction still waits to
// hold (restrictionWaits) keeps its keep. One report a transaction, its row before
// its report_keeps row (the package's order).
func releaseKeeps(ctx context.Context, q db.Querier, now time.Time) error {
	pool, ok := q.(db.Beginner)
	if !ok {
		return errors.New("modevents: releaseKeeps needs a pool")
	}
	since := now.Add(-HoldLife)
	for _, t := range ReportTables {
		waits := `EXISTS (SELECT 1 FROM ` + t.Table + ` x WHERE x.` + t.ID + ` = k.report_id AND ` + restrictionWaits(t, "$2::timestamptz") + `)`
		list, err := collectIDs(q.Query(ctx, `SELECT k.report_id FROM report_keeps k WHERE k.kind = $1
			AND NOT EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = k.kind AND h.report_id = k.report_id)
			AND NOT `+waits+` ORDER BY 1`, t.Kind, since))
		if err != nil {
			return err
		}
		for _, id := range list {
			if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				if _, err := tx.Exec(ctx, `SELECT 1 FROM `+t.Table+` WHERE `+t.ID+` = $1 FOR UPDATE`, id); err != nil {
					return err
				}
				var prev *time.Time
				var until time.Time
				// Checked again after the report's lock, in a new statement: a
				// ban that committed meanwhile (its trigger waited for the lock)
				// is seen, and its keep stays.
				err := tx.QueryRow(ctx, `DELETE FROM report_keeps k WHERE k.kind = $1 AND k.report_id = $3
					AND NOT EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = k.kind AND h.report_id = k.report_id)
					AND NOT `+waits+`
					RETURNING prev_released_at, kept_until`, t.Kind, since, id).Scan(&prev, &until)
				if errors.Is(err, pgx.ErrNoRows) {
					return nil // a decision rests on it again
				}
				if err != nil {
					return err
				}
				_, err = tx.Exec(ctx, `UPDATE `+t.Table+` SET hold_released_at = $2 WHERE `+t.ID+` = $1 AND hold_released_at = $3`, id, prev, until)
				return err
			}); err != nil {
				return err
			}
		}
	}
	return nil
}

// PurgeReports is expire_reports' deletion of one report table: a report
// 90 days after receipt (received names the column), never one on hold,
// one released from a hold 7 days after the release at the earliest (a
// release time moved for the previous build counts as the one it
// replaced), never one a decision rests on (report_holds), nor one a restriction
// still waits to hold (restrictionWaits: a previous build's ban, hold or removal, before the
// backfill). The candidates are read first; then each batch's rows are
// locked and the conditions checked again in a new statement, so a
// decision or ban that took a report while the read ran (it holds the
// report's row until it commits) is seen and the report kept.
func PurgeReports(ctx context.Context, pool interface {
	db.Beginner
	db.Querier
}, t ReportTable, received string, now time.Time) error {
	cond := `NOT x.hold AND x.` + received + ` < $1
		AND (x.hold_released_at IS NULL OR x.hold_released_at < $2 OR EXISTS (SELECT 1 FROM report_keeps k WHERE k.kind = $3
			AND k.report_id = x.` + t.ID + ` AND k.kept_until = x.hold_released_at AND (k.prev_released_at IS NULL OR k.prev_released_at < $2)))
		AND NOT EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = $3 AND h.report_id = x.` + t.ID + `)
		AND NOT ` + restrictionWaits(t, "$4::timestamptz")
	args := []any{now.Add(-90 * 24 * time.Hour), now.Add(-releaseGrace), t.Kind, now.Add(-HoldLife)}
	list, err := collectIDs(pool.Query(ctx, `SELECT x.`+t.ID+` FROM `+t.Table+` x WHERE `+cond+` ORDER BY 1`, args...))
	if err != nil {
		return err
	}
	for len(list) > 0 {
		n := min(len(list), 500)
		batch := list[:n]
		list = list[n:]
		if err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM `+t.Table+` WHERE `+t.ID+` = ANY($1) ORDER BY `+t.ID+` FOR UPDATE`, batch); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `DELETE FROM `+t.Table+` x WHERE x.`+t.ID+` = ANY($5) AND `+cond, append(args, batch)...)
			return err
		}); err != nil {
			return err
		}
	}
	return nil
}

// args passes now to a statement that uses $1.
func args(sql string, now time.Time) []any {
	if strings.Contains(sql, "$1") {
		return []any{now}
	}
	return nil
}
