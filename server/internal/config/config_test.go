package config

import (
	"bytes"
	"compress/gzip"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/wordlist"
)

const key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" // 32 zero bytes

func env(m map[string]string) Getenv { return func(k string) string { return m[k] } }

// p8 returns a fresh .p8 key on curve, as Apple's download (PEM PKCS#8).
func p8(t testing.TB, curve elliptic.Curve) string {
	t.Helper()
	k, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}

var goodP8 = func() string {
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}()

// withProd adds every setting production requires (requireProd) to m,
// with stand-in values: Load checks presence and shape, not the keys.
func withProd(m map[string]string) map[string]string {
	out := map[string]string{"PLAIN_ENV": "prod", "PLAIN_APPLE_TEAM_ID": "ABCDE12345", "PLAIN_APPLE_KEY_ID": "KEY1234567",
		"PLAIN_APPLE_PRIVATE_KEY": goodP8, "PLAIN_APNS_KEY_ID": "KEY7654321", "PLAIN_APNS_PRIVATE_KEY": goodP8,
		"PLAIN_BUCKET_ENDPOINT": "https://bucket.example", "PLAIN_BUCKET_NAME": "b", "PLAIN_BUCKET_ACCESS_KEY_ID": "a",
		"PLAIN_BUCKET_SECRET_ACCESS_KEY": "s", "PLAIN_RESEND_API_KEY": "re_x", "PLAIN_TRUST_PROXY": "1",
		"PLAIN_SUPPORT_EMAIL": "help@example.com", "PLAIN_DB_VOLUME_BYTES": "1000000000",
		"PLAIN_BLOCKED_WORDS": "builtin"}
	for k, v := range m {
		if k != "PLAIN_ENV" {
			out[k] = v
		}
	}
	return out
}

// M32: in prod every needed setting is required at start, and PLAIN_ENV
// is required everywhere.
func TestProdRequires(t *testing.T) {
	base := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
	if _, err := Load(env(base)); err != nil {
		t.Fatal(err)
	}
	for name, drop := range map[string][]string{
		"PLAIN_APPLE_TEAM_ID":   {"PLAIN_APPLE_TEAM_ID", "PLAIN_APPLE_KEY_ID", "PLAIN_APPLE_PRIVATE_KEY"},
		"PLAIN_APNS_KEY_ID":     {"PLAIN_APNS_KEY_ID", "PLAIN_APNS_PRIVATE_KEY"},
		"PLAIN_BUCKET_*":        {"PLAIN_BUCKET_ENDPOINT", "PLAIN_BUCKET_NAME", "PLAIN_BUCKET_ACCESS_KEY_ID", "PLAIN_BUCKET_SECRET_ACCESS_KEY"},
		"PLAIN_RESEND_API_KEY":  {"PLAIN_RESEND_API_KEY"},
		"PLAIN_TRUST_PROXY=1":   {"PLAIN_TRUST_PROXY"},
		"PLAIN_SUPPORT_EMAIL":   {"PLAIN_SUPPORT_EMAIL"},
		"PLAIN_DB_VOLUME_BYTES": {"PLAIN_DB_VOLUME_BYTES"},
		"PLAIN_BLOCKED_WORDS":   {"PLAIN_BLOCKED_WORDS"},
	} {
		m := map[string]string{}
		for k, v := range base {
			m[k] = v
		}
		for _, k := range drop {
			delete(m, k)
		}
		_, err := Load(env(m))
		if err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s: got %v", name, err)
		}
		if err != nil && (strings.Contains(err.Error(), "re_x") || strings.Contains(err.Error(), "PRIVATE KEY")) {
			t.Errorf("%s: error leaks a value: %v", name, err)
		}
	}
	// Mail off and host routing off are refused too.
	for name, over := range map[string][2]string{"PLAIN_RESEND_API_KEY": {"PLAIN_MAIL", "off"}, "PLAIN_HOST_ROUTING": {"PLAIN_HOST_ROUTING", "0"},
		"PLAIN_SUPPORT_EMAIL": {"PLAIN_SUPPORT_EMAIL", "nobody"}} {
		m := map[string]string{}
		for k, v := range base {
			m[k] = v
		}
		m[over[0]] = over[1]
		if _, err := Load(env(m)); err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s=%s: got %v", over[0], over[1], err)
		}
	}
	// PLAIN_ENV unset: never a silent dev default.
	dev := map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	if _, err := Load(env(dev)); err == nil || !strings.Contains(err.Error(), "PLAIN_ENV is required") {
		t.Fatalf("no PLAIN_ENV: %v", err)
	}
	// Dev needs none of the production settings.
	dev["PLAIN_ENV"] = "dev"
	if _, err := Load(env(dev)); err != nil {
		t.Fatal(err)
	}
}

