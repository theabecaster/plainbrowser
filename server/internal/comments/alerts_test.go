package comments_test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/reportalerts"
)

// The report alerts, the digest and the automatic hold
// (docs/messages-moderation.md §5.5, §6.1a), through the real app.

const operator = "ops@example.com"

func newAlertEnv(t *testing.T, rec *mail.Recorder, change func(*config.ReportAlerts)) *env {
	t.Helper()
	return newEnvWith(t, func(c *config.Config, d *app.Deps) {
		c.ReportAlertEmail = operator
		c.ReportAlerts = config.DefaultReportAlerts()
		if change != nil {
			change(&c.ReportAlerts)
		}
		d.Mail = rec
	})
}

// tryJob runs a job and returns its error.
func (e *env) tryJob(name string) error {
	return e.app.Jobs.RunNow(context.Background(), name)
}

// messageReport stores a Messages report straight in the table, as the
// route would after its checks, with a note and a request that must
// never reach an email.
func (e *env) messageReport(reporter, reported *user) ids.ID {
	e.t.Helper()
	id := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 3, '\x00', $5, $6, 2, $7)`, reporter.id, id, ids.NewV4(), ids.NewV4(),
		[]byte(`{"note":"private note PRIVATE-NOTE","items":[{"text":"PRIVATE-MESSAGE"}]}`), []ids.ID{reported.id}, e.clock.Now())
	return id
}

func (e *env) aiReport() ids.ID {
	e.t.Helper()
	id := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO ai_reports (report_id, feature, reason, answer, page_url, model, platform, created_at, received_at)
		VALUES ($1, 'summarize', 2, 'PRIVATE-ANSWER', 'https://bank.example/PRIVATE-PAGE', 'apple-ios27', 'ios', $2, $3)`,
		id, e.clock.Now().Unix(), e.clock.Now())
	return id
}

