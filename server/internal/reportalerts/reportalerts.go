// Package reportalerts tells the operator about reports by email
// (docs/messages-moderation.md §6.1a): an alert for new reports of every
// kind, coalesced and capped, and a daily digest of the open ones. It also
// runs the automatic hold's sweep (§5.5). Mail is optional: with no
// address the jobs only sweep.
//
// What an email may hold: ids, kinds, categories, ages, the reported
// handles, and for a comment its host and its public text. Never a
// message, a reporter, a reporter's note, or anything of an AI summary
// report beyond its kind (its page and search are the reporter's).
//
// Appeals (docs/research/mod-notices-design.md) ride in the same mails,
// under the same pace and caps: a waiting appeal is named by its decision
// id, kind, age and the appealing account's handle only. Never the
// appeal's text, never who reported.
package reportalerts

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
)

// Service runs the two jobs.
type Service struct {
	Pool  *pgxpool.Pool
	Clock clock.Clock
	Log   *slog.Logger
	Mail  mail.Sender
	// To is the operator's address. Empty: no mail.
	To    string
	Rules config.ReportAlerts
}

// ErrRetryLater is the alert job's answer while a failed send waits for
// its next try: the job stays failed in job_runs, so /readyz shows "job"
// and `plain-server status` the error, until a send goes.
var ErrRetryLater = errors.New("reportalerts: the last alert failed; waiting to retry")

// detailMax is how many reports one alert describes in full; the rest it
// names one line each, so every report it marks is in it.
const detailMax = 25

// digestLines is how many reports and held comments the digest lists one
// line each; its counts and its oldest always cover all of them.
const digestLines = 100

// batchMax is how many reports of each kind one alert takes.
const batchMax = 200

// HoldRule is the comments package's form of the rule.
func (s *Service) HoldRule() comments.HoldRule {
	return comments.HoldRule{Reporters: s.Rules.HoldReporters, MinAge: s.Rules.HoldMinAge, PerDay: s.Rules.HoldsPerDay}
}

// state is report_alert_state's row.
type state struct {
	SentAt   *time.Time
	Day      *time.Time
	DayCount int
	Failures int
	NextTry  *time.Time
	DigestOn *time.Time
}

func (s *Service) state(ctx context.Context) (state, error) {
	var st state
	err := s.Pool.QueryRow(ctx, `SELECT sent_at, day, day_count, failures, next_try_at, digest_on FROM report_alert_state`).
		Scan(&st.SentAt, &st.Day, &st.DayCount, &st.Failures, &st.NextTry, &st.DigestOn)
	return st, err
}

// backoff is the wait after n failed sends in a row: 1, 2, 4 … minutes,
// at most 30.
func backoff(n int) time.Duration {
	d := time.Minute
	for i := 1; i < n && d < 30*time.Minute; i++ {
		d *= 2
	}
	return min(d, 30*time.Minute)
}

func utcDay(t time.Time) time.Time { return t.UTC().Truncate(24 * time.Hour) }