func TestBudgets(t *testing.T) {
	base := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	c, err := Load(env(base))
	if err != nil || c.MailDailyBudget != 90 || c.StorageBudgetBytes != 50<<30 || c.TrustCloudflare {
		t.Fatalf("%+v %v", c, err)
	}
	base["PLAIN_MAIL_DAILY_BUDGET"], base["PLAIN_STORAGE_BUDGET_BYTES"], base["PLAIN_TRUST_CLOUDFLARE"] = "5000", "1000", "1"
	if c, err = Load(env(base)); err != nil || c.MailDailyBudget != 5000 || c.StorageBudgetBytes != 1000 || !c.TrustCloudflare {
		t.Fatalf("%+v %v", c, err)
	}
	base["PLAIN_MAIL_DAILY_BUDGET"] = "0"
	if _, err := Load(env(base)); err == nil {
		t.Fatal("a zero budget was accepted")
	}
	// N17: the history read budgets.
	delete(base, "PLAIN_MAIL_DAILY_BUDGET")
	if c, err = Load(env(base)); err != nil || c.HistoryReadAccountBytes != 256<<20 || c.HistoryReadTotalBytes != 4<<30 {
		t.Fatalf("history defaults: %d %d %v", c.HistoryReadAccountBytes, c.HistoryReadTotalBytes, err)
	}
	base["PLAIN_HISTORY_READ_ACCOUNT_BYTES"], base["PLAIN_HISTORY_READ_TOTAL_BYTES"] = "2097152", "1099511627776"
	if c, err = Load(env(base)); err != nil || c.HistoryReadAccountBytes != 2<<20 || c.HistoryReadTotalBytes != 1<<40 {
		t.Fatalf("history overrides: %d %d %v", c.HistoryReadAccountBytes, c.HistoryReadTotalBytes, err)
	}
	for _, bad := range []string{"0", "1000", "1099511627777", "lots"} {
		base["PLAIN_HISTORY_READ_TOTAL_BYTES"] = bad
		if _, err := Load(env(base)); err == nil || !strings.Contains(err.Error(), "PLAIN_HISTORY_READ_TOTAL_BYTES") {
			t.Fatalf("%q: %v", bad, err)
		}
	}
}

