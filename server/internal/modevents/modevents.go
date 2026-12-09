// Package modevents records what moderation does to a person's comment or
// account (docs/research/mod-notices-design.md §6 to §9): one event per
// restriction, the person's appeals, the reports a decision rests on, and
// the push and email notices still to send. Every function runs inside the
// caller's transaction, after the caller took the action's own locks
// (design §6's order: the account row or the author's guard, then the
// comment's root and the comment, then these rows). It imports nothing
// above the database, so auth, comments and ops all call it.
package modevents

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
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
	ShownAt      *time.Time
	AppealUntil  *time.Time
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
	restored, reversed_at, decided_by, rev, toast_rev, seen_rev, shown_at, appeal_until, changed_at, backfilled, report_id, outcome, told_at`

// Scan reads one event; nil without an error when there is no row. extra
// receives columns selected after Columns.
func Scan(row pgx.Row, extra ...any) (*Event, error) {
	var e Event
	dest := []any{&e.ID, &e.Account, &e.Kind, &e.Phase, &e.Rule, &e.Auto, &e.Basis, &e.At, &e.Silent, &e.SilentReason, &e.Source,
		&e.Comment, &e.Host, &e.Body, &e.State, &e.Restored, &e.ReversedAt, &e.DecidedBy, &e.Rev, &e.ToastRev, &e.SeenRev,
		&e.ShownAt, &e.AppealUntil, &e.ChangedAt, &e.Backfilled, &e.ReportID, &e.Outcome, &e.ToldAt}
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

// Lock reads one event FOR UPDATE.
func Lock(ctx context.Context, tx pgx.Tx, id ids.ID) (*Event, error) {
	return Scan(tx.QueryRow(ctx, `SELECT `+Columns+` FROM mod_events WHERE id = $1 FOR UPDATE`, id))
}

// ActiveForComment locks the active event of a comment, or returns nil.
func ActiveForComment(ctx context.Context, tx pgx.Tx, comment ids.ID) (*Event, error) {
	return Scan(tx.QueryRow(ctx, `SELECT `+Columns+` FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active' FOR UPDATE`, comment))
}

// ActiveBan locks the active ban event of an account, or returns nil.
func ActiveBan(ctx context.Context, tx pgx.Tx, account ids.ID) (*Event, error) {
	return Scan(tx.QueryRow(ctx, `SELECT `+Columns+` FROM mod_events WHERE account_id = $1 AND kind = 'ban' AND state = 'active' FOR UPDATE`, account))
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
		if err := holdReports(ctx, tx, e.ID, a.Reports, a.Now); err != nil {
			return nil, err
		}
	}
	return e, nil
}

// nextRev is the first revision of a new decision on a target: one more
// than any earlier decision on it, so revisions never repeat on one comment
// or one account's bans, and a command retried after a lost answer cannot
// match a newer decision with the revision it read of an older one.
// mod_targets keeps the last revision of decisions that were deleted.
func nextRev(ctx context.Context, tx pgx.Tx, where string, arg any) (int, error) {
	target := "b:"
	if strings.HasPrefix(where, "comment_id") {
		target = "c:"
	}
	var n int
	err := tx.QueryRow(ctx, `SELECT greatest(coalesce((SELECT max(rev) FROM mod_events WHERE `+where+`), 0),
		coalesce((SELECT rev FROM mod_targets WHERE target = $2), 0)) + 1`, arg, target+fmt.Sprint(arg)).Scan(&n)
	return n, err
}

func insert(ctx context.Context, tx pgx.Tx, e *Event) error {
	_, err := tx.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, phase, rule, auto, basis, at, silent, silent_reason, source,
			comment_id, host, body, state, decided_by, rev, toast_rev, seen_rev, changed_at, report_id, outcome)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, 0, $19, $20, $21)`,
		e.ID, e.Account, e.Kind, e.Phase, e.Rule, e.Auto, e.Basis, e.At, e.Silent, e.SilentReason, e.Source,
		e.Comment, e.Host, e.Body, e.State, e.DecidedBy, e.Rev, e.ToastRev, e.ChangedAt, e.ReportID, e.Outcome)
	return err
}

func holdReports(ctx context.Context, tx pgx.Tx, event ids.ID, reports []ids.ID, now time.Time) error {
	if len(reports) == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO report_holds (report_id, event_id, at) SELECT r, $2, $3 FROM unnest($1::uuid[]) r
		ON CONFLICT DO NOTHING`, reports, event, now)
	return err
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
	return toRemoved(ctx, tx, e, rule, by, reports, now)
}

