package auth

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/ratelimit"
)

// Email sign-in (docs/messages-auth.md §4A; owner, 2026-12-05): a 6-digit
// code sent to an address signs in, or makes the account when the address
// has none. No password. The address is stored normalized, only to sign
// in; the code only as a keyed hash.

const (
	emailCodeLife     = 10 * time.Minute
	emailCodeAttempts = 5
	emailResendAfter  = 30 * time.Second
	emailMaxLen       = 254
)

// The email limits (M21). Each per-address rule is kept per purpose, so
// sign-ins someone else starts for an address never use up, replace or
// lock out its Delete Account code. A send is counted only when a code is
// really sent: a start refused by the 30-second wait counts nothing.
//
// Every send's allowances are reserved atomically before the code goes out
// and given back when it does not (review N18): a source has 5 sends an
// hour and 10 a day, so no one source can use up the service's budget, and
// the last emailRecheckReserve sends of the day are kept for re-checks
// (reauth for Delete Account, and a sign-in to an address that already has
// an account: "Sign in again", a new phone).
var (
	limEmailStartAddr = ratelimit.Rule{Bucket: "email_start_addr", Limit: 5, Window: time.Hour}
	limEmailDayAddr   = ratelimit.Rule{Bucket: "email_day_addr", Limit: 10, Window: 24 * time.Hour}
	limEmailStartTo   = ratelimit.Rule{Bucket: "email_start_to", Limit: 5, Window: time.Hour}
	limEmailDayTo     = ratelimit.Rule{Bucket: "email_day_to", Limit: 10, Window: 24 * time.Hour}
	// Wrong codes, per address, purpose and source: a stranger's guesses
	// never lock the owner out. Guessing stays bounded by the 5 tries of
	// each code and the sends above (at most 50 tries a day in 10^6).
	limEmailFailTo = ratelimit.Rule{Bucket: "email_fail_to", Limit: 15, Window: time.Hour}

	errEmailInvalid     = httpx.E(http.StatusBadRequest, "email_invalid", "email_invalid")
	errEmailCodeWrong   = e401("email_code_wrong")
	errEmailCodeExpired = e401("email_code_expired")
	errEmailNoMethod    = e403("email_no_method")
	errEmailUnavailable = httpx.E(http.StatusServiceUnavailable, "email_unavailable", "email_unavailable")
	errEmailSendFailed  = httpx.E(http.StatusBadGateway, "email_send_failed", "email_send_failed")
)

// devEmailCodes holds the last code sent to each address, for POST
// /v1/dev/email-code. Filled only while the dev route is enabled.
type devEmailCodes struct {
	mu    sync.Mutex
	codes map[string]string
}

func (d *devEmailCodes) put(email, code string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.codes == nil {
		d.codes = map[string]string{}
	}
	d.codes[email] = code
}

func (d *devEmailCodes) get(email string) (string, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	c, ok := d.codes[email]
	return c, ok
}

// NormalizeEmail trims and lowercases an address and checks its shape:
// one '@', a local part, a domain with a dot and no empty label, no
// spaces or control characters, at most 254 bytes. It does not rewrite
// provider-specific forms (dots, +tags): the address is what was typed.
func NormalizeEmail(raw string) (string, bool) {
	e := strings.ToLower(strings.TrimSpace(raw))
	if len(e) == 0 || len(e) > emailMaxLen || !utf8.ValidString(e) {
		return "", false
	}
	for _, r := range e {
		if r <= ' ' || r == 0x7f || r == '<' || r == '>' || r == ',' || r == ';' || r == '"' || r == '\\' {
			return "", false
		}
	}
	at := strings.IndexByte(e, '@')
	if at <= 0 || at != strings.LastIndexByte(e, '@') {
		return "", false
	}
	domain := e[at+1:]
	if !strings.Contains(domain, ".") || strings.HasPrefix(domain, ".") || strings.HasSuffix(domain, ".") || strings.Contains(domain, "..") {
		return "", false
	}
	return e, true
}

