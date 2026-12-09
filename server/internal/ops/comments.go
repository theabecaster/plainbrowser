package ops

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The Site Comments commands (site-comments §10). Like the others, each
// one that changes or reads moderation state writes an ops_log row; the
// row names the comment or the host, never a comment's text.

// commentsRun dispatches `comments ...`.
func (e *Env) commentsRun(ctx context.Context, pos []string, flags map[string]string) error {
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	now := e.Clock.Now()
	switch arg(1) {
	case "show":
		if e.JSON {
			return e.commentsShowJSON(ctx, arg(2))
		}
		return e.commentsShow(ctx, arg(2))
	case "held":
		return e.commentsHeld(ctx)
	case "sites":
		if len(pos) == 2 {
			return e.commentsSites(ctx)
		}
	case "hold", "remove", "restore", "unsilence":
		return e.commentMove(ctx, arg(1), arg(2), flags)
	case "host":
		host, state := arg(2), arg(3)
		if err := comments.SetHost(ctx, e.Pool, host, state, flags["reason"], now); err != nil {
			return err
		}
		e.printf("%s: %s\n", host, state)
		return e.logRow(ctx, "comments host "+state, nil, nil, nil, note(host, flags["reason"]))
	case "optout":
		host, what := arg(2), arg(3)
		if what != "add" && what != "remove" {
			return errors.New("comments optout <host> add|remove [--note <text>]")
		}
		if err := comments.SetOptOut(ctx, e.Pool, host, what == "add", flags["note"], now); err != nil {
			return err
		}
		if what == "add" {
			e.printf("%s: opted out. Its comments are kept but hidden.\n", host)
		} else {
			e.printf("%s: no longer opted out. Its comments show again.\n", host)
		}
		return e.logRow(ctx, "comments optout "+what, nil, nil, nil, note(host, flags["note"]))
	case "mode":
		mode := map[string]string{"on": "on", "read-only": "read_only", "off": "off"}[arg(2)]
		if mode == "" {
			return errors.New("comments mode on|read-only|off")
		}
		if err := comments.SetMode(ctx, e.Pool, mode); err != nil {
			return err
		}
		e.printf("comments mode: %s\n", arg(2))
		return e.logRow(ctx, "comments mode", nil, nil, nil, arg(2))
	}
	return errors.New("unknown command\n" + Usage)
}

// targetAccount reads --account: the account the operator believes the
// target belongs to, as an @handle, an account id, or "none" for a
// comment whose author is gone (design §5 "The right item").
func (e *Env) targetAccount(ctx context.Context, flags map[string]string) (*ids.ID, error) {
	v := flags["account"]
	switch v {
	case "":
		return nil, errors.New("--account <@handle|account id|none> is needed: the author or account as you read it")
	case "none":
		return nil, nil
	}
	id, err := e.account(ctx, v)
	if err != nil {
		return nil, err
	}
	return &id, nil
}

