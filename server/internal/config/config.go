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
	// GetURL is where GET /get redirects: the public beta link today, the
	// App Store later. Empty: /get answers 404.
	GetURL string
	// DBVolumeBytes is PLAIN_DB_VOLUME_BYTES for the disk check (operations 9.2).
	DBVolumeBytes int64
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
	if v := get("PLAIN_DB_MAX_CONNS"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 2 || n > 500 {
			errs = append(errs, "PLAIN_DB_MAX_CONNS must be 2 to 500")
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
	if v := get("PLAIN_GET_URL"); v != "" {
		u, err := url.Parse(v)
		if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
			errs = append(errs, "PLAIN_GET_URL must be an https URL")
		} else {
			c.GetURL = u.String()
		}
	}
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