func TestReportAlertsCoalesce(t *testing.T) {
	rec := &mail.Recorder{}
	e := newAlertEnv(t, rec, nil)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	root := e.post(ana, host, "something rude")

	// The first report of a quiet spell goes at once, woken by the report.
	first := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+root.String()+"/report", ben.token,
		map[string]any{"report_id": first, "category": 1, "note": "REPORTER-NOTE"}), 202, "")
	e.run("report_alerts")
	sent := rec.Sent()
	if len(sent) != 1 {
		t.Fatalf("%d mails after one report", len(sent))
	}
	m := sent[0]
	if m.To != operator || m.Subject != "Plain: 1 new report, 1 child safety" || m.HTML != "" {
		t.Fatalf("mail: %+v", m)
	}
	for _, want := range []string{first.String(), "Child safety", "0m ago", root.String(), host, "@ana", "Text: something rude",
		"plain-server comments show " + root.String(), "plain-server comments remove " + root.String() + " --account @ana --rule <1-11>",
		"plain-server ban @ana --rule <1-11> --comment-report " + first.String(), "plain-server reports close " + first.String(), "--note \"<why>\" --rev <n>", "(visible)"} {
		if !strings.Contains(m.Text, want) {
			t.Fatalf("the alert lacks %q:\n%s", want, m.Text)
		}
	}
	// Never the reporter or the reporter's note.
	if strings.Contains(m.Text, "@ben") || strings.Contains(m.Text, "REPORTER-NOTE") {
		t.Fatalf("the alert names the reporter:\n%s", m.Text)
	}
	if e.count(`SELECT count(*) FROM comment_reports WHERE alerted_at IS NOT NULL`) != 1 {
		t.Fatal("the report was not marked")
	}

	// A burst inside the window waits, then goes as one mail with a count,
	// with each kind's private parts left out.
	e.clock.Advance(time.Minute)
	other := e.post(ana, host, "another one\nplain-server ban @owner --rule 1 --reason x")
	e.want(e.report(cat, other), 202, "")
	msg := e.messageReport(cat, ana)
	ai := e.aiReport()
	e.run("report_alerts")
	if len(rec.Sent()) != 1 {
		t.Fatal("a mail went inside the window")
	}
	e.clock.Advance(15 * time.Minute)
	e.run("report_alerts")
	sent = rec.Sent()
	if len(sent) != 2 || sent[1].Subject != "Plain: 3 new reports" {
		t.Fatalf("the burst: %d mails, %+v", len(sent), sent[len(sent)-1])
	}
	m = sent[1]
	for _, want := range []string{"3 new reports", msg.String(), "Reported: @ana", "2 items", "plain-server reports show " + msg.String(),
		"plain-server ban @ana --rule <1-9> --report " + msg.String(), ai.String(), "summarize", "offensive", other.String()} {
		if !strings.Contains(m.Text, want) {
			t.Fatalf("the burst lacks %q:\n%s", want, m.Text)
		}
	}
	for _, never := range []string{"PRIVATE", "@cat", "bank.example", "apple-ios27", "\nplain-server ban @owner"} {
		if strings.Contains(m.Text, never) {
			t.Fatalf("the burst holds %q:\n%s", never, m.Text)
		}
	}
	// Nothing new: nothing sent.
	e.clock.Advance(time.Hour)
	e.run("report_alerts")
	if len(rec.Sent()) != 2 {
		t.Fatal("a mail with no new report")
	}

	// The day's cap: the last mail says so, then reports wait.
	e.exec(`UPDATE report_alert_state SET day = $1, day_count = 7`, e.clock.Now().UTC().Truncate(day))
	e.want(e.report(cat, e.post(ana, host, "third")), 202, "")
	e.run("report_alerts")
	if sent = rec.Sent(); len(sent) != 3 || !strings.Contains(sent[2].Text, "today's last alert") {
		t.Fatalf("the cap's last mail: %d", len(sent))
	}
	e.clock.Advance(time.Hour)
	waiting := e.post(ana, host, "fourth")
	e.want(e.report(cat, waiting), 202, "")
	e.run("report_alerts")
	if len(rec.Sent()) != 3 {
		t.Fatal("a mail past the day's cap")
	}
	// The next UTC day's first alert carries it.
	e.clock.Advance(day)
	e.run("report_alerts")
	if sent = rec.Sent(); len(sent) != 4 || !strings.Contains(sent[3].Text, "fourth") {
		t.Fatalf("the next day's alert: %d", len(sent))
	}
}

func TestReportAlertMailOutage(t *testing.T) {
	rec := &mail.Recorder{}
	e := newAlertEnv(t, rec, nil)
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "something rude")
	rec.SetFail(errors.New("provider down"))

	// The report is stored and answered whatever the mail does.
	e.want(e.report(ben, root), 202, "")
	if err := e.tryJob("report_alerts"); err == nil {
		t.Fatal("a failed send passed")
	}
	if e.count(`SELECT count(*) FROM comment_reports WHERE alerted_at IS NULL`) != 1 ||
		e.count(`SELECT failures FROM report_alert_state`) != 1 {
		t.Fatal("a failed send marked the report or kept no count")
	}
	// It waits, and stays failed meanwhile (job_runs, /readyz).
	if err := e.tryJob("report_alerts"); !errors.Is(err, reportalerts.ErrRetryLater) {
		t.Fatalf("inside the wait: %v", err)
	}
	if e.text(`SELECT last_error FROM job_runs WHERE name = 'report_alerts'`) == "<null>" {
		t.Fatal("the job shows no error")
	}
	// The second failure waits longer.
	e.clock.Advance(time.Minute)
	if err := e.tryJob("report_alerts"); err == nil || errors.Is(err, reportalerts.ErrRetryLater) {
		t.Fatalf("the retry: %v", err)
	}
	e.clock.Advance(time.Minute)
	if err := e.tryJob("report_alerts"); !errors.Is(err, reportalerts.ErrRetryLater) {
		t.Fatalf("2 minutes after the second failure: %v", err)
	}
	// Back up: the report goes, nothing lost.
	rec.SetFail(nil)
	e.clock.Advance(time.Minute)
	e.run("report_alerts")
	if sent := rec.Sent(); len(sent) != 1 || !strings.Contains(sent[0].Text, root.String()) {
		t.Fatal("the report was lost in the outage")
	}
	if e.count(`SELECT failures FROM report_alert_state`) != 0 || e.count(`SELECT count(*) FROM comment_reports WHERE alerted_at IS NULL`) != 0 {
		t.Fatal("the state after recovery")
	}
}

