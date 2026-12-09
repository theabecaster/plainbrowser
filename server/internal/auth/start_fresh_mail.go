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

// startFreshClaim is how long a claimed row waits before another run may
// take it again (a run that died mid-send).
const startFreshClaim = 10 * time.Minute

// SendStartFreshMail is the start_fresh_mail job
// (docs/research/key-recovery-design.md §0.2): one short email to the
// account's address for each Start Fresh, written in the replacing
// transaction. Only an account with an email address that is not a review
// address; counted against the daily send budget (the part new addresses
// may use, so sign-in codes keep the re-check reserve). Each row is sent at
// most once and deleted whatever the outcome: the notice is best effort.
func (s *Service) SendStartFreshMail(ctx context.Context) error {
	now := s.now()
	rows, err := s.Pool.Query(ctx, `UPDATE start_fresh_mail SET claimed_at = $1
		WHERE (account_id, started_at) IN (
			SELECT account_id, started_at FROM start_fresh_mail
			WHERE claimed_at IS NULL OR claimed_at < $2
			ORDER BY started_at LIMIT 50 FOR UPDATE SKIP LOCKED)
		RETURNING account_id, started_at`, now, now.Add(-startFreshClaim))
	if err != nil {
		return err
	}
	type due struct {
		account ids.ID
		at      time.Time
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (due, error) {
		var d due
		return d, r.Scan(&d.account, &d.at)
	})
	if err != nil {
		return err
	}
	for _, d := range list {
		s.sendStartFresh(ctx, d.account, d.at, now)
		if _, err := s.Pool.Exec(ctx, `DELETE FROM start_fresh_mail WHERE account_id = $1 AND started_at = $2`, d.account, d.at); err != nil {
			return err
		}
	}
	return nil
}

func (s *Service) sendStartFresh(ctx context.Context, account ids.ID, at, now time.Time) {
	if !s.EmailEnabled() {
		return
	}
	var email string
	var handle *string
	err := s.Pool.QueryRow(ctx, `SELECT e.email, a.handle FROM email_identities e JOIN accounts a ON a.id = e.account_id
		WHERE e.account_id = $1 AND NOT e.review`, account).Scan(&email, &handle)
	if errors.Is(err, pgx.ErrNoRows) {
		return // Sign in with Apple only, a review account, or deleted
	}
	if err != nil {
		s.Log.Error("start fresh mail: lookup", "err", err)
		return
	}
	if err := ratelimit.Reserve(ctx, s.Pool, now, s.emailSendBudget(false), serviceKey); err != nil {
		s.Log.Error("email budget used", slog.String("kind", "email_budget"), slog.String("for", "start_fresh"))
		return
	}
	name := ""
	if handle != nil {
		name = *handle
	}
	sendCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	if err := s.mailer().Send(sendCtx, StartFreshMessage(email, name, at, s.Cfg.MailDomain)); err != nil {
		s.Log.Error("start fresh mail not sent", "err", err)
	}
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
	first := "Messages for " + who + " started fresh on a new device on " + when + ". Your other devices were signed out of Messages."
	second := "If this wasn't you, secure this email account first, then open Plain and sign in again."
	text := first + "\n\n" + second + "\n\nPlain · plainbrowser.com\n"
	return mail.Message{To: to, Subject: "Messages started fresh on a new device", Text: text,
		HTML: noticeHTML("Messages started fresh on a new device", first, second, domain)}
}

// noticeHTML dresses a two-paragraph notice like the code email
// (emailCodeHTML): paper and ink, the mark from the web host, no link.
func noticeHTML(title, first, second, domain string) string {
	mark := ""
	if domain != "" {
		host := trimAPI(domain)
		mark = `<tr><td style="padding:0 0 28px 0"><img src="https://` + host + `/brand/mark@2x.png" width="44" height="44" alt="Plain" style="display:block;border:0;border-radius:10px"></td></tr>`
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
		para(first, "0 0 12px 0") + para(second, "0 0 32px 0") +
		`<tr><td class="pl-soft pl-rule" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:13px;line-height:20px;color:#4E5D68;border-top:1px solid #E7DCCB;padding:16px 0 0 0">Plain &#183; plainbrowser.com</td></tr>` +
		`</table></td></tr></table></body></html>`
}

func htmlEscape(s string) string { return html.EscapeString(s) }

func trimAPI(domain string) string { return strings.TrimPrefix(domain, "api.") }
