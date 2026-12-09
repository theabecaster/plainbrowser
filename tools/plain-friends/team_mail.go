package main

// Mail to the owner (§9.3) through Resend's HTTP API
// (https://resend.com/docs/api-reference/emails/send-email): plain text,
// from team@plainbrowser.com to PLAIN_TEAM_MAIL_TO, one Idempotency-Key per
// mail (Resend keeps it 24 hours).
//
// One allocator for the bot's share of the account's daily mail
// (PLAIN_TEAM_MAIL_DAILY, default 2): the day's first reports go at once
// (all but one of the share), the rest, Monday's roll-up and anything that
// could not be mailed go in one digest at 14:00 UTC. Sending, attempts and
// their limits: team_mailsend.go. The mail never names Abe: it is to him.

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode"
)

// MailConfig is the mail settings (host variables).
type MailConfig struct {
	Key      string // PLAIN_TEAM_MAIL_KEY, a sending-only Resend key
	To       string // PLAIN_TEAM_MAIL_TO, never in the repository
	From     string
	Daily    int    // PLAIN_TEAM_MAIL_DAILY
	Endpoint string // tests
}

const (
	mailFrom      = "Plain Team <team@plainbrowser.com>"
	digestHourUTC = 14
	mailRetryFor  = 72 * time.Hour // refused attempts only
	mailKeyLife   = 23 * time.Hour // inside Resend's 24 hours
)

// Mail is one message.
type Mail struct {
	Key, Subject, Text string
}

// Mailer sends one mail.
type Mailer interface {
	Send(ctx context.Context, m Mail) error
}

// resend is the Resend sender.
type resend struct {
	cfg MailConfig
	hc  *http.Client
}

func newResend(cfg MailConfig) *resend {
	if cfg.Endpoint == "" {
		cfg.Endpoint = "https://api.resend.com/emails"
	}
	if cfg.From == "" {
		cfg.From = mailFrom
	}
	return &resend{cfg: cfg, hc: &http.Client{Timeout: 20 * time.Second}}
}

func (r *resend) Send(ctx context.Context, m Mail) error {
	body, err := json.Marshal(map[string]any{"from": r.cfg.From, "to": []string{r.cfg.To}, "subject": m.Subject, "text": m.Text})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, r.cfg.Endpoint, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+r.cfg.Key)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", m.Key)
	res, err := r.hc.Do(req)
	if err != nil {
		return &mailError{ambiguous: true} // the request may have reached Resend
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(res.Body, 4<<10))
	if res.StatusCode/100 != 2 {
		var e struct {
			Name string `json:"name"`
		}
		json.Unmarshal(raw, &e)
		me := &mailError{status: res.StatusCode, name: oneLine(e.Name, 60)}
		switch {
		case res.StatusCode >= 500:
			me.ambiguous = true
		case res.StatusCode == 409 && e.Name == "invalid_idempotent_request":
			me.sent = true // the key went with an earlier body; ours never change, so it went
		case res.StatusCode == 409:
			me.ambiguous = true // concurrent_idempotent_requests: another try is running
		}
		return me
	}
	return nil
}

// mailSubject is "Plain bug: <subject>" with line breaks and controls out.
func mailSubject(r Report) string {
	if r.Legacy {
		return "Plain: " + legacySubject
	}
	return "Plain bug: " + oneLine(r.Subject, 120)
}

func oneLine(s string, n int) string {
	s = strings.Map(func(c rune) rune {
		if c == '\n' || c == '\r' || c == '\t' || c == 0x2028 || c == 0x2029 {
			return ' '
		}
		if unicode.IsControl(c) || unicode.Is(unicode.Cf, c) {
			return -1
		}
		return c
	}, s)
	return clip(strings.Join(strings.Fields(s), " "), n)
}

