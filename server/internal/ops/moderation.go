package ops

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The moderation terminal app's commands and the --json forms
// (docs/moderation-cli.md). Human output elsewhere stays as it was.

// jsonVersion is the contract's "v".
const jsonVersion = 1

// jtime is a time printed as RFC 3339 in UTC, to the second.
type jtime time.Time

func (t jtime) MarshalJSON() ([]byte, error) {
	return json.Marshal(time.Time(t).UTC().Format(time.RFC3339))
}

func jt(t time.Time) jtime { return jtime(t) }

func jtp(t *time.Time) *jtime {
	if t == nil {
		return nil
	}
	v := jtime(*t)
	return &v
}

// acct is the contract's Account.
type acct struct {
	ID     ids.ID  `json:"id"`
	Handle *string `json:"handle"`
}

func (e *Env) acct(ctx context.Context, id ids.ID) acct {
	var h *string
	if err := e.Pool.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&h); err != nil {
		h = nil
	}
	return acct{ID: id, Handle: h}
}

func (e *Env) acctp(ctx context.Context, id *ids.ID) *acct {
	if id == nil {
		return nil
	}
	a := e.acct(ctx, *id)
	return &a
}

// safep is devices.Safe of an optional string; empty becomes null.
func safep(s *string) *string {
	if s == nil || *s == "" {
		return nil
	}
	v := devices.Safe(*s)
	return &v
}

func (e *Env) printJSON(v map[string]any) error {
	v["v"] = jsonVersion
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	e.printf("%s\n", b)
	return nil
}

func ageS(now, t time.Time) int64 { return int64(max(now.Sub(t), 0) / time.Second) }

// heldBy reads the latest hold of a comment from the moderation log:
// "auto", "operator", or "" when the log holds none.
func (e *Env) heldBy(ctx context.Context, comment ids.ID) (string, *time.Time, error) {
	var command string
	var at time.Time
	err := e.Pool.QueryRow(ctx, `SELECT command, at FROM ops_log WHERE command IN ('comments hold', $2)
		AND (note = $1 OR note LIKE $1 || ':%') ORDER BY at DESC, id DESC LIMIT 1`, comment.String(), comments.AutoHoldCommand).Scan(&command, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", nil, nil
	}
	if err != nil {
		return "", nil, err
	}
	if command == comments.AutoHoldCommand {
		return "auto", &at, nil
	}
	return "operator", &at, nil
}

// commentRef is a comment report's "comment".
type commentRef struct {
	ID       ids.ID  `json:"id"`
	Host     string  `json:"host"`
	State    *string `json:"state"`
	AutoHeld bool    `json:"auto_held"`
}

type aiRef struct {
	Feature  string `json:"feature"`
	Model    string `json:"model"`
	Platform string `json:"platform"`
}

// reportJSON is the contract's Report; the show fields are added to its
// map form.
type reportJSON struct {
	ID            ids.ID      `json:"id"`
	Kind          string      `json:"kind"`
	State         string      `json:"state"`
	Outcome       *string     `json:"outcome"`
	Rev           int         `json:"rev"` // reports close --rev
	ReceivedAt    jtime       `json:"received_at"`
	AgeS          int64       `json:"age_s"`
	Category      *int        `json:"category"`
	Reason        *int        `json:"reason"`
	RetentionHold bool        `json:"retention_hold"`
	Alerted       bool        `json:"alerted"`
	Reporter      *acct       `json:"reporter"`
	Reported      []acct      `json:"reported"`
	Items         *int        `json:"items"`
	Comment       *commentRef `json:"comment"`
	AI            *aiRef      `json:"ai"`
}

func (e *Env) alerted(ctx context.Context, table, column string, id ids.ID) bool {
	var at *time.Time
	_ = e.Pool.QueryRow(ctx, `SELECT alerted_at FROM `+table+` WHERE `+column+` = $1`, id).Scan(&at)
	return at != nil
}

