// Package config reads the server's settings from environment variables.
// Nothing is read from files, so the same binary runs locally, in tests and
// on Railway.
package config

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"net/mail"
	"net/url"
	"strconv"
	"strings"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/wordlist"
)

// Config is every setting the server reads at start.
type Config struct {
	// Env is PLAIN_ENV, "dev" or "prod" (auth §3). Required: a missing
	// value must never start a production database in dev mode with the
	// dev routes open. In prod, Load also requires every setting a
	// working service needs (requireProd).
	Env string
	// Addr is the API listen address. PORT (Railway) wins over PLAIN_ADDR.
	Addr string
	// HealthAddr, when set, is a separate listener for /healthz and
	// /readyz. When empty they are served on Addr, which opens first.
	HealthAddr string
	// DatabaseURL is the Postgres connection string.
	DatabaseURL string
	// DBMaxConns caps the pool.
	DBMaxConns int32
	// CountdownPublishConcurrency caps how many countdown publish calls may
	// hold a dedicated pooled connection across an outside APNs call (up to
	// 10 s each) at once. Default is max(1, min(DBMaxConns/4, DBMaxConns-2))
	// (5 at the default DBMaxConns of 20), and overrides are validated as
	// 1 to DBMaxConns-2 so the scheduler's job-lock connection plus at least
	// one normal query always keep headroom.
	CountdownPublishConcurrency int
	// RateKey keys the HMAC of source addresses (auth §11). At least 32 bytes.
	RateKey []byte
	// TrustProxyHeader says whether X-Real-IP is set by a trusted edge
	// (Railway). Off, the connection's remote address is used.
	TrustProxyHeader bool
	// TrustCloudflare is PLAIN_TRUST_CLOUDFLARE=1: the web host sits
	// behind Cloudflare's proxy (the plainbrowser.com Worker), so a
	// request whose peer is in Cloudflare's published ranges is counted
	// under its CF-Connecting-IP (httpx.Middleware). Off, the header is
	// never read.
	TrustCloudflare bool
	// LogLevel is debug, info, warn or error.
	LogLevel string
	// ShutdownGrace is how long in-flight requests get at shutdown.
	ShutdownGrace time.Duration
	// AppleAudiences are the bundle ids accepted as an identity token's
	// `aud` on the native endpoint (auth §3).
	AppleAudiences []string
	// PasskeyRPID and PasskeyOrigin are the WebAuthn identifiers (auth §3).
	PasskeyRPID   string
	PasskeyOrigin string
	// TombstoneKey keys the ban tombstone tags (auth §6.3). 32 bytes.
	TombstoneKey []byte
	// AppleTeamID, AppleKeyID and AppleKeyPEM make the client secret (auth
	// §4.5). All empty: the code exchange is unavailable, so Apple accounts
	// cannot be created or linked (local runs).
	AppleTeamID string
	AppleKeyID  string
	AppleKeyPEM string
	// AppleKey is AppleKeyPEM parsed by Load (N1): a key that does not
	// parse stops the start before the database is touched, never after
	// the migrations ran.
	AppleKey *ecdsa.PrivateKey
	// HostRouting routes by exact Host (share-plain §4.1): APIHost serves
	// /v1, WebHost the web routes, any other Host gets 421. Off (local
	// runs), every route answers on every host.
	HostRouting bool
	APIHost     string
	WebHost     string
	// GetPlainURL is GET_PLAIN_URL, validated by the web package: an
	// invalid value never stops the service.
	GetPlainURL string
	// GetPlainAuto is GET_PLAIN_AUTO: /get moves on at once.
	GetPlainAuto bool
	// AppScheme is the environment's app URL scheme.
	AppScheme string
	// AASAApps are the "<TEAM_ID>.<bundle id>" identifiers the web host
	// lists under webcredentials (auth §3): the app and its Share
	// extension. PLAIN_AASA_APPS, or derived from the team id.
	AASAApps []string
	// DBVolumeBytes is PLAIN_DB_VOLUME_BYTES for the disk check (operations 9.2).
	DBVolumeBytes int64
	// Bucket is the S3-compatible object store: attachments and the
	// deletion list. Endpoint empty: none configured (an in-memory store
	// in dev; prod refuses to start).
	Bucket Bucket
	// APNs is the push provider key. KeyPEM empty: pushes are not sent (the
	// jobs wait).
	APNs APNs
	// SupportEmail is PLAIN_SUPPORT_EMAIL: the address /support shows.
	SupportEmail string
	// RestoreID and DBMoved are PLAIN_RESTORE_ID and PLAIN_DB_MOVED
	// (operations 7.3).
	RestoreID string
	DBMoved   string
	// DevAuthSecret is PLAIN_DEV_AUTH_SECRET: at least 32 characters. Set,
	// it enables POST /v1/auth/dev (auth/dev.go). Dev only: prod refuses
	// to start with it.
	DevAuthSecret string
	// Mail is how email sign-in codes leave (auth §4A): "resend", "log"
	// (dev only: the log holds the codes) or "off". PLAIN_MAIL; by default
	// "resend" when PLAIN_RESEND_API_KEY is set, else "log" in dev and
	// "off" in prod. "resend" without a key refuses to start.
	Mail         string
	ResendAPIKey string
	// MailFrom is PLAIN_MAIL_FROM, the codes' sender.
	MailFrom string
	// MailDailyBudget is PLAIN_MAIL_DAILY_BUDGET: the most sign-in emails
	// the whole service sends in a UTC day (auth §4A, M21), so one abuser
	// cannot spend the provider's quota and stop email sign-in for
	// everyone. 0: the default (mailDailyBudget).
	MailDailyBudget int
	// StorageBudgetBytes is PLAIN_STORAGE_BUDGET_BYTES: the most attachment
	// bytes the bucket holds at once (wire §9). 0: the default.
	StorageBudgetBytes int64
	// HistoryReadAccountBytes is PLAIN_HISTORY_READ_ACCOUNT_BYTES: the most
	// history bytes one account downloads in a UTC day (N17). 0: the default.
	HistoryReadAccountBytes int64
	// HistoryReadTotalBytes is PLAIN_HISTORY_READ_TOTAL_BYTES: the most
	// history bytes the whole service sends in a UTC day (N17), so egress
	// stays inside the cost cap. 0: the default.
	HistoryReadTotalBytes int64
	// ReportAlertEmail is PLAIN_REPORT_ALERT_EMAIL: the operator's address
	// for report alerts and the daily digest (moderation §6.1a). Empty: no
	// mail, and the start logs that alerts are off.
	ReportAlertEmail string
	// ReportAlerts are the alert mail's pace and the auto-hold rule.
	ReportAlerts ReportAlerts
	// Review holds App Review's sign-ins (docs/decisions.md, "App Review:
	// the review accounts"): PLAIN_REVIEW_EMAIL and PLAIN_REVIEW_CODE for
	// the reviewer, PLAIN_REVIEW_TEAM_EMAIL and PLAIN_REVIEW_TEAM_CODE for
	// the Plain Team friend the bot runs. Each address is at the service's
	// own domain and accepts only its fixed 6-digit code, never an email;
	// the code works only once `plain-server review setup` marked the
	// address's account (auth §4A "Review sign-in"). Empty: none.
	Review []ReviewSignIn
	// Team is Plain Team, everyone's first friend
	// (docs/research/team-friend-design.md §7, §8.2, §13.2).
	Team Team
	// Agent is the agents' account, @plain.dev (docs/messages-auth.md §4B):
	// the owner's Mac's agents write to the owner through it.
	Agent Agent
	// BlockedWords is the Site Comments word list
	// (docs/research/private-tuning-design.md §2): PLAIN_BLOCKED_WORDS,
	// the base64 of the gzip of a list that replaces the built-in one;
	// "builtin" for the built-in list, chosen; unset, the built-in list in
	// dev, and prod refuses to start. A malformed value is refused in
	// every environment. Load always fills it.
	BlockedWords wordlist.List
	// Packages is Package status's aggregator (docs/messages-api.md §16b).
	Packages Packages
}

