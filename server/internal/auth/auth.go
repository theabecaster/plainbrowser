// Package auth implements docs/messages-auth.md: Sign in with Apple,
// passkeys, accounts and handles, sessions, re-authentication, linking and
// removing methods, the invite gate, and account deletion at the auth
// layer.
package auth

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/webauthn"
)

// Config is the environment's auth identifiers and keys (auth §3).
type Config struct {
	// Env is "dev" or "prod"; it keys the per-subject Apple lock.
	Env string
	// AppleAudiences are the bundle ids accepted on the native endpoint.
	AppleAudiences []string
	// Passkey holds the RP id and the app's WebAuthn origin.
	Passkey webauthn.Params
	// TombstoneKey keys the tombstone tags (auth §6.3). 32 bytes.
	TombstoneKey []byte
	// RateKey keys the HMAC of source addresses (auth §11).
	RateKey []byte
	// DevAuthSecret enables POST /v1/auth/dev in the dev environment
	// (dev.go). Empty: no such route.
	DevAuthSecret string
	// MailDomain is the web host the sign-in email binds its code to (the
	// "@plainbrowser.com #123456" line). Empty: no such line.
	MailDomain string
	// MailDailyBudget is the service's daily sign-in email budget (M21).
	// 0: 90.
	MailDailyBudget int
	// Review is App Review's fixed-code sign-ins (review.go). Empty: none.
	Review []ReviewSignIn
	// TeamAccount is Plain Team's account id (team.go). Nil: no Plain Team.
	TeamAccount ids.ID
	// TeamSecretHash is the SHA-256 of the bot's 32-byte secret, the only
	// form the server keeps. Nil: POST /v1/auth/team answers 404.
	TeamSecretHash []byte
	// AgentAccount and AgentSecretHash are the agents' account and the hash
	// of its CLI's secret (agent.go). Either unset: POST /v1/auth/agent
	// answers 404.
	AgentAccount    ids.ID
	AgentSecretHash []byte
	// TeamProvider is Plain Team's cloud provider and TeamProcessors the
	// processor's name per provider (config Team). Load requires both with
	// a Plain Team account.
	TeamProvider   string
	TeamProcessors map[string]string
}

// TeamSecretHash is the form of PLAIN_TEAM_SECRET the server keeps. Nil
// for no secret.
func TeamSecretHash(secret []byte) []byte {
	if secret == nil {
		return nil
	}
	h := sha256.Sum256(append([]byte("plain.team.secret\x00"), secret...))
	return h[:]
}