func (e *Env) messageReportJSON(ctx context.Context, r *reportRow) reportJSON {
	now := e.Clock.Now()
	cat, items := r.Category, r.Items
	j := reportJSON{ID: r.ID, Kind: "message", State: r.State, Outcome: r.Outcome, Rev: r.Rev, ReceivedAt: jt(r.Received), AgeS: ageS(now, r.Received),
		Category: &cat, RetentionHold: r.Hold, Alerted: e.alerted(ctx, "reports", "report_id", r.ID), Items: &items, Reported: []acct{}}
	rep := e.acct(ctx, r.Reporter)
	j.Reporter = &rep
	for _, a := range r.Reported {
		j.Reported = append(j.Reported, e.acct(ctx, a))
	}
	return j
}

func (e *Env) commentReportJSON(ctx context.Context, r *commentReport) (reportJSON, error) {
	now := e.Clock.Now()
	cat := r.Category
	j := reportJSON{ID: r.ID, Kind: "comment", State: r.State, Outcome: r.Outcome, Rev: r.Rev, ReceivedAt: jt(r.Created), AgeS: ageS(now, r.Created),
		Category: &cat, RetentionHold: r.Hold, Alerted: e.alerted(ctx, "comment_reports", "id", r.ID), Reported: []acct{}}
	rep := e.acct(ctx, r.Reporter)
	j.Reporter = &rep
	if r.Author != nil {
		j.Reported = append(j.Reported, e.acct(ctx, *r.Author))
	}
	ref := &commentRef{ID: r.Comment, Host: devices.Safe(r.Host)}
	var state string
	err := e.Pool.QueryRow(ctx, `SELECT state FROM comments WHERE id = $1`, r.Comment).Scan(&state)
	if err == nil {
		ref.State = &state
		if state == "held" {
			by, _, err := e.heldBy(ctx, r.Comment)
			if err != nil {
				return j, err
			}
			ref.AutoHeld = by == "auto"
		}
	} else if !errors.Is(err, pgx.ErrNoRows) {
		return j, err
	}
	j.Comment = ref
	return j, nil
}

func (e *Env) aiReportJSON(ctx context.Context, r *aiReport) reportJSON {
	now := e.Clock.Now()
	reason := r.Reason
	return reportJSON{ID: r.ID, Kind: "ai", State: r.State, Outcome: r.Outcome, Rev: r.Rev, ReceivedAt: jt(r.Received), AgeS: ageS(now, r.Received),
		Reason: &reason, Alerted: e.alerted(ctx, "ai_reports", "report_id", r.ID), Reported: []acct{},
		AI: &aiRef{Feature: r.Feature, Model: devices.Safe(r.Model), Platform: r.Platform}}
}

// reportsListJSON is `reports list --json`.
func (e *Env) reportsListJSON(ctx context.Context) error {
	rows, err := e.Pool.Query(ctx, `SELECT `+reportColumns+` FROM reports WHERE state = 'open' OR hold
		ORDER BY least(category, 3), received_at`)
	if err != nil {
		return err
	}
	msgs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (*reportRow, error) { return scanReport(r) })
	if err != nil {
		return err
	}
	out := []reportJSON{}
	for _, r := range msgs {
		out = append(out, e.messageReportJSON(ctx, r))
	}
	cmts, err := e.commentReports(ctx, `state = 'open' OR hold ORDER BY least(category, 3), created_at`)
	if err != nil {
		return err
	}
	for _, r := range cmts {
		j, err := e.commentReportJSON(ctx, r)
		if err != nil {
			return err
		}
		out = append(out, j)
	}
	ais, err := e.aiReports(ctx, `state = 'open' ORDER BY received_at`)
	if err != nil {
		return err
	}
	for _, r := range ais {
		out = append(out, e.aiReportJSON(ctx, r))
	}
	return e.printJSON(map[string]any{"now": jt(e.Clock.Now()), "reports": out})
}

// merge turns a Report into a map and adds the show fields.
func merge(j reportJSON, extra map[string]any) (map[string]any, error) {
	b, err := json.Marshal(j)
	if err != nil {
		return nil, err
	}
	m := map[string]any{}
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, err
	}
	for k, v := range extra {
		m[k] = v
	}
	return m, nil
}