// optRev reads --rev: the revision of the decision the operator read.
func optRev(flags map[string]string) (*int, error) {
	v := flags["rev"]
	if v == "" {
		return nil, nil
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 1 {
		return nil, errors.New("--rev is a revision number (1 or more)")
	}
	return &n, nil
}

// clip is the first n characters of a text, escaped for a terminal.
func clip(s *string, n int) string {
	if s == nil {
		return "(no text)"
	}
	r := []rune(*s)
	if len(r) > n {
		return devices.Safe(string(r[:n])) + "…"
	}
	return devices.Safe(*s)
}

// commentMove is comments hold|remove|restore|unsilence (design §5): each
// names the author it believes the comment has and, when it has a
// decision, the revision read; then one transaction does the move and its
// decision, and one line says what happened: the comment, its new state,
// the author, the site, the time, the first 80 characters, and the
// decision with its revision.
func (e *Env) commentMove(ctx context.Context, verb, idArg string, flags map[string]string) error {
	id, err := ids.Parse(idArg)
	if err != nil {
		return errors.New("a comment id is needed")
	}
	account, err := e.targetAccount(ctx, flags)
	if err != nil {
		return err
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	now := e.Clock.Now()
	t := comments.Target{Account: account, Rev: rev, By: e.operator(), Now: now}
	silentFlag, mistake := flags["silent"] == "1", flags["mistake"] == "1"
	if silentFlag && verb != "remove" {
		return errors.New("--silent is only for comments remove")
	}
	if mistake && verb != "restore" {
		return errors.New("--mistake is only for comments restore and unban")
	}
	var rule *int
	var res *comments.Result
	switch verb {
	case "hold":
		res, err = comments.Hold(ctx, e.Pool, id, t)
	case "remove":
		n, perr := strconv.Atoi(flags["rule"])
		if perr != nil || n < 1 || n > maxRule {
			return errors.New("--rule <1-11> is needed")
		}
		rule = &n
		var silent *comments.Silent
		if silentFlag {
			silent = &comments.Silent{Reason: strings.TrimSpace(flags["reason"])}
		} else if flags["reason"] != "" {
			return errors.New("--reason is only for --silent")
		}
		res, err = comments.Remove(ctx, e.Pool, id, t, n, silent)
	case "restore":
		res, err = comments.Restore(ctx, e.Pool, id, t, mistake)
	case "unsilence":
		res, err = comments.Unsilence(ctx, e.Pool, id, t)
	}
	if err != nil {
		return err
	}
	author := "deleted account"
	if res.Author != nil {
		author = e.handleOf(ctx, *res.Author)
	}
	line := fmt.Sprintf("%s: %s", id, map[string]string{"hold": "held", "remove": "removed", "restore": "visible", "unsilence": "unsilenced"}[verb])
	if res.Note != "" && strings.HasPrefix(res.Note, "already") {
		line = fmt.Sprintf("%s: %s", id, res.Note)
	}
	if rule != nil {
		line += fmt.Sprintf(" (rule %d)", *rule)
	}
	if silentFlag {
		line += " silently"
	}
	line += fmt.Sprintf("  %s  %s  %s  %q", author, devices.Safe(res.Host), now.UTC().Format(time.RFC3339), clip(res.Body, 80))
	if res.Event != nil {
		line += fmt.Sprintf("  decision %s rev %d %s", res.Event.ID, res.Event.Rev, res.Event.State)
	}
	if res.Note != "" && !strings.HasPrefix(res.Note, "already") {
		line += "  (" + res.Note + ")"
	}
	e.printf("%s\n", line)
	if strings.HasPrefix(res.Note, "already") {
		return nil // nothing changed: no log row
	}
	logNote := id.String()
	switch {
	case silentFlag:
		logNote += ": silent: " + strings.TrimSpace(flags["reason"])
	case mistake:
		logNote += ": mistake: " + res.Note
	}
	return e.logRow(ctx, "comments "+verb, res.Author, nil, rule, logNote)
}

// note joins a host and the owner's words for an ops_log row.
func note(host, text string) string {
	if text == "" {
		return host
	}
	return host + ": " + text
}

// commentsShow prints a comment, its host, author, reports, and its
// parent for a reply, with moderation 6.3's output escaping.
func (e *Env) commentsShow(ctx context.Context, s string) error {
	id, err := ids.Parse(s)
	if err != nil {
		return errors.New("a comment id is needed")
	}
	now := e.Clock.Now()
	show := func(label string, id ids.ID) (*ids.ID, error) {
		var host, state string
		var parent, author *ids.ID
		var body *string
		var likes, replies int
		var created time.Time
		var expires *time.Time
		err := e.Pool.QueryRow(ctx, `SELECT host, parent_id, account_id, body, state, like_count, reply_count, created_at, expires_at
			FROM comments WHERE id = $1`, id).Scan(&host, &parent, &author, &body, &state, &likes, &replies, &created, &expires)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, comments.ErrNoComment
		}
		if err != nil {
			return nil, err
		}
		e.printf("%s %s  %s  host %s  posted %s ago  likes %d  replies %d\n", label, id, state, devices.Safe(host), age(now, created), likes, replies)
		if expires != nil {
			e.printf("    expires %s\n", expires.UTC().Format(time.RFC3339))
		}
		if author != nil {
			e.printf("    Author: %s  %s\n", e.handleOf(ctx, *author), *author)
		} else {
			e.printf("    Author: deleted account\n")
		}
		if body != nil {
			e.printf("    Text: %s\n", devices.Safe(*body))
		} else {
			e.printf("    Text: (none)\n")
		}
		return parent, nil
	}
	parent, err := show("Comment", id)
	if err != nil {
		return err
	}
	if ev, err := e.eventPin(ctx, id); err != nil {
		return err
	} else if ev != nil {
		phase := ""
		if ev.Phase != nil {
			phase = *ev.Phase
		}
		line := fmt.Sprintf("    Decision %s  %s  rev %d (pass --rev %d)", ev.ID, phase, ev.Rev, ev.Rev)
		if ev.Silent {
			line += "  silent"
		}
		if ev.CanRetract {
			line += "  nobody told yet (--mistake retracts)"
		}
		e.printf("%s\n", line)
	}
	if parent != nil {
		if _, err := show("Parent", *parent); err != nil && !errors.Is(err, comments.ErrNoComment) {
			return err
		}
	}
	list, err := e.commentReports(ctx, `comment_id = $1 ORDER BY created_at`, id)
	if err != nil {
		return err
	}
	for _, r := range list {
		e.printf("Report %s  %s  category %d  %s ago  by %s\n", r.ID, r.status(), r.Category, age(now, r.Created), e.handleOf(ctx, r.Reporter))
		if r.Note != nil && *r.Note != "" {
			e.printf("    Note: %s\n", devices.Safe(*r.Note))
		}
		e.printf("    Text when reported: %s\n", devices.Safe(r.Body))
	}
	e.printf("%d reports\n", len(list))
	if e.ReadOnly {
		return nil
	}
	return e.logRow(ctx, "comments show", nil, nil, nil, id.String())
}

// commentReport is a stored comment report.
type commentReport struct {
	ID       ids.ID
	Comment  ids.ID
	Reporter ids.ID
	Category int
	Note     *string
	Host     string
	Author   *ids.ID
	Body     string
	Created  time.Time
	State    string
	Outcome  *string
	Hold     bool
}

func (r *commentReport) status() string {
	if r.Outcome != nil {
		return r.State + " (" + *r.Outcome + ")"
	}
	return r.State
}

func (e *Env) commentReports(ctx context.Context, where string, args ...any) ([]*commentReport, error) {
	rows, err := e.Pool.Query(ctx, `SELECT id, comment_id, reporter, category, note, host, author, body_copy, created_at, state, outcome, hold
		FROM comment_reports WHERE `+where, args...)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (*commentReport, error) {
		var r commentReport
		err := row.Scan(&r.ID, &r.Comment, &r.Reporter, &r.Category, &r.Note, &r.Host, &r.Author, &r.Body, &r.Created, &r.State, &r.Outcome, &r.Hold)
		return &r, err
	})
}

