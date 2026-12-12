package ops

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// Appeals, an account's history and the backfill (docs/research/
// mod-notices-design.md §5, §13; docs/moderation-cli.md).

// appealDeadline is the 14-day target for an answer (moderation §10).
const appealDeadline = 14 * 24 * time.Hour

// noteChars is the most characters a note to the person may have.
const noteChars = 280

var (
	// A link or a way to reach someone, in any script (reviews 82, 83, 85):
	// "://" or www.; a domain, its letters and marks in any script, with a
	// plain, full-width or half-width dot; an IP address, v4 or v6 (hex
	// groups from a word's start, so "std::vector" is prose); or a scheme
	// that reaches someone, not inside a word. The ideographic full stop is
	// a sentence's end in Chinese and Japanese, never taken for a dot: the
	// app shows the note as plain text, which makes no link of it.
	linkLike = regexp.MustCompile(`(?i)(://|\bwww\.|[\p{L}\p{M}\p{N}-][.\x{FF0E}\x{FF61}][\p{L}\p{M}]{2,}|` +
		`\b\d{1,3}(?:\.\d{1,3}){3}\b|\[[0-9a-f:.]*:[0-9a-f:.]*\]|\b(?:[0-9a-f]{1,4}:)+:(?:[0-9a-f]{1,4}\b)?|(?:^|[^\w:])::[0-9a-f]{1,4}\b|\b(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}\b|` +
		`(?:^|[^\p{L}\p{M}\p{N}])(?:tel|mailto|sms|facetime|callto|skype|whatsapp|javascript):|(?:^|[^\p{L}\p{M}\p{N}])data:[a-z]+/)`)
	handleLike = regexp.MustCompile(`@([A-Za-z0-9._]+)`)
)

// cleanNote is design §5's guard on the one free text that reaches a
// sanctioned person: trimmed, with control, format and bidi characters
// dropped and line breaks made spaces; at most 280 characters; no link
// and no @handle other than the person's own. Empty is no note.
func cleanNote(raw string, own string) (*string, error) {
	n := modevents.CleanText(raw)
	if n == "" {
		return nil, nil
	}
	if utf8.RuneCountInString(n) > noteChars {
		return nil, fmt.Errorf("refused: the note is %d characters; at most %d. Nothing changed", utf8.RuneCountInString(n), noteChars)
	}
	if linkLike.MatchString(n) {
		return nil, errors.New("refused: the note holds a link or something that looks like one. Nothing changed")
	}
	for _, m := range handleLike.FindAllStringSubmatch(n, -1) {
		if own == "" || !strings.EqualFold(strings.TrimRight(m[1], "."), own) {
			return nil, errors.New("refused: the note names a handle other than the person's own. Never name anyone. Nothing changed")
		}
	}
	return &n, nil
}

// noteWarning goes to stderr with the note, before an answer that carries
// one is sent (design §5, review 90-1).
const noteWarning = "Shown to the person. Never name anyone or quote anyone else."

// appealsRun dispatches `appeals ...`.
func (e *Env) appealsRun(ctx context.Context, pos []string, flags map[string]string) error {
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	switch {
	case arg(1) == "list" && len(pos) == 2:
		return e.appealsList(ctx)
	case arg(1) == "show" && len(pos) == 3:
		return e.appealsShow(ctx, arg(2))
	case (arg(1) == "uphold" || arg(1) == "reverse") && len(pos) == 3:
		return e.appealsAnswer(ctx, arg(1), arg(2), flags)
	}
	return errors.New("unknown command\n" + Usage)
}

// appealRow is the contract's Appeal.
type appealRow struct {
	EventID     ids.ID      `json:"event_id"`
	Rev         int         `json:"rev"`
	Kind        string      `json:"kind"`
	Phase       *string     `json:"phase"`
	Rule        *int        `json:"rule"`
	Account     acct        `json:"account"`
	EventAt     jtime       `json:"event_at"`
	AppealedAt  *jtime      `json:"appealed_at"`
	WaitingS    *int64      `json:"waiting_s"`
	Overdue     bool        `json:"overdue"`
	OwnDecision bool        `json:"own_decision"`
	Comment     *commentPin `json:"comment"`
}

type commentPin struct {
	ID   ids.ID `json:"id"`
	Host string `json:"host"`
}