func toRemoved(ctx context.Context, tx pgx.Tx, e *Event, rule int, by string, reports []ids.ID, now time.Time) error {
	phase := PhaseRemoved
	e.Phase, e.Rule, e.Rev, e.ShownAt, e.AppealUntil, e.ChangedAt = &phase, &rule, e.Rev+1, nil, nil, now
	e.ToastRev = e.Rev
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET phase = 'removed', rule = $2, rev = $3, toast_rev = $3, shown_at = NULL,
		appeal_until = NULL, changed_at = $4, decided_by = coalesce($5, decided_by) WHERE id = $1`, e.ID, rule, e.Rev, now, strp(by)); err != nil {
		return err
	}
	return holdReports(ctx, tx, e.ID, reports, now)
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
// Retractable under the event's lock.
func Retract(ctx context.Context, tx pgx.Tx, e *Event, now time.Time) error {
	e.State, e.ChangedAt = StateRetracted, now
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'retracted', changed_at = $2 WHERE id = $1`, e.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET state = 'cancelled', outcome = 'retracted', done_at = $2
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
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'closed', rev = $2, changed_at = $3 WHERE id = $1`, e.ID, e.Rev, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'withdrawn', answered_at = $2 WHERE event_id = $1 AND state = 'waiting'`, e.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET state = 'cancelled', outcome = 'closed', done_at = $2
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
	e.Silent, e.Rev, e.ChangedAt = false, e.Rev+1, now
	e.ToastRev = e.Rev
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET silent = false, rev = $2, toast_rev = $2, changed_at = $3 WHERE id = $1`,
		e.ID, e.Rev, now); err != nil {
		return err
	}
	return holdReports(ctx, tx, e.ID, reports, now)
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
	if err := insert(ctx, tx, e); err != nil {
		return nil, err
	}
	if a.Report != nil {
		if err := holdReports(ctx, tx, e.ID, []ids.ID{*a.Report}, a.Now); err != nil {
			return nil, err
		}
	}
	return e, queue(ctx, tx, e, true, a.Now)
}

// RepairStaleBan reverses an active ban decision of an account that is not
// banned (a previous build lifted the ban during a deploy, or a crash), and
// answers its waiting appeal, before a new ban is recorded.
func RepairStaleBan(ctx context.Context, tx pgx.Tx, e *Event, now time.Time) error {
	if _, err := tx.Exec(ctx, `UPDATE mod_events SET state = 'reversed', reversed_at = $2, rev = rev + 1, toast_rev = rev + 1, changed_at = $2
		WHERE id = $1`, e.ID, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE mod_appeals SET state = 'reversed', answered_at = $2, answered_by = 'server' WHERE event_id = $1 AND state = 'waiting'`, e.ID, now); err != nil {
		return err
	}
	e.State, e.Rev = StateReversed, e.Rev+1
	if err := queue(ctx, tx, e, true, now); err != nil {
		return err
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
	if err := toRemoved(ctx, tx, e, rule, by, reports, now); err != nil {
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
	}
	return nil
}

// DeleteAccount is E11 and A5 for Delete Account: every event of the
// account goes, with its appeals, holds and pending notices (by the
// tables' cascade). The ban record (tombstones, sanctions, the banned/
// object) is not here and stays.
func DeleteAccount(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	_, err := tx.Exec(ctx, `DELETE FROM mod_events WHERE account_id = $1`, account)
	return err
}