// N1: the .p8 keys are parsed by Load, before any database work. A key
// Railway mangled is refused at once and by name; the forms a variable
// commonly takes are accepted; the value never shows in the error.
func TestP8Keys(t *testing.T) {
	good := p8(t, elliptic.P256())
	lines := strings.Split(strings.TrimSpace(good), "\n")
	body := strings.Join(lines[1:len(lines)-1], "") // the base64 body without BEGIN and END
	accepted := map[string]string{
		"as downloaded":       good,
		"escaped line breaks": strings.ReplaceAll(good, "\n", `\n`),
		"base64-wrapped PEM":  base64.StdEncoding.EncodeToString([]byte(good)),
		"base64 PEM with breaks": func() string {
			b := base64.StdEncoding.EncodeToString([]byte(good))
			return b[:40] + "\n" + b[40:]
		}(),
		"bare body": body,
	}
	for name, v := range accepted {
		if _, err := ParseP8(v); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	refused := map[string]string{
		"junk":           "not a key at all",
		"empty PEM":      "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----",
		"cut PEM":        good[:len(good)/2],
		"P-384":          p8(t, elliptic.P384()),
		"base64 of junk": base64.StdEncoding.EncodeToString([]byte("hello there, not a key")),
		"base64 cut PEM": base64.StdEncoding.EncodeToString([]byte(good[:len(good)/2])),
	}
	for name, v := range refused {
		_, err := ParseP8(v)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if len(v) > 8 && strings.Contains(err.Error(), v[len(v)/2:len(v)/2+8]) {
			t.Errorf("%s: error leaks the value: %v", name, err)
		}
	}

	base := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
	c, err := Load(env(base))
	if err != nil || c.AppleKey == nil || c.APNs.Key == nil {
		t.Fatalf("good keys: %v", err)
	}
	// A base64-wrapped PEM in the variable loads.
	m := map[string]string{}
	for k, v := range base {
		m[k] = v
	}
	m["PLAIN_APPLE_PRIVATE_KEY"] = base64.StdEncoding.EncodeToString([]byte(good))
	if c, err := Load(env(m)); err != nil || c.AppleKey == nil {
		t.Fatalf("base64-wrapped: %v", err)
	}
	// A bad key, an id of the wrong shape: refused by name, nothing echoed.
	for name, over := range map[string][2]string{
		"PLAIN_APPLE_PRIVATE_KEY": {"PLAIN_APPLE_PRIVATE_KEY", good[:len(good)/2]},
		"PLAIN_APNS_PRIVATE_KEY":  {"PLAIN_APNS_PRIVATE_KEY", "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"},
		"PLAIN_APPLE_KEY_ID":      {"PLAIN_APPLE_KEY_ID", "key-1"},
		"PLAIN_APNS_KEY_ID":       {"PLAIN_APNS_KEY_ID", "short"},
	} {
		m := map[string]string{}
		for k, v := range base {
			m[k] = v
		}
		m[over[0]] = over[1]
		_, err := Load(env(m))
		if err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s: got %v", name, err)
		}
		if err != nil && (strings.Contains(err.Error(), "PRIVATE KEY-----") || strings.Contains(err.Error(), "MIG")) {
			t.Errorf("%s: error leaks a value: %v", name, err)
		}
	}
}

func TestLoadDefaults(t *testing.T) {
	c, err := Load(env(map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Env != "dev" || c.Addr != "127.0.0.1:8080" || c.DBMaxConns != 20 || c.CountdownPublishConcurrency != 5 || len(c.RateKey) != 32 || c.TrustProxyHeader {
		t.Fatalf("defaults: %+v", c)
	}
}

func TestLoadPortWins(t *testing.T) {
	c, err := Load(env(withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key,
		"PLAIN_TOMBSTONE_KEY": key, "PORT": "9000", "PLAIN_ADDR": "127.0.0.1:1", "PLAIN_TRUST_PROXY": "1"})))
	if err != nil {
		t.Fatal(err)
	}
	if c.Addr != ":9000" || c.Env != "prod" || !c.TrustProxyHeader {
		t.Fatalf("%+v", c)
	}
}

func TestLoadRefusals(t *testing.T) {
	base := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://secret@x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	cases := map[string]map[string]string{
		"DATABASE_URL":           {"DATABASE_URL": ""},
		"PLAIN_RATE_KEY":         {"PLAIN_RATE_KEY": "c2hvcnQ"},
		"PLAIN_ENV is required":  {"PLAIN_ENV": "staging"},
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
	base := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	dev, err := Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if dev.PasskeyRPID != "dev.plainbrowser.com" || dev.PasskeyOrigin != "https://dev.plainbrowser.com" ||
		len(dev.AppleAudiences) != 1 || dev.AppleAudiences[0] != "dev.abrahamgonzalez.plainbrowser.dev" {
		t.Fatalf("dev: %+v", dev)
	}
	prod, err := Load(env(withProd(base)))
	if err != nil {
		t.Fatal(err)
	}
	if prod.PasskeyRPID != "plainbrowser.com" || prod.PasskeyOrigin != "https://plainbrowser.com" ||
		prod.AppleAudiences[0] != "dev.abrahamgonzalez.plainbrowser" {
		t.Fatalf("prod: %+v", prod)
	}
}