// Alert is the report_alerts job, every minute and woken by each stored
// report. It first holds the comments the automatic hold's rule reached
// (catching a hold the report request could not make), then, when an
// address is set, mails the reports no alert has named yet: at once after
// a quiet spell, else when Every has passed since the last mail, at most
// PerDay mails a UTC day. A failed send is retried with a growing wait
// and marks nothing, so no report is lost to an outage.
func (s *Service) Alert(ctx context.Context) error {
	now := s.Clock.Now()
	due, err := comments.AutoHoldDue(ctx, s.Pool, s.HoldRule())
	if err != nil {
		return err
	}
	for _, id := range due {
		if _, err := comments.AutoHold(ctx, s.Pool, id, s.HoldRule(), now); err != nil {
			return err
		}
	}
	if s.To == "" {
		return nil
	}
	st, err := s.state(ctx)
	if err != nil {
		return err
	}
	if st.Failures > 0 && st.NextTry != nil && now.Before(*st.NextTry) {
		return ErrRetryLater
	}
	if st.SentAt != nil && now.Sub(*st.SentAt) < s.Rules.Every && !now.Before(*st.SentAt) {
		return nil // inside the window: the reports go together in the next mail
	}
	today := utcDay(now)
	count := st.DayCount
	if st.Day == nil || !utcDay(*st.Day).Equal(today) {
		count = 0
	}
	if s.Rules.PerDay > 0 && count >= s.Rules.PerDay {
		return nil // the day's alerts are used; tomorrow's first alert and the digest carry them
	}
	list, err := Pending(ctx, s.Pool)
	if err != nil {
		return err
	}
	appeals, err := Appeals(ctx, s.Pool, true, batchMax)
	if err != nil || len(list)+len(appeals) == 0 {
		return err
	}
	// The mail's place in the day's budget is taken before it is sent and
	// given back if the send fails: the Plain Team watchdog (team.go)
	// spends from the same budget, so the two never pass it together.
	n, ok, err := s.reserve(ctx, s.Pool, today)
	if err != nil || !ok {
		return err
	}
	last := s.Rules.PerDay > 0 && n == s.Rules.PerDay
	msg := AlertMessage(s.To, list, now, last, s.Rules.Every, appeals...)
	sctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	sendErr := s.Mail.Send(sctx, msg)
	cancel()
	wctx := context.WithoutCancel(ctx)
	if sendErr != nil {
		f := st.Failures + 1
		s.Log.Error("report alert not sent", slog.String("kind", "report_alert"), slog.Int("failures", f))
		rerr := s.release(wctx, today)
		_, err := s.Pool.Exec(wctx, `UPDATE report_alert_state SET failures = $1, next_try_at = $2`, f, now.Add(backoff(f)))
		return errors.Join(sendErr, rerr, err)
	}
	if err := markAlerted(wctx, s.Pool, list, now); err != nil {
		return err
	}
	if len(appeals) > 0 {
		// Exactly the appeals the mail named: an entry's removal appealed
		// while the mail about its hold was on its way is a new one.
		var events []ids.ID
		var phases []string
		for _, a := range appeals {
			events = append(events, a.Event)
			phases = append(phases, a.Phase)
		}
		if _, err := s.Pool.Exec(wctx, `UPDATE mod_appeals p SET alerted_at = $1 FROM unnest($2::uuid[], $3::text[]) AS n(event_id, phase)
			WHERE p.event_id = n.event_id AND p.phase = n.phase AND p.state = 'waiting' AND p.alerted_at IS NULL`,
			now, events, phases); err != nil {
			return err
		}
	}
	_, err = s.Pool.Exec(wctx, `UPDATE report_alert_state SET sent_at = $1, failures = 0, next_try_at = NULL`, now)
	return err
}

// reserve takes one place in today's alert budget, atomically: n is the
// day's count with it. ok false: the day's places are used.
func (s *Service) reserve(ctx context.Context, q db.Querier, today time.Time) (n int, ok bool, err error) {
	limit := s.Rules.PerDay
	if limit <= 0 {
		limit = 1 << 30
	}
	err = q.QueryRow(ctx, `UPDATE report_alert_state SET day = $1, day_count = CASE WHEN day = $1 THEN day_count + 1 ELSE 1 END
		WHERE day IS NULL OR day < $1 OR (day = $1 AND day_count < $2) RETURNING day_count`, today, limit).Scan(&n)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, false, nil
	}
	return n, err == nil, err
}

// release gives back a place reserve took, after a failed send.
func (s *Service) release(ctx context.Context, today time.Time) error {
	_, err := s.Pool.Exec(ctx, `UPDATE report_alert_state SET day_count = day_count - 1 WHERE day = $1 AND day_count > 0`, today)
	return err
}