// Packages is the tracking aggregator's settings. Provider is
// PLAIN_PACKAGES_PROVIDER: "17track" (the default, owner 2026-12-18) or
// "aftership", each with PLAIN_PACKAGES_API_KEY; "fake" (dev only); or unset:
// 17TRACK when PLAIN_PACKAGES_API_KEY is set, else the fake in dev and none in
// prod (every entry answers unavailable). DailyBudget is PLAIN_PACKAGES_DAILY_BUDGET, new codes a UTC
// day for everyone; 0 is the default.
type Packages struct {
	Provider    string
	APIKey      string
	DailyBudget int
}

// Team is Plain Team's settings. Account zero: no Plain Team (nothing
// befriends, greets, watches or signs in as it).
type Team struct {
	// Account is PLAIN_TEAM_ACCOUNT: the account id of Plain Team.
	Account ids.ID
	// Secret is PLAIN_TEAM_SECRET decoded: 32 random bytes, base64url, the
	// bot's sign-in (POST /v1/auth/team). Nil: that sign-in is off.
	Secret []byte
	// Processors are PLAIN_TEAM_AI_PROCESSOR_<PROVIDER> (team_ai.go): the
	// company that processes the questions for each cloud provider, as the
	// consent card says it ("Processed by <name>.", App Review 5.1.2(i)).
	// Processors[Provider] is required with an account.
	Processors map[string]string
	// Provider is PLAIN_TEAM_AI_PROVIDER: the cloud provider Plain Team's
	// answers come from, the same value as the bot's. Required with an
	// account: there is no switch that keeps answers to the phone's help
	// (lead ruling 2026-12-15), so a missing one is a configuration error.
	Provider string
	// RetentionDays is PLAIN_TEAM_AI_RETENTION_DAYS: within how many days the
	// provider deletes what it gets, as the privacy policy says it ("{N}").
	// Required with an account.
	RetentionDays int
}

// ReviewSignIn is one review address and its fixed code. Role is
// "reviewer" or "team".
type ReviewSignIn struct {
	Role  string
	Email string
	Code  string
}

