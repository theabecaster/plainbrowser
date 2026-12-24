package auth

import (
	"context"
	"errors"
	"html"
	"log/slog"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/ratelimit"
)

// startFreshMailTries is how often a Start Fresh notice is tried before it is
// dropped; startFreshMailWait the wait after the first failed try, doubled
// after each one (10 min, 20, 40, ... 1280: about 42 hours in all, so a
// day's used-up send budget or a long provider outage still lets it
// through, and nothing is ever retried in a storm).
const (
	startFreshMailTries = 9
	startFreshMailWait  = 10 * time.Minute
)

// SendStartFreshMail is the start_fresh_mail job
// (docs/research/key-recovery-design.md §0.2): one short email to the
// account's address for each Start Fresh, written in the replacing
// transaction. Only an account with an email address that is not a review
// address. It is counted against the whole daily send budget, re-check
// reserve included: it goes to an address the account already proved, as a
// re-check does, so sign-ups that use up their part never silence it. The
// notice is the person's only word that their other devices were signed
// out, so a failed send is never the end of it: each row is claimed for one
// try (its next_at moved past the try, so a restart mid-send tries again
// later rather than never), and deleted only once it is sent or can never
// be. At most 50 a run.
func (s *Service) SendStartFreshMail(ctx context.Context) error {
	now := s.now()
	for range 50 {
		var account ids.ID
		var at time.Time
		var attempts int
		err := s.Pool.QueryRow(ctx, `UPDATE start_fresh_mail
			SET attempts = attempts + 1, next_at = $1::timestamptz + make_interval(secs => $2::float8 * power(2, attempts))
			WHERE (account_id, started_at) = (
				SELECT account_id, started_at FROM start_fresh_mail
				WHERE next_at IS NULL OR next_at <= $1
				ORDER BY started_at LIMIT 1 FOR UPDATE SKIP LOCKED)
			RETURNING account_id, started_at, attempts`, now, startFreshMailWait.Seconds()).Scan(&account, &at, &attempts)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		// A row past its tries (its last failure's delete was lost) goes unsent.
		done := attempts <= startFreshMailTries && s.sendStartFresh(ctx, account, at, now)
		if !done && attempts < startFreshMailTries {
			continue // tried again at next_at
		}
		if !done {
			s.Log.Error("start fresh mail dropped", "tries", min(attempts, startFreshMailTries))
		}
		if _, err := s.Pool.Exec(ctx, `DELETE FROM start_fresh_mail WHERE account_id = $1 AND started_at = $2`, account, at); err != nil {
			return err
		}
	}
	return nil
}

// sendStartFresh sends one notice. True: it is done (sent, or it can never
// be: email is off, no address, a review address, the account gone). False:
// it failed this time (the lookup, the budget, the mail provider) and is
// tried again.
func (s *Service) sendStartFresh(ctx context.Context, account ids.ID, at, now time.Time) bool {
	if !s.EmailEnabled() {
		return true
	}
	var email string
	var handle *string
	err := s.Pool.QueryRow(ctx, `SELECT e.email, a.handle FROM email_identities e JOIN accounts a ON a.id = e.account_id
		WHERE e.account_id = $1 AND NOT e.review`, account).Scan(&email, &handle)
	if errors.Is(err, pgx.ErrNoRows) {
		return true // Sign in with Apple only, a review account, or deleted
	}
	if err != nil {
		s.Log.Error("start fresh mail: lookup", "err", err)
		return false
	}
	if err := ratelimit.Reserve(ctx, s.Pool, now, s.emailSendBudget(true), serviceKey); err != nil {
		s.Log.Error("email budget used", slog.String("kind", "email_budget"), slog.String("for", "start_fresh"))
		return false
	}
	name := ""
	if handle != nil {
		name = *handle
	}
	sendCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	if err := s.mailer().Send(sendCtx, StartFreshMessage(email, name, at, s.Cfg.MailDomain)); err != nil {
		s.Log.Error("start fresh mail not sent", "err", err)
		return false
	}
	return true
}