func TestWebSettings(t *testing.T) {
	base := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	c, err := Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if !c.HostRouting || c.APIHost != "api.dev.plainbrowser.com" || c.WebHost != "dev.plainbrowser.com" ||
		c.AppScheme != "plainbrowser.dev" || !c.GetPlainAuto || c.GetPlainURL != "" {
		t.Fatalf("%+v", c)
	}
	base = withProd(base)
	base["GET_PLAIN_AUTO"] = "0"
	// A bad link value must never stop the service: Load accepts it.
	base["GET_PLAIN_URL"] = "http://evil.example/"
	c, err = Load(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if !c.HostRouting || c.APIHost != "api.plainbrowser.com" || c.WebHost != "plainbrowser.com" ||
		c.AppScheme != "plainbrowser" || c.GetPlainAuto || c.GetPlainURL != "http://evil.example/" {
		t.Fatalf("%+v", c)
	}
}

func TestDevAuthSecretIsDevOnly(t *testing.T) {
	base := map[string]string{
		"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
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
	base := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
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

// App Review's sign-ins (decisions, "App Review: the review accounts"):
// both pairs go together, each address is at the service's own domain,
// each code is 6 digits that are not a pattern, and no error echoes a value.
func TestReviewSignIns(t *testing.T) {
	base := func() map[string]string {
		return withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key,
			"PLAIN_REVIEW_EMAIL": " Review-AB12@PlainBrowser.com ", "PLAIN_REVIEW_CODE": "480613",
			"PLAIN_REVIEW_TEAM_EMAIL": "team-cd34@plainbrowser.com", "PLAIN_REVIEW_TEAM_CODE": "926175"})
	}
	c, err := Load(env(base()))
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Review) != 2 || c.Review[0] != (ReviewSignIn{"reviewer", "review-ab12@plainbrowser.com", "480613"}) || c.Review[1].Role != "team" {
		t.Fatalf("%+v", c.Review)
	}
	// None set: none.
	m := base()
	for _, k := range []string{"PLAIN_REVIEW_EMAIL", "PLAIN_REVIEW_CODE", "PLAIN_REVIEW_TEAM_EMAIL", "PLAIN_REVIEW_TEAM_CODE"} {
		delete(m, k)
	}
	if c, err := Load(env(m)); err != nil || len(c.Review) != 0 {
		t.Fatalf("unset: %+v %v", c.Review, err)
	}
	// The dev service takes its own host and the parent domain.
	m = map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key,
		"PLAIN_REVIEW_EMAIL": "r@dev.plainbrowser.com", "PLAIN_REVIEW_CODE": "480613",
		"PLAIN_REVIEW_TEAM_EMAIL": "t@plainbrowser.com", "PLAIN_REVIEW_TEAM_CODE": "926175"}
	if c, err := Load(env(m)); err != nil || len(c.Review) != 2 {
		t.Fatalf("dev: %+v %v", c.Review, err)
	}
	for name, over := range map[string]map[string]string{
		"PLAIN_REVIEW_EMAIL and PLAIN_REVIEW_CODE go together": {"PLAIN_REVIEW_CODE": ""},
		"PLAIN_REVIEW_TEAM_EMAIL and PLAIN_REVIEW_TEAM_CODE":   {"PLAIN_REVIEW_TEAM_EMAIL": ""},
		"PLAIN_REVIEW_EMAIL must be an address at":             {"PLAIN_REVIEW_EMAIL": "someone@gmail.com"},
		"PLAIN_REVIEW_TEAM_EMAIL must be an address at":        {"PLAIN_REVIEW_TEAM_EMAIL": "t@evilplainbrowser.com"},
		"PLAIN_REVIEW_CODE must be 6 random digits":            {"PLAIN_REVIEW_CODE": "000000"},
		"PLAIN_REVIEW_TEAM_CODE must be 6 random digits":       {"PLAIN_REVIEW_TEAM_CODE": "1234567"},
		"must differ": {"PLAIN_REVIEW_TEAM_CODE": "480613"},
	} {
		m := base()
		for k, v := range over {
			m[k] = v
		}
		_, err := Load(env(m))
		if err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s: got %v", name, err)
		}
		if err != nil && (strings.Contains(err.Error(), "480613") || strings.Contains(err.Error(), "926175") || strings.Contains(err.Error(), "gmail")) {
			t.Errorf("%s: error leaks a value: %v", name, err)
		}
	}
	for code, strong := range map[string]bool{"480613": true, "000000": false, "123456": false, "654321": false, "789012": false,
		"210987": false, "12345a": false, "112233": true} {
		if ReviewCodeStrong(code) != strong {
			t.Errorf("%s: strong %v", code, !strong)
		}
	}
}