func (s *Service) emailKey(email string) []byte {
	m := hmac.New(sha256.New, s.Cfg.RateKey)
	m.Write([]byte("plain-email-key-v1\x00"))
	m.Write([]byte(email))
	return m.Sum(nil)
}

// emailLimitKey keys an address's limits per purpose. sign_in keeps the
// original key.
func (s *Service) emailLimitKey(purpose, email string) []byte {
	if purpose == "sign_in" {
		return s.emailKey(email)
	}
	return s.emailKey(purpose + "\x00" + email)
}

// emailRecheckReserve is how many of the day's sends only re-checks may
// use (review N18), at most half the budget.
const emailRecheckReserve = 20

// emailSendBudget is the whole service's daily send limit (M21). recheck
// false is the part a new address may use: the budget less the re-check
// reserve. Both are one counter.
func (s *Service) emailSendBudget(recheck bool) ratelimit.Rule {
	n := s.Cfg.MailDailyBudget
	if n <= 0 {
		n = 90
	}
	if !recheck {
		n -= min(emailRecheckReserve, n/2)
	}
	return ratelimit.Rule{Bucket: "email_send_all", Limit: n, Window: 24 * time.Hour}
}

// EmailBudgetCheck reports "email_budget" once today's sign-in emails pass
// 80 % of the part new addresses may use, so the owner hears before email
// sign-up stops (the re-check reserve still serves).
func (s *Service) EmailBudgetCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		rule := s.emailSendBudget(false)
		n, err := ratelimit.Current(ctx, s.Pool, s.now(), rule, serviceKey)
		if err == nil && n*5 >= rule.Limit*4 {
			return []string{"email_budget"}
		}
		return nil
	}
}

func (s *Service) emailCodeHash(email, code string) []byte {
	m := hmac.New(sha256.New, s.Cfg.RateKey)
	m.Write([]byte("plain-email-code-v1\x00"))
	m.Write([]byte(email))
	m.Write([]byte{0})
	m.Write([]byte(code))
	return m.Sum(nil)
}

// CanonicalEmail is the mailbox an address reaches, for bans only (the
// sign-in identity stays as typed): the local part loses a "+tag" on every
// domain, and Gmail's also loses its dots, with googlemail.com as
// gmail.com. A ban of one form so covers the others (M21's minor: "+tag"
// got around an email ban).
func CanonicalEmail(email string) string {
	at := strings.LastIndexByte(email, '@')
	if at <= 0 {
		return email
	}
	local, domain := email[:at], email[at+1:]
	if i := strings.IndexByte(local, '+'); i > 0 {
		local = local[:i]
	}
	if domain == "googlemail.com" {
		domain = "gmail.com"
	}
	if domain == "gmail.com" {
		local = strings.ReplaceAll(local, ".", "")
	}
	if local == "" {
		return email
	}
	return local + "@" + domain
}

// emailTags are the tombstone tags of an address: its own and, when it
// differs, its canonical form's.
func (s *Service) emailTags(email string) [][]byte {
	tags := [][]byte{s.emailTag(email)}
	if c := CanonicalEmail(email); c != email {
		tags = append(tags, s.emailTag(c))
	}
	return tags
}

func (s *Service) emailTag(email string) []byte {
	m := hmac.New(sha256.New, s.Cfg.TombstoneKey)
	m.Write([]byte("plain-tombstone-v1\x00email\x00"))
	m.Write([]byte(email))
	return m.Sum(nil)
}

// newEmailCode is six uniform decimal digits.
func newEmailCode() string {
	var b [8]byte
	for {
		if _, err := rand.Read(b[:]); err != nil {
			panic(err)
		}
		// Rejection sampling keeps the digits uniform.
		v := binary.BigEndian.Uint64(b[:])
		const limit = (1<<64 - 1) / 1_000_000 * 1_000_000
		if v < limit {
			return fmt.Sprintf("%06d", v%1_000_000)
		}
	}
}

func (s *Service) mailer() mail.Sender {
	if s.Mail == nil {
		return mail.Off{}
	}
	return s.Mail
}

// EmailEnabled reports whether a mailer is configured.
func (s *Service) EmailEnabled() bool {
	_, off := s.mailer().(mail.Off)
	return !off
}