// reportsShowJSON is `reports show <id> --json`.
func (e *Env) reportsShowJSON(ctx context.Context, id, kind string) error {
	now := e.Clock.Now()
	var m map[string]any
	var logID ids.ID
	if ar, err := e.aiReportIf(ctx, id, kind); err != nil {
		return err
	} else if ar != nil {
		sources := []string{}
		for _, s := range ar.Sources {
			sources = append(sources, devices.Safe(s))
		}
		if m, err = merge(e.aiReportJSON(ctx, ar), map[string]any{"answer": devices.Safe(ar.Answer), "page_url": safep(ar.PageURL),
			"query": safep(ar.Query), "sources": sources}); err != nil {
			return err
		}
		logID = ar.ID
	} else if cr, err := e.commentReportIf(ctx, id, kind); err != nil {
		return err
	} else if cr != nil {
		j, err := e.commentReportJSON(ctx, cr)
		if err != nil {
			return err
		}
		var rep *repeatMark
		if cr.Author != nil {
			r, err := e.repeat(ctx, *cr.Author)
			if err != nil {
				return err
			}
			rep = &r
		}
		if m, err = merge(j, map[string]any{"note": safep(cr.Note), "text_when_reported": devices.Safe(cr.Body), "author_repeat": rep}); err != nil {
			return err
		}
		logID = cr.ID
	} else {
		r, err := e.report(ctx, id)
		if err != nil {
			return err
		}
		var req devices.Report
		if err := httpx.DecodeJSON(r.Request, &req); err != nil {
			return errors.New("the stored request does not parse")
		}
		type msg struct {
			Role     string   `json:"role"`
			Verified bool     `json:"verified"`
			Sender   *acct    `json:"sender"`
			SentAt   *jtime   `json:"sent_at"`
			Lines    []string `json:"lines"`
			ts       uint64
		}
		msgs := []msg{}
		for _, it := range req.Items {
			v := devices.VerifyItem(ctx, e.Pool, it, r.Reporter, req.ConversationID)
			m := msg{Role: v.Role, Verified: v.Verified, Lines: []string{}}
			if v.Header != nil {
				m.ts = v.Header.SenderTS
			}
			if v.Verified {
				a := e.acct(ctx, v.Header.SenderAccount)
				m.Sender = &a
				t := jt(time.UnixMilli(int64(v.Header.SenderTS)))
				m.SentAt = &t
				m.Lines = append(m.Lines, v.Lines()...)
			}
			msgs = append(msgs, m)
		}
		sort.SliceStable(msgs, func(i, j int) bool { return msgs[i].ts < msgs[j].ts })
		type reported struct {
			Account   acct           `json:"account"`
			Deleted   bool           `json:"deleted"`
			Member    *int64         `json:"member"`
			CreatedAt *jtime         `json:"created_at"`
			InvitedBy *acct          `json:"invited_by"`
			Banned    bool           `json:"banned"`
			Reports   map[string]int `json:"reports_90d"`
			Repeat    repeatMark     `json:"repeat"`
		}
		accounts := []reported{}
		for _, a := range r.Reported {
			x := reported{Account: e.acct(ctx, a), Reports: map[string]int{"open": 0, "no_action": 0, "banned": 0}}
			if x.Repeat, err = e.repeat(ctx, a); err != nil {
				return err
			}
			var member int64
			var created time.Time
			var invited *ids.ID
			err := e.Pool.QueryRow(ctx, `SELECT member_number, created_at, invited_by, banned_at IS NOT NULL FROM accounts WHERE id = $1`, a).
				Scan(&member, &created, &invited, &x.Banned)
			if errors.Is(err, pgx.ErrNoRows) {
				x.Deleted = true
			} else if err != nil {
				return err
			} else {
				x.Member, x.CreatedAt, x.InvitedBy = &member, jtp(&created), e.acctp(ctx, invited)
			}
			rows, err := e.Pool.Query(ctx, `SELECT coalesce(outcome, state), count(*) FROM reports
				WHERE reported @> ARRAY[$1]::uuid[] AND received_at > $2 GROUP BY 1`, a, now.Add(-90*24*time.Hour))
			if err != nil {
				return err
			}
			var name string
			var n int
			if _, err := pgx.ForEachRow(rows, []any{&name, &n}, func() error { x.Reports[name] = n; return nil }); err != nil {
				return err
			}
			accounts = append(accounts, x)
		}
		if m, err = merge(e.messageReportJSON(ctx, r), map[string]any{"note": safep(req.Note), "conversation_id": req.ConversationID,
			"messages": msgs, "reported_accounts": accounts}); err != nil {
			return err
		}
		logID = r.ID
	}
	// The audit row first: a failure prints nothing on stdout.
	if !e.ReadOnly {
		if err := e.logRow(ctx, "reports show", nil, &logID, nil, ""); err != nil {
			return err
		}
	}
	m["now"] = jt(now)
	return e.printJSON(m)
}