// encodeList is the variable's value for a list's text (made-up entries).
func encodeList(t *testing.T, text string) string {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	_, _ = w.Write([]byte(text))
	_ = w.Close()
	return base64.StdEncoding.EncodeToString(b.Bytes())
}

// PLAIN_BLOCKED_WORDS (docs/research/private-tuning-design.md §2): unset is
// the built-in list in dev and a refusal in prod that names builtin;
// builtin is the built-in list everywhere; a list replaces it; a malformed
// value is refused in every environment, before any database work, and no
// error names an entry.
func TestBlockedWords(t *testing.T) {
	dev := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	prod := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
	with := func(m map[string]string, v string, set bool) map[string]string {
		out := map[string]string{}
		for k, x := range m {
			out[k] = x
		}
		delete(out, wordlist.Var)
		if set {
			out[wordlist.Var] = v
		}
		return out
	}
	builtin := wordlist.Default()
	c, err := Load(env(with(dev, "", false)))
	if err != nil || c.BlockedWords.Source != wordlist.SourceDefault || c.BlockedWords.Hash() != builtin.Hash() {
		t.Fatalf("dev unset: %v %+v", err, c.BlockedWords.Source)
	}
	if _, err := Load(env(with(prod, "", false))); err == nil || !strings.Contains(err.Error(), "PLAIN_BLOCKED_WORDS") || !strings.Contains(err.Error(), "builtin") {
		t.Fatalf("prod unset: %v", err)
	}
	if _, err := Load(env(with(prod, "  ", true))); err == nil || !strings.Contains(err.Error(), "PLAIN_BLOCKED_WORDS") {
		t.Fatalf("prod blank: %v", err)
	}
	for _, m := range []map[string]string{dev, prod} {
		c, err := Load(env(with(m, "builtin", true)))
		if err != nil || c.BlockedWords.Source != wordlist.SourceBuiltin || c.BlockedWords.Hash() != builtin.Hash() {
			t.Fatalf("%s builtin: %v", m["PLAIN_ENV"], err)
		}
		value := encodeList(t, "# made up\nzqxv token\nfrobnitz\n")
		c, err = Load(env(with(m, value+"\n", true)))
		if err != nil || c.BlockedWords.Source != wordlist.SourceEnv || len(c.BlockedWords.Entries) != 2 {
			t.Fatalf("%s list: %v", m["PLAIN_ENV"], err)
		}
		for name, bad := range map[string]string{
			"not base64": "%%%", "cut": value[:len(value)-8], "empty list": encodeList(t, "# nothing\n"),
			"folds to nothing": encodeList(t, "frobnitz\n...\n"),
		} {
			_, err := Load(env(with(m, bad, true)))
			if err == nil || !strings.Contains(err.Error(), "PLAIN_BLOCKED_WORDS") {
				t.Errorf("%s %s: got %v", m["PLAIN_ENV"], name, err)
			}
			if err != nil && (strings.Contains(err.Error(), "frobnitz") || strings.Contains(err.Error(), bad)) {
				t.Errorf("%s %s: the error leaks: %v", m["PLAIN_ENV"], name, err)
			}
		}
	}
}