// markAlerted sets alerted_at on exactly the reports the mail named.
func markAlerted(ctx context.Context, pool *pgxpool.Pool, list []Item, now time.Time) error {
	byKind := map[string][]ids.ID{}
	for _, it := range list {
		byKind[it.Kind] = append(byKind[it.Kind], it.ID)
	}
	for kind, q := range map[string]string{
		KindMessage: `UPDATE reports SET alerted_at = $1 WHERE report_id = ANY($2) AND alerted_at IS NULL`,
		KindComment: `UPDATE comment_reports SET alerted_at = $1 WHERE id = ANY($2) AND alerted_at IS NULL`,
		KindAI:      `UPDATE ai_reports SET alerted_at = $1 WHERE report_id = ANY($2) AND alerted_at IS NULL`,
	} {
		if len(byKind[kind]) == 0 {
			continue
		}
		if _, err := pool.Exec(ctx, q, now, byKind[kind]); err != nil {
			return err
		}
	}
	return nil
}

// Digest is the report_digest job, hourly: once a UTC day, from
// DigestHour, one mail listing the open reports and the held comments,
// with a loud line when a report is past StaleAfter. Nothing when there
// are none. A failed send is tried again the next hour.
func (s *Service) Digest(ctx context.Context) error {
	if s.To == "" {
		return nil
	}
	now := s.Clock.Now()
	if now.UTC().Hour() < s.Rules.DigestHour {
		return nil
	}
	st, err := s.state(ctx)
	if err != nil {
		return err
	}
	today := utcDay(now)
	if st.DigestOn != nil && !utcDay(*st.DigestOn).Before(today) {
		return nil
	}
	d, err := loadDigest(ctx, s.Pool, now, s.Rules.StaleAfter)
	if err != nil {
		return err
	}
	if d.openTotal > 0 || d.heldTotal > 0 || d.appealsTotal > 0 {
		sctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		err := s.Mail.Send(sctx, digestMessage(s.To, d, now, s.Rules.StaleAfter))
		cancel()
		if err != nil {
			s.Log.Error("report digest not sent", slog.String("kind", "report_digest"))
			return err
		}
	}
	_, err = s.Pool.Exec(context.WithoutCancel(ctx), `UPDATE report_alert_state SET digest_on = $1`, today)
	return err
}

// The kinds of report.
const (
	KindMessage = "message"
	KindComment = "comment"
	KindAI      = "ai"
)

// Item is one report as an email may show it.
type Item struct {
	Kind     string
	ID       ids.ID
	Received time.Time
	Category int // message, comment
	// Message: the reported handles ("deleted account" for a gone one)
	// and the item count.
	Reported []string
	Items    int
	// Comment.
	Comment      ids.ID
	Host         string
	Author       string // handle, or "deleted account"
	Text         string // the copy kept at report time
	CommentState string // "" when the row is gone
	AutoHeld     bool
	// AI.
	Feature string
	Reason  int
}

// Pending lists the open reports no alert has named, at most batchMax of
// each kind (the rest go in the next alert): child safety first, then
// oldest first.
func Pending(ctx context.Context, q *pgxpool.Pool) ([]Item, error) {
	list, err := reports(ctx, q, true, false, batchMax)
	sort.SliceStable(list, func(i, j int) bool {
		ui, uj := list[i].Kind != KindAI && list[i].Category == 1, list[j].Kind != KindAI && list[j].Category == 1
		if ui != uj {
			return ui
		}
		return list[i].Received.Before(list[j].Received)
	})
	return list, err
}

// OpenReports lists every open report, oldest first.
func OpenReports(ctx context.Context, q *pgxpool.Pool) ([]Item, error) {
	return openOldest(ctx, q, nil)
}