type emailStartRequest struct {
	Email   string `json:"email"`
	Purpose string `json:"purpose"`
}

// HandleEmailStart is POST /v1/auth/email/start {"email"} (sign_in, no
// session) or {"purpose": "reauth"} with the session's bearer: it sends a
// new code and answers 204. A new code replaces the address's last one.
func (s *Service) HandleEmailStart(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req emailStartRequest
	if err := body(w, r, &req); err != nil {
		return err
	}
	if !s.EmailEnabled() {
		return errEmailUnavailable
	}
	addr := s.addrKey(r)
	now := s.now()
	var email string
	var session *ids.ID
	var reauthKey []byte
	recheck := false
	purpose := req.Purpose
	switch purpose {
	case "", "sign_in":
		purpose = "sign_in"
		var ok bool
		if email, ok = NormalizeEmail(req.Email); !ok {
			return errEmailInvalid
		}
		// A sign-in to an address with an account is a re-check: "Sign in
		// again", or the account on a new phone.
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE email = $1)`, email).Scan(&recheck); err != nil {
			return err
		}
	case "reauth":
		sess, err := s.Authenticate(ctx, r, NeedBanOK)
		if err != nil {
			return err
		}
		reauthKey = accountKey(sess.Account)
		err = s.Pool.QueryRow(ctx, `SELECT email FROM email_identities WHERE account_id = $1`, sess.Account).Scan(&email)
		if errors.Is(err, pgx.ErrNoRows) {
			return errEmailNoMethod
		} else if err != nil {
			return err
		}
		session = &sess.ID
		recheck = true
	default:
		return errBadRequest
	}
	// The Plain Team account's address (PLAIN_TEAM_ACCOUNT): only the bot's
	// own sign-in (POST /v1/auth/team) reaches that account, never a code.
	// It is answered as an address nobody reads: the same limits are taken,
	// a random code is stored and never sent, and the answer is the same 204,
	// so nothing tells it apart from outside (team.go).
	teamAddr, err := s.teamAddress(ctx, s.Pool, email)
	if err != nil {
		return err
	}
	// A review address (review.go) never gets an email or a random code,
	// and answers like any address when its account is not a review one.
	review, isReview := s.reviewSignIn(email)
	isReview = isReview && !teamAddr
	if isReview {
		marked, err := reviewMarked(ctx, s.Pool, email)
		if err != nil {
			return err
		}
		if !marked {
			s.reviewLog(slog.LevelWarn, "review sign-in for an address without its review account", review, purpose)
			noContent(w)
			return nil
		}
	}
	// Every allowance is reserved in one statement each, in order: the
	// source's hour and day, the account's re-checks, the address's hour
	// and day, then the service's day (not for a review address: nothing
	// is sent). A refusal gives back what was taken.
	toKey := s.emailLimitKey(purpose, email)
	type held struct {
		rule ratelimit.Rule
		key  []byte
	}
	var taken []held
	release := func() {
		for _, h := range taken {
			if err := ratelimit.Release(context.WithoutCancel(ctx), s.Pool, now, h.rule, h.key); err != nil {
				s.Log.Error("rate limit write failed", "bucket", h.rule.Bucket)
			}
		}
		taken = nil
	}
	steps := []held{{limEmailStartAddr, addr}, {limEmailDayAddr, addr}}
	if reauthKey != nil {
		steps = append(steps, held{limReauth, reauthKey})
	}
	steps = append(steps, held{limEmailStartTo, toKey}, held{limEmailDayTo, toKey})
	if !isReview {
		steps = append(steps, held{s.emailSendBudget(recheck), serviceKey})
	}
	for i, h := range steps {
		if err := ratelimit.Reserve(ctx, s.Pool, now, h.rule, h.key); err != nil {
			release()
			if !isReview && i == len(steps)-1 && errors.As(err, new(*httpx.Error)) {
				s.Log.Error("email budget used", slog.String("kind", "email_budget"), slog.Bool("recheck", recheck))
				return errEmailUnavailable
			}
			return err
		}
		taken = append(taken, h)
	}
	// One code a resend interval, held in one statement: two starts at once cannot both
	// replace the code. A used code's row keeps its send time until the sweep. Each
	// purpose has its own row, so a sign-in never replaces a Delete Account code.
	code := newEmailCode()
	if isReview {
		code = review.Code
	}
	var replaced bool
	err = s.Pool.QueryRow(ctx, `INSERT INTO email_purpose_codes (email, code_hash, purpose, session_id, attempts, created_at, expires_at)
		VALUES ($1, $2, $3, $4, 0, $5, $6)
		ON CONFLICT (email, purpose) DO UPDATE SET code_hash = $2, session_id = $4, attempts = 0, created_at = $5, expires_at = $6
		WHERE email_purpose_codes.created_at <= $5 - $7::interval
		RETURNING true`,
		email, s.emailCodeHash(email, code), purpose, session, now, now.Add(emailCodeLife), fmt.Sprintf("%d seconds", int(emailResendAfter.Seconds()))).Scan(&replaced)
	if errors.Is(err, pgx.ErrNoRows) {
		// Inside the 30-second wait: nothing is sent, nothing is used up.
		release()
		var last time.Time
		if err := s.Pool.QueryRow(ctx, `SELECT created_at FROM email_purpose_codes WHERE email = $1 AND purpose = $2`, email, purpose).Scan(&last); err != nil {
			return err
		}
		return httpx.RateLimited(max(1, int((emailResendAfter-now.Sub(last)).Seconds())+1))
	} else if err != nil {
		release()
		return err
	}
	if isReview {
		s.reviewLog(slog.LevelInfo, "review sign-in code ready", review, purpose)
		noContent(w)
		return nil
	}
	if teamAddr {
		s.Log.Warn("a code was asked for the Plain Team account's address: none sent", slog.String("purpose", purpose))
		noContent(w)
		return nil
	}
	if s.DevAuthEnabled() {
		s.devCodes.put(email, code)
	}
	sendCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	if err := s.mailer().Send(sendCtx, EmailCodeMessage(email, code, s.Cfg.MailDomain)); err != nil {
		s.Log.Error("email code not sent", "err", err)
		// The code cannot arrive: it goes, so a resend is not held back. Every
		// allowance stays counted: the provider may have counted the send, and
		// a source retrying through an outage must still stop at its limits.
		_, _ = s.Pool.Exec(context.WithoutCancel(ctx), `DELETE FROM email_purpose_codes WHERE email = $1 AND purpose = $2 AND created_at = $3`, email, purpose, now)
		if errors.Is(err, mail.ErrUnavailable) {
			return errEmailUnavailable
		}
		return errEmailSendFailed
	}
	noContent(w)
	return nil
}

// EmailCodeMessage is the sign-in email (auth §4A), dressed as Plain: the
// paper ground and ink of the app (DesignSystem Palette.background and
// Palette.ink, light and dark), Plain's mark from the web host, the code in
// the serif face, large and spaced. The code leads the subject and the
// first line, so iOS offers it above the keyboard; the text part ends with
// the domain-bound line ("@plainbrowser.com #123456"), the format iOS reads
// to offer a code only on that domain. domain empty leaves the line and the
// mark out.
func EmailCodeMessage(to, code, domain string) mail.Message {
	text := "Your Plain code is " + code + "\n\n" +
		"It expires in 10 minutes.\n\n" +
		"If you didn't ask for this, ignore this email.\n\n" +
		"Plain · plainbrowser.com\n"
	if domain != "" {
		text += "\n@" + domain + " #" + code + "\n"
	}
	return mail.Message{To: to, Subject: code + " is your Plain code", Text: text, HTML: emailCodeHTML(code, domain)}
}

// emailCodeHTML is table-based and inline-styled for Apple Mail, Gmail and
// Outlook; the <style> block only adds dark mode where the client reads it.
// The serif is Apple's New York (ui-serif), Georgia elsewhere; the code's
// fallbacks skip Georgia (old-style figures) for faces with lining digits.
// Colors: paper #FFF6E6 and ink #0A2133 by day, the reverse by night; the
// supporting ink is the ink at 72% (#4E5D68) and 76% (#C6C3BC).
func emailCodeHTML(code, domain string) string {
	mark := ""
	if domain != "" {
		host := strings.TrimPrefix(domain, "api.")
		mark = `<tr><td style="padding:0 0 28px 0"><img src="https://` + host + `/brand/mark@2x.png" width="44" height="44" alt="Plain" style="display:block;border:0;border-radius:10px"></td></tr>`
	}
	return `<!doctype html><html lang="en"><head><meta charset="utf-8">` +
		`<meta name="viewport" content="width=device-width,initial-scale=1">` +
		`<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark">` +
		`<title>Your Plain code</title>` +
		`<style>@media (prefers-color-scheme: dark){` +
		`.pl-bg{background:#0A2133!important}.pl-ink{color:#FFF6E6!important}.pl-soft{color:#C6C3BC!important}.pl-rule{border-color:#2A3F52!important}}` +
		`</style></head>` +
		`<body class="pl-bg" style="margin:0;padding:0;background:#FFF6E6">` +
		`<table role="presentation" class="pl-bg" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#FFF6E6">` +
		`<tr><td align="center" style="padding:40px 24px">` +
		`<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:420px">` +
		mark +
		`<tr><td class="pl-ink" style="font-family:ui-serif,'New York',Georgia,'Times New Roman',serif;font-size:22px;line-height:28px;color:#0A2133;padding:0 0 20px 0">Your Plain code</td></tr>` +
		`<tr><td class="pl-ink" style="font-family:ui-serif,'New York',Charter,'Bitstream Charter','Times New Roman',Times,serif;font-size:44px;line-height:52px;font-weight:bold;letter-spacing:8px;font-variant-numeric:lining-nums tabular-nums;font-feature-settings:'lnum' 1,'tnum' 1;color:#0A2133;padding:0 0 20px 0">` + code + `</td></tr>` +
		`<tr><td class="pl-soft" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:16px;line-height:24px;color:#4E5D68;padding:0 0 8px 0">It expires in 10 minutes.</td></tr>` +
		`<tr><td class="pl-soft" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:16px;line-height:24px;color:#4E5D68;padding:0 0 32px 0">If you didn&#8217;t ask for this, ignore this email.</td></tr>` +
		`<tr><td class="pl-soft pl-rule" style="font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;font-size:13px;line-height:20px;color:#4E5D68;border-top:1px solid #E7DCCB;padding:16px 0 0 0">Plain &#183; plainbrowser.com</td></tr>` +
		`</table></td></tr></table></body></html>`
}