func TestReportAlertSettings(t *testing.T) {
	base := func(extra map[string]string) map[string]string {
		m := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
		for k, v := range extra {
			m[k] = v
		}
		return m
	}
	// Unset: no address, the defaults.
	c, err := Load(env(base(nil)))
	if err != nil {
		t.Fatal(err)
	}
	if c.ReportAlertEmail != "" || c.ReportAlerts != DefaultReportAlerts() || c.ReportAlerts.HoldReporters != 3 {
		t.Fatalf("defaults: %+v", c.ReportAlerts)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_REPORT_ALERT_EMAIL": "ops@plainbrowser.com", "PLAIN_AUTO_HOLD_REPORTERS": "0"})))
	if err != nil || c.ReportAlertEmail != "ops@plainbrowser.com" || c.ReportAlerts.HoldReporters != 0 {
		t.Fatalf("set: %v %+v", err, c)
	}
	// Refused, naming the variable and never echoing the value.
	for name, v := range map[string]string{"PLAIN_REPORT_ALERT_EMAIL": "Ops <secret-a@x.com>", "PLAIN_AUTO_HOLD_REPORTERS": "1"} {
		for _, bad := range []string{v, "secret-b,x@y.com"} {
			if name == "PLAIN_AUTO_HOLD_REPORTERS" && bad != v {
				bad = "-2"
			}
			_, err := Load(env(base(map[string]string{name: bad})))
			if err == nil || !strings.Contains(err.Error(), name) || strings.Contains(err.Error(), "secret") {
				t.Fatalf("%s=%q: %v", name, bad, err)
			}
		}
	}
}

// Plain Team's variables: the secret needs the account (no sign-up switch:
// every new account is Plain Team's friend); the secret is 32 bytes of base64url; errors never echo values.
func TestTeamSettings(t *testing.T) {
	const id = "0b6c3f9e-5c1e-4b8e-9a5e-6f1d2c3b4a59"
	secret := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))
	base := func(m map[string]string) map[string]string {
		out := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
		for k, v := range m {
			out[k] = v
		}
		// A Plain Team account needs its provider and processor (team_ai_test.go).
		if out["PLAIN_TEAM_ACCOUNT"] != "" {
			out["PLAIN_TEAM_AI_PROVIDER"], out["PLAIN_TEAM_AI_PROCESSOR_OPENAI"], out["PLAIN_TEAM_AI_RETENTION_DAYS"] = "openai", "Example Co.", "30"
		}
		return out
	}
	c, err := Load(env(base(nil)))
	if err != nil || c.Team.Account != [16]byte{} || c.Team.Secret != nil {
		t.Fatalf("unset: %+v %v", c.Team, err)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_TEAM_ACCOUNT": strings.ToUpper(id), "PLAIN_TEAM_SECRET": secret})))
	if err != nil || c.Team.Account.String() != id || !bytes.Equal(c.Team.Secret, bytes.Repeat([]byte{7}, 32)) {
		t.Fatalf("set: %+v %v", c.Team, err)
	}
	short := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{7}, 16))
	for want, m := range map[string]map[string]string{
		"PLAIN_TEAM_ACCOUNT must be an account id":   {"PLAIN_TEAM_ACCOUNT": "plain.team"},
		"PLAIN_TEAM_SECRET must be 32 random bytes":  {"PLAIN_TEAM_ACCOUNT": id, "PLAIN_TEAM_SECRET": short},
		"PLAIN_TEAM_SECRET needs PLAIN_TEAM_ACCOUNT": {"PLAIN_TEAM_SECRET": secret},
	} {
		_, err := Load(env(base(m)))
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v", want, err)
		}
		if err != nil && (strings.Contains(err.Error(), secret) || strings.Contains(err.Error(), short)) {
			t.Errorf("the error echoes the secret")
		}
	}
}