// commentJSON is the contract's Comment.
type commentJSON struct {
	ID        ids.ID  `json:"id"`
	Host      string  `json:"host"`
	ParentID  *ids.ID `json:"parent_id"`
	State     string  `json:"state"`
	Author    *acct   `json:"author"`
	Text      *string `json:"text"`
	Likes     int     `json:"likes"`
	Replies   int     `json:"replies"`
	CreatedAt jtime   `json:"created_at"`
	ExpiresAt *jtime  `json:"expires_at"`
	AutoHeld  bool    `json:"auto_held"`
	// Incarnation: pass it to comments hold|remove --incarnation, so they
	// never act on a comment posted again under the id (additive, v 1).
	Incarnation string `json:"incarnation"`
}

func (e *Env) commentJSON(ctx context.Context, id ids.ID) (*commentJSON, error) {
	var c commentJSON
	var author *ids.ID
	var body *string
	var created time.Time
	var expires *time.Time
	var inc comments.IncarnationParts
	// The token in the same statement as the text (review 92-1).
	err := e.Pool.QueryRow(ctx, `SELECT host, parent_id, account_id, body, state, like_count, reply_count, created_at, expires_at, `+comments.IncarnationSQL+`
		FROM comments c WHERE id = $1`, id).Scan(append([]any{&c.Host, &c.ParentID, &author, &body, &c.State, &c.Likes, &c.Replies, &created, &expires}, inc.Dest()...)...)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, comments.ErrNoComment
	}
	if err != nil {
		return nil, err
	}
	e.afterRead("comment")
	c.ID, c.Host, c.Author, c.CreatedAt, c.ExpiresAt = id, devices.Safe(c.Host), e.acctp(ctx, author), jt(created), jtp(expires)
	c.Incarnation = inc.Token(created)
	if body != nil {
		t := devices.Safe(*body)
		c.Text = &t
	}
	if c.State == "held" {
		by, _, err := e.heldBy(ctx, id)
		if err != nil {
			return nil, err
		}
		c.AutoHeld = by == "auto"
	}
	return &c, nil
}

// commentsShowJSON is `comments show <id> --json`.
func (e *Env) commentsShowJSON(ctx context.Context, s string) error {
	id, err := ids.Parse(s)
	if err != nil {
		return errors.New("a comment id is needed")
	}
	now := e.Clock.Now()
	c, err := e.commentJSON(ctx, id)
	if err != nil {
		return err
	}
	var parent *commentJSON
	if c.ParentID != nil {
		if parent, err = e.commentJSON(ctx, *c.ParentID); err != nil && !errors.Is(err, comments.ErrNoComment) {
			return err
		}
	}
	list, err := e.commentReports(ctx, `comment_id = $1 ORDER BY created_at`, id)
	if err != nil {
		return err
	}
	type report struct {
		ID            ids.ID  `json:"id"`
		State         string  `json:"state"`
		Outcome       *string `json:"outcome"`
		Category      int     `json:"category"`
		CreatedAt     jtime   `json:"created_at"`
		AgeS          int64   `json:"age_s"`
		Reporter      acct    `json:"reporter"`
		Note          *string `json:"note"`
		Text          string  `json:"text_when_reported"`
		RetentionHold bool    `json:"retention_hold"`
	}
	reports := []report{}
	for _, r := range list {
		reports = append(reports, report{ID: r.ID, State: r.State, Outcome: r.Outcome, Category: r.Category, CreatedAt: jt(r.Created),
			AgeS: ageS(now, r.Created), Reporter: e.acct(ctx, r.Reporter), Note: safep(r.Note), Text: devices.Safe(r.Body), RetentionHold: r.Hold})
	}
	if !e.ReadOnly {
		if err := e.logRow(ctx, "comments show", nil, nil, nil, id.String()); err != nil {
			return err
		}
	}
	ev, err := e.eventPin(ctx, id)
	if err != nil {
		return err
	}
	var rep *repeatMark
	if c.Author != nil {
		r, err := e.repeat(ctx, c.Author.ID)
		if err != nil {
			return err
		}
		rep = &r
	}
	targetRev, err := modevents.CommentRev(ctx, e.Pool, id)
	if err != nil {
		return err
	}
	return e.printJSON(map[string]any{"now": jt(now), "comment": c, "parent": parent, "reports": reports, "event": ev, "target_rev": targetRev,
		"author_repeat": rep})
}