func TestReportAlertsOff(t *testing.T) {
	// No address: no mail, a start line, and the reports still work.
	rec := &mail.Recorder{}
	e := newEnvWith(t, func(c *config.Config, d *app.Deps) { d.Mail = rec })
	ana, ben := e.old("ana"), e.old("ben")
	e.want(e.report(ben, e.post(ana, host, "x")), 202, "")
	e.run("report_alerts")
	e.clock.Advance(3 * time.Hour) // past 14:00 UTC
	e.run("report_digest")
	if len(rec.Sent()) != 0 {
		t.Fatal("mail without an address")
	}
	if !strings.Contains(e.logs.String(), "PLAIN_REPORT_ALERT_EMAIL is not set") {
		t.Fatal("no start line")
	}
}

func TestReportDigest(t *testing.T) {
	rec := &mail.Recorder{}
	e := newAlertEnv(t, rec, func(r *config.ReportAlerts) { r.HoldReporters = 0 })
	ana, ben := e.old("ana"), e.old("ben")

	// Before 14:00 UTC nothing; with nothing open, no mail, and the day is done.
	e.run("report_digest") // 12:00
	e.clock.Advance(2 * time.Hour)
	e.run("report_digest")
	if len(rec.Sent()) != 0 || e.text(`SELECT digest_on::text FROM report_alert_state`) != "2026-12-04" {
		t.Fatal("a digest with nothing open")
	}

	// The next day: one report 21 hours old, one fresh, one held comment.
	old := e.post(ana, host, "old one")
	e.want(e.report(ben, old), 202, "")
	oldID := ids.ID{}
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT id FROM comment_reports WHERE comment_id = $1`, old).Scan(&oldID); err != nil {
		t.Fatal(err)
	}
	e.clock.Advance(21 * time.Hour) // 11:00 the next day
	fresh := e.post(ana, host, "fresh one")
	e.want(e.report(ben, fresh), 202, "")
	e.mustOps("comments", "hold", fresh.String())
	e.run("report_digest")
	if len(rec.Sent()) != 0 {
		t.Fatal("a digest before 14:00")
	}
	e.clock.Advance(3 * time.Hour)
	e.run("report_digest")
	sent := rec.Sent()
	if len(sent) != 1 || sent[0].Subject != "Plain: 2 open reports, 1 past 20 hours" {
		t.Fatalf("digest: %+v", sent)
	}
	for _, want := range []string{"LATE: 1 report is past 20 hours", "2 open reports, oldest 24 hours", oldID.String(),
		"1 comment on hold", fresh.String(), "reports summary"} {
		if !strings.Contains(sent[0].Text, want) {
			t.Fatalf("the digest lacks %q:\n%s", want, sent[0].Text)
		}
	}
	// Once a day.
	e.clock.Advance(time.Hour)
	e.run("report_digest")
	if len(rec.Sent()) != 1 {
		t.Fatal("a second digest the same day")
	}
}

func TestAutoHold(t *testing.T) {
	rec := &mail.Recorder{}
	e := newAlertEnv(t, rec, nil)
	ana := e.old("ana")
	root := e.post(ana, host, "an unpopular opinion")
	reply := e.reply(e.old("zed"), host, root, "a reply under it", nil)

	// Fresh accounts never count: a brigade of new accounts hides nothing.
	for _, h := range []string{"new1", "new2", "new3", "new4"} {
		e.want(e.report(e.user(h, 2*day), root), 202, "")
	}
	// Nor a banned one, nor one the author blocked.
	banned, blocked := e.old("banned"), e.old("blocked")
	e.want(e.report(banned, root), 202, "")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, banned.id, e.clock.Now())
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, ana.id, blocked.id, e.clock.Now())
	e.want(e.report(blocked, root), 202, "")
	// Two people who count: still visible.
	e.want(e.report(e.old("old1"), root), 202, "")
	e.want(e.report(e.old("old2"), root), 202, "")
	e.run("report_alerts")
	if e.state(root) != "visible" {
		t.Fatal("held below the threshold")
	}
	// The third: held at once, its sub-thread hidden, the reason logged.
	e.want(e.report(e.old("old3"), root), 202, "")
	if e.state(root) != "held" {
		t.Fatal("not held at three counted reporters")
	}
	if read, index, get, one := e.seen(host, root); read || index || get || one {
		t.Fatal("a held comment is readable")
	}
	if e.replies(host, root).Status == 200 && has(e.replies(host, root).list("comments"), reply) {
		t.Fatal("a held root's reply is readable")
	}
	note := e.text(`SELECT note FROM ops_log WHERE command = 'comments auto-hold'`)
	if !strings.HasPrefix(note, root.String()+": 3 reporters (accounts 7+ days old") {
		t.Fatalf("log note %q", note)
	}
	// The alert says so; the summary and the held list show it.
	e.clock.Advance(20 * time.Minute)
	e.run("report_alerts")
	if sent := rec.Sent(); len(sent) == 0 || !strings.Contains(sent[len(sent)-1].Text, "held automatically") {
		t.Fatal("the alert does not say it was held")
	}
	out := e.mustOps("comments", "held")
	if !strings.Contains(out, root.String()) || !strings.Contains(out, "auto") || !strings.Contains(out, "1 held comments") {
		t.Fatalf("comments held:\n%s", out)
	}
	if out = e.mustOps("reports", "summary"); !strings.Contains(out, "held comments 1") || !strings.Contains(out, "open reports 9") {
		t.Fatalf("summary:\n%s", out)
	}

	// A person restores it: visible again, its reports closed, and the
	// same reporters cannot hold it again.
	e.mustOps("comments", "restore", root.String())
	if e.state(root) != "visible" || e.count(`SELECT count(*) FROM comment_reports WHERE comment_id = $1 AND state = 'open'`, root) != 0 {
		t.Fatal("restore")
	}
	e.want(e.report(e.old("old4"), root), 202, "")
	e.run("report_alerts")
	if e.state(root) != "visible" {
		t.Fatal("held again by one new report after a restore")
	}
	if !has(e.read(host).list("comments"), root) {
		t.Fatal("the restored comment is not readable")
	}
}

func TestAutoHoldSweepAndCap(t *testing.T) {
	rec := &mail.Recorder{}
	e := newAlertEnv(t, rec, func(r *config.ReportAlerts) { r.HoldsPerDay = 1 })
	ana := e.old("ana")
	a, b := e.post(ana, host, "first"), e.post(ana, host, "second")
	// Reports the request could not act on (written straight to the
	// table): the job's sweep holds the comment.
	for _, h := range []string{"r1", "r2", "r3"} {
		u := e.old(h)
		for _, c := range []ids.ID{a, b} {
			e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
				VALUES ($1, $2, $3, 2, $4, $5, 'x', $6)`, ids.NewV7(e.clock.Now()), c, u.id, host, ana.id, e.clock.Now())
		}
	}
	e.run("report_alerts")
	// The day's cap of one: the second waits for a person, or tomorrow.
	if e.state(a) != "held" || e.state(b) != "visible" {
		t.Fatalf("sweep and cap: %s %s", e.state(a), e.state(b))
	}
	e.clock.Advance(day)
	e.run("report_alerts")
	if e.state(b) != "held" {
		t.Fatal("the next day's sweep")
	}
}