// openOldest lists the open reports oldest first, at most limit of each
// kind (nil: all). The oldest limit overall are among them.
func openOldest(ctx context.Context, q *pgxpool.Pool, limit any) ([]Item, error) {
	list, err := reports(ctx, q, false, true, limit)
	sort.SliceStable(list, func(i, j int) bool { return list[i].Received.Before(list[j].Received) })
	return list, err
}

func handleOrGone(h *string) string {
	if h == nil {
		return "deleted account"
	}
	return "@" + *h
}

// limit nil: all of them. oldestFirst: by age alone, child safety not first.
func reports(ctx context.Context, q *pgxpool.Pool, onlyNew, oldestFirst bool, limit any) ([]Item, error) {
	var out []Item
	rows, err := q.Query(ctx, `SELECT r.report_id, r.received_at, r.category, r.items,
		coalesce((SELECT array_agg(coalesce('@' || a.handle, 'deleted account') ORDER BY x.n)
			FROM unnest(r.reported) WITH ORDINALITY AS x(id, n) LEFT JOIN accounts a ON a.id = x.id), '{}')
		FROM reports r WHERE r.state = 'open' AND (NOT $2 OR r.alerted_at IS NULL)
		ORDER BY (r.category = 1 AND NOT $3) DESC, r.received_at LIMIT $1`, limit, onlyNew, oldestFirst)
	if err != nil {
		return nil, err
	}
	msgs, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (Item, error) {
		it := Item{Kind: KindMessage}
		err := row.Scan(&it.ID, &it.Received, &it.Category, &it.Items, &it.Reported)
		return it, err
	})
	if err != nil {
		return nil, err
	}
	out = append(out, msgs...)
	rows, err = q.Query(ctx, `SELECT r.id, r.created_at, r.category, r.comment_id, r.host, a.handle, r.body_copy || coalesce(' [mentions: ' || (SELECT string_agg('@' || coalesce(x->>'handle', '?') || ' ' || (x->>'account_id') || ' (units ' || (x->>'s') || '+' || (x->>'l') || ') shown as "' || coalesce(x->>'name', '@' || coalesce(x->>'handle', '?')) || '"', ', ' ORDER BY (x->>'s')::int)
			FROM jsonb_array_elements(r.mentions_copy) x) || ']', ''), coalesce(c.state, ''),
		c.state = 'held' AND coalesce((SELECT o.command = $2 FROM ops_log o
			WHERE o.command IN ('comments hold', $2) AND (o.note = r.comment_id::text OR o.note LIKE r.comment_id::text || ':%')
			ORDER BY o.at DESC, o.id DESC LIMIT 1), false)
		FROM comment_reports r LEFT JOIN accounts a ON a.id = r.author LEFT JOIN comments c ON c.id = r.comment_id
		WHERE r.state = 'open' AND (NOT $3 OR r.alerted_at IS NULL)
		ORDER BY (r.category = 1 AND NOT $4) DESC, r.created_at LIMIT $1`, limit, comments.AutoHoldCommand, onlyNew, oldestFirst)
	if err != nil {
		return nil, err
	}
	cmts, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (Item, error) {
		it := Item{Kind: KindComment}
		var handle *string
		var autoHeld *bool
		err := row.Scan(&it.ID, &it.Received, &it.Category, &it.Comment, &it.Host, &handle, &it.Text, &it.CommentState, &autoHeld)
		it.Author = handleOrGone(handle)
		it.AutoHeld = autoHeld != nil && *autoHeld
		return it, err
	})
	if err != nil {
		return nil, err
	}
	out = append(out, cmts...)
	rows, err = q.Query(ctx, `SELECT report_id, received_at, feature, reason FROM ai_reports
		WHERE state = 'open' AND (NOT $2 OR alerted_at IS NULL) ORDER BY received_at LIMIT $1`, limit, onlyNew)
	if err != nil {
		return nil, err
	}
	ais, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (Item, error) {
		it := Item{Kind: KindAI}
		err := row.Scan(&it.ID, &it.Received, &it.Feature, &it.Reason)
		return it, err
	})
	if err != nil {
		return nil, err
	}
	return append(out, ais...), nil
}