// Defaults of the budgets. Reasons in docs/decisions.md ("Messages:
// production server", 2026-12-05).
const (
	// Resend's free tier sends 100 emails a day; the budget stays under it
	// so the last few are never refused by the provider mid-sign-in.
	mailDailyBudget = 90
	// 50 GiB of attachments is about $0.75 a month of bucket storage, well
	// inside the $20 cost cap, and far above what the alpha uses.
	storageBudgetBytes = 50 << 30
	// History reads (N17). An account's log holds at most 64 MiB, so 256
	// MiB a day is four full restores (a new phone, a reinstall) and
	// leaves room for the everyday trickle; one account can no longer pull
	// gigabytes an hour. The service-wide 4 GiB a day is about 120 GiB a
	// month, about $6 of egress at $0.05/GB: well inside the $20 cap with
	// the rest of the bill.
	historyReadAccountBytes = 256 << 20
	historyReadTotalBytes   = 4 << 30
)

// ReportAlerts holds the report alert and auto-hold values (moderation
// §6.1a, §5.5). Reasons in DefaultReportAlerts.
type ReportAlerts struct {
	// Every is the least time between two alert mails: the reports that
	// arrive inside it go together in the next one.
	Every time.Duration
	// PerDay caps the alert mails of a UTC day.
	PerDay int
	// DigestHour is the UTC hour from which the day's digest goes.
	DigestHour int
	// StaleAfter is the age at which the digest calls a report late.
	StaleAfter time.Duration
	// HoldReporters is K: a Site Comments comment is held once K counted
	// accounts report it. 0: no automatic hold.
	HoldReporters int
	// HoldMinAge is how old a reporting account must be to count.
	HoldMinAge time.Duration
	// HoldsPerDay caps the automatic holds of a UTC day.
	HoldsPerDay int
}

// DefaultReportAlerts are the values Plain decides (moderation §6.1a).
func DefaultReportAlerts() ReportAlerts {
	return ReportAlerts{
		// The first report of a quiet spell goes at once; a burst after it
		// waits at most 15 minutes and arrives as one mail with a count.
		// Fast enough for a 24-hour promise, slow enough that a brigade of
		// reports is a handful of mails, not one per report.
		Every: 15 * time.Minute,
		// Resend's free tier sends 100 a day and sign-in codes may use 90
		// (mailDailyBudget): 8 alerts and the digest fit in the other 10,
		// so alerts never take a sign-in code's place. Past the cap, new
		// reports wait for the next day's first alert and the digest.
		PerDay: 8,
		// 14:00 UTC is morning across the Americas (6:00 Pacific, 8:00
		// Mexico City): the digest arrives at the start of the operator's
		// day, with the whole day left to act inside 24 hours.
		DigestHour: 14,
		// Four hours before the 24-hour promise breaks: the same mark as the
		// "Report waiting" push (moderation 6.1).
		StaleAfter: 20 * time.Hour,
		// Three different people is more than one grudge or one friend
		// helping; Site Comments is young, so a higher K would rarely fire.
		HoldReporters: 3,
		// The age Site Comments already treats as new (no links, lower
		// limits): a brigade must have planned a week ahead.
		HoldMinAge: 7 * 24 * time.Hour,
		// Bounds what a brigade of old accounts can hide before a person
		// looks; past it, reports still alert and wait for the operator.
		HoldsPerDay: 20,
	}
}

// Bucket holds the PLAIN_BUCKET_* settings.
type Bucket struct {
	Endpoint  string
	Region    string
	Name      string
	AccessKey string
	SecretKey string
	PathStyle bool
}

// APNs holds the PLAIN_APNS_* settings.
type APNs struct {
	TeamID string
	KeyID  string
	KeyPEM string
	// Topic is the environment's bundle id (apns-topic).
	Topic string
	// Key is KeyPEM parsed by Load (N1).
	Key *ecdsa.PrivateKey
}

// DefaultCountdownPublishConcurrency returns the default cap on concurrent
// countdown publish calls for a pool of maxConns:
// max(1, min(maxConns/4, maxConns-2)) (5 at the default DBMaxConns of 20).
// Each in-flight publish call holds one dedicated pooled connection for its
// session advisory lock across an outside APNs call (up to 10 s), and the job
// scheduler holds one connection for its job advisory lock, so capping publish
// concurrency at most maxConns-2 (and a quarter of the pool by default) leaves
// headroom for the scheduler plus normal HTTP traffic and message delivery.
func DefaultCountdownPublishConcurrency(maxConns int32) int {
	return max(1, min(int(maxConns)/4, int(maxConns)-2))
}

// Getenv is os.Getenv's shape, injected for tests.
type Getenv func(string) string

