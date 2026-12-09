package main

// Mail to the owner (§9.3) through Resend's HTTP API
// (https://resend.com/docs/api-reference/emails/send-email): plain text,
// from team@plainbrowser.com to PLAIN_TEAM_MAIL_TO, one Idempotency-Key per
// mail (Resend keeps it 24 hours).
//
// One allocator for the bot's share of the account's daily mail
// (PLAIN_TEAM_MAIL_DAILY, default 2): the day's first reports go at once
// (all but one of the share), the rest, Monday's roll-up and anything that
// could not be mailed go in one digest at 14:00 UTC. A mail that fails is
// retried with backoff for 3 days, then named, with its text, in the next
// digest; nothing is dropped. The mail never names Abe: it is to him.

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
	mailRetryFor  = 72 * time.Hour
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
		return err
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(res.Body, 4<<10))
	if res.StatusCode/100 != 2 {
		var e struct {
			Name string `json:"name"`
		}
		json.Unmarshal(raw, &e)
		return fmt.Errorf("resend answered %d %s", res.StatusCode, e.Name)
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
	if err := tx.QueryRow(`SELECT count(*) FROM mail WHERE kind = 'report' AND state IN ('ready', 'sent', 'failed') AND created >= ?`,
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

func (t *Team) sentOn(day string) int {
	var n int
	t.db.QueryRow(`SELECT sent FROM mail_days WHERE day = ?`, day).Scan(&n)
	return n
}

// runMail makes the digest when it is due and sends what the day's share
// allows.
func (t *Team) runMail(ctx context.Context, f *Friend) {
	if t.mail == nil {
		return
	}
	if err := t.makeDigest(); err != nil {
		f.saveFailed(fmt.Errorf("digest: %w", err))
		return
	}
	now := t.now()
	day := t.day()
	rows, err := t.db.Query(`SELECT key, kind, subject, body, first_try, tries FROM mail WHERE state = 'ready' AND next_at <= ?
		ORDER BY kind = 'digest' DESC, created LIMIT 5`, now.UnixMilli())
	if err != nil {
		f.logf("mail: %v", err)
		return
	}
	type due struct {
		key, kind, subject, body string
		first                    int64
		tries                    int
	}
	var list []due
	for rows.Next() {
		var d due
		if err := rows.Scan(&d.key, &d.kind, &d.subject, &d.body, &d.first, &d.tries); err == nil {
			list = append(list, d)
		}
	}
	rows.Close()
	for _, d := range list {
		sent := t.sentOn(day)
		reserve := 0
		if d.kind == "report" && t.meta("digest_sent") != day {
			reserve = 1 // keep one for today's digest
		}
		if sent >= t.daily()-reserve {
			return // tomorrow's share
		}
		if d.first == 0 {
			d.first = now.UnixMilli()
			t.db.Exec(`UPDATE mail SET first_try = ? WHERE key = ?`, d.first, d.key)
		}
		err := t.mail.Send(ctx, Mail{Key: d.key, Subject: d.subject, Text: d.body})
		if err == nil {
			if err := t.mailSent(d.key, d.kind, day); err != nil {
				f.saveFailed(fmt.Errorf("mail: %w", err))
				return
			}
			f.logf("mailed %s", d.key)
			continue
		}
		f.failed("mail "+d.key, err)
		if now.Sub(time.UnixMilli(d.first)) >= mailRetryFor {
			if err := t.mailGaveUp(d.key, d.kind, err); err != nil {
				f.saveFailed(fmt.Errorf("mail: %w", err))
			}
			continue
		}
		wait := min(time.Minute*time.Duration(1<<min(d.tries, 9)), 6*time.Hour)
		t.db.Exec(`UPDATE mail SET tries = tries + 1, next_at = ?, note = ? WHERE key = ?`, now.Add(wait).UnixMilli(), clip(err.Error(), 200), d.key)
	}
}

func (t *Team) mailSent(key, kind, day string) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := t.ms()
	if _, err := tx.Exec(`UPDATE mail SET state = 'sent', sent_at = ?, note = '' WHERE key = ?`, now, key); err != nil {
		return err
	}
	if _, err := tx.Exec(`INSERT INTO mail_days (day, sent) VALUES (?, 1) ON CONFLICT (day) DO UPDATE SET sent = sent + 1`, day); err != nil {
		return err
	}
	if kind == "digest" {
		if _, err := tx.Exec(`UPDATE mail SET state = 'sent', sent_at = ? WHERE state = 'digested' AND note = ?`, now, key); err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_sent', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, day); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// mailGaveUp ends a mail's retries: it is listed in the next digest. A
// digest that could not go puts its reports back for the next one.
func (t *Team) mailGaveUp(key, kind string, cause error) error {
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`UPDATE mail SET state = 'failed', listed = 0, note = ? WHERE key = ?`, clip(cause.Error(), 200), key); err != nil {
		return err
	}
	if kind == "digest" {
		if _, err := tx.Exec(`UPDATE mail SET state = 'queued', note = '' WHERE state = 'digested' AND note = ?`, key); err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE mail SET listed = 0 WHERE state = 'failed' AND note LIKE ?`, "listed in "+key+"%"); err != nil {
			return err
		}
		// The digest itself is not listed again: its contents go back.
		if _, err := tx.Exec(`UPDATE mail SET listed = 1 WHERE key = ?`, key); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// makeDigest writes today's digest once it is 14:00 UTC, if there is
// anything to say: the reports waiting, what could not be mailed, and on
// Mondays the week's groups and the reports whose emails passed 90 days.
func (t *Team) makeDigest() error {
	now := t.now().UTC()
	day := now.Format("2006-01-02")
	if now.Hour() < digestHourUTC || t.meta("digest_day") == day {
		return nil
	}
	tx, err := t.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	key := "plain-team-digest-" + day
	var b strings.Builder
	count := 0
	q, err := tx.Query(`SELECT key, body FROM mail WHERE kind = 'report' AND state = 'queued' ORDER BY created`)
	if err != nil {
		return err
	}
	var queued []string
	for q.Next() {
		var k, body string
		if err := q.Scan(&k, &body); err != nil {
			q.Close()
			return err
		}
		queued = append(queued, k)
		fmt.Fprintf(&b, "%s\n\n", body)
		b.WriteString("----\n\n")
		count++
	}
	q.Close()
	q, err = tx.Query(`SELECT key, subject, body FROM mail WHERE state = 'failed' AND listed = 0 ORDER BY created`)
	if err != nil {
		return err
	}
	var failed []string
	var fb strings.Builder
	for q.Next() {
		var k, subject, body string
		if err := q.Scan(&k, &subject, &body); err != nil {
			q.Close()
			return err
		}
		failed = append(failed, k)
		fmt.Fprintf(&fb, "%s\n%s\n----\n\n", subject, body)
	}
	q.Close()
	if len(failed) > 0 {
		b.WriteString("Could not be mailed (tried for 3 days):\n\n")
		b.WriteString(fb.String())
	}
	monday := now.Weekday() == time.Monday
	if monday {
		roll, err := t.rollUp(tx, now)
		if err != nil {
			return err
		}
		b.WriteString(roll)
	}
	if count == 0 && len(failed) == 0 && !monday {
		if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_day', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, day); err != nil {
			return err
		}
		return tx.Commit()
	}
	subject := fmt.Sprintf("Plain bugs: %d waiting, %s", count, day)
	if count == 0 && len(failed) == 0 {
		subject = "Plain bugs: the week, " + day
	}
	if _, err := tx.Exec(`INSERT INTO mail (key, kind, subject, body, state, created) VALUES (?, 'digest', ?, ?, 'ready', ?)
		ON CONFLICT (key) DO NOTHING`, key, subject, b.String(), t.ms()); err != nil {
		return err
	}
	for _, k := range queued {
		if _, err := tx.Exec(`UPDATE mail SET state = 'digested', note = ? WHERE key = ?`, key, k); err != nil {
			return err
		}
	}
	for _, k := range failed {
		if _, err := tx.Exec(`UPDATE mail SET listed = 1, note = ? WHERE key = ?`, "listed in "+key, k); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(`INSERT INTO team_meta (k, v) VALUES ('digest_day', ?) ON CONFLICT (k) DO UPDATE SET v = excluded.v`, day); err != nil {
		return err
	}
	return tx.Commit()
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