// Hooks are the parts of other specs that auth's transactions call. The
// devices layer (wire §4) provides them; the defaults do nothing.
type Hooks interface {
	// DeviceSignedOut marks a device signed out (wire §4) in the
	// transaction that ended its bound session.
	// All the devices one operation ends come in one call, so the hook
	// can take its locks once, in order.
	DevicesSignedOut(ctx context.Context, tx pgx.Tx, account ids.ID, devices []ids.ID, now time.Time) error
	// SessionsEnded runs in the transaction that ended the sessions (Sign
	// Out, an expiry, a replacement), bound or not: what they held that
	// other devices see (a join code on screen) ends with them.
	SessionsEnded(ctx context.Context, tx pgx.Tx, account ids.ID, sessions []ids.ID) error
	// DeleteAccountData is operations 5.1's step: devices, queues, sent
	// rows, attachments. Auth inserts the deletion_list row itself.
	DeleteAccountData(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error
	// PreserveForReports is moderation's preservation (auth §8 step 1),
	// called before any identity row goes, with the account's tags and its
	// handle's keyed hash (HandleTag; nil without a handle).
	PreserveForReports(ctx context.Context, tx pgx.Tx, account ids.ID, tags [][]byte, handleTag []byte, now time.Time) error
}

// NoHooks is the Hooks that does nothing.
type NoHooks struct{}

func (NoHooks) DevicesSignedOut(context.Context, pgx.Tx, ids.ID, []ids.ID, time.Time) error {
	return nil
}
func (NoHooks) SessionsEnded(context.Context, pgx.Tx, ids.ID, []ids.ID) error      { return nil }
func (NoHooks) DeleteAccountData(context.Context, pgx.Tx, ids.ID, time.Time) error { return nil }
func (NoHooks) PreserveForReports(context.Context, pgx.Tx, ids.ID, [][]byte, []byte, time.Time) error {
	return nil
}

// Service is the auth layer.
type Service struct {
	Pool   *pgxpool.Pool
	Clock  clock.Clock
	Log    *slog.Logger
	Cfg    Config
	Keys   apple.KeySource
	Apple  apple.API
	Bucket bucket.Store
	Hooks  Hooks
	// Mail sends the email sign-in codes (email.go). Nil: email sign-in
	// is off (503 email_unavailable).
	Mail mail.Sender
	// devCodes keeps the last code per address for the dev route.
	devCodes devEmailCodes
	// Sleep waits d or until ctx ends; the redeem delay uses it (auth
	// §6.3). Tests replace it.
	Sleep func(ctx context.Context, d time.Duration)
	// WakeRevocations and WakeDeletes, when set, nudge the outbox worker
	// and the finish_deletes job after a commit.
	WakeRevocations func()
	WakeDeletes     func()
	// NotifyDeletes, when set, is finish_deletes' fan-out (operations 5.1):
	// the account_deleted rows, after the reconcile.
	NotifyDeletes func(ctx context.Context) error
	// BanStep, when set, runs inside the ban's transaction after its locks
	// (moderation 7.1): Site Comments deletes the account's likes there
	// and stops counting its replies. already: the account was banned
	// before this run. UnbanStep runs in the unban of a banned account.
	BanStep   func(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error
	UnbanStep func(ctx context.Context, tx pgx.Tx, account ids.ID) error
	// ProfileStep, when set, runs inside a profile write's transaction
	// after the new revision is stored (wire §4A): the devices layer tells
	// the account's other devices with a `profile` stream event, so a
	// rename reaches them at once (review round 2, N9).
	ProfileStep func(ctx context.Context, tx pgx.Tx, sess *Session, revision int64) error
	// HandleBlocked, when set, reports whether a normalized handle holds a
	// word of the Site Comments word list (App Review 1.2, audit A6): such
	// a handle is refused as reserved, by the check and by the set alike,
	// so the app shows it as unavailable and nothing says why. Nil: no
	// word check.
	HandleBlocked func(handle string) bool
}

// Lifetimes and limits of the spec.
const (
	challengeLife     = 5 * time.Minute
	unboundLife       = 24 * time.Hour
	boundLife         = 90 * 24 * time.Hour
	slideAfter        = 24 * time.Hour
	reauthLife        = 5 * time.Minute
	maxSessions       = 10
	maxPasskeys       = 10
	handleChangeEvery = 7 * 24 * time.Hour
	handleHold        = 30 * 24 * time.Hour
	pendingHandleLife = 30 * 24 * time.Hour
	bucketTimeout     = 3 * time.Second
	bodyLimit         = 16 << 10
	maxChallengesAddr = 20
)

var b64 = base64.RawURLEncoding.Strict()

// B64 is a base64url field without padding. Padding or an invalid
// character is bad_request (auth §9.2).
type B64 []byte

// UnmarshalText decodes strictly.
func (b *B64) UnmarshalText(text []byte) error {
	out, err := b64.DecodeString(string(text))
	if err != nil {
		return err
	}
	*b = out
	return nil
}

// MarshalText encodes without padding.
func (b B64) MarshalText() ([]byte, error) { return []byte(b64.EncodeToString(b)), nil }

func randomBytes(n int) []byte {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err) // crypto/rand does not fail on supported platforms
	}
	return b
}

func sha(b []byte) []byte {
	s := sha256.Sum256(b)
	return s[:]
}

// Tombstone tags, exact bytes of auth §6.3 (vector V10).
func (s *Service) appleTag(sub string) []byte {
	m := hmac.New(sha256.New, s.Cfg.TombstoneKey)
	m.Write([]byte("plain-tombstone-v1\x00apple\x00"))
	m.Write([]byte(sub))
	return m.Sum(nil)
}

// HandleTag is the keyed hash a pending case keeps of a deleted account's
// handle (moderation 7.5, review round 2): the handle itself is not kept.
// The owner can still test a handle against it; nobody without
// TOMBSTONE_KEY can.
func (s *Service) HandleTag(handle string) []byte {
	m := hmac.New(sha256.New, s.Cfg.TombstoneKey)
	m.Write([]byte("plain-case-handle-v1\x00"))
	m.Write([]byte(handle))
	return m.Sum(nil)
}

func (s *Service) passkeyTag(credentialID []byte) []byte {
	m := hmac.New(sha256.New, s.Cfg.TombstoneKey)
	m.Write([]byte("plain-tombstone-v1\x00passkey\x00"))
	m.Write(credentialID)
	return m.Sum(nil)
}