// Load reads and validates the configuration.
func Load(get Getenv) (Config, error) {
	c := Config{
		Env:              get("PLAIN_ENV"),
		Addr:             def(get("PLAIN_ADDR"), "127.0.0.1:8080"),
		HealthAddr:       get("PLAIN_HEALTH_ADDR"),
		DatabaseURL:      get("DATABASE_URL"),
		LogLevel:         def(get("PLAIN_LOG_LEVEL"), "info"),
		TrustProxyHeader: get("PLAIN_TRUST_PROXY") == "1",
		TrustCloudflare:  get("PLAIN_TRUST_CLOUDFLARE") == "1",
		DBMaxConns:       20,
		ShutdownGrace:    20 * time.Second,
	}
	var errs []string
	if p := get("PORT"); p != "" {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			errs = append(errs, "PORT is not a port number")
		} else {
			c.Addr = ":" + p
		}
	}
	if c.Env != "dev" && c.Env != "prod" {
		errs = append(errs, "PLAIN_ENV is required: dev or prod")
	}
	if c.DatabaseURL == "" {
		errs = append(errs, "DATABASE_URL is required")
	}
	for _, a := range strings.Split(get("PLAIN_AASA_APPS"), ",") {
		if a = strings.TrimSpace(a); a != "" {
			c.AASAApps = append(c.AASAApps, a)
		}
	}
	if v := get("PLAIN_DB_MAX_CONNS"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 4 || n > 500 {
			errs = append(errs, "PLAIN_DB_MAX_CONNS must be 4 to 500")
		} else {
			c.DBMaxConns = int32(n)
		}
	}
	maxPublish := int(c.DBMaxConns) - 2
	c.CountdownPublishConcurrency = DefaultCountdownPublishConcurrency(c.DBMaxConns)
	if v := get("PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > maxPublish {
			errs = append(errs, fmt.Sprintf("PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY must be 1 to %d (at most PLAIN_DB_MAX_CONNS-2)", maxPublish))
		} else {
			c.CountdownPublishConcurrency = n
		}
	}
	if v := get("PLAIN_SHUTDOWN_GRACE_S"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 0 || n > 600 {
			errs = append(errs, "PLAIN_SHUTDOWN_GRACE_S must be 0 to 600")
		} else {
			c.ShutdownGrace = time.Duration(n) * time.Second
		}
	}
	if v := get("PLAIN_DB_VOLUME_BYTES"); v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 0 {
			errs = append(errs, "PLAIN_DB_VOLUME_BYTES must be a byte count")
		} else {
			c.DBVolumeBytes = n
		}
	}
	// Identifiers per environment (auth §3); each can be overridden.
	aud, rp := "dev.abrahamgonzalez.plainbrowser.dev", "dev.plainbrowser.com"
	if c.Env == "prod" {
		aud, rp = "dev.abrahamgonzalez.plainbrowser", "plainbrowser.com"
	}
	for _, a := range strings.Split(def(get("PLAIN_APPLE_AUDIENCES"), aud), ",") {
		if a = strings.TrimSpace(a); a != "" {
			c.AppleAudiences = append(c.AppleAudiences, a)
		}
	}
	c.PasskeyRPID = def(get("PLAIN_PASSKEY_RP_ID"), rp)
	c.PasskeyOrigin = def(get("PLAIN_PASSKEY_ORIGIN"), "https://"+c.PasskeyRPID)
	if u, err := url.Parse(c.PasskeyOrigin); err != nil || u.Scheme != "https" || u.Host == "" || u.Path != "" {
		errs = append(errs, "PLAIN_PASSKEY_ORIGIN must be an https origin with no path")
	}
	tk, err := decodeKey(get("PLAIN_TOMBSTONE_KEY"))
	if err != nil || len(tk) != 32 {
		errs = append(errs, "PLAIN_TOMBSTONE_KEY must be base64url of exactly 32 bytes")
	}
	c.TombstoneKey = tk
	c.AppleTeamID, c.AppleKeyID, c.AppleKeyPEM = get("PLAIN_APPLE_TEAM_ID"), get("PLAIN_APPLE_KEY_ID"), get("PLAIN_APPLE_PRIVATE_KEY")
	if n := btoi(c.AppleTeamID != "") + btoi(c.AppleKeyID != "") + btoi(c.AppleKeyPEM != ""); n != 0 && n != 3 {
		errs = append(errs, "PLAIN_APPLE_TEAM_ID, PLAIN_APPLE_KEY_ID and PLAIN_APPLE_PRIVATE_KEY go together")
	} else if n == 3 {
		// Parsed here, before any database work (N1): a bad key used to
		// fail in app.Start after the migrations had run.
		if !AppleID(c.AppleTeamID) {
			errs = append(errs, "PLAIN_APPLE_TEAM_ID must be 10 uppercase letters and digits")
		}
		if !AppleID(c.AppleKeyID) {
			errs = append(errs, "PLAIN_APPLE_KEY_ID must be 10 uppercase letters and digits")
		}
		if c.AppleKey, err = ParseP8(c.AppleKeyPEM); err != nil {
			errs = append(errs, "PLAIN_APPLE_PRIVATE_KEY "+err.Error())
		}
	}
	apiHost, webHost, scheme := "api.dev.plainbrowser.com", "dev.plainbrowser.com", "plainbrowser.dev"
	if c.Env == "prod" {
		apiHost, webHost, scheme = "api.plainbrowser.com", "plainbrowser.com", "plainbrowser"
	}
	c.APIHost = strings.ToLower(def(get("PLAIN_API_HOST"), apiHost))
	c.WebHost = strings.ToLower(def(get("PLAIN_WEB_HOST"), webHost))
	c.AppScheme = def(get("PLAIN_APP_SCHEME"), scheme)
	c.HostRouting = get("PLAIN_HOST_ROUTING") != "0"
	if c.APIHost == c.WebHost {
		errs = append(errs, "PLAIN_API_HOST and PLAIN_WEB_HOST must differ")
	}
	if len(c.AASAApps) == 0 && c.AppleTeamID != "" && len(c.AppleAudiences) > 0 {
		c.AASAApps = []string{c.AppleTeamID + "." + c.AppleAudiences[0], c.AppleTeamID + "." + c.AppleAudiences[0] + ".share"}
	}
	c.Bucket = Bucket{Endpoint: get("PLAIN_BUCKET_ENDPOINT"), Region: def(get("PLAIN_BUCKET_REGION"), "auto"),
		Name: get("PLAIN_BUCKET_NAME"), AccessKey: get("PLAIN_BUCKET_ACCESS_KEY_ID"),
		SecretKey: get("PLAIN_BUCKET_SECRET_ACCESS_KEY"), PathStyle: get("PLAIN_BUCKET_PATH_STYLE") == "1"}
	if n := btoi(c.Bucket.Endpoint != "") + btoi(c.Bucket.Name != "") + btoi(c.Bucket.AccessKey != "") + btoi(c.Bucket.SecretKey != ""); n != 0 && n != 4 {
		errs = append(errs, "PLAIN_BUCKET_ENDPOINT, PLAIN_BUCKET_NAME, PLAIN_BUCKET_ACCESS_KEY_ID and PLAIN_BUCKET_SECRET_ACCESS_KEY go together")
	}
	c.APNs = APNs{TeamID: def(get("PLAIN_APNS_TEAM_ID"), c.AppleTeamID), KeyID: get("PLAIN_APNS_KEY_ID"),
		KeyPEM: get("PLAIN_APNS_PRIVATE_KEY"), Topic: get("PLAIN_APNS_TOPIC")}
	if c.APNs.Topic == "" && len(c.AppleAudiences) > 0 {
		c.APNs.Topic = c.AppleAudiences[0]
	}
	if (c.APNs.KeyID != "") != (c.APNs.KeyPEM != "") || (c.APNs.KeyPEM != "" && (c.APNs.TeamID == "" || c.APNs.Topic == "")) {
		errs = append(errs, "PLAIN_APNS_KEY_ID and PLAIN_APNS_PRIVATE_KEY go together, with a team id and a topic")
	} else if c.APNs.KeyPEM != "" {
		if !AppleID(c.APNs.TeamID) {
			errs = append(errs, "PLAIN_APNS_TEAM_ID (or PLAIN_APPLE_TEAM_ID) must be 10 uppercase letters and digits")
		}
		if !AppleID(c.APNs.KeyID) {
			errs = append(errs, "PLAIN_APNS_KEY_ID must be 10 uppercase letters and digits")
		}
		if c.APNs.Key, err = ParseP8(c.APNs.KeyPEM); err != nil {
			errs = append(errs, "PLAIN_APNS_PRIVATE_KEY "+err.Error())
		}
	}
	c.RestoreID, c.DBMoved = get("PLAIN_RESTORE_ID"), get("PLAIN_DB_MOVED")
	c.SupportEmail = get("PLAIN_SUPPORT_EMAIL")
	c.DevAuthSecret = get("PLAIN_DEV_AUTH_SECRET")
	if c.DevAuthSecret != "" {
		if c.Env != "dev" {
			errs = append(errs, "PLAIN_DEV_AUTH_SECRET is for the dev environment only")
		} else if len(c.DevAuthSecret) < 32 {
			errs = append(errs, "PLAIN_DEV_AUTH_SECRET must be at least 32 characters")
		}
	}
	c.ResendAPIKey = get("PLAIN_RESEND_API_KEY")
	c.MailFrom = def(get("PLAIN_MAIL_FROM"), "Plain <signin@plainbrowser.com>")
	c.Mail = get("PLAIN_MAIL")
	if c.Mail == "" {
		switch {
		case c.ResendAPIKey != "":
			c.Mail = "resend"
		case c.Env == "dev":
			c.Mail = "log"
		default:
			c.Mail = "off"
		}
	}
	switch c.Mail {
	case "resend":
		if c.ResendAPIKey == "" {
			errs = append(errs, "PLAIN_MAIL=resend needs PLAIN_RESEND_API_KEY")
		}
	case "log":
		if c.Env != "dev" {
			errs = append(errs, "PLAIN_MAIL=log is for the dev environment only")
		}
	case "off":
	default:
		errs = append(errs, "PLAIN_MAIL must be resend, log or off")
	}
	c.MailDailyBudget, c.StorageBudgetBytes = mailDailyBudget, storageBudgetBytes
	c.HistoryReadAccountBytes, c.HistoryReadTotalBytes = historyReadAccountBytes, historyReadTotalBytes
	for _, b := range []struct {
		name string
		dst  *int64
	}{{"PLAIN_HISTORY_READ_ACCOUNT_BYTES", &c.HistoryReadAccountBytes}, {"PLAIN_HISTORY_READ_TOTAL_BYTES", &c.HistoryReadTotalBytes}} {
		if v := get(b.name); v != "" {
			// At least 1 MiB (one page fits), at most 1 TiB (the counters
			// count KiB in a 32-bit column).
			n, err := strconv.ParseInt(v, 10, 64)
			if err != nil || n < 1<<20 || n > 1<<40 {
				errs = append(errs, b.name+" must be a byte count from 1 MiB to 1 TiB")
			} else {
				*b.dst = n
			}
		}
	}
	if v := get("PLAIN_MAIL_DAILY_BUDGET"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 1_000_000 {
			errs = append(errs, "PLAIN_MAIL_DAILY_BUDGET must be 1 to 1000000")
		} else {
			c.MailDailyBudget = n
		}
	}
	if v := get("PLAIN_STORAGE_BUDGET_BYTES"); v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 1 {
			errs = append(errs, "PLAIN_STORAGE_BUDGET_BYTES must be a byte count")
		} else {
			c.StorageBudgetBytes = n
		}
	}
	if c.BlockedWords, err = wordlist.Load(get(wordlist.Var)); err != nil {
		errs = append(errs, err.Error())
	}
	c.ReportAlerts = DefaultReportAlerts()
	if v := strings.TrimSpace(get("PLAIN_REPORT_ALERT_EMAIL")); v != "" {
		// One bare address: never echoed in the error.
		if a, err := mail.ParseAddress(v); err != nil || a.Address != v || a.Name != "" {
			errs = append(errs, "PLAIN_REPORT_ALERT_EMAIL must be one email address")
		} else {
			c.ReportAlertEmail = v
		}
	}
	if v := get("PLAIN_AUTO_HOLD_REPORTERS"); v != "" {
		// Never 1: one person alone never hides a comment.
		n, err := strconv.Atoi(v)
		if err != nil || n == 1 || n < 0 || n > 100 {
			errs = append(errs, "PLAIN_AUTO_HOLD_REPORTERS must be 0 (off) or 2 to 100")
		} else {
			c.ReportAlerts.HoldReporters = n
		}
	}
	review, reviewErrs := loadReview(get, c.WebHost)
	c.Review = review
	errs = append(errs, reviewErrs...)
	team, teamErrs := loadTeam(get)
	c.Team = team
	errs = append(errs, teamErrs...)
	agent, agentErrs := loadAgent(get, team.Account)
	c.Agent = agent
	errs = append(errs, agentErrs...)
	pk, pkErrs := loadPackages(get, c.Env)
	c.Packages = pk
	errs = append(errs, pkErrs...)
	c.GetPlainURL = get("GET_PLAIN_URL")
	c.GetPlainAuto = get("GET_PLAIN_AUTO") != "0"
	key, err := decodeKey(get("PLAIN_RATE_KEY"))
	if err != nil {
		errs = append(errs, "PLAIN_RATE_KEY must be base64url of at least 32 bytes")
	}
	c.RateKey = key
	switch c.LogLevel {
	case "debug", "info", "warn", "error":
	default:
		errs = append(errs, "PLAIN_LOG_LEVEL must be debug, info, warn or error")
	}
	if c.Env == "prod" {
		errs = append(errs, requireProd(c)...)
	}
	if len(errs) > 0 {
		return Config{}, errors.New("config: " + strings.Join(errs, "; "))
	}
	return c, nil
}