// AppealItem is a waiting appeal as an email may show it: never its text.
type AppealItem struct {
	Event  ids.ID
	Phase  string // hidden, removed or ban: an entry's hold and removal are two appeals
	Kind   string // comment or ban
	At     time.Time
	Handle string // "@ana", or "deleted account"
}

// AppealOverdue is the 14-day answer target (moderation §10).
const AppealOverdue = 14 * 24 * time.Hour

// Appeals lists the waiting appeals, oldest first; with onlyNew, only the
// ones no alert has named. limit nil: all of them.
func Appeals(ctx context.Context, q *pgxpool.Pool, onlyNew bool, limit any) ([]AppealItem, error) {
	rows, err := q.Query(ctx, `SELECT p.event_id, p.phase, e.kind, p.at, a.handle FROM mod_appeals p JOIN mod_events e ON e.id = p.event_id
		LEFT JOIN accounts a ON a.id = e.account_id
		WHERE p.state = 'waiting' AND (NOT $2 OR p.alerted_at IS NULL) ORDER BY p.at, p.event_id LIMIT $1`, limit, onlyNew)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (AppealItem, error) {
		var a AppealItem
		var h *string
		err := row.Scan(&a.Event, &a.Phase, &a.Kind, &a.At, &h)
		a.Handle = handleOrGone(h)
		return a, err
	})
}

func appealLine(a AppealItem, now time.Time) string {
	mark := ""
	if now.Sub(a.At) >= AppealOverdue {
		mark = "  OVERDUE"
	}
	return fmt.Sprintf("  %s  %-7s  waiting %s  %s%s\n", a.Event, a.Kind, Age(now, a.At), a.Handle, mark)
}

// Held is a comment in the held state.
type Held struct {
	ID          ids.ID
	Host        string
	OpenReports int
}

// HeldComments lists the held comments, oldest first.
func HeldComments(ctx context.Context, q *pgxpool.Pool) ([]Held, error) {
	return heldOldest(ctx, q, nil)
}

func heldOldest(ctx context.Context, q *pgxpool.Pool, limit any) ([]Held, error) {
	rows, err := q.Query(ctx, `SELECT c.id, c.host, (SELECT count(*) FROM comment_reports r WHERE r.comment_id = c.id AND r.state = 'open')
		FROM comments c WHERE c.state = 'held' ORDER BY c.created_at LIMIT $1`, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Held, error) {
		var h Held
		err := row.Scan(&h.ID, &h.Host, &h.OpenReports)
		return h, err
	})
}

// Categories names a Messages or comment report's category, in the app's
// words (moderation §3).
var Categories = map[int]string{1: "Child safety", 2: "Threats or self-harm", 3: "Harassment or unwanted sexual content",
	4: "Spam or scam", 5: "Something else"}

// AIReasons names an AI summary report's reason.
var AIReasons = map[int]string{1: "wrong", 2: "offensive", 3: "harmful", 4: "other"}

// Age is a short age: 45m, 3h, 2d.
func Age(now, t time.Time) string {
	d := max(now.Sub(t), 0)
	switch {
	case d < time.Hour:
		return fmt.Sprintf("%dm", int(d/time.Minute))
	case d < 48*time.Hour:
		return fmt.Sprintf("%dh", int(d/time.Hour))
	}
	return fmt.Sprintf("%dd", int(d/(24*time.Hour)))
}

func plural(n int, one, many string) string {
	if n == 1 {
		return "1 " + one
	}
	return fmt.Sprintf("%d %s", n, many)
}