// commentsHeld is `comments held [--json]`: every held comment, oldest
// hold first.
func (e *Env) commentsHeld(ctx context.Context) error {
	rows, err := e.Pool.Query(ctx, `SELECT c.id, c.host, c.parent_id, c.account_id, c.body, c.created_at,
		(SELECT count(*) FROM comment_reports r WHERE r.comment_id = c.id AND r.state = 'open')
		FROM comments c WHERE c.state = 'held' ORDER BY c.created_at`)
	if err != nil {
		return err
	}
	type held struct {
		ID          ids.ID  `json:"id"`
		Host        string  `json:"host"`
		ParentID    *ids.ID `json:"parent_id"`
		Author      *acct   `json:"author"`
		Text        *string `json:"text"`
		CreatedAt   jtime   `json:"created_at"`
		HeldAt      *jtime  `json:"held_at"`
		HeldBy      *string `json:"held_by"`
		OpenReports int     `json:"open_reports"`
		heldAt      time.Time
		author      *ids.ID
	}
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (*held, error) {
		var h held
		var body *string
		var created time.Time
		err := row.Scan(&h.ID, &h.Host, &h.ParentID, &h.author, &body, &created, &h.OpenReports)
		h.Host, h.Text, h.CreatedAt = devices.Safe(h.Host), safep(body), jt(created)
		return &h, err
	})
	if err != nil {
		return err
	}
	for _, h := range list {
		h.Author = e.acctp(ctx, h.author)
		by, at, err := e.heldBy(ctx, h.ID)
		if err != nil {
			return err
		}
		if by != "" {
			h.HeldBy, h.HeldAt, h.heldAt = &by, jtp(at), *at
		}
	}
	// Oldest hold first; a hold the log no longer holds counts as oldest.
	sort.SliceStable(list, func(i, j int) bool { return list[i].heldAt.Before(list[j].heldAt) })
	now := e.Clock.Now()
	if e.JSON {
		if list == nil {
			list = []*held{}
		}
		return e.printJSON(map[string]any{"now": jt(now), "comments": list})
	}
	e.printf("%-36s  %-5s  %-8s  %-7s  %-20s  %s\n", "comment", "held", "by", "reports", "author", "host")
	for _, h := range list {
		ago, by, author := "?", "?", "deleted account"
		if h.HeldBy != nil {
			ago, by = age(now, h.heldAt), *h.HeldBy
		}
		if h.Author != nil && h.Author.Handle != nil {
			author = "@" + *h.Author.Handle
		}
		e.printf("%-36s  %-5s  %-8s  %-7d  %-20s  %s\n", h.ID, ago, by, h.OpenReports, author, h.Host)
	}
	e.printf("%d held comments\n", len(list))
	return nil
}