// loadPackages reads the aggregator's settings. Errors name the variable,
// never its value.
func loadPackages(get Getenv, env string) (Packages, []string) {
	p := Packages{Provider: get("PLAIN_PACKAGES_PROVIDER"), APIKey: get("PLAIN_PACKAGES_API_KEY")}
	var errs []string
	if p.Provider == "" && p.APIKey != "" {
		p.Provider = "17track"
	}
	switch p.Provider {
	case "17track", "aftership":
		if p.APIKey == "" {
			errs = append(errs, "PLAIN_PACKAGES_PROVIDER="+p.Provider+" needs PLAIN_PACKAGES_API_KEY")
		}
	case "fake":
		if env != "dev" {
			errs = append(errs, "PLAIN_PACKAGES_PROVIDER=fake is for the dev environment only")
		}
		if p.APIKey != "" {
			errs = append(errs, "PLAIN_PACKAGES_API_KEY is set but PLAIN_PACKAGES_PROVIDER is fake")
		}
	case "":
	default:
		errs = append(errs, "PLAIN_PACKAGES_PROVIDER must be 17track, aftership or fake")
	}
	if v := get("PLAIN_PACKAGES_DAILY_BUDGET"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 1_000_000 {
			errs = append(errs, "PLAIN_PACKAGES_DAILY_BUDGET must be 1 to 1000000")
		} else {
			p.DailyBudget = n
		}
	}
	return p, errs
}