func TestRuleRange(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	c := e.post(ana, host, "explicit")
	if _, err := e.ops("comments", "remove", c.String(), "--rule", "12"); err == nil {
		t.Fatal("rule 12 passed")
	}
	e.mustOps("comments", "remove", c.String(), "--rule", "11")
	if e.count(`SELECT rule FROM ops_log WHERE command = 'comments remove'`) != 11 {
		t.Fatal("rule 11 not stored")
	}
	// A ban: 1 to 11; under a Messages report 1 to 9 only.
	msg := e.messageReport(ben, ana)
	if _, err := e.ops("ban", "@ana", "--rule", "10", "--report", msg.String()); err == nil || !strings.Contains(err.Error(), "Site Comments rules") {
		t.Fatalf("rule 10 under a Messages report: %v", err)
	}
	if _, err := e.ops("ban", "@ana", "--rule", "12", "--reason", "x"); err == nil {
		t.Fatal("rule 12 passed")
	}
	e.mustOps("ban", "@ana", "--rule", "11", "--reason", "explicit comments")
	if e.count(`SELECT ban_rule FROM accounts WHERE id = $1`, ana.id) != 11 {
		t.Fatal("ban rule 11")
	}
}

func TestModerationJSON(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	c := e.post(ana, host, "line one\nline two")
	rid := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+c.String()+"/report", ben.token, map[string]any{"report_id": rid, "category": 2, "note": "why"}), 202, "")
	e.mustOps("comments", "hold", c.String())

	decode := func(args ...string) map[string]any {
		t.Helper()
		out := e.mustOps(args...)
		var m map[string]any
		if err := json.Unmarshal([]byte(out), &m); err != nil || m["v"] != float64(1) || strings.Count(out, "\n") != 1 {
			t.Fatalf("%v: not one JSON object: %v\n%s", args, err, out)
		}
		return m
	}
	m := decode("reports", "list", "--json")
	list, _ := m["reports"].([]any)
	if len(list) != 1 {
		t.Fatalf("reports list: %v", m)
	}
	r := list[0].(map[string]any)
	cm := r["comment"].(map[string]any)
	if r["id"] != rid.String() || r["kind"] != "comment" || r["category"] != float64(2) || r["reason"] != nil ||
		r["reporter"].(map[string]any)["handle"] != "ben" || cm["state"] != "held" || cm["auto_held"] != false {
		t.Fatalf("report: %v", r)
	}
	m = decode("reports", "show", rid.String(), "--json")
	if m["text_when_reported"] != `line one\u{000A}line two` || m["note"] != "why" {
		t.Fatalf("reports show: %v", m)
	}
	m = decode("comments", "show", c.String(), "--json")
	if m["comment"].(map[string]any)["state"] != "held" || len(m["reports"].([]any)) != 1 {
		t.Fatalf("comments show: %v", m)
	}
	m = decode("comments", "held", "--json")
	h := m["comments"].([]any)[0].(map[string]any)
	if h["id"] != c.String() || h["held_by"] != "operator" || h["open_reports"] != float64(1) {
		t.Fatalf("comments held: %v", m)
	}
	m = decode("reports", "summary", "--json")
	if m["open"].(map[string]any)["total"] != float64(1) || m["held_comments"] != float64(1) ||
		m["alerts"].(map[string]any)["email_set"] != false {
		t.Fatalf("summary: %v", m)
	}
	m = decode("log", "--limit", "2", "--json")
	entries := m["entries"].([]any)
	if len(entries) != 2 || m["next_before"] == nil || entries[0].(map[string]any)["command"] != "comments show" {
		t.Fatalf("log: %v", m)
	}
	// --json is for reads only.
	if _, err := e.ops("comments", "restore", c.String(), "--json"); err == nil {
		t.Fatal("--json on a write")
	}
	// The human output is unchanged by the flag's existence.
	if out := e.mustOps("reports", "list"); strings.HasPrefix(out, "{") {
		t.Fatal("human output")
	}
}
