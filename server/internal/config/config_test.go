package config

import (
	"strings"
	"testing"
)

const key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" // 32 zero bytes

func env(m map[string]string) Getenv { return func(k string) string { return m[k] } }

func TestLoadDefaults(t *testing.T) {
	c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Env != "dev" || c.Addr != "127.0.0.1:8080" || c.DBMaxConns != 20 || len(c.RateKey) != 32 || c.TrustProxyHeader {
		t.Fatalf("defaults: %+v", c)
	}
}

func TestLoadPortWins(t *testing.T) {
	c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key,
		"PLAIN_TOMBSTONE_KEY": key, "PORT": "9000", "PLAIN_ADDR": "127.0.0.1:1", "PLAIN_ENV": "prod", "PLAIN_TRUST_PROXY": "1"}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Addr != ":9000" || c.Env != "prod" || !c.TrustProxyHeader {
		t.Fatalf("%+v", c)
	}
}

func TestLoadRefusals(t *testing.T) {
	base := map[string]string{"DATABASE_URL": "postgres://secret@x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	cases := map[string]map[string]string{
		"DATABASE_URL":           {"DATABASE_URL": ""},
		"PLAIN_RATE_KEY":         {"PLAIN_RATE_KEY": "c2hvcnQ"},
		"PLAIN_ENV":              {"PLAIN_ENV": "staging"},
		"PORT":                   {"PORT": "http"},
		"PLAIN_LOG_LEVEL":        {"PLAIN_LOG_LEVEL": "loud"},
		"PLAIN_DB_MAX_CONNS":     {"PLAIN_DB_MAX_CONNS": "3"},
		"PLAIN_SHUTDOWN_GRACE_S": {"PLAIN_SHUTDOWN_GRACE_S": "-1"},
		"PLAIN_DB_VOLUME_BYTES":  {"PLAIN_DB_VOLUME_BYTES": "big"},
		"PLAIN_API_HOST":         {"PLAIN_API_HOST": "x.example", "PLAIN_WEB_HOST": "X.example"},
		"PLAIN_TOMBSTONE_KEY":    {"PLAIN_TOMBSTONE_KEY": ""},
		"PLAIN_PASSKEY_ORIGIN":   {"PLAIN_PASSKEY_ORIGIN": "https://plainbrowser.com/"},
		"PLAIN_APPLE_TEAM_ID":    {"PLAIN_APPLE_TEAM_ID": "T"},
	}
	for want, over := range cases {
		m := map[string]string{}
		for k, v := range base {
			m[k] = v
		}
		for k, v := range over {
			m[k] = v
		}
		_, err := Load(env(m))
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: got %v", want, err)
		}
		if err != nil && strings.Contains(err.Error(), "secret") {
			t.Errorf("%s: error leaks the database URL", want)
		}
	}
}

func TestEnvironmentIdentifiers(t *testing.T) {
	base := map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	dev, err := Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if dev.PasskeyRPID != "dev.plainbrowser.com" || dev.PasskeyOrigin != "https://dev.plainbrowser.com" ||
		len(dev.AppleAudiences) != 1 || dev.AppleAudiences[0] != "dev.abrahamgonzalez.plainbrowser.dev" {
		t.Fatalf("dev: %+v", dev)
	}
	base["PLAIN_ENV"] = "prod"
	prod, err := Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if prod.PasskeyRPID != "plainbrowser.com" || prod.PasskeyOrigin != "https://plainbrowser.com" ||
		prod.AppleAudiences[0] != "dev.abrahamgonzalez.plainbrowser" {
		t.Fatalf("prod: %+v", prod)
	}
}

func TestWebSettings(t *testing.T) {
	base := map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	c, err := Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if !c.HostRouting || c.APIHost != "api.dev.plainbrowser.com" || c.WebHost != "dev.plainbrowser.com" ||
		c.AppScheme != "plainbrowser.dev" || !c.GetPlainAuto || c.GetPlainURL != "" {
		t.Fatalf("%+v", c)
	}
	base["PLAIN_ENV"], base["PLAIN_HOST_ROUTING"], base["GET_PLAIN_AUTO"] = "prod", "0", "0"
	// A bad link value must never stop the service: Load accepts it.
	base["GET_PLAIN_URL"] = "http://evil.example/"
	c, err = Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if c.HostRouting || c.APIHost != "api.plainbrowser.com" || c.WebHost != "plainbrowser.com" ||
		c.AppScheme != "plainbrowser" || c.GetPlainAuto || c.GetPlainURL != "http://evil.example/" {
		t.Fatalf("%+v", c)
	}
}

func TestDevAuthSecretIsDevOnly(t *testing.T) {
	base := map[string]string{
		"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"PLAIN_TOMBSTONE_KEY": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
	}
	load := func(over map[string]string) (Config, error) {
		return Load(func(k string) string {
			if v, ok := over[k]; ok {
				return v
			}
			return base[k]
		})
	}
	long := "0123456789012345678901234567890123456789"
	if c, err := load(map[string]string{"PLAIN_DEV_AUTH_SECRET": long}); err != nil || c.DevAuthSecret != long {
		t.Fatalf("dev: %v", err)
	}
	if _, err := load(map[string]string{"PLAIN_ENV": "prod", "PLAIN_DEV_AUTH_SECRET": long}); err == nil {
		t.Fatal("prod accepted PLAIN_DEV_AUTH_SECRET")
	}
	if _, err := load(map[string]string{"PLAIN_DEV_AUTH_SECRET": "short"}); err == nil {
		t.Fatal("a short secret was accepted")
	}
}

func TestMailModes(t *testing.T) {
	base := map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	load := func(over map[string]string) (Config, error) {
		return Load(func(k string) string {
			if v, ok := over[k]; ok {
				return v
			}
			return base[k]
		})
	}
	if c, err := load(nil); err != nil || c.Mail != "log" || c.MailFrom != "Plain <signin@plainbrowser.com>" {
		t.Fatalf("dev default: %q %v", c.Mail, err)
	}
	if c, err := load(map[string]string{"PLAIN_RESEND_API_KEY": "re_x"}); err != nil || c.Mail != "resend" {
		t.Fatalf("key: %q %v", c.Mail, err)
	}
	if _, err := load(map[string]string{"PLAIN_MAIL": "resend"}); err == nil {
		t.Fatal("resend without a key was accepted")
	}
	if _, err := load(map[string]string{"PLAIN_ENV": "prod", "PLAIN_MAIL": "log"}); err == nil || !strings.Contains(err.Error(), "PLAIN_MAIL=log") {
		t.Fatalf("prod accepted log mail: %v", err)
	}
	if _, err := load(map[string]string{"PLAIN_MAIL": "pigeon"}); err == nil {
		t.Fatal("an unknown mode was accepted")
	}
}