// The agents' sign-in: the hash 32 bytes, never Plain Team's account; one
// variable alone starts with the sign-in off; errors never echo a value.
func TestAgentSettings(t *testing.T) {
	const id = "4f6a2d1c-8e3b-4c7a-9b5d-2e1f0a9c8b7d"
	hash := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{9}, 32))
	base := func(m map[string]string) map[string]string {
		out := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
		for k, v := range m {
			out[k] = v
		}
		if out["PLAIN_TEAM_ACCOUNT"] != "" {
			out["PLAIN_TEAM_AI_PROVIDER"], out["PLAIN_TEAM_AI_PROCESSOR_OPENAI"], out["PLAIN_TEAM_AI_RETENTION_DAYS"] = "openai", "Example Co.", "30"
		}
		return out
	}
	c, err := Load(env(base(nil)))
	if err != nil || c.Agent.On() || c.Agent.SecretHash != nil {
		t.Fatalf("unset: %+v %v", c.Agent, err)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_AGENT_ACCOUNT": strings.ToUpper(id), "PLAIN_AGENT_SECRET_HASH": hash + "="})))
	if err != nil || !c.Agent.On() || c.Agent.Account.String() != id || !bytes.Equal(c.Agent.SecretHash, bytes.Repeat([]byte{9}, 32)) {
		t.Fatalf("set: %+v %v", c.Agent, err)
	}
	// One alone: the server starts with the sign-in off (the revoke).
	for name, m := range map[string]map[string]string{
		"PLAIN_AGENT_SECRET_HASH": {"PLAIN_AGENT_ACCOUNT": id},
		"PLAIN_AGENT_ACCOUNT":     {"PLAIN_AGENT_SECRET_HASH": hash},
	} {
		c, err := Load(env(base(m)))
		if err != nil || c.Agent.On() || !strings.HasPrefix(c.Agent.Partial, name+" is unset") || strings.Contains(c.Agent.Partial, hash) {
			t.Errorf("%s alone missing: %+v %v", name, c.Agent, err)
		}
	}
	short := base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{9}, 16))
	for want, m := range map[string]map[string]string{
		"PLAIN_AGENT_ACCOUNT must be an account id":    {"PLAIN_AGENT_ACCOUNT": "plain.dev", "PLAIN_AGENT_SECRET_HASH": hash},
		"PLAIN_AGENT_SECRET_HASH must be 32 bytes":     {"PLAIN_AGENT_ACCOUNT": id, "PLAIN_AGENT_SECRET_HASH": short},
		"PLAIN_AGENT_ACCOUNT must not be Plain Team's": {"PLAIN_AGENT_ACCOUNT": id, "PLAIN_AGENT_SECRET_HASH": hash, "PLAIN_TEAM_ACCOUNT": id},
	} {
		_, err := Load(env(base(m)))
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v", want, err)
		}
		if err != nil && (strings.Contains(err.Error(), hash) || strings.Contains(err.Error(), short)) {
			t.Errorf("the error echoes the hash")
		}
	}
}

func TestModNoticesVariableIsIgnored(t *testing.T) {
	dev := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	prod := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
	for _, base := range []map[string]string{dev, prod} {
		if _, err := Load(env(base)); err != nil {
			t.Fatalf("%s unset: %v", base["PLAIN_ENV"], err)
		}
		for _, v := range []string{"off", "routes", "all", "bad-value"} {
			m := map[string]string{}
			for k, x := range base {
				m[k] = x
			}
			m["PLAIN_MOD_NOTICES"] = v
			if _, err := Load(env(m)); err != nil {
				t.Errorf("%s PLAIN_MOD_NOTICES=%q: %v", base["PLAIN_ENV"], v, err)
			}
		}
	}
}