// AlertMessage is the alert email. The subject holds counts only.
func AlertMessage(to string, list []Item, now time.Time, lastToday bool, every time.Duration, appeals ...AppealItem) mail.Message {
	urgent := 0
	for _, it := range list {
		if it.Kind != KindAI && it.Category == 1 {
			urgent++
		}
	}
	var parts []string
	if len(list) > 0 {
		parts = append(parts, plural(len(list), "new report", "new reports"))
	}
	if urgent > 0 {
		parts = append(parts, fmt.Sprintf("%d child safety", urgent))
	}
	if len(appeals) > 0 {
		parts = append(parts, plural(len(appeals), "new appeal", "new appeals"))
	}
	subject := "Plain: " + strings.Join(parts, ", ")
	var b strings.Builder
	if len(list) > 0 {
		fmt.Fprintf(&b, "%s. Plain's terms promise action within 24 hours of each.\n", plural(len(list), "new report", "new reports"))
	}
	fmt.Fprintf(&b, "Run each command inside the service: railway ssh -- <command>\n")
	if len(appeals) > 0 {
		fmt.Fprintf(&b, "\n%s, answered within 14 days (plain-server appeals show <id>, then appeals uphold or reverse):\n",
			plural(len(appeals), "new appeal", "new appeals"))
		for _, a := range appeals {
			b.WriteString(appealLine(a, now))
		}
	}
	for i, it := range list {
		if i == detailMax {
			fmt.Fprintf(&b, "\nAnd %d more, one line each (plain-server reports show <id>):\n", len(list)-detailMax)
		}
		if i >= detailMax {
			fmt.Fprintf(&b, "  %s  %s\n", it.ID, shortLine(it, now))
			continue
		}
		b.WriteString("\n")
		writeItem(&b, it, now)
	}
	if lastToday {
		fmt.Fprintf(&b, "\nThis is today's last alert. Later reports come in tomorrow's first alert and the daily digest; check with plain-server reports summary.\n")
	} else {
		fmt.Fprintf(&b, "\nMore reports in the next %d minutes come together in one mail.\n", int(every/time.Minute))
	}
	return mail.Message{To: to, Subject: subject, Text: b.String()}
}

// shortLine is a report's kind, category or reason, and age.
func shortLine(it Item, now time.Time) string {
	what := Categories[it.Category]
	if it.Kind == KindAI {
		what = it.Feature + " " + AIReasons[it.Reason]
	}
	if it.AutoHeld {
		what += "  (comment held automatically)"
	}
	return fmt.Sprintf("%-7s  %s  %s ago", it.Kind, what, Age(now, it.Received))
}