// StartFreshMessage is the notice of a Start Fresh (key-recovery-design
// §0.2): text only, no link and no button, so it can never be used to lead
// someone to a sign-in page. The HTML part is the code email's paper and
// ink with the same words.
func StartFreshMessage(to, handle string, at time.Time, domain string) mail.Message {
	who := "your account"
	if handle != "" {
		who = "@" + handle
	}
	when := at.UTC().Format("January 2, 2006 at 15:04 UTC")
	// The owner's words (2026-12-10): what happened, then what to do, in order.
	const subject = "Your Plain messages were reset"
	paragraphs := [][]string{
		{"Messages for " + who + " were set up again on a new device on " + when + ". Your earlier messages are not on that device, and your other devices were signed out."},
		{"If this was you, you don't need to do anything."},
		{"If it wasn't you, someone else can read this email account. Do this, in order:",
			"1. Change the password of this email account.",
			"2. Open Plain on your phone, tap Messages and sign in again.",
			"3. Tap Start Fresh, not Use Another Device. That signs the other device out."},
	}
	// The footer names Plain without its domain: mail apps turn a bare
	// domain into a link, and this notice carries none.
	text := ""
	for _, p := range paragraphs {
		text += strings.Join(p, "\n") + "\n\n"
	}
	text += "Plain\n"
	return mail.Message{To: to, Subject: subject, Text: text, HTML: noticeHTML(subject, paragraphs, domain)}
}

// noticeHTML dresses a notice like the code email (emailCodeHTML): paper
// and ink, the mark from the web host, no link. Each paragraph's lines
// after its first (the steps) start on their own line.
func noticeHTML(title string, paragraphs [][]string, domain string) string {
	mark := ""
	if domain != "" {
		host := trimAPI(domain)
		mark = `<tr><td style="padding:0 0 28px 0"><img src="https://` + htmlEscape(host) + `/brand/mark@2x.png" width="44" height="44" alt="Plain" style="display:block;border:0;border-radius:10px"></td></tr>`
	}
	para := func(s, pad string) string {
		return `<tr><td class="pl-soft" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:16px;line-height:24px;color:#4E5D68;padding:` + pad + `">` + htmlEscape(s) + `</td></tr>`
	}
	return `<!doctype html><html lang="en"><head><meta charset="utf-8">` +
		`<meta name="viewport" content="width=device-width,initial-scale=1">` +
		`<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark">` +
		`<title>` + htmlEscape(title) + `</title>` +
		`<style>@media (prefers-color-scheme: dark){` +
		`.pl-bg{background:#0A2133!important}.pl-ink{color:#FFF6E6!important}.pl-soft{color:#C6C3BC!important}.pl-rule{border-color:#2A3F52!important}}` +
		`</style></head>` +
		`<body class="pl-bg" style="margin:0;padding:0;background:#FFF6E6">` +
		`<table role="presentation" class="pl-bg" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#FFF6E6">` +
		`<tr><td align="center" style="padding:40px 24px">` +
		`<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:420px">` +
		mark +
		`<tr><td class="pl-ink" style="font-family:ui-serif,'New York',Georgia,'Times New Roman',serif;font-size:22px;line-height:28px;color:#0A2133;padding:0 0 20px 0">` + htmlEscape(title) + `</td></tr>` +
		noticeBody(paragraphs, para) +
		`<tr><td class="pl-soft pl-rule" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:13px;line-height:20px;color:#4E5D68;border-top:1px solid #E7DCCB;padding:16px 0 0 0">Plain</td></tr>` +
		`</table></td></tr></table></body></html>`
}

// noticeBody renders the paragraphs: the last with the footer's room under it.
func noticeBody(paragraphs [][]string, para func(s, pad string) string) string {
	out := ""
	for i, p := range paragraphs {
		pad := "0 0 12px 0"
		if i == len(paragraphs)-1 {
			pad = "0 0 32px 0"
		}
		if len(p) == 1 {
			out += para(p[0], pad)
			continue
		}
		out += para(p[0], "0 0 8px 0")
		lines := make([]string, 0, len(p)-1)
		for _, l := range p[1:] {
			lines = append(lines, htmlEscape(l))
		}
		out += strings.Replace(para("\x00", pad), "\x00", strings.Join(lines, "<br>"), 1)
	}
	return out
}

func htmlEscape(s string) string { return html.EscapeString(s) }

func trimAPI(domain string) string { return strings.TrimPrefix(domain, "api.") }