// modLog is `log [--limit n] [--before <id>] [--json]`: the moderation
// log, newest first.
func (e *Env) modLog(ctx context.Context, flags map[string]string) error {
	limit := 50
	if v := flags["limit"]; v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 1000 {
			return errors.New("--limit is 1 to 1000")
		}
		limit = n
	}
	before := int64(1<<63 - 1)
	if v := flags["before"]; v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 1 {
			return errors.New("--before is a log id")
		}
		before = n
	}
	rows, err := e.Pool.Query(ctx, `SELECT id, at, command, account_id, report_id, rule, note FROM ops_log
		WHERE id < $1 ORDER BY id DESC LIMIT $2`, before, limit+1)
	if err != nil {
		return err
	}
	type entry struct {
		ID       int64   `json:"id"`
		At       jtime   `json:"at"`
		Command  string  `json:"command"`
		Account  *acct   `json:"account"`
		ReportID *ids.ID `json:"report_id"`
		Rule     *int    `json:"rule"`
		Note     *string `json:"note"`
		account  *ids.ID
		at       time.Time
	}
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (*entry, error) {
		var x entry
		var note *string
		err := row.Scan(&x.ID, &x.at, &x.Command, &x.account, &x.ReportID, &x.Rule, &note)
		x.At, x.Note = jt(x.at), safep(note)
		return &x, err
	})
	if err != nil {
		return err
	}
	var next *int64
	if len(list) > limit {
		list = list[:limit]
		n := list[limit-1].ID
		next = &n
	}
	for _, x := range list {
		x.Account = e.acctp(ctx, x.account)
	}
	if e.JSON {
		if list == nil {
			list = []*entry{}
		}
		return e.printJSON(map[string]any{"entries": list, "next_before": next})
	}
	for _, x := range list {
		line := fmt.Sprintf("%6d  %s  %s", x.ID, x.at.UTC().Format(time.RFC3339), x.Command)
		if x.Account != nil {
			h := "deleted account"
			if x.Account.Handle != nil {
				h = "@" + *x.Account.Handle
			}
			line += "  " + h
		}
		if x.ReportID != nil {
			line += "  report " + x.ReportID.String()
		}
		if x.Rule != nil {
			line += "  rule " + strconv.Itoa(*x.Rule)
		}
		if x.Note != nil {
			line += "  " + *x.Note
		}
		e.printf("%s\n", line)
	}
	if next != nil {
		e.printf("more: log --before %d\n", *next)
	}
	return nil
}