// Error constructors: auth §10's codes and statuses.
func e401(code string) *httpx.Error { return httpx.E(http.StatusUnauthorized, code, code) }
func e403(code string) *httpx.Error { return httpx.E(http.StatusForbidden, code, code) }
func e409(code string) *httpx.Error { return httpx.E(http.StatusConflict, code, code) }

var (
	errBadRequest     = httpx.E(http.StatusBadRequest, "bad_request", "malformed body")
	errSessionInvalid = httpx.ErrSessionInvalid
	errAccountBanned  = e403("account_banned")
	errDeviceRequired = e403("device_required")
	errHandleRequired = e403("handle_required")
	errReauthRequired = e403("reauth_required")
	errInviteRequired = e403("invite_required")
	errInviteInvalid  = e403("invite_invalid")
	errNoAccount      = httpx.E(http.StatusNotFound, "no_account", "no account for this sign-in")
	errSessionLimit   = e409("session_limit")
	errSessionBound   = e409("session_bound")
	errUnavailable    = httpx.ErrUnavailable
)

func errAppleUnavailable() *httpx.Error {
	return &httpx.Error{Status: http.StatusServiceUnavailable, Code: "apple_unavailable",
		Message: "Apple's keys or token endpoint unreachable", RetryAfter: 30}
}

func errAppleBusy() *httpx.Error {
	return &httpx.Error{Status: http.StatusServiceUnavailable, Code: "apple_busy",
		Message: "a revocation for this Apple identity is pending", RetryAfter: 60}
}

// codeError maps a webauthn or apple refusal to its 401 (or 503).
func codeError(err error) error {
	var wc webauthn.Code
	if errors.As(err, &wc) {
		return e401(string(wc))
	}
	var ac apple.Code
	if errors.As(err, &ac) {
		if ac == apple.ErrUnavailable {
			return errAppleUnavailable()
		}
		return e401(string(ac))
	}
	return err
}

// body reads an auth request body: at most 16 KB; a malformed body, a
// field of the wrong type or a bad base64url field is bad_request.
func body(w http.ResponseWriter, r *http.Request, v any) error {
	b, err := httpx.ReadBody(w, r, bodyLimit)
	if err != nil {
		if err == httpx.ErrTooLarge {
			return err
		}
		return errBadRequest
	}
	if len(b) == 0 {
		return errBadRequest
	}
	if httpx.DecodeJSON(b, v) != nil {
		return errBadRequest
	}
	return nil
}

func noContent(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) now() time.Time { return s.Clock.Now() }

// lockAccount takes the account's row lock (auth §6.6: one lock per
// account, first in every account transaction). It reports whether the
// account exists.
func lockAccount(ctx context.Context, tx pgx.Tx, id ids.ID) (*account, error) {
	a := &account{ID: id}
	err := tx.QueryRow(ctx, `SELECT member_number, created_at, state, handle, webauthn_user_id,
		handle_changed_at, auth_version, banned_at IS NOT NULL, coalesce(ban_rule, 0), invite_hold
		FROM accounts WHERE id = $1 FOR UPDATE`, id).Scan(&a.MemberNumber, &a.CreatedAt, &a.State,
		&a.Handle, &a.WebAuthnUserID, &a.HandleChangedAt, &a.AuthVersion, &a.Banned, &a.BanRule, &a.InviteHold)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return a, nil
}

type account struct {
	ID              ids.ID
	MemberNumber    int64
	CreatedAt       time.Time
	State           string
	Handle          *string
	WebAuthnUserID  []byte
	HandleChangedAt *time.Time
	AuthVersion     int
	Banned          bool
	BanRule         int
	InviteHold      bool
}

// accountJSON is the account object of auth §9.1.
type accountJSON struct {
	ID           ids.ID  `json:"id"`
	Handle       *string `json:"handle"`
	MemberNumber int64   `json:"member_number"`
	CreatedAt    int64   `json:"created_at"`
	State        string  `json:"state"`
}

func (a *account) json() accountJSON {
	return accountJSON{ID: a.ID, Handle: a.Handle, MemberNumber: a.MemberNumber,
		CreatedAt: a.CreatedAt.UnixMilli(), State: a.State}
}

// signedIn is auth §9.1's shared response.
type signedIn struct {
	SessionToken     string      `json:"session_token"`
	SessionExpiresAt int64       `json:"session_expires_at"`
	Created          bool        `json:"created"`
	Account          accountJSON `json:"account"`
}