// mailText is a report's mail body: the person's words verbatim, the
// version line the card showed, the report number, and where to reply.
func mailText(r Report) string {
	var b strings.Builder
	b.WriteString(r.Words)
	b.WriteString("\n\n")
	if r.Legacy {
		b.WriteString("Sent as a plain message from an older version of Plain.\n")
	} else {
		fmt.Fprintf(&b, "Plain %s (%d) · iOS %s · %s · %s\n", r.Version, r.Build, r.IOS, r.DeviceClass, r.Lang)
		b.WriteString("Subject: " + oneLine(r.Subject, 120) + "\n")
	}
	fmt.Fprintf(&b, "Report %d\nReply in plain-mod, Feedback, %d\n", r.Num, r.Num)
	return b.String()
}

func dayStart(t time.Time) time.Time {
	u := t.UTC()
	return time.Date(u.Year(), u.Month(), u.Day(), 0, 0, 0, 0, time.UTC)
}

func (t *Team) daily() int {
	if t.cfg.Mail.Daily > 0 {
		return t.cfg.Mail.Daily
	}
	return 2
}

// queueReportMail writes a report's mail in the report's transaction:
// ready (at once) while the day's immediate share lasts, else queued for
// the digest.
func (t *Team) queueReportMail(tx *sql.Tx, r Report) error {
	var at int
	if err := tx.QueryRow(`SELECT count(*) FROM mail WHERE kind = 'report' AND state IN ('ready', 'sending', 'sent', 'failed', 'unknown') AND created >= ?`,
		dayStart(t.now()).UnixMilli()).Scan(&at); err != nil {
		return err
	}
	state := "queued"
	if at < t.daily()-1 {
		state = "ready"
	}
	_, err := tx.Exec(`INSERT INTO mail (key, kind, report_num, account, subject, body, state, created) VALUES (?, 'report', ?, ?, ?, ?, ?, ?)`,
		fmt.Sprintf("plain-team-report-%d-%s", r.Num, r.ID), r.Num, r.Account.String(), mailSubject(r), mailText(r), state, t.ms())
	return err
}

// rollUp is Monday's part of the digest: the week's groups (confirmed and
// suggested) by count, and the report numbers whose emails passed 90 days.
func (t *Team) rollUp(tx *sql.Tx, now time.Time) (string, error) {
	var b strings.Builder
	week := now.Add(-7 * 24 * time.Hour).UnixMilli()
	rows, err := tx.Query(`SELECT `+reportCols+` FROM reports WHERE created >= ? ORDER BY num`, week)
	if err != nil {
		return "", err
	}
	var rs []Report
	for rows.Next() {
		r, err := scanReport(rows)
		if err != nil {
			rows.Close()
			return "", err
		}
		rs = append(rs, r)
	}
	rows.Close()
	fmt.Fprintf(&b, "This week: %d reports.\n", len(rs))
	groups := map[int64][]int64{}
	for _, r := range rs {
		if r.Group != 0 {
			groups[r.Group] = append(groups[r.Group], r.Num)
		}
	}
	for g, nums := range groups {
		fmt.Fprintf(&b, "Group %d: %d reports (%s)\n", g, len(nums), joinNums(nums))
	}
	for _, s := range suggestGroups(rs) {
		fmt.Fprintf(&b, "Suggested group: %d reports (%s)\n", len(s), joinNums(s))
	}
	old, err := tx.Query(`SELECT DISTINCT report_num FROM mail WHERE kind = 'report' AND state = 'sent' AND sent_at < ? AND sent_at >= ?
		ORDER BY report_num`, now.Add(-90*24*time.Hour).UnixMilli(), now.Add(-97*24*time.Hour).UnixMilli())
	if err != nil {
		return "", err
	}
	var nums []int64
	for old.Next() {
		var n int64
		if old.Scan(&n) == nil {
			nums = append(nums, n)
		}
	}
	old.Close()
	if len(nums) > 0 {
		fmt.Fprintf(&b, "Report emails past 90 days, to delete: %s\n", joinNums(nums))
	}
	return b.String() + "\n", nil
}

func joinNums(n []int64) string {
	s := make([]string, len(n))
	for i, v := range n {
		s[i] = fmt.Sprint(v)
	}
	return strings.Join(s, ", ")
}