func (e *Env) appealRowOf(ctx context.Context, ev *modevents.Event, ap *modevents.Appeal, now time.Time) appealRow {
	r := appealRow{EventID: ev.ID, Rev: ev.Rev, Kind: ev.Kind, Phase: ev.Phase, Rule: ev.Rule, Account: e.acct(ctx, ev.Account),
		EventAt: jt(ev.At), OwnDecision: ev.DecidedBy != nil && *ev.DecidedBy == e.operator()}
	if ap != nil {
		at := jt(ap.At)
		r.AppealedAt = &at
		if ap.State == modevents.AppealWaiting {
			w := ageS(now, ap.At)
			r.WaitingS, r.Overdue = &w, now.Sub(ap.At) > appealDeadline
		}
	}
	if ev.Comment != nil {
		host := ""
		if ev.Host != nil {
			host = devices.Safe(*ev.Host)
		}
		r.Comment = &commentPin{ID: *ev.Comment, Host: host}
	}
	return r
}

func (e *Env) routesState() string {
	if e.Notices == "routes" || e.Notices == "all" {
		return "on"
	}
	return "off"
}

// appealsList is `appeals list [--json]`: every waiting appeal, oldest
// first. It works whatever PLAIN_MOD_NOTICES says, and says it.
func (e *Env) appealsList(ctx context.Context) error {
	now := e.Clock.Now()
	rows, err := e.Pool.Query(ctx, `SELECT `+modevents.AppealColumns+` FROM mod_appeals WHERE state = 'waiting' ORDER BY at, event_id`)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (*modevents.Appeal, error) { return modevents.ScanAppeal(r) })
	if err != nil {
		return err
	}
	out := []appealRow{}
	for _, ap := range list {
		ev, err := modevents.Get(ctx, e.Pool, ap.Event)
		if err != nil {
			return err
		}
		if ev == nil {
			continue // deleted with its account since the list was read
		}
		out = append(out, e.appealRowOf(ctx, ev, ap, now))
	}
	if e.JSON {
		return e.printJSON(map[string]any{"now": jt(now), "routes": e.routesState(), "appeals": out})
	}
	if e.routesState() == "off" {
		e.printf("the app's notices are off here (PLAIN_MOD_NOTICES); appeals still count\n")
	}
	e.printf("%-36s  %-7s  %-7s  %-9s  %-20s  %s\n", "decision", "kind", "phase", "waiting", "account", "")
	for _, r := range out {
		phase := "-"
		if r.Phase != nil {
			phase = *r.Phase
		}
		handle := "deleted account"
		if r.Account.Handle != nil {
			handle = "@" + *r.Account.Handle
		}
		wait, over := "", ""
		if r.WaitingS != nil {
			wait = age(now, now.Add(-time.Duration(*r.WaitingS)*time.Second))
		}
		if r.Overdue {
			over = "OVERDUE"
		}
		e.printf("%-36s  %-7s  %-7s  %-9s  %-20s  %s\n", r.EventID, r.Kind, phase, wait, handle, over)
	}
	e.printf("%d appeals waiting\n", len(out))
	return nil
}

// historyRow is one decision in a history.
type historyRow struct {
	EventID     ids.ID  `json:"event_id"`
	Kind        string  `json:"kind"`
	Phase       *string `json:"phase"`
	Rule        *int    `json:"rule"`
	At          jtime   `json:"at"`
	Silent      bool    `json:"silent"`
	Auto        bool    `json:"auto"`
	State       string  `json:"state"`
	AppealState *string `json:"appeal_state"`
	Host        *string `json:"host"`
}

// history lists an account's decisions, newest first (report entries
// left out: they are the account's own reports).
func (e *Env) history(ctx context.Context, account ids.ID) ([]historyRow, []*modevents.Event, error) {
	list, err := modevents.ScanAll(e.Pool.Query(ctx, `SELECT `+modevents.Columns+` FROM mod_events
		WHERE account_id = $1 AND kind <> 'report' ORDER BY at DESC, id DESC`, account))
	if err != nil {
		return nil, nil, err
	}
	out := []historyRow{}
	for _, ev := range list {
		r := historyRow{EventID: ev.ID, Kind: ev.Kind, Phase: ev.Phase, Rule: ev.Rule, At: jt(ev.At), Silent: ev.Silent, Auto: ev.Auto,
			State: ev.State, Host: safep(ev.Host)}
		if ap, err := modevents.AppealOf(ctx, e.Pool, ev.ID, ev.AppealPhase(), false); err != nil {
			return nil, nil, err
		} else if ap != nil {
			r.AppealState = &ap.State
		}
		out = append(out, r)
	}
	return out, list, nil
}