// ReportOutcome records the reporter's quiet entry for a closed report
// (design §11 step 5): "Report reviewed" with whether Plain acted. Never
// which action, never the reported person's outcome. A second close with
// another outcome changes the entry; the same outcome changes nothing. A
// reporter whose account is gone gets nothing.
func ReportOutcome(ctx context.Context, tx pgx.Tx, reporter, report ids.ID, received time.Time, host *string, acted bool, now time.Time) error {
	outcome := "no_action"
	if acted {
		outcome = "acted"
	}
	// The reporter's row, held against its Delete Account until this
	// commits (which deletes the account's decisions after the row).
	var one int
	if err := tx.QueryRow(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, reporter).Scan(&one); errors.Is(err, pgx.ErrNoRows) {
		return nil
	} else if err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, at, host, state, rev, toast_rev, changed_at, report_id, outcome)
		VALUES ($1, $2, 'report', $3, $4, 'closed', 1, 0, $5, $6, $7)
		ON CONFLICT (report_id) WHERE kind = 'report'
		DO UPDATE SET outcome = $7, rev = mod_events.rev + 1, changed_at = $5 WHERE mod_events.outcome IS DISTINCT FROM $7`,
		ids.NewV7(now), reporter, received, host, now, report, outcome)
	return err
}

// Counts is what Backfill did.
type Counts struct {
	Bans, Hidden, Removed, Reversed, Orphans, Closed, HeldToRemoved int64
}

func (c Counts) String() string {
	return fmt.Sprintf("ban events added %d, hidden %d, removed %d; events reversed %d, closed %d; events of deleted accounts removed %d; holds that became removals %d",
		c.Bans, c.Hidden, c.Removed, c.Reversed, c.Closed, c.Orphans, c.HeldToRemoved)
}

// Backfill gives every standing restriction its event and repairs what a
// previous build or a crash left (design §6): an active ban event on an
// account that is not banned is reversed, a comment event whose comment is
// visible again is reversed, one whose author deleted the comment is
// closed, and events of accounts that no longer exist go. It inserts only
// what is missing, so it is safe to run again. by is recorded as who
// decided a repair.
func Backfill(ctx context.Context, tx pgx.Tx, now time.Time) (Counts, error) {
	var c Counts
	steps := []struct {
		n   *int64
		sql string
	}{
		{&c.Orphans, `DELETE FROM mod_events e WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = e.account_id)`},
		{&c.Reversed, `UPDATE mod_events e SET state = 'reversed', reversed_at = $1, rev = rev + 1, toast_rev = rev + 1, changed_at = $1
			WHERE e.kind = 'ban' AND e.state = 'active' AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = e.account_id AND a.banned_at IS NOT NULL)`},
		{&c.Reversed, `UPDATE mod_events e SET state = 'reversed', restored = true, reversed_at = $1, rev = rev + 1,
			toast_rev = CASE WHEN e.phase = 'hidden' AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')
				THEN toast_rev ELSE rev + 1 END, changed_at = $1
			WHERE e.kind = 'comment' AND e.state = 'active' AND EXISTS (SELECT 1 FROM comments c WHERE c.id = e.comment_id AND c.state = 'visible')`},
		{&c.Closed, `UPDATE mod_events e SET state = 'closed', rev = rev + 1, changed_at = $1
			WHERE e.kind = 'comment' AND e.state = 'active' AND EXISTS (SELECT 1 FROM comments c WHERE c.id = e.comment_id
				AND c.state IN ('removed', 'deleted') AND c.body IS NULL)`},
		// A hold a previous build turned into a removal: the decision follows,
		// with the rule of that removal's log row; the hold's waiting appeal
		// is answered by it.
		{&c.HeldToRemoved, `UPDATE mod_events e SET phase = 'removed', rev = rev + 1, toast_rev = rev + 1, shown_at = NULL, appeal_until = NULL,
				changed_at = $1, rule = (SELECT x.rule FROM ops_log x WHERE x.command = 'comments remove' AND x.note = e.comment_id::text
					ORDER BY x.at DESC, x.id DESC LIMIT 1)
			WHERE e.kind = 'comment' AND e.state = 'active' AND e.phase = 'hidden' AND EXISTS (SELECT 1 FROM comments c
				WHERE c.id = e.comment_id AND c.state = 'removed' AND c.body IS NOT NULL)`},
		{nil, `UPDATE mod_appeals p SET state = 'upheld', answered_at = $1, answered_by = 'server' FROM mod_events e
			WHERE p.event_id = e.id AND p.state = 'waiting' AND p.phase = 'hidden' AND e.phase = 'removed'`},
		// A repaired reversal tells the person as an ordinary one does: a
		// ban's by push and email, a comment's whose appeal it answered by
		// push (the rows of this run carry reversed_at = $1).
		{nil, `INSERT INTO mod_outbox (event_id, account_id, rev, channel, not_before, created_at)
			SELECT e.id, e.account_id, e.rev, ch, $1::timestamptz + interval '10 minutes', $1 FROM mod_events e,
				unnest(CASE WHEN e.kind = 'ban' THEN ARRAY['push', 'email'] ELSE ARRAY['push'] END) ch
			WHERE e.state = 'reversed' AND e.reversed_at = $1 AND (e.kind = 'ban'
				OR EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting'))
			ON CONFLICT DO NOTHING`},
		// No appeal waits on a decision that is no longer active.
		{nil, `UPDATE mod_appeals p SET state = CASE WHEN e.state = 'reversed' THEN 'reversed' ELSE 'withdrawn' END, answered_at = $1,
				answered_by = CASE WHEN e.state = 'reversed' THEN 'server' END
			FROM mod_events e WHERE p.event_id = e.id AND p.state = 'waiting' AND e.state <> 'active'`},
		{&c.Bans, `INSERT INTO mod_events (id, account_id, kind, rule, basis, at, source, state, rev, toast_rev, changed_at, backfilled)
			SELECT gen_random_uuid(), a.id, 'ban', a.ban_rule,
				(SELECT CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id) THEN 'messages'
					WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id) THEN 'comments' END
				FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
				a.banned_at,
				(SELECT CASE WHEN s.report_id IS NOT NULL THEN 'report' ELSE 'own' END
				FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
				'active', ` + revOf(`'b:' || a.id`, `account_id = a.id AND kind = 'ban'`) + `, 0, $1, true
			FROM accounts a WHERE a.banned_at IS NOT NULL
				AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active')`},
		{&c.Hidden, `INSERT INTO mod_events (id, account_id, kind, phase, auto, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled)
			SELECT gen_random_uuid(), c.account_id, 'comment', 'hidden', coalesce(h.command = 'comments auto-hold', false), coalesce(h.at, $1),
				CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
				c.id, c.host, c.body, 'active', ` + revOf(`'c:' || c.id`, `comment_id = c.id AND kind = 'comment'`) + `, 0, $1, true
			FROM comments c JOIN accounts a ON a.id = c.account_id
			LEFT JOIN LATERAL (SELECT l.command, l.at FROM ops_log l WHERE l.command IN ('comments hold', 'comments auto-hold')
				AND (l.note = c.id::text OR l.note LIKE c.id::text || ':%') ORDER BY l.at DESC, l.id DESC LIMIT 1) h ON true
			WHERE c.state = 'held'
				AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')`},
		{&c.Removed, `INSERT INTO mod_events (id, account_id, kind, phase, rule, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled)
			SELECT gen_random_uuid(), c.account_id, 'comment', 'removed', l.rule, l.at,
				CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
				c.id, c.host, c.body, 'active', ` + revOf(`'c:' || c.id`, `comment_id = c.id AND kind = 'comment'`) + `, 0, $1, true
			FROM comments c JOIN accounts a ON a.id = c.account_id
			JOIN LATERAL (SELECT x.rule, x.at FROM ops_log x WHERE x.command = 'comments remove' AND x.note = c.id::text
				ORDER BY x.at DESC, x.id DESC LIMIT 1) l ON true
			WHERE c.state = 'removed' AND c.body IS NOT NULL AND l.at > $1::timestamptz - interval '90 days'
				AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')
				AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.changed_at >= l.at)`},
		// The reports backfilled decisions rest on, held from the decision's
		// own time, so the 180 days never start again.
		{nil, `INSERT INTO report_holds (report_id, event_id, at)
			SELECT r.id, e.id, e.at FROM mod_events e JOIN comment_reports r ON r.comment_id = e.comment_id
			WHERE e.backfilled AND e.kind = 'comment' AND e.state = 'active' AND e.at > $1::timestamptz - interval '180 days'
			ON CONFLICT DO NOTHING`},
		{nil, `INSERT INTO report_holds (report_id, event_id, at)
			SELECT s.report_id, e.id, e.at FROM mod_events e
			JOIN LATERAL (SELECT x.report_id FROM sanctions x WHERE x.account_id = e.account_id AND x.kind = 'ban'
				ORDER BY x.at DESC, x.id DESC LIMIT 1) s ON s.report_id IS NOT NULL
			WHERE e.backfilled AND e.kind = 'ban' AND e.state = 'active' AND e.at > $1::timestamptz - interval '180 days'
			ON CONFLICT DO NOTHING`},
		{nil, `DELETE FROM report_holds h USING mod_events e WHERE h.event_id = e.id AND e.state <> 'active'`},
	}
	for _, s := range steps {
		tag, err := tx.Exec(ctx, s.sql, args(s.sql, now)...)
		if err != nil {
			return c, err
		}
		if s.n != nil {
			*s.n += tag.RowsAffected()
		}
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
// no appeal waits, and in any case 180 days after the decision. Outbox
// rows go 7 days after they ended; a pending one that never could leave
// goes after 7 days too.
func Expire(ctx context.Context, q db.Querier, now time.Time) error {
	for _, s := range []string{
		`DELETE FROM mod_events e WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = e.account_id)`,
		`DELETE FROM mod_events e WHERE (e.silent OR e.state = 'retracted') AND e.changed_at < $1::timestamptz - interval '90 days'
			AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')`,
		`DELETE FROM mod_events e WHERE NOT e.silent AND e.state <> 'retracted'
			AND NOT (e.state = 'active' AND (e.kind = 'ban'
				OR (e.phase = 'hidden' AND EXISTS (SELECT 1 FROM comments c WHERE c.id = e.comment_id))))
			AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')
			AND (e.appeal_until IS NULL OR e.appeal_until < $1)
			AND ((e.seen_rev >= e.rev AND e.changed_at < $1::timestamptz - interval '90 days') OR e.changed_at < $1::timestamptz - interval '365 days')`,
		`DELETE FROM report_holds h USING mod_events e WHERE h.event_id = e.id AND (e.state <> 'active' OR h.at < $1::timestamptz - interval '180 days'
			OR (e.appeal_until IS NOT NULL AND e.appeal_until < $1
				AND NOT EXISTS (SELECT 1 FROM mod_appeals p WHERE p.event_id = e.id AND p.state = 'waiting')))`,
		`DELETE FROM mod_targets t WHERE (t.target LIKE 'c:%' AND NOT EXISTS (SELECT 1 FROM comments c WHERE 'c:' || c.id = t.target))
			OR (t.target LIKE 'b:%' AND NOT EXISTS (SELECT 1 FROM accounts a WHERE 'b:' || a.id = t.target))`,
		`DELETE FROM mod_outbox WHERE (state <> 'pending' AND done_at < $1::timestamptz - interval '7 days') OR (state = 'pending' AND not_before < $1::timestamptz - interval '7 days')`,
	} {
		if _, err := q.Exec(ctx, s, args(s, now)...); err != nil {
			return err
		}
	}
	return nil
}

// revOf is the SQL of a backfilled decision's first revision: past every
// earlier one on the target, kept or deleted.
func revOf(target, where string) string {
	return `greatest(coalesce((SELECT max(x.rev) FROM mod_events x WHERE x.` + where + `), 0),
		coalesce((SELECT t.rev FROM mod_targets t WHERE t.target = ` + target + `), 0)) + 1`
}

// args passes now to a statement that uses $1.
func args(sql string, now time.Time) []any {
	if strings.Contains(sql, "$1") {
		return []any{now}
	}
	return nil
}