func TestCountdownPublishConcurrency(t *testing.T) {
	base := func(extra map[string]string) map[string]string {
		m := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
		for k, v := range extra {
			m[k] = v
		}
		return m
	}
	for _, tc := range []struct {
		maxConns string
		want     int
	}{
		{"", 5},
		{"4", 1},
		{"7", 1},
		{"8", 2},
		{"12", 3},
		{"40", 10},
	} {
		extra := map[string]string{}
		if tc.maxConns != "" {
			extra["PLAIN_DB_MAX_CONNS"] = tc.maxConns
		}
		c, err := Load(env(base(extra)))
		if err != nil || c.CountdownPublishConcurrency != tc.want {
			t.Fatalf("maxConns=%q: got %d err=%v, want %d", tc.maxConns, c.CountdownPublishConcurrency, err, tc.want)
		}
	}
	c, err := Load(env(base(map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "3"})))
	if err != nil || c.CountdownPublishConcurrency != 3 {
		t.Fatalf("override 3: got %d err=%v", c.CountdownPublishConcurrency, err)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "18"})))
	if err != nil || c.CountdownPublishConcurrency != 18 {
		t.Fatalf("override 18: got %d err=%v", c.CountdownPublishConcurrency, err)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_DB_MAX_CONNS": "4", "PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "2"})))
	if err != nil || c.CountdownPublishConcurrency != 2 {
		t.Fatalf("override 2 with maxConns=4: got %d err=%v", c.CountdownPublishConcurrency, err)
	}
	for _, tc := range []struct {
		over map[string]string
		want string
	}{
		{map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "0"}, "1 to 18 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "-1"}, "1 to 18 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "19"}, "1 to 18 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "20"}, "1 to 18 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_DB_MAX_CONNS": "4", "PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "3"}, "1 to 2 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_DB_MAX_CONNS": "4", "PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "4"}, "1 to 2 (at most PLAIN_DB_MAX_CONNS-2)"},
		{map[string]string{"PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY": "many"}, "1 to 18 (at most PLAIN_DB_MAX_CONNS-2)"},
	} {
		_, err := Load(env(base(tc.over)))
		if err == nil || !strings.Contains(err.Error(), "PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY") || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%v: got %v, want substring %q", tc.over, err, tc.want)
		}
	}
}

func TestPackagesSettings(t *testing.T) {
	base := map[string]string{
		"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key,
	}
	load := func(over map[string]string) (Config, error) {
		return Load(func(k string) string {
			if v, ok := over[k]; ok {
				return v
			}
			return base[k]
		})
	}
	secret := "as_key_never_echoed_0123456789"
	c, err := load(map[string]string{"PLAIN_PACKAGES_PROVIDER": "aftership", "PLAIN_PACKAGES_API_KEY": secret, "PLAIN_PACKAGES_DAILY_BUDGET": "900"})
	if err != nil || c.Packages.Provider != "aftership" || c.Packages.APIKey != secret || c.Packages.DailyBudget != 900 {
		t.Fatalf("aftership: %+v %v", c.Packages.Provider, err)
	}
	for _, over := range []map[string]string{
		{"PLAIN_PACKAGES_PROVIDER": "17track", "PLAIN_PACKAGES_API_KEY": secret},
		{"PLAIN_PACKAGES_API_KEY": secret}, // 17TRACK is the default
	} {
		if c, err := load(over); err != nil || c.Packages.Provider != "17track" || c.Packages.APIKey != secret {
			t.Fatalf("17track: %q %v", c.Packages.Provider, err)
		}
	}
	if c, err := load(nil); err != nil || c.Packages.Provider != "" || c.Packages.DailyBudget != 0 {
		t.Fatalf("unset: %v", err)
	}
	if _, err := load(map[string]string{"PLAIN_PACKAGES_PROVIDER": "fake"}); err != nil {
		t.Fatalf("fake in dev: %v", err)
	}
	for name, over := range map[string]map[string]string{
		"aftership without a key": {"PLAIN_PACKAGES_PROVIDER": "aftership"},
		"17track without a key":   {"PLAIN_PACKAGES_PROVIDER": "17track"},
		"fake with a key":         {"PLAIN_PACKAGES_PROVIDER": "fake", "PLAIN_PACKAGES_API_KEY": secret},
		"fake in prod":            {"PLAIN_ENV": "prod", "PLAIN_PACKAGES_PROVIDER": "fake"},
		"unknown provider":        {"PLAIN_PACKAGES_PROVIDER": "ship24", "PLAIN_PACKAGES_API_KEY": secret},
		"bad budget":              {"PLAIN_PACKAGES_DAILY_BUDGET": "0"},
	} {
		_, err := load(over)
		if err == nil {
			t.Errorf("%s: accepted", name)
		} else if strings.Contains(err.Error(), secret) {
			t.Errorf("%s: the error echoes the key", name)
		}
	}
}