// commentReport finds one comment report by id, or nil.
func (e *Env) commentReport(ctx context.Context, id string) (*commentReport, error) {
	rid, err := ids.Parse(id)
	if err != nil {
		return nil, nil
	}
	list, err := e.commentReports(ctx, `id = $1`, rid)
	if err != nil || len(list) == 0 {
		return nil, err
	}
	return list[0], nil
}

// commentReportsList prints the comment reports that are open or on
// hold, after the Messages reports. Nothing is printed when there are
// none.
func (e *Env) commentReportsList(ctx context.Context) error {
	list, err := e.commentReports(ctx, `state = 'open' OR hold ORDER BY least(category, 3), created_at`)
	if err != nil || len(list) == 0 {
		return err
	}
	now := e.Clock.Now()
	e.printf("\n%-36s  %-7s  %-6s  %-4s  %-3s  %-20s  %-4s  %-20s  %s\n", "id", "kind", "state", "age", "cat", "reporter", "hold", "author", "host  comment")
	for _, r := range list {
		hold, author := "", "deleted account"
		if r.Hold {
			hold = "hold"
		}
		if r.Author != nil {
			author = e.handleOf(ctx, *r.Author)
		}
		e.printf("%-36s  %-7s  %-6s  %-4s  %-3d  %-20s  %-4s  %-20s  %s  %s\n", r.ID, "comment", r.State, age(now, r.Created), r.Category,
			e.handleOf(ctx, r.Reporter), hold, author, devices.Safe(r.Host), r.Comment)
	}
	e.printf("%d comment reports\n", len(list))
	return nil
}