// requireProd names every setting production needs that is missing (M32):
// without each one the service would start "healthy" with a feature
// silently broken. Values are never echoed, only names.
func requireProd(c Config) []string {
	var missing []string
	need := func(ok bool, what string) {
		if !ok {
			missing = append(missing, what)
		}
	}
	need(c.AppleKeyPEM != "", "PLAIN_APPLE_TEAM_ID, PLAIN_APPLE_KEY_ID and PLAIN_APPLE_PRIVATE_KEY (Sign in with Apple)")
	need(c.APNs.KeyPEM != "", "PLAIN_APNS_KEY_ID and PLAIN_APNS_PRIVATE_KEY (push)")
	need(c.Bucket.Endpoint != "", "PLAIN_BUCKET_* (attachments and the deletion list)")
	need(c.Mail == "resend", "PLAIN_RESEND_API_KEY (email sign-in)")
	need(c.TrustProxyHeader, "PLAIN_TRUST_PROXY=1 (per-address rate limits behind Railway's edge)")
	need(supportAddress(c.SupportEmail), "PLAIN_SUPPORT_EMAIL (the /support page and the ban notice)")
	need(c.DBVolumeBytes > 0, "PLAIN_DB_VOLUME_BYTES (the disk check)")
	need(c.HostRouting, "PLAIN_HOST_ROUTING on (the API and web hosts apart)")
	need(c.BlockedWords.Source != wordlist.SourceDefault, "PLAIN_BLOCKED_WORDS (the Site Comments word list, or builtin for the built-in one)")
	if len(missing) == 0 {
		return nil
	}
	return []string{"prod needs " + strings.Join(missing, ", ")}
}

