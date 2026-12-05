package config

import (
	"strings"
	"testing"
)

const key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" // 32 zero bytes

func env(m map[string]string) Getenv { return func(k string) string { return m[k] } }

func TestLoadDefaults(t *testing.T) {
	c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Env != "dev" || c.Addr != "127.0.0.1:8080" || c.DBMaxConns != 20 || len(c.RateKey) != 32 || c.TrustProxyHeader {
		t.Fatalf("defaults: %+v", c)
	}
}

func TestLoadPortWins(t *testing.T) {
	c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key,
		"PORT": "9000", "PLAIN_ADDR": "127.0.0.1:1", "PLAIN_ENV": "prod", "PLAIN_TRUST_PROXY": "1"}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Addr != ":9000" || c.Env != "prod" || !c.TrustProxyHeader {
		t.Fatalf("%+v", c)
	}
}

func TestLoadRefusals(t *testing.T) {
	base := map[string]string{"DATABASE_URL": "postgres://secret@x", "PLAIN_RATE_KEY": key}
	cases := map[string]map[string]string{
		"DATABASE_URL":           {"DATABASE_URL": ""},
		"PLAIN_RATE_KEY":         {"PLAIN_RATE_KEY": "c2hvcnQ"},
		"PLAIN_ENV":              {"PLAIN_ENV": "staging"},
		"PORT":                   {"PORT": "http"},
		"PLAIN_LOG_LEVEL":        {"PLAIN_LOG_LEVEL": "loud"},
		"PLAIN_DB_MAX_CONNS":     {"PLAIN_DB_MAX_CONNS": "1"},
		"PLAIN_SHUTDOWN_GRACE_S": {"PLAIN_SHUTDOWN_GRACE_S": "-1"},
		"PLAIN_DB_VOLUME_BYTES":  {"PLAIN_DB_VOLUME_BYTES": "big"},
		"PLAIN_GET_URL":          {"PLAIN_GET_URL": "http://example.com/x"},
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