type sanctionRow struct {
	Kind string `json:"kind"`
	Rule *int   `json:"rule"`
	At   jtime  `json:"at"`
}

func (e *Env) sanctions(ctx context.Context, account ids.ID) ([]sanctionRow, error) {
	rows, err := e.Pool.Query(ctx, `SELECT kind, rule, at FROM sanctions WHERE account_id = $1 ORDER BY at DESC, id DESC`, account)
	if err != nil {
		return nil, err
	}
	out := []sanctionRow{}
	var kind string
	var rule *int
	var at time.Time
	_, err = pgx.ForEachRow(rows, []any{&kind, &rule, &at}, func() error {
		out = append(out, sanctionRow{Kind: kind, Rule: rule, At: jt(at)})
		return nil
	})
	return out, err
}

// counts12m are an account's moderation counts over 12 months, from the
// moderation log and the sanctions (ids, rule and date only: they outlive
// the decisions and Delete Account).
type counts12m struct {
	Holds    int `json:"holds"`
	Removals int `json:"removals"`
	Bans     int `json:"bans"`
	Unbans   int `json:"unbans"`
}

func (e *Env) counts12m(ctx context.Context, account ids.ID) (counts12m, error) {
	var c counts12m
	since := e.Clock.Now().AddDate(-1, 0, 0)
	// A row the previous build logged names no account (its automatic hold
	// never did, its commands not always): it counts when its note's
	// comment is still the account's, was there when the row was logged,
	// and the row is from before this feature's migration. A row logged
	// since that names no account is one Delete Account cleared: it never
	// comes back under the account that takes its comment's id next. One
	// whose comment has gone (thread expired, deleted) cannot be told apart
	// and is not counted.
	const mine = `(l.account_id = $1 OR (l.account_id IS NULL
		AND l.at < (SELECT m.applied_at FROM schema_migrations m WHERE m.name = 'mod_notices')
		AND EXISTS (SELECT 1 FROM comments c WHERE c.account_id = $1 AND c.created_at <= l.at
			AND c.id = CASE WHEN split_part(l.note, ':', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
				THEN split_part(l.note, ':', 1)::uuid END)))`
	err := e.Pool.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM ops_log l WHERE `+mine+` AND l.at > $2 AND l.command IN ('comments hold', $3)),
		(SELECT count(*) FROM ops_log l WHERE `+mine+` AND l.at > $2 AND l.command = 'comments remove'),
		(SELECT count(*) FROM sanctions WHERE account_id = $1 AND at > $2 AND kind = 'ban'),
		(SELECT count(*) FROM sanctions WHERE account_id = $1 AND at > $2 AND kind = 'unban')`,
		account, since, comments.AutoHoldCommand).Scan(&c.Holds, &c.Removals, &c.Bans, &c.Unbans)
	return c, err
}

// repeatMark is the marker beside a handle (owner, 2026-12-09: "I do want
// to be able to see when a user keeps getting these"). It informs; it
// never acts.
type repeatMark struct {
	Holds12m    int `json:"holds_12m"`
	Removals12m int `json:"removals_12m"`
	Bans12m     int `json:"bans_12m"`
}

func (e *Env) repeat(ctx context.Context, account ids.ID) (repeatMark, error) {
	c, err := e.counts12m(ctx, account)
	return repeatMark{Holds12m: c.Holds, Removals12m: c.Removals, Bans12m: c.Bans}, err
}

func (r repeatMark) text() string {
	if r.Holds12m+r.Removals12m+r.Bans12m == 0 {
		return ""
	}
	return fmt.Sprintf("REPEAT: %d holds, %d removals, %d bans in 12 months", r.Holds12m, r.Removals12m, r.Bans12m)
}

// appealsShow is `appeals show <event_id> [--json]`: one decision, the
// person's appeal and earlier ones, the comment as it is now, the
// account's other decisions and sanctions, and the reports it rests on.
// It logs `appeals show`.
func (e *Env) appealsShow(ctx context.Context, s string) error {
	id, err := ids.Parse(s)
	if err != nil {
		return errors.New("a decision id (event_id) is needed")
	}
	now := e.Clock.Now()
	ev, err := modevents.Get(ctx, e.Pool, id)
	if err != nil {
		return err
	}
	if ev == nil || ev.Kind == modevents.KindReport {
		return errors.New("no such decision")
	}
	ap, err := modevents.AppealOf(ctx, e.Pool, ev.ID, ev.AppealPhase(), false)
	if err != nil {
		return err
	}
	base := e.appealRowOf(ctx, ev, ap, now)
	canRetract, err := modevents.Retractable(ctx, e.Pool, ev)
	if err != nil {
		return err
	}
	reports, err := collect(e.Pool.Query(ctx, `SELECT DISTINCT report_id FROM report_holds WHERE event_id = $1 ORDER BY report_id`, ev.ID))
	if err != nil {
		return err
	}
	// The same with each report's kind: an id can name a Messages report
	// and a comment report (reports show --kind).
	type heldReport struct {
		Kind string `json:"kind"`
		ID   ids.ID `json:"id"`
	}
	hrows, err := e.Pool.Query(ctx, `SELECT kind, report_id FROM report_holds WHERE event_id = $1 ORDER BY report_id, kind`, ev.ID)
	if err != nil {
		return err
	}
	held, err := pgx.CollectRows(hrows, func(r pgx.CollectableRow) (heldReport, error) {
		var h heldReport
		return h, r.Scan(&h.Kind, &h.ID)
	})
	if err != nil {
		return err
	}
	if held == nil {
		held = []heldReport{}
	}
	rows, err := e.Pool.Query(ctx, `SELECT `+modevents.AppealColumns+` FROM mod_appeals WHERE event_id = $1 AND phase <> $2 ORDER BY at`, ev.ID, ev.AppealPhase())
	if err != nil {
		return err
	}
	earlierList, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (*modevents.Appeal, error) { return modevents.ScanAppeal(r) })
	if err != nil {
		return err
	}
	type earlier struct {
		Phase      string  `json:"phase"`
		Text       string  `json:"text"`
		At         jtime   `json:"at"`
		State      string  `json:"state"`
		AnsweredAt *jtime  `json:"answered_at"`
		Answer     *string `json:"answer"`
	}
	earlierOut := []earlier{}
	for _, x := range earlierList {
		earlierOut = append(earlierOut, earlier{Phase: x.Phase, Text: devices.Safe(x.Text), At: jt(x.At), State: x.State, AnsweredAt: jtp(x.AnsweredAt), Answer: x.Code})
	}
	m, err := mergeAny(base, map[string]any{
		"text": nil, "silent": ev.Silent, "auto": ev.Auto, "source": ev.Source, "report_ids": reports, "reports": held, "state": ev.State,
		"shown_at": jtp(ev.ShownAt), "appeal_until": jtp(ev.AppealUntil), "can_retract": canRetract, "appeal_state": nil,
		"answered_at": nil, "answer": nil, "answer_note": nil, "decided_by": ev.DecidedBy, "answered_by": nil,
		"earlier_appeals": earlierOut, "basis": ev.Basis, "silent_reason": safep(ev.SilentReason),
	})
	if err != nil {
		return err
	}
	if ap != nil {
		m["text"], m["appeal_state"], m["answered_at"], m["answer"] = devices.Safe(ap.Text), ap.State, jtp(ap.AnsweredAt), ap.Code
		m["answer_note"], m["answered_by"] = safep(ap.Note), ap.By
	}
	if ev.Comment != nil {
		c := map[string]any{"id": *ev.Comment, "host": base.Comment.Host, "text": safep(ev.Body), "state": nil, "can_restore": false, "why_not": nil}
		var state string
		var body *string
		var author *ids.ID
		err := e.Pool.QueryRow(ctx, `SELECT state, body, account_id FROM comments WHERE id = $1`, *ev.Comment).Scan(&state, &body, &author)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			c["why_not"] = "its thread expired: the decision alone can be reversed"
		case err != nil:
			return err
		default:
			c["state"] = state
			switch {
			case state == "visible":
				c["why_not"] = "it is visible"
			case state == "deleted" || author == nil:
				c["why_not"] = "its author's account is gone"
			case body == nil:
				c["why_not"] = "its author deleted it"
			default:
				c["can_restore"] = true
			}
		}
		m["comment"] = c
	}
	hist, _, err := e.history(ctx, ev.Account)
	if err != nil {
		return err
	}
	sanc, err := e.sanctions(ctx, ev.Account)
	if err != nil {
		return err
	}
	rep, err := e.repeat(ctx, ev.Account)
	if err != nil {
		return err
	}
	if !e.ReadOnly {
		if err := e.logRow(ctx, "appeals show", &ev.Account, nil, nil, ev.ID.String()); err != nil {
			return err
		}
	}
	if e.JSON {
		return e.printJSON(map[string]any{"now": jt(now), "appeal": m, "history": hist, "sanctions": sanc, "repeat": rep})
	}
	handle := "deleted account"
	if base.Account.Handle != nil {
		handle = "@" + *base.Account.Handle
	}
	phase := ""
	if ev.Phase != nil {
		phase = " " + *ev.Phase
	}
	e.printf("Decision %s  %s%s  %s  rev %d  %s\n", ev.ID, ev.Kind, phase, ev.State, ev.Rev, ev.At.UTC().Format(time.RFC3339))
	e.printf("Account: %s  %s\n", handle, ev.Account)
	if t := rep.text(); t != "" {
		e.printf("%s\n", t)
	}
	if ev.Rule != nil {
		e.printf("Rule: %d\n", *ev.Rule)
	}
	if ev.Silent {
		e.printf("Silent: %s\n", clip(ev.SilentReason, 200))
	}
	if base.OwnDecision {
		e.printf("This is your own decision.\n")
	}
	if ev.Comment != nil {
		e.printf("Comment %s on %s: %s\n", *ev.Comment, base.Comment.Host, clip(ev.Body, 500))
	}
	if ap != nil {
		e.printf("Appeal (%s, %s): %s\n", ap.State, ap.At.UTC().Format(time.RFC3339), devices.Safe(ap.Text))
	} else {
		e.printf("No appeal of this decision.\n")
	}
	for _, x := range earlierOut {
		e.printf("Earlier appeal (%s, %s): %s\n", x.Phase, x.State, x.Text)
	}
	e.printf("Reports it rests on: %d\n", len(reports))
	e.printf("Other decisions of the account: %d; sanctions: %d\n", len(hist)-1, len(sanc))
	if canRetract {
		e.printf("Nobody told yet: --mistake retracts it.\n")
	}
	return nil
}

func collect(rows pgx.Rows, err error) ([]ids.ID, error) {
	if err != nil {
		return nil, err
	}
	out, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if out == nil {
		out = []ids.ID{}
	}
	return out, err
}

// mergeAny turns a struct into a map and adds members.
func mergeAny(v any, extra map[string]any) (map[string]any, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	m := map[string]any{}
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, err
	}
	for k, x := range extra {
		m[k] = x
	}
	return m, nil
}

// appealsAnswer is `appeals uphold|reverse <event_id> --account <a> --rev
// <n> ...` (A2, A3). One transaction; the person is told by the app and,
// for a ban, by push and email.
func (e *Env) appealsAnswer(ctx context.Context, verb, s string, flags map[string]string) error {
	// Before anything is read or changed (review 70): an answer is never
	// silent and never a mistake's retraction.
	if flags["silent"] == "1" || flags["mistake"] == "1" {
		return errors.New("--silent and --mistake are not for appeals: an answer is always told")
	}
	id, err := ids.Parse(s)
	if err != nil {
		return errors.New("a decision id (event_id) is needed")
	}
	account, err := e.targetAccount(ctx, flags)
	if err != nil {
		return err
	}
	if account == nil {
		return errors.New("--account none: a decision always has an account")
	}
	if err := e.bindAccount(ctx, *account, flags["account"]); err != nil {
		return err
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	if rev == nil {
		return errors.New("--rev <n> is needed: the decision's revision as you read it")
	}
	ev, err := modevents.Get(ctx, e.Pool, id)
	if err != nil {
		return err
	}
	if ev == nil || ev.Kind == modevents.KindReport {
		return errors.New("no such decision")
	}
	if ev.Account != *account {
		return errors.New("refused: the decision belongs to another account than --account (read it again). Nothing changed")
	}
	var own string
	if err := e.Pool.QueryRow(ctx, `SELECT coalesce(handle, '') FROM accounts WHERE id = $1`, *account).Scan(&own); err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	note, err := cleanNote(flags["note"], own)
	if err != nil {
		return err
	}
	var rule *int
	if v := flags["rule"]; v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > maxRule {
			return errors.New("--rule is 1 to 11")
		}
		rule = &n
	}
	code := flags["answer"]
	if code != "" && !slices.Contains(modevents.AnswerCodes, code) {
		return errors.New("--answer is kept, rule or context")
	}
	// The audit rows are written in the change's own transaction: a change
	// is never committed without them (a retry after a failure cannot add
	// them, the revision having moved).
	logRule := rule
	if verb == "uphold" && ev.Kind == modevents.KindBan {
		logRule = ev.Rule
	}
	if verb == "uphold" && ev.Kind == modevents.KindBan && code == "" {
		code = "kept"
	}
	logNote := id.String()
	if code != "" {
		logNote += ": " + code
	}
	var answered map[string]any
	var answer *string
	audit := func(ctx context.Context, tx pgx.Tx) error {
		switch {
		case verb == "uphold" && ev.Kind == modevents.KindComment && ev.Phase != nil && *ev.Phase == modevents.PhaseHidden && ev.Comment != nil:
			// Upholding a hold's appeal is a removal: logged as one, so the
			// repeat counts see it.
			if err := e.logRowIn(ctx, tx, "comments remove", account, nil, rule, ev.Comment.String()+": appeals uphold"); err != nil {
				return err
			}
		case verb == "reverse" && ev.Kind == modevents.KindBan:
			if err := e.logRowIn(ctx, tx, "unban", account, nil, nil, "appeals reverse "+id.String()); err != nil {
				return err
			}
		}
		if err := e.logRowIn(ctx, tx, "appeals "+verb, account, nil, logRule, logNote); err != nil {
			return err
		}
		if e.op == nil {
			return nil
		}
		// The --json object's decision and answer, as this transaction
		// leaves them (last in it).
		var err error
		if answered, err = decisionIn(ctx, tx, ev, true); err != nil {
			return err
		}
		answer = nil
		ap, err := modevents.AppealOf(ctx, tx, ev.ID, ev.AppealPhase(), false)
		if err == nil && ap != nil {
			answer = ap.Code
		}
		return err
	}
	// The note's warning and the note as the person will read it, on
	// stderr before the answer is sent (review 90-1): seen while it can still
	// be stopped, and seen on a refusal too, whose stdout stays empty.
	if note != nil {
		e.warnf("%s\nNote as the person will read it: %s\n", noteWarning, devices.Safe(*note))
	}
	t := comments.Target{Account: account, Rev: rev, By: e.operator(), Now: e.Clock.Now(), Log: audit}
	line := ""
	// What the --json object says beside the decision: the comment's state
	// after, and a ban's result.
	var commentState, banResult *string
	switch {
	case verb == "uphold" && ev.Kind == modevents.KindComment:
		res, err := comments.UpholdAppeal(ctx, e.Pool, id, t, rule, code, note)
		if err != nil {
			return err
		}
		commentState = statep(res.State)
		phase := ""
		if res.Event.Phase != nil {
			phase = *res.Event.Phase
		}
		line = fmt.Sprintf("%s: upheld  %s  comment %s  %q  rev %d", id, e.handleOf(ctx, *account), phase, clip(res.Event.Body, 80), res.Event.Rev)
	case verb == "uphold":
		if rule != nil {
			return errors.New("refused: --rule is only for upholding a hidden comment's appeal. Nothing changed")
		}
		upheld, _, err := e.Auth.UpholdBan(ctx, *account, id, *rev, code, note, e.operator(), audit)
		if err != nil {
			return err
		}
		kept := "kept"
		banResult = &kept
		line = fmt.Sprintf("%s: upheld (%s)  %s  ban  rev %d", id, code, e.handleOf(ctx, *account), upheld.Rev)
	case ev.Kind == modevents.KindComment:
		if rule != nil || code != "" {
			return errors.New("refused: --rule and --answer are for appeals uphold. Nothing changed")
		}
		res, err := comments.ReverseDecision(ctx, e.Pool, id, t, note)
		if err != nil {
			return err
		}
		commentState = statep(res.State)
		line = fmt.Sprintf("%s: reversed  %s  comment now %s  %q  rev %d", id, e.handleOf(ctx, *account), res.State, clip(res.Event.Body, 80), res.Event.Rev)
		if res.Note != "" {
			line += "  (" + res.Note + ")"
		}
	default:
		if rule != nil || code != "" {
			return errors.New("refused: --rule and --answer are for appeals uphold. Nothing changed")
		}
		if e.NoBucket {
			return errors.New("appeals reverse of a ban lifts it, which needs the bucket (PLAIN_BUCKET_*). Nothing changed")
		}
		res, err := e.Auth.Unban(ctx, *account, auth.Unbanning{Rev: rev, Event: &id, Note: note, By: e.operator(), RequireAppeal: true,
			Claim: e.claimHold, Fence: e.fence, Log: func(ctx context.Context, tx pgx.Tx, _ string) error { return audit(ctx, tx) }})
		if err != nil {
			if e.op != nil {
				e.op.bucket = res.BucketChanged
			}
			return err
		}
		r := unbanResult(res.Result)
		banResult = &r
		line = fmt.Sprintf("%s: reversed  %s  ban lifted (%s)", id, e.handleOf(ctx, *account), res.Result)
		if res.Event != nil {
			line += fmt.Sprintf("  rev %d", res.Event.Rev)
		}
	}
	if e.op != nil {
		e.set(answerFields(ev, verb, answered, answer, logRule, commentState, banResult))
	}
	// Printed only once the answer went through: a refused command leaves
	// stdout empty (docs/moderation-cli.md).
	e.printf("%s\n", line)
	return nil
}

