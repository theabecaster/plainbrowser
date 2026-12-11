package ops

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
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
	case "hold", "remove", "restore":
		id, err := ids.Parse(arg(2))
		if err != nil {
			return errors.New("a comment id is needed")
		}
		var rule *int
		switch arg(1) {
		case "hold":
			err = comments.Hold(ctx, e.Pool, id)
		case "remove":
			n, perr := strconv.Atoi(flags["rule"])
			if perr != nil || n < 1 || n > maxRule {
				return errors.New("--rule <1-11> is needed")
			}
			rule = &n
			err = comments.Remove(ctx, e.Pool, id, now)
		case "restore":
			err = comments.Restore(ctx, e.Pool, id, now)
		}
		if err != nil {
			return err
		}
		e.printf("%s: %s\n", id, map[string]string{"hold": "held", "remove": "removed", "restore": "visible"}[arg(1)])
		return e.logRow(ctx, "comments "+arg(1), nil, nil, rule, id.String())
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
		if err := e.printMentions(ctx, "    Mentions", `SELECT m.account_id::text, a.handle, m.s, m.l, m.name
			FROM comment_mentions m LEFT JOIN accounts a ON a.id = m.account_id WHERE m.comment_id = $1 ORDER BY m.s`, id); err != nil {
			return nil, err
		}
		return parent, nil
	}
	parent, err := show("Comment", id)
	if err != nil {
		return err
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
	}
	e.printf("Text when reported: %s\n", devices.Safe(r.Body))
	if err := e.printMentions(ctx, "Mentions when reported", `SELECT x->>'account_id', x->>'handle', (x->>'s')::int, (x->>'l')::int, x->>'name'
		FROM comment_reports r, jsonb_array_elements(r.mentions_copy) x WHERE r.id = $1 ORDER BY (x->>'s')::int`, r.ID); err != nil {
		return err
	}
	if e.ReadOnly {
		return nil
	}
	return e.logRow(ctx, "reports show", nil, &r.ID, nil, "")
}

// commentReportClose is `reports close` for a comment report.
func (e *Env) commentReportClose(ctx context.Context, r *commentReport, outcome, text string) error {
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
	if _, err := e.Pool.Exec(ctx, `UPDATE comment_reports SET state = 'closed', outcome = $2, closed_at = $3 WHERE id = $1`,
		r.ID, outcome, e.Clock.Now()); err != nil {
		return err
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

// printMentions prints a comment's mentions (docs/research/comment-mentions-design.md
// §4): each account, its handle, the range of the words it covers and the
// name readers were shown, so a spoofed name keeps the account it targeted.
// The query returns account id, handle, s, l and name. Nothing when none.
func (e *Env) printMentions(ctx context.Context, label, query string, id ids.ID) error {
	rows, err := e.Pool.Query(ctx, query, id)
	if err != nil {
		return err
	}
	type mention struct {
		account      string
		handle, name *string
		s, l         int
	}
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (mention, error) {
		var m mention
		err := row.Scan(&m.account, &m.handle, &m.s, &m.l, &m.name)
		return m, err
	})
	if err != nil || len(list) == 0 {
		return err
	}
	e.printf("%s:\n", label)
	for _, m := range list {
		handle, name := "deleted account", "(no name: the handle)"
		if m.handle != nil {
			handle = "@" + *m.handle
		}
		if m.name != nil {
			name = "\u201c" + devices.Safe(*m.name) + "\u201d"
		}
		e.printf("  %s  %s  shown as %s  (units %d+%d)\n", handle, m.account, name, m.s, m.l)
	}
	return nil
}