// reportsSummary is `reports summary [--json]`: counts by kind and state,
// open reports by age, and the alert mail's state.
func (e *Env) reportsSummary(ctx context.Context) error {
	now := e.Clock.Now()
	type open struct {
		kind string
		id   ids.ID
		at   time.Time
	}
	var opens []open
	for _, q := range []struct{ kind, sql string }{
		{"message", `SELECT report_id, received_at FROM reports WHERE state = 'open'`},
		{"comment", `SELECT id, created_at FROM comment_reports WHERE state = 'open'`},
		{"ai", `SELECT report_id, received_at FROM ai_reports WHERE state = 'open'`},
	} {
		rows, err := e.Pool.Query(ctx, q.sql)
		if err != nil {
			return err
		}
		var id ids.ID
		var at time.Time
		if _, err := pgx.ForEachRow(rows, []any{&id, &at}, func() error {
			opens = append(opens, open{q.kind, id, at})
			return nil
		}); err != nil {
			return err
		}
	}
	byKind := map[string]int{"message": 0, "comment": 0, "ai": 0}
	buckets := []struct {
		name  string
		under time.Duration
	}{{"under_1h", time.Hour}, {"1h_to_6h", 6 * time.Hour}, {"6h_to_20h", 20 * time.Hour}, {"20h_to_24h", 24 * time.Hour}, {"over_24h", 1<<63 - 1}}
	byAge := map[string]int{}
	for _, b := range buckets {
		byAge[b.name] = 0
	}
	var oldest *open
	for i, o := range opens {
		byKind[o.kind]++
		for _, b := range buckets {
			if now.Sub(o.at) < b.under {
				byAge[b.name]++
				break
			}
		}
		if oldest == nil || o.at.Before(oldest.at) {
			oldest = &opens[i]
		}
	}
	week := now.Add(-7 * 24 * time.Hour)
	closed := map[string]int{}
	var retention, held, notAlerted int
	if err := e.Pool.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM reports WHERE hold) + (SELECT count(*) FROM comment_reports WHERE hold),
		(SELECT count(*) FROM comments WHERE state = 'held'),
		(SELECT count(*) FROM reports WHERE state = 'open' AND alerted_at IS NULL)
		+ (SELECT count(*) FROM comment_reports WHERE state = 'open' AND alerted_at IS NULL)
		+ (SELECT count(*) FROM ai_reports WHERE state = 'open' AND alerted_at IS NULL)`).
		Scan(&retention, &held, &notAlerted); err != nil {
		return err
	}
	var cm, cc, ca int
	if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM reports WHERE state = 'closed' AND closed_at >= $1),
		(SELECT count(*) FROM comment_reports WHERE state = 'closed' AND closed_at >= $1),
		(SELECT count(*) FROM ai_reports WHERE state = 'closed' AND closed_at >= $1)`, week).Scan(&cm, &cc, &ca); err != nil {
		return err
	}
	closed["message"], closed["comment"], closed["ai"] = cm, cc, ca
	var sentAt, nextTry *time.Time
	var digestOn *time.Time
	var failures int
	if err := e.Pool.QueryRow(ctx, `SELECT sent_at, failures, next_try_at, digest_on FROM report_alert_state`).
		Scan(&sentAt, &failures, &nextTry, &digestOn); err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	waiting, oldestAppeal, overdue, silent30, err := e.appealsSummary(ctx)
	if err != nil {
		return err
	}
	if e.JSON {
		var oldestS *int64
		if oldestAppeal != nil {
			v := ageS(now, *oldestAppeal)
			oldestS = &v
		}
		var old any
		if oldest != nil {
			old = map[string]any{"id": oldest.id, "kind": oldest.kind, "received_at": jt(oldest.at), "age_s": ageS(now, oldest.at)}
		}
		var digest any
		if digestOn != nil {
			digest = digestOn.UTC().Format("2006-01-02")
		}
		return e.printJSON(map[string]any{
			"now":             jt(now),
			"open":            map[string]int{"message": byKind["message"], "comment": byKind["comment"], "ai": byKind["ai"], "total": len(opens)},
			"open_by_age":     byAge,
			"oldest_open":     old,
			"closed_last_7d":  closed,
			"retention_holds": retention,
			"held_comments":   held,
			"alerts": map[string]any{"email_set": e.AlertEmailSet, "not_alerted_open": notAlerted, "last_sent_at": jtp(sentAt),
				"failures": failures, "next_try_at": jtp(nextTry), "digest_on": digest},
			"appeals":             map[string]any{"waiting": waiting, "oldest_waiting_s": oldestS, "overdue": overdue},
			"silent_removals_30d": silent30,
		})
	}
	e.printf("open reports %d  (messages %d, comments %d, AI summaries %d)\n", len(opens), byKind["message"], byKind["comment"], byKind["ai"])
	if oldest != nil {
		e.printf("oldest %s %s, %s old\n", oldest.kind, oldest.id, age(now, oldest.at))
	}
	e.printf("by age: under 1h %d, 1-6h %d, 6-20h %d, 20-24h %d, over 24h %d\n",
		byAge["under_1h"], byAge["1h_to_6h"], byAge["6h_to_20h"], byAge["20h_to_24h"], byAge["over_24h"])
	if late := byAge["20h_to_24h"] + byAge["over_24h"]; late > 0 {
		e.printf("LATE: %d open 20 hours or more; the 24-hour promise is at risk\n", late)
	}
	e.printf("closed in 7 days: messages %d, comments %d, AI summaries %d\n", cm, cc, ca)
	e.printf("held comments %d (comments held)  retention holds %d\n", held, retention)
	e.printf("appeals waiting %d", waiting)
	if oldestAppeal != nil {
		e.printf(" (oldest %s)", age(now, *oldestAppeal))
	}
	if overdue > 0 {
		e.printf("  OVERDUE: %d past 14 days", overdue)
	}
	e.printf("  silent removals in 30 days %d\n", silent30)
	mail := "off (PLAIN_REPORT_ALERT_EMAIL is not set here)"
	if e.AlertEmailSet {
		mail = "on"
	}
	last := "never"
	if sentAt != nil {
		last = sentAt.UTC().Format(time.RFC3339)
	}
	e.printf("alert email %s  last sent %s  not yet alerted %d", mail, last, notAlerted)
	if failures > 0 {
		e.printf("  FAILING: %d in a row", failures)
	}
	e.printf("\n")
	return nil
}