// loadReview reads the review sign-ins. An address must be at webHost or
// its parent domain (plainbrowser.com), so a mistyped setting can never
// name a stranger's mailbox; a code is 6 digits, not a repeated digit or a
// straight run, and the two codes differ. Errors name the variable, never
// its value.
func loadReview(get Getenv, webHost string) ([]ReviewSignIn, []string) {
	var out []ReviewSignIn
	var errs []string
	for _, v := range []struct{ role, email, code string }{
		{"reviewer", "PLAIN_REVIEW_EMAIL", "PLAIN_REVIEW_CODE"},
		{"team", "PLAIN_REVIEW_TEAM_EMAIL", "PLAIN_REVIEW_TEAM_CODE"},
	} {
		email, code := strings.ToLower(strings.TrimSpace(get(v.email))), strings.TrimSpace(get(v.code))
		if email == "" && code == "" {
			continue
		}
		if email == "" || code == "" {
			errs = append(errs, v.email+" and "+v.code+" go together")
			continue
		}
		if !reviewAddress(email, webHost) {
			errs = append(errs, v.email+" must be an address at "+webHost+" or its parent domain")
			continue
		}
		if !ReviewCodeStrong(code) {
			errs = append(errs, v.code+" must be 6 random digits (not one digit repeated or a straight run)")
			continue
		}
		out = append(out, ReviewSignIn{Role: v.role, Email: email, Code: code})
	}
	if len(out) == 2 && (out[0].Email == out[1].Email || out[0].Code == out[1].Code) {
		errs = append(errs, "PLAIN_REVIEW_EMAIL and PLAIN_REVIEW_TEAM_EMAIL, and their codes, must differ")
	}
	return out, errs
}

// Agent is the agents' account's sign-in (POST /v1/auth/agent). With
// either variable unset the route answers 404 and its sessions end, so
// unsetting one is the revoke: the server still starts (Partial says
// which is missing, and check-config refuses it so a deploy never ships
// it by mistake).
type Agent struct {
	// Account is PLAIN_AGENT_ACCOUNT: the account id of @plain.dev.
	Account ids.ID
	// SecretHash is PLAIN_AGENT_SECRET_HASH decoded: the 32-byte hash of
	// the CLI's secret (auth.AgentSecretHash). The secret itself never
	// leaves the owner's Mac; the server holds only this.
	SecretHash []byte
	// Partial names the one variable set without the other ("" when both
	// or neither); the sign-in is then off.
	Partial string
}

// On reports whether the agents' sign-in is configured.
func (a Agent) On() bool { return a.Account != ids.Nil && len(a.SecretHash) == 32 }

// loadAgent reads the agents' account's settings: the hash exactly 32
// bytes of base64url, never Plain Team's account; one variable alone
// turns the sign-in off (Partial), it does not stop the server. Errors
// name the variable, never its value.
func loadAgent(get Getenv, team ids.ID) (Agent, []string) {
	var a Agent
	var errs []string
	acct := strings.TrimSpace(get("PLAIN_AGENT_ACCOUNT"))
	hash := strings.TrimSpace(get("PLAIN_AGENT_SECRET_HASH"))
	if acct == "" && hash == "" {
		return a, nil
	}
	if acct == "" || hash == "" {
		missing := "PLAIN_AGENT_SECRET_HASH"
		if acct == "" {
			missing = "PLAIN_AGENT_ACCOUNT"
		}
		return Agent{Partial: missing + " is unset: the agents' sign-in is off (PLAIN_AGENT_ACCOUNT and PLAIN_AGENT_SECRET_HASH go together)"}, nil
	}
	id, err := ids.Parse(strings.ToLower(acct))
	if err != nil || id == ids.Nil {
		errs = append(errs, "PLAIN_AGENT_ACCOUNT must be an account id")
	} else if id == team {
		errs = append(errs, "PLAIN_AGENT_ACCOUNT must not be Plain Team's account")
	}
	b, err := base64.RawURLEncoding.Strict().DecodeString(strings.TrimRight(hash, "="))
	if err != nil || len(b) != 32 {
		errs = append(errs, "PLAIN_AGENT_SECRET_HASH must be 32 bytes in base64url")
	}
	if len(errs) > 0 {
		return Agent{}, errs
	}
	return Agent{Account: id, SecretHash: b}, nil
}