// writeItem is one report's lines. Every value a person wrote goes
// through devices.Safe, so it stays on one line and cannot pose as a
// command line.
func writeItem(b *strings.Builder, it Item, now time.Time) {
	switch it.Kind {
	case KindMessage:
		fmt.Fprintf(b, "Messages report %s  %s  %s ago\n", it.ID, Categories[it.Category], Age(now, it.Received))
		fmt.Fprintf(b, "  Reported: %s  (%s)\n", strings.Join(it.Reported, " "), plural(it.Items, "item", "items"))
		fmt.Fprintf(b, "  The messages are private and are not in this email: open with reports show.\n")
		fmt.Fprintf(b, "  plain-server reports show %s --kind message\n", it.ID)
		ban := "<@handle>"
		if len(it.Reported) == 1 && strings.HasPrefix(it.Reported[0], "@") {
			ban = it.Reported[0]
		}
		fmt.Fprintf(b, "  plain-server ban %s --rule <1-9> --report %s\n", ban, it.ID)
		fmt.Fprintf(b, "  plain-server reports close %s --kind %s --outcome no_action|banned --note \"<why>\" --rev <n>\n", it.ID, it.Kind) // reports show: rev
	case KindComment:
		state := it.CommentState
		switch {
		case state == "":
			state = "gone"
		case it.AutoHeld:
			state = "held automatically: several people reported it; hidden until you decide"
		}
		fmt.Fprintf(b, "Comment report %s  %s  %s ago\n", it.ID, Categories[it.Category], Age(now, it.Received))
		fmt.Fprintf(b, "  Comment %s on %s by %s  (%s)\n", it.Comment, devices.Safe(it.Host), it.Author, state)
		fmt.Fprintf(b, "  Text: %s\n", devices.Safe(it.Text))
		fmt.Fprintf(b, "  plain-server comments show %s\n", it.Comment)
		author, account := "<@handle>", "none"
		if strings.HasPrefix(it.Author, "@") {
			author, account = it.Author, it.Author
		}
		rev := ""
		if it.CommentState == "held" {
			rev = " --rev <n>" // the hold's decision: comments show --json, event.rev
		}
		fmt.Fprintf(b, "  plain-server comments remove %s --account %s --rule <1-11>%s\n", it.Comment, account, rev)
		if it.CommentState == "held" {
			fmt.Fprintf(b, "  plain-server comments restore %s --account %s --rev <n>\n", it.Comment, account)
		}
		fmt.Fprintf(b, "  plain-server ban %s --rule <1-11> --comment-report %s\n", author, it.ID)
		fmt.Fprintf(b, "  plain-server reports close %s --kind %s --outcome no_action|banned --note \"<why>\" --rev <n>\n", it.ID, it.Kind) // reports show: rev
	case KindAI:
		fmt.Fprintf(b, "AI summary report %s  %s  %s  %s ago\n", it.ID, it.Feature, AIReasons[it.Reason], Age(now, it.Received))
		fmt.Fprintf(b, "  The summary, the page and the search are the reporter's: open with reports show.\n")
		fmt.Fprintf(b, "  plain-server reports show %s --kind ai\n", it.ID)
		fmt.Fprintf(b, "  plain-server reports close %s --kind ai --outcome no_action --note \"<what changes>\" --rev <n>\n", it.ID) // reports show: rev
	}
}

// digestData is what the daily digest says: the first digestLines of each
// list, and the counts, the oldest and the late ones over all of them.
type digestData struct {
	open         []Item
	openTotal    int
	openLate     int
	openOldest   time.Time
	held         []Held
	heldTotal    int
	appeals      []AppealItem
	appealsTotal int
	overdue      int
}

// loadDigest reads the digest's data without loading every case: counts
// and the oldest come from the database, and each list is cut to
// digestLines there.
func loadDigest(ctx context.Context, q *pgxpool.Pool, now time.Time, staleAfter time.Duration) (digestData, error) {
	var d digestData
	var oldest *time.Time
	if err := q.QueryRow(ctx, `SELECT count(*), count(*) FILTER (WHERE t <= $1), min(t) FROM (
			SELECT received_at AS t FROM reports WHERE state = 'open'
			UNION ALL SELECT created_at FROM comment_reports WHERE state = 'open'
			UNION ALL SELECT received_at FROM ai_reports WHERE state = 'open') x`, now.Add(-staleAfter)).
		Scan(&d.openTotal, &d.openLate, &oldest); err != nil {
		return d, err
	}
	if oldest != nil {
		d.openOldest = *oldest
	}
	open, err := openOldest(ctx, q, digestLines)
	if err != nil {
		return d, err
	}
	sort.SliceStable(open, func(i, j int) bool { return open[i].Received.Before(open[j].Received) })
	d.open = open[:min(len(open), digestLines)]
	if err := q.QueryRow(ctx, `SELECT count(*) FROM comments WHERE state = 'held'`).Scan(&d.heldTotal); err != nil {
		return d, err
	}
	if d.held, err = heldOldest(ctx, q, digestLines); err != nil {
		return d, err
	}
	if err := q.QueryRow(ctx, `SELECT count(*), count(*) FILTER (WHERE at <= $1) FROM mod_appeals WHERE state = 'waiting'`,
		now.Add(-AppealOverdue)).Scan(&d.appealsTotal, &d.overdue); err != nil {
		return d, err
	}
	d.appeals, err = Appeals(ctx, q, false, digestLines)
	return d, err
}