type emailFinishRequest struct {
	Email   string `json:"email"`
	Code    string `json:"code"`
	Purpose string `json:"purpose"`
	// AllowCreate false: a sign-in that must find an existing account
	// ("Sign in again", review M10) answers no_account instead of making
	// one. Absent means true.
	AllowCreate *bool `json:"allow_create"`
}

// HandleEmailFinish is POST /v1/auth/email/finish {"email", "code"}:
// SignedIn, 201 when the account was created. With {"purpose": "reauth",
// "code"} and the session's bearer it marks the session re-authenticated
// and answers 204.
func (s *Service) HandleEmailFinish(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	var req emailFinishRequest
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	out, err := s.emailFinish(ctx, r, &req)
	if err != nil {
		s.finishOutcome(ctx, r, err)
		return err
	}
	if out == nil {
		noContent(w)
		return nil
	}
	status := http.StatusOK
	if out.Created {
		status = http.StatusCreated
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, status, out)
	return nil
}

func (s *Service) emailFinish(ctx context.Context, r *http.Request, req *emailFinishRequest) (*signedIn, error) {
	if !s.EmailEnabled() {
		return nil, errEmailUnavailable
	}
	code := strings.TrimSpace(req.Code)
	if len(code) != 6 || strings.Trim(code, "0123456789") != "" {
		return nil, errEmailCodeWrong
	}
	now := s.now()
	var email string
	var sess *Session
	switch req.Purpose {
	case "", "sign_in":
		var ok bool
		if email, ok = NormalizeEmail(req.Email); !ok {
			return nil, errEmailInvalid
		}
	case "reauth":
		var err error
		if sess, err = s.Authenticate(ctx, r, NeedBanOK); err != nil {
			return nil, err
		}
		err = s.Pool.QueryRow(ctx, `SELECT email FROM email_identities WHERE account_id = $1`, sess.Account).Scan(&email)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errEmailNoMethod
		} else if err != nil {
			return nil, err
		}
	default:
		return nil, errBadRequest
	}
	wantPurpose := "sign_in"
	if sess != nil {
		wantPurpose = "reauth"
	}
	// Wrong codes count per address, purpose and source (M21).
	key := s.emailKey(wantPurpose + "\x00fail\x00" + email + "\x00" + string(s.addrKey(r)))
	if err := s.check(ctx, limEmailFailTo, key); err != nil {
		return nil, err
	}
	// The Plain Team account's address takes no code (HandleEmailStart).
	teamAddr, err := s.teamAddress(ctx, s.Pool, email)
	if err != nil {
		return nil, err
	}
	// A review address also has one day's budget of wrong codes, whoever
	// sends them (review.go).
	review, isReview := s.reviewSignIn(email)
	isReview = isReview && !teamAddr
	if isReview {
		if err := s.check(ctx, limReviewFail, s.reviewFailKey(email)); err != nil {
			s.reviewLog(slog.LevelError, "review sign-in locked for the day: too many wrong codes", review, wantPurpose)
			return nil, err
		}
	}
	var out *signedIn
	wrong, reviewLocked := false, false
	for attempt := 0; ; attempt++ {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			wrong = false
			var hash []byte
			var purpose string
			var session *ids.ID
			var attempts int
			var expires time.Time
			err := tx.QueryRow(ctx, `SELECT code_hash, purpose, session_id, attempts, expires_at FROM email_purpose_codes
				WHERE email = $1 AND purpose = $2 FOR UPDATE`, email, wantPurpose).Scan(&hash, &purpose, &session, &attempts, &expires)
			if errors.Is(err, pgx.ErrNoRows) {
				return errEmailCodeExpired
			} else if err != nil {
				return err
			}
			if !now.Before(expires) || attempts >= emailCodeAttempts || purpose != wantPurpose ||
				(sess != nil && (session == nil || *session != sess.ID)) {
				return errEmailCodeExpired
			}
			// A review address's day budget is checked again under the code
			// row's lock and counted in the same transaction, so finishes at
			// once cannot all pass the check made before it.
			if isReview {
				if err := ratelimit.Check(ctx, tx, now, limReviewFail, s.reviewFailKey(email)); err != nil {
					reviewLocked = true
					return err
				}
			}
			if subtle.ConstantTimeCompare(hash, s.emailCodeHash(email, code)) != 1 {
				// Counted and committed: the fifth wrong code ends the code.
				wrong = true
				if isReview {
					if err := ratelimit.Add(ctx, tx, now, limReviewFail, s.reviewFailKey(email)); err != nil {
						return err
					}
				}
				_, err := tx.Exec(ctx, `UPDATE email_purpose_codes SET attempts = attempts + 1 WHERE email = $1 AND purpose = $2`, email, wantPurpose)
				return err
			}
			// The Plain Team account never signs in with a code: a right one
			// (stored before this rule, or guessed) is answered as an expired
			// code, as for an account that is not a review one.
			if teamAddr {
				return errEmailCodeExpired
			}
			if marked, err := s.teamAddress(ctx, tx, email); err != nil {
				return err
			} else if marked {
				return errEmailCodeExpired
			}
			// Only an account the review command made takes a review code.
			if isReview {
				if marked, err := reviewMarked(ctx, tx, email); err != nil {
					return err
				} else if !marked {
					return errEmailCodeExpired
				}
			}
			// Used: dead at once, but its send time stays for the resend wait.
			if _, err := tx.Exec(ctx, `UPDATE email_purpose_codes SET attempts = $2, expires_at = $3 WHERE email = $1 AND purpose = $4`,
				email, emailCodeAttempts, now, wantPurpose); err != nil {
				return err
			}
			if sess != nil {
				a, err := lockAccount(ctx, tx, sess.Account)
				if err != nil {
					return err
				}
				if a == nil {
					return errSessionInvalid
				}
				var still bool
				if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1 AND email = $2)`,
					sess.Account, email).Scan(&still); err != nil {
					return err
				}
				if !still {
					return errEmailCodeExpired
				}
				return grantReauth(ctx, tx, sess.ID, a, now)
			}
			// A review code never makes an account.
			allowCreate := (req.AllowCreate == nil || *req.AllowCreate) && !isReview
			out, err = s.emailAdoptTx(ctx, tx, email, s.addrKey(r), allowCreate, now)
			return err
		})
		// Two first sign-ins racing past the code row cannot happen (the
		// row is locked and deleted), but an address another account
		// claimed meanwhile can: once more, as a sign-in.
		if err != nil && attempt == 0 && db.IsUnique(err, "email_identities_email_key") {
			continue
		}
		if err != nil {
			if reviewLocked {
				s.reviewLog(slog.LevelError, "review sign-in locked for the day: too many wrong codes", review, wantPurpose)
			}
			return nil, err
		}
		break
	}
	if wrong {
		s.fail(ctx, limEmailFailTo, key)
		if isReview {
			s.reviewLog(slog.LevelWarn, "review sign-in: wrong code", review, wantPurpose)
		}
		return nil, errEmailCodeWrong
	}
	if isReview {
		s.reviewLog(slog.LevelInfo, "review sign-in", review, wantPurpose)
	}
	return out, nil
}

func (s *Service) emailAdoptTx(ctx context.Context, tx pgx.Tx, email string, addrKey []byte, allowCreate bool, now time.Time) (*signedIn, error) {
	var accountID ids.ID
	err := tx.QueryRow(ctx, `SELECT account_id FROM email_identities WHERE email = $1`, email).Scan(&accountID)
	switch {
	case err == nil:
		a, err := lockAccount(ctx, tx, accountID)
		if err != nil {
			return nil, err
		}
		if a == nil {
			return nil, errEmailCodeExpired
		}
		if _, err := tx.Exec(ctx, `UPDATE email_identities SET verified_at = $2 WHERE account_id = $1`, accountID, now); err != nil {
			return nil, err
		}
		token, expires, err := s.newSession(ctx, tx, accountID, "email", now)
		if err != nil {
			return nil, err
		}
		return &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Account: a.json()}, nil
	case errors.Is(err, pgx.ErrNoRows):
	default:
		return nil, err
	}
	if !allowCreate {
		return nil, errNoAccount
	}
	return s.createAccount(ctx, tx, creation{
		addrKey: addrKey,
		tag:     s.emailTag(email),
		also:    s.emailTags(email)[1:],
		method: func(ctx context.Context, tx pgx.Tx, account ids.ID) (string, error) {
			_, err := tx.Exec(ctx, `INSERT INTO email_identities (account_id, email, created_at, verified_at)
				VALUES ($1, $2, $3, $3)`, account, email, now)
			return "email", err
		},
	}, now)
}

// HandleDevEmailCode is POST /v1/dev/email-code {"secret", "email"}: the
// last code sent to the address, for tests and the simulator on the dev
// server. Served only with the dev route; a wrong secret is 404.
func (s *Service) HandleDevEmailCode(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	if !s.DevAuthEnabled() {
		return httpx.ErrNotFound
	}
	var req struct {
		Secret string `json:"secret"`
		Email  string `json:"email"`
	}
	if err := s.finishBody(w, r, &req); err != nil {
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		return err
	}
	if subtle.ConstantTimeCompare([]byte(req.Secret), []byte(s.Cfg.DevAuthSecret)) != 1 {
		s.finishFailed(ctx, r)
		return httpx.ErrNotFound
	}
	email, ok := NormalizeEmail(req.Email)
	if !ok {
		return errEmailInvalid
	}
	code, ok := s.devCodes.get(email)
	if !ok {
		return httpx.ErrNotFound
	}
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, map[string]string{"code": code})
	return nil
}