func statep(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// answerFields are an appeal answer's members of its --json object, from
// its transaction: the decision as it left it, the answer's code as stored, the rule, the
// comment and a ban's result. An answer always changes its decision: there
// is no answer that changes nothing (a repeat is refused at the revision).
func answerFields(ev *modevents.Event, verb string, decision map[string]any, answer *string, rule *int, commentState, banResult *string) map[string]any {
	var comment, ban any
	if ev.Comment != nil {
		comment = map[string]any{"id": *ev.Comment, "state": commentState}
	}
	if banResult != nil {
		ban = map[string]any{"result": *banResult}
	}
	return map[string]any{"decision": decision, "verb": map[string]string{"uphold": "upheld", "reverse": "reversed"}[verb],
		"answer": answer, "rule": rule, "comment": comment, "ban": ban}
}

// accountHistory is `account history <account_id|@handle> [--json]`
// (owner decision 1): what moderation did to one account, with counts, so
// a person who keeps getting these is seen. It informs; nothing acts on
// it.
func (e *Env) accountHistory(ctx context.Context, who string) error {
	id, err := e.account(ctx, who)
	if err != nil {
		return err
	}
	now := e.Clock.Now()
	// The generation with the state, in one statement and before every
	// other read (review 91-2): a change that lands after it leaves the
	// token stale, so a command given it is refused, never one that agrees
	// with a state this output does not show.
	var deleted, banned bool
	var stamp string
	if err := e.Pool.QueryRow(ctx, `SELECT NOT EXISTS (SELECT 1 FROM accounts WHERE id = $1),
		EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND banned_at IS NOT NULL) OR EXISTS (SELECT 1 FROM tombstones WHERE account_id = $1),
		`+modevents.GenerationSQL, id).Scan(&deleted, &banned, &stamp); err != nil {
		return err
	}
	gen := modevents.FormatGeneration(id, !deleted, stamp)
	e.afterRead("account")
	hist, list, err := e.history(ctx, id)
	if err != nil {
		return err
	}
	type appealCounts struct {
		Waiting   int `json:"waiting"`
		Upheld    int `json:"upheld"`
		Reversed  int `json:"reversed"`
		Withdrawn int `json:"withdrawn"`
	}
	type counts struct {
		Holds          int          `json:"holds"`
		Removals       int          `json:"removals"`
		SilentRemovals int          `json:"silent_removals"`
		Bans           int          `json:"bans"`
		Unbans         int          `json:"unbans"`
		Appeals        appealCounts `json:"appeals"`
	}
	var c counts
	for _, ev := range list {
		switch {
		case ev.Kind == modevents.KindBan:
			c.Bans++
			if ev.State == modevents.StateReversed {
				c.Unbans++
			}
		case ev.Phase != nil && *ev.Phase == modevents.PhaseHidden:
			c.Holds++
		case ev.Silent:
			c.SilentRemovals++
		default:
			c.Removals++
		}
	}
	rows, err := e.Pool.Query(ctx, `SELECT p.state, count(*) FROM mod_appeals p JOIN mod_events e ON e.id = p.event_id
		WHERE e.account_id = $1 GROUP BY 1`, id)
	if err != nil {
		return err
	}
	var st string
	var n int
	if _, err := pgx.ForEachRow(rows, []any{&st, &n}, func() error {
		switch st {
		case modevents.AppealWaiting:
			c.Appeals.Waiting = n
		case modevents.AppealUpheld:
			c.Appeals.Upheld = n
		case modevents.AppealReversed:
			c.Appeals.Reversed = n
		case modevents.AppealWithdrawn:
			c.Appeals.Withdrawn = n
		}
		return nil
	}); err != nil {
		return err
	}
	c12, err := e.counts12m(ctx, id)
	if err != nil {
		return err
	}
	sanc, err := e.sanctions(ctx, id)
	if err != nil {
		return err
	}
	rep := repeatMark{Holds12m: c12.Holds, Removals12m: c12.Removals, Bans12m: c12.Bans}
	banRev, err := modevents.BanRev(ctx, e.Pool, id)
	if err != nil {
		return err
	}
	if e.JSON {
		return e.printJSON(map[string]any{"now": jt(now), "account": e.acct(ctx, id), "deleted": deleted, "banned": banned,
			"ban_rev": banRev, "generation": gen, "counts": c, "counts_12m": c12, "repeat": rep, "events": hist, "sanctions": sanc})
	}
	e.printf("%s  %s  deleted: %v  banned: %v  ban rev: %d  generation %s\n", e.handleOf(ctx, id), id, deleted, banned, banRev, gen)
	if t := rep.text(); t != "" {
		e.printf("%s\n", t)
	}
	e.printf("decisions: %d holds, %d removals (%d silent), %d bans (%d lifted); appeals: %d waiting, %d upheld, %d reversed, %d withdrawn\n",
		c.Holds, c.Removals, c.SilentRemovals, c.Bans, c.Unbans, c.Appeals.Waiting, c.Appeals.Upheld, c.Appeals.Reversed, c.Appeals.Withdrawn)
	e.printf("12 months: %d holds, %d removals, %d bans, %d unbans\n", c12.Holds, c12.Removals, c12.Bans, c12.Unbans)
	for _, h := range hist {
		phase, rule, appeal := "", "", ""
		if h.Phase != nil {
			phase = " " + *h.Phase
		}
		if h.Rule != nil {
			rule = " rule " + strconv.Itoa(*h.Rule)
		}
		if h.AppealState != nil {
			appeal = "  appeal " + *h.AppealState
		}
		e.printf("  %s  %s%s%s  %s%s  %s\n", time.Time(h.At).UTC().Format(time.RFC3339), h.Kind, phase, rule, h.State, appeal, h.EventID)
	}
	return nil
}

// noticesBackfill is `notices backfill`: comments.BackfillDecisions, one
// target per transaction under the live paths' locks, so it is safe at any
// time (the daily expire_mod_events job runs it too), logged.
func (e *Env) noticesBackfill(ctx context.Context) error {
	c, err := comments.BackfillDecisions(ctx, e.Pool, e.Clock.Now())
	if err != nil {
		return err
	}
	e.printf("%s\n", c)
	return e.logRow(ctx, "notices backfill", nil, nil, nil, c.String())
}

// eventPin is comments show --json's "event": the comment's active
// decision, with the revision a change must pass.
type eventPin struct {
	ID         ids.ID  `json:"id"`
	Rev        int     `json:"rev"`
	Phase      *string `json:"phase"`
	State      string  `json:"state"`
	Silent     bool    `json:"silent"`
	ShownAt    *jtime  `json:"shown_at"`
	CanRetract bool    `json:"can_retract"`
}

func (e *Env) eventPin(ctx context.Context, comment ids.ID) (*eventPin, error) {
	ev, err := modevents.Scan(e.Pool.QueryRow(ctx, `SELECT `+modevents.Columns+` FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active'`, comment))
	if err != nil || ev == nil {
		return nil, err
	}
	can, err := modevents.Retractable(ctx, e.Pool, ev)
	if err != nil {
		return nil, err
	}
	return &eventPin{ID: ev.ID, Rev: ev.Rev, Phase: ev.Phase, State: ev.State, Silent: ev.Silent, ShownAt: jtp(ev.ShownAt), CanRetract: can}, nil
}

// appealsSummary is reports summary's "appeals" and silent removals.
func (e *Env) appealsSummary(ctx context.Context) (waiting int, oldest *time.Time, overdue, silent30 int, err error) {
	now := e.Clock.Now()
	err = e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM mod_appeals WHERE state = 'waiting'),
		(SELECT min(at) FROM mod_appeals WHERE state = 'waiting'),
		(SELECT count(*) FROM mod_appeals WHERE state = 'waiting' AND at < $1),
		(SELECT count(*) FROM mod_events WHERE silent AND at > $2)`, now.Add(-appealDeadline), now.Add(-30*24*time.Hour)).
		Scan(&waiting, &oldest, &overdue, &silent30)
	return
}