// DigestMessage is the daily digest of the lists as given.
func DigestMessage(to string, open []Item, held []Held, now time.Time, staleAfter time.Duration, appeals ...AppealItem) mail.Message {
	d := digestData{open: open, openTotal: len(open), held: held, heldTotal: len(held), appeals: appeals, appealsTotal: len(appeals)}
	for _, it := range open {
		if now.Sub(it.Received) >= staleAfter {
			d.openLate++
		}
		if d.openOldest.IsZero() || it.Received.Before(d.openOldest) {
			d.openOldest = it.Received
		}
	}
	for _, a := range appeals {
		if now.Sub(a.At) >= AppealOverdue {
			d.overdue++
		}
	}
	d.open, d.held, d.appeals = open[:min(len(open), digestLines)], held[:min(len(held), digestLines)], appeals[:min(len(appeals), digestLines)]
	return digestMessage(to, d, now, staleAfter)
}

func digestMessage(to string, d digestData, now time.Time, staleAfter time.Duration) mail.Message {
	var b strings.Builder
	open, held, appeals := d.open, d.held, d.appeals
	late, oldest, overdue := d.openLate, d.openOldest, d.overdue
	subject := "Plain: " + plural(d.openTotal, "open report", "open reports")
	if len(appeals) > 0 {
		subject += ", " + plural(d.appealsTotal, "appeal waiting", "appeals waiting")
	}
	if overdue > 0 {
		subject += fmt.Sprintf(", %d overdue", overdue)
	}
	if late > 0 {
		subject += fmt.Sprintf(", %d past %d hours", late, int(staleAfter/time.Hour))
		fmt.Fprintf(&b, "LATE: %s past %d hours. The 24-hour promise breaks soon; act on them first.\n\n",
			plural(late, "report is", "reports are"), int(staleAfter/time.Hour))
	}
	if d.openTotal > 0 {
		fmt.Fprintf(&b, "%s, oldest %d hours.\n", plural(d.openTotal, "open report", "open reports"), int(now.Sub(oldest)/time.Hour))
		for _, it := range open {
			mark := ""
			if now.Sub(it.Received) >= staleAfter {
				mark = "  LATE"
			}
			fmt.Fprintf(&b, "  %s  %-7s  %s%s\n", it.ID, it.Kind, Age(now, it.Received), mark)
		}
		if d.openTotal > len(open) {
			fmt.Fprintf(&b, "  and %d more: plain-server reports list\n", d.openTotal-len(open))
		}
	} else {
		b.WriteString("No open reports.\n")
	}
	if d.heldTotal > 0 {
		fmt.Fprintf(&b, "\n%s on hold, hidden until you restore or remove:\n", plural(d.heldTotal, "comment", "comments"))
		for _, h := range held {
			fmt.Fprintf(&b, "  %s  %s  %s\n", h.ID, devices.Safe(h.Host), plural(h.OpenReports, "open report", "open reports"))
		}
		if d.heldTotal > len(held) {
			fmt.Fprintf(&b, "  and %d more: plain-server comments held\n", d.heldTotal-len(held))
		}
	}
	if len(appeals) > 0 {
		fmt.Fprintf(&b, "\n%s, oldest %s (answer within 14 days):\n", plural(d.appealsTotal, "appeal waiting", "appeals waiting"), Age(now, appeals[0].At))
		for _, a := range appeals {
			b.WriteString(appealLine(a, now))
		}
		if d.appealsTotal > len(appeals) {
			fmt.Fprintf(&b, "  and %d more: plain-server appeals list\n", d.appealsTotal-len(appeals))
		}
	}
	b.WriteString("\nplain-server reports summary, then reports list and reports show <id>. Run inside the service: railway ssh -- <command>\n")
	return mail.Message{To: to, Subject: subject, Text: b.String()}
}