// commentReportShow is `reports show` for a comment report.
func (e *Env) commentReportShow(ctx context.Context, r *commentReport) error {
	now := e.Clock.Now()
	e.printf("Comment report %s  %s  category %d  received %s ago\n", r.ID, r.status(), r.Category, age(now, r.Created))
	if r.Hold {
		e.printf("ON HOLD\n")
	}
	e.printf("Reporter: %s\n", e.handleOf(ctx, r.Reporter))
	if r.Note != nil && *r.Note != "" {
		e.printf("Note: %s\n", devices.Safe(*r.Note))
	}
	e.printf("Host: %s\nComment: %s (comments show)\n", devices.Safe(r.Host), r.Comment)
	if r.Author != nil {
		e.printf("Author: %s  %s\n", e.handleOf(ctx, *r.Author), *r.Author)
		if rep, err := e.repeat(ctx, *r.Author); err != nil {
			return err
		} else if t := rep.text(); t != "" {
			e.printf("%s\n", t)
		}
	}
	e.printf("Text when reported: %s\n", devices.Safe(r.Body))
	if e.ReadOnly {
		return nil
	}
	return e.logRow(ctx, "reports show", nil, &r.ID, nil, "")
}

// commentReportClose is `reports close` for a comment report.
func (e *Env) commentReportClose(ctx context.Context, r *commentReport, outcome, text string) error {
	if r.State == "closed" && r.Outcome != nil && *r.Outcome == outcome {
		e.printf("closed: %s (already; nothing changed)\n", outcome)
		return nil
	}
	if outcome == "banned" {
		banned := 0
		if r.Author != nil {
			if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL)
				+ (SELECT count(*) FROM tombstones WHERE account_id = $1)`, *r.Author).Scan(&banned); err != nil {
				return err
			}
		}
		if banned == 0 {
			return errors.New("refused: the reported comment's author is not banned")
		}
	}
	now := e.Clock.Now()
	same := false
	if err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, r.Reporter); err != nil {
			return err
		}
		var state string
		var was *string
		if err := tx.QueryRow(ctx, `SELECT state, outcome FROM comment_reports WHERE id = $1 FOR UPDATE`, r.ID).Scan(&state, &was); err != nil {
			return err
		}
		if same = state == "closed" && was != nil && *was == outcome; same {
			return nil
		}
		if _, err := tx.Exec(ctx, `UPDATE comment_reports SET state = 'closed', outcome = $2, closed_at = $3 WHERE id = $1`,
			r.ID, outcome, now); err != nil {
			return err
		}
		host := r.Host
		return modevents.ReportOutcome(ctx, tx, r.Reporter, r.ID, r.Created, &host, outcome == "banned", now)
	}); err != nil {
		return err
	}
	if same {
		e.printf("closed: %s (already; nothing changed)\n", outcome)
		return nil
	}
	e.printf("closed: %s\n", outcome)
	return e.logRow(ctx, "reports close "+outcome, nil, &r.ID, nil, text)
}

// commentReportHold is `reports hold` for a comment report.
func (e *Env) commentReportHold(ctx context.Context, r *commentReport, onOff, reason string) error {
	var err error
	if onOff == "on" {
		_, err = e.Pool.Exec(ctx, `UPDATE comment_reports SET hold = true, hold_reason = $2 WHERE id = $1`, r.ID, reason)
	} else {
		_, err = e.Pool.Exec(ctx, `UPDATE comment_reports SET hold = false, hold_released_at = $2 WHERE id = $1 AND hold`, r.ID, e.Clock.Now())
	}
	if err != nil {
		return err
	}
	e.printf("hold %s\n", onOff)
	return e.logRow(ctx, "reports hold "+onOff, nil, &r.ID, nil, reason)
}

// commentReportForBan checks `ban --comment-report`: the reported
// comment's author must be the account.
func (e *Env) commentReportForBan(ctx context.Context, id string, account ids.ID) (*ids.ID, error) {
	r, err := e.commentReport(ctx, id)
	if err != nil {
		return nil, err
	}
	if r == nil {
		return nil, errors.New("no such comment report")
	}
	if r.Author == nil || *r.Author != account {
		return nil, fmt.Errorf("refused: the reported comment was not written by that account. Nothing changed")
	}
	return &r.ID, nil
}