// loadTeam reads Plain Team's settings. The secret needs the account; the secret is exactly 32 bytes of base64url, so it
// cannot be guessed. Errors name the variable, never its value.
func loadTeam(get Getenv) (Team, []string) {
	var t Team
	var errs []string
	if v := strings.TrimSpace(get("PLAIN_TEAM_ACCOUNT")); v != "" {
		id, err := ids.Parse(strings.ToLower(v))
		if err != nil || id == ids.Nil {
			errs = append(errs, "PLAIN_TEAM_ACCOUNT must be an account id")
		} else {
			t.Account = id
		}
	}
	if v := strings.TrimSpace(get("PLAIN_TEAM_SECRET")); v != "" {
		b, err := base64.RawURLEncoding.Strict().DecodeString(strings.TrimRight(v, "="))
		if err != nil || len(b) != 32 {
			errs = append(errs, "PLAIN_TEAM_SECRET must be 32 random bytes in base64url")
		} else {
			t.Secret = b
		}
	}
	if t.Account == ids.Nil && t.Secret != nil {
		errs = append(errs, "PLAIN_TEAM_SECRET needs PLAIN_TEAM_ACCOUNT")
	}
	errs = append(errs, loadTeamAI(get, &t)...)
	return t, errs
}

// reviewAddress is a plain address (the shape auth's NormalizeEmail
// accepts) whose domain is webHost or the domain webHost sits under.
func reviewAddress(email, webHost string) bool {
	if !supportAddress(email) {
		return false
	}
	at := strings.IndexByte(email, '@')
	domain := email[at+1:]
	if !strings.Contains(domain, ".") || strings.HasPrefix(domain, ".") || strings.HasSuffix(domain, ".") || strings.Contains(domain, "..") {
		return false
	}
	webHost = strings.ToLower(webHost)
	return domain == webHost || strings.HasSuffix(webHost, "."+domain)
}

// ReviewCodeStrong reports whether code is 6 ASCII digits that are not a
// guessable pattern: one digit repeated, or a straight run up or down.
func ReviewCodeStrong(code string) bool {
	if len(code) != 6 || strings.Trim(code, "0123456789") != "" {
		return false
	}
	same, up, down := true, true, true
	for i := 1; i < len(code); i++ {
		d := int(code[i]) - int(code[i-1])
		same = same && d == 0
		up = up && (d == 1 || d == -9)
		down = down && (d == -1 || d == 9)
	}
	return !same && !up && !down
}

// supportAddress is web's rule for a published address: one "@", no
// space, quote, bracket or control character, at most 254 bytes.
func supportAddress(v string) bool {
	if len(v) < 3 || len(v) > 254 || strings.Count(v, "@") != 1 || strings.HasPrefix(v, "@") || strings.HasSuffix(v, "@") {
		return false
	}
	for _, r := range v {
		if r <= ' ' || r >= 0x7f || strings.ContainsRune(`"'<>&?#,;:\/`, r) {
			return false
		}
	}
	return true
}

// ParseP8 reads an Apple .p8 key (Sign in with Apple, APNs): a PKCS#8
// P-256 private key. Accepted forms, because a Railway variable often
// loses the PEM's line breaks: the PEM text as downloaded; the PEM with its
// line breaks written as a literal \n; the whole PEM file base64-encoded
// (`base64 -i AuthKey.p8`); or the bare base64 body without the BEGIN and
// END lines. Its error says what is wrong, never the value.
func ParseP8(v string) (*ecdsa.PrivateKey, error) {
	v = strings.TrimSpace(strings.ReplaceAll(v, `\n`, "\n"))
	var der []byte
	if strings.Contains(v, "-----BEGIN") {
		block, _ := pem.Decode([]byte(v))
		if block == nil {
			return nil, errors.New("is not a readable PEM key (check the BEGIN and END lines)")
		}
		der = block.Bytes
	} else {
		raw, ok := decodeBase64(strings.Join(strings.Fields(v), ""))
		if !ok {
			return nil, errors.New("is neither PEM text nor base64")
		}
		if bytes.Contains(raw, []byte("-----BEGIN")) {
			block, _ := pem.Decode(raw)
			if block == nil {
				return nil, errors.New("is base64 of text that is not a readable PEM key")
			}
			der = block.Bytes
		} else {
			der = raw
		}
	}
	k, err := x509.ParsePKCS8PrivateKey(der)
	if err != nil {
		return nil, errors.New("is not a PKCS#8 private key (use the .p8 file Apple gives)")
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok || ec.Curve != elliptic.P256() {
		return nil, errors.New("is not a P-256 key (use the .p8 file Apple gives)")
	}
	return ec, nil
}

func decodeBase64(s string) ([]byte, bool) {
	if s == "" {
		return nil, false
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(s); err == nil {
			return b, true
		}
	}
	return nil, false
}

// AppleID is Apple's form of a team or key id: 10 uppercase letters and
// digits.
func AppleID(s string) bool {
	if len(s) != 10 {
		return false
	}
	for _, r := range s {
		if (r < 'A' || r > 'Z') && (r < '0' || r > '9') {
			return false
		}
	}
	return true
}

func def(v, d string) string {
	if v == "" {
		return d
	}
	return v
}

func decodeKey(s string) ([]byte, error) {
	b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(s, "="))
	if err != nil {
		return nil, err
	}
	if len(b) < 32 {
		return nil, fmt.Errorf("short key")
	}
	return b, nil
}

func btoi(b bool) int {
	if b {
		return 1
	}
	return 0
}
