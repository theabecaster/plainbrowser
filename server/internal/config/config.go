// Package config reads the server's settings from environment variables.
// Nothing is read from files, so the same binary runs locally, in tests and
// on Railway.
package config

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Config is every setting the server reads at start.
type Config struct {
	// Env is "dev" or "prod" (auth §3). It selects nothing by itself; the
	// identifiers below are set per environment.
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
	// RateKey keys the HMAC of source addresses (auth §11). At least 32 bytes.
	RateKey []byte
	// TrustProxyHeader says whether X-Real-IP is set by a trusted edge
	// (Railway). Off, the connection's remote address is used.
	TrustProxyHeader bool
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
}

// Getenv is os.Getenv's shape, injected for tests.
type Getenv func(string) string

// Load reads and validates the configuration.
func Load(get Getenv) (Config, error) {
	c := Config{
		Env:              def(get("PLAIN_ENV"), "dev"),
		Addr:             def(get("PLAIN_ADDR"), "127.0.0.1:8080"),
		HealthAddr:       get("PLAIN_HEALTH_ADDR"),
		DatabaseURL:      get("DATABASE_URL"),
		LogLevel:         def(get("PLAIN_LOG_LEVEL"), "info"),
		TrustProxyHeader: get("PLAIN_TRUST_PROXY") == "1",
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
		errs = append(errs, "PLAIN_ENV must be dev or prod")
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
	if len(errs) > 0 {
		return Config{}, errors.New("config: " + strings.Join(errs, "; "))
	}
	return c, nil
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
