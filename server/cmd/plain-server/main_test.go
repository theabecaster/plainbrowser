package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/testpg"
	"plainbrowser.com/server/internal/wordlist"
)

// N1: a key that does not parse stops the start before the database is
// touched. The old order ran every migration, then failed on the key, and
// left the previous build serving a schema it could no longer start on.
func TestBadKeyStopsBeforeMigrating(t *testing.T) {
	url := testpg.EmptyURL(t)
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" // 32 zero bytes
	for k, v := range map[string]string{
		"PLAIN_ENV": "dev", "DATABASE_URL": url, "PLAIN_ADDR": "127.0.0.1:0", "PORT": "", "PLAIN_HEALTH_ADDR": "",
		"PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key, "PLAIN_LOG_LEVEL": "error",
		"PLAIN_APPLE_TEAM_ID": "ABCDE12345", "PLAIN_APPLE_KEY_ID": "KEY1234567",
		// What production logged on 12-06: "apple: key is not PEM".
		"PLAIN_APPLE_PRIVATE_KEY": "-----BEGIN PRIVATE KEY----- MIGHAgEAMBMGByqGSM49 -----END PRIVATE KEY-----",
		"PLAIN_APNS_KEY_ID":       "", "PLAIN_APNS_PRIVATE_KEY": "", "PLAIN_BUCKET_ENDPOINT": "", "PLAIN_DEV_AUTH_SECRET": "",
		"PLAIN_MAIL": "", "PLAIN_RESEND_API_KEY": "", "PLAIN_BLOCKED_WORDS": "",
	} {
		t.Setenv(k, v)
	}
	if code := run(nil); code != 2 {
		t.Fatalf("exit %d, want 2 (a configuration error, before the database)", code)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	var tables int
	if err := conn.QueryRow(ctx, `SELECT count(*) FROM pg_tables WHERE schemaname = 'public'`).Scan(&tables); err != nil {
		t.Fatal(err)
	}
	if tables != 0 {
		t.Fatalf("the database was touched: %d tables", tables)
	}
}

// check-config runs Load alone: a bad key exits 2, a good configuration 0, and neither opens
// the database (DATABASE_URL here points nowhere).
func TestCheckConfig(t *testing.T) {
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	for k, v := range map[string]string{
		"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://nobody@127.0.0.1:1/none", "PORT": "",
		"PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key, "PLAIN_APPLE_TEAM_ID": "", "PLAIN_APPLE_KEY_ID": "",
		"PLAIN_APPLE_PRIVATE_KEY": "", "PLAIN_APNS_KEY_ID": "", "PLAIN_APNS_PRIVATE_KEY": "", "PLAIN_BUCKET_ENDPOINT": "",
		"PLAIN_DEV_AUTH_SECRET": "", "PLAIN_MAIL": "", "PLAIN_RESEND_API_KEY": "", "PLAIN_LOG_LEVEL": "",
		"PLAIN_BLOCKED_WORDS": "",
	} {
		t.Setenv(k, v)
	}
	if code := run([]string{"check-config"}); code != 0 {
		t.Fatalf("good config: exit %d", code)
	}
	t.Setenv("PLAIN_APNS_KEY_ID", "KEY7654321")
	t.Setenv("PLAIN_APNS_TEAM_ID", "ABCDE12345")
	t.Setenv("PLAIN_APNS_PRIVATE_KEY", "not a key")
	if code := run([]string{"check-config"}); code != 2 {
		t.Fatalf("bad key: exit %d", code)
	}
}

// words encode: a list in, the value out on stdout, the count and hash on
// stderr; it reads no environment (PLAIN_ENV unset, nothing else set) and
// opens no database. A refused list exits 1 naming a line, never a word; a
// usage error exits 2. The value round-trips through config.Load, and
// check-config prints the same hash line.
func TestWordsEncode(t *testing.T) {
	t.Setenv("PLAIN_ENV", "")
	t.Setenv("DATABASE_URL", "")
	list := "# made up\nzqxv token\nfrobnitz\n"
	var out, errOut bytes.Buffer
	if code := words([]string{"encode"}, strings.NewReader(list), &out, &errOut); code != 0 {
		t.Fatalf("exit %d: %s", code, errOut.String())
	}
	value := strings.TrimSpace(out.String())
	want := wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"zqxv token", "frobnitz"}}
	if got := errOut.String(); got != "words: entries=2 sha256="+want.Hash()+"\n" {
		t.Fatalf("stderr %q", got)
	}
	if strings.Contains(errOut.String(), "frobnitz") {
		t.Fatal("stderr names an entry")
	}
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	vars := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://nobody@127.0.0.1:1/none",
		"PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key, "PLAIN_BLOCKED_WORDS": value}
	get := func(k string) string { return vars[k] }
	cfg, err := config.Load(get)
	if err != nil || cfg.BlockedWords.Hash() != want.Hash() || cfg.BlockedWords.Source != "env" {
		t.Fatalf("round trip: %v", err)
	}
	var cc, ccErr bytes.Buffer
	if code := checkConfig(get, &cc, &ccErr); code != 0 || cc.String() != "config ok\n"+want.Summary()+"\nagent sign-in off\n" {
		t.Fatalf("check-config: %d %q %q", code, cc.String(), ccErr.String())
	}
	vars["PLAIN_BLOCKED_WORDS"] = value[:len(value)-6]
	cc.Reset()
	ccErr.Reset()
	if code := checkConfig(get, &cc, &ccErr); code != 2 || !strings.Contains(ccErr.String(), "PLAIN_BLOCKED_WORDS") || cc.Len() != 0 {
		t.Fatalf("check-config, cut value: %d %q", code, ccErr.String())
	}
	for name, tc := range map[string]struct {
		args []string
		in   string
		code int
		want string
	}{
		"usage":     {nil, list, 2, "usage"},
		"other":     {[]string{"decode"}, list, 2, "usage"},
		"duplicate": {[]string{"encode"}, "frobnitz\nFROBNITZ\n", 1, "lines 1 and 2"},
		"innocent":  {[]string{"encode"}, "frobnitz\nscunthorpe\n", 1, "innocent sentence 1"},
		"empty":     {[]string{"encode"}, "", 1, "no entry"},
		"too big":   {[]string{"encode"}, strings.Repeat("#", wordlist.MaxDecoded+1), 1, "over 256 KiB"},
	} {
		out.Reset()
		errOut.Reset()
		code := words(tc.args, strings.NewReader(tc.in), &out, &errOut)
		if code != tc.code || out.Len() != 0 || !strings.Contains(errOut.String(), tc.want) {
			t.Errorf("%s: exit %d, stdout %d bytes, stderr %q", name, code, out.Len(), errOut.String())
		}
		if strings.Contains(errOut.String(), "frobnitz") || strings.Contains(errOut.String(), "scunthorpe") {
			t.Errorf("%s: stderr names an entry", name)
		}
	}
}

// check-config refuses a Plain Team without its provider and processor name
// (exit 2, naming the variable; no switch, lead ruling 2026-12-15) and with
// both prints the provider, never the company. Without the account, no line.
func TestCheckConfigNeedsTheTeamProvider(t *testing.T) {
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	vars := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://nobody@127.0.0.1:1/none",
		"PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	get := func(k string) string { return vars[k] }
	var out, errOut bytes.Buffer
	if code := checkConfig(get, &out, &errOut); code != 0 || strings.Contains(out.String(), "plain team") {
		t.Fatalf("no account: %d %q", code, out.String())
	}
	vars["PLAIN_TEAM_ACCOUNT"] = "0b6c3f9e-5c1e-4b8e-9a5e-6f1d2c3b4a59"
	out.Reset()
	if code := checkConfig(get, &out, &errOut); code != 2 || !strings.Contains(errOut.String(), "PLAIN_TEAM_AI_PROVIDER") {
		t.Fatalf("no provider: %d %q", code, errOut.String())
	}
	vars["PLAIN_TEAM_AI_PROVIDER"], vars["PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC"], vars["PLAIN_TEAM_AI_RETENTION_DAYS"] = "anthropic", "Example Co.", "30"
	out.Reset()
	if code := checkConfig(get, &out, &errOut); code != 0 || !strings.Contains(out.String(), "plain team: provider anthropic") ||
		strings.Contains(out.String(), "Example Co.") {
		t.Fatalf("set: %d %q", code, out.String())
	}
}

// team status prints the provider the service runs with, as the app's
// account status does, never "articles" while Plain Team has one, and never
// the processor's name.
func TestTeamStatusNamesTheProvider(t *testing.T) {
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	env := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": testpg.URL(t), "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key,
		"PLAIN_TEAM_ACCOUNT": "0b6c3f9e-5c1e-4b8e-9a5e-6f1d2c3b4a59", "PLAIN_TEAM_AI_PROVIDER": "anthropic",
		"PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC": "Example Co.", "PLAIN_TEAM_AI_RETENTION_DAYS": "30"}
	var out, errOut bytes.Buffer
	code := command([]string{"team", "status"}, func(k string) string { return env[k] }, &out, &errOut)
	if code != 0 || !strings.Contains(out.String(), "assist    on (anthropic)\n") || strings.Contains(out.String(), "Example Co.") {
		t.Fatalf("team status: %d %q %q", code, out.String(), errOut.String())
	}
}

// check-config knows the agents' sign-in: off with neither variable, on
// with both, refused (exit 2, naming the variables) with one; never a value.
func TestCheckConfigAgentSignIn(t *testing.T) {
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	hash := "CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk"
	vars := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://nobody@127.0.0.1:1/none",
		"PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	get := func(k string) string { return vars[k] }
	var out, errOut bytes.Buffer
	if code := checkConfig(get, &out, &errOut); code != 0 || !strings.Contains(out.String(), "agent sign-in off") {
		t.Fatalf("neither: %d %q", code, out.String())
	}
	vars["PLAIN_AGENT_ACCOUNT"] = "4f6a2d1c-8e3b-4c7a-9b5d-2e1f0a9c8b7d"
	out.Reset()
	if code := checkConfig(get, &out, &errOut); code != 2 || !strings.Contains(errOut.String(), "PLAIN_AGENT_SECRET_HASH") {
		t.Fatalf("account alone: %d %q", code, errOut.String())
	}
	vars["PLAIN_AGENT_SECRET_HASH"] = hash
	out.Reset()
	errOut.Reset()
	if code := checkConfig(get, &out, &errOut); code != 0 || !strings.Contains(out.String(), "agent sign-in on") ||
		strings.Contains(out.String(), hash) || strings.Contains(out.String(), vars["PLAIN_AGENT_ACCOUNT"]) {
		t.Fatalf("both: %d %q %q", code, out.String(), errOut.String())
	}
	delete(vars, "PLAIN_AGENT_ACCOUNT")
	out.Reset()
	errOut.Reset()
	if code := checkConfig(get, &out, &errOut); code != 2 || !strings.Contains(errOut.String(), "PLAIN_AGENT_ACCOUNT") ||
		strings.Contains(errOut.String(), hash) {
		t.Fatalf("hash alone: %d %q", code, errOut.String())
	}
}

// With --json anywhere, --database never takes a flag as its URL: the
// refusal is the JSON error object, before the configuration or a
// database.
func TestDatabaseValueIsNeverAFlag(t *testing.T) {
	token := time.Now().UTC().Format("20060102") + "-database00000000"
	none := func(string) string { return "" }
	var out, errOut bytes.Buffer
	code := command([]string{"ban", "@ana", "--rule", "3", "--reason", "account", "--database", "--json", "--op", token}, none, &out, &errOut)
	want := `{"changed":null,"code":"invalid","message":"--database needs a value","ok":false,"op":"` + token + `","v":1}` + "\n"
	if code != 1 || out.String() != want || errOut.Len() != 0 {
		t.Fatalf("JSON: %d %q %q", code, out.String(), errOut.String())
	}
	out.Reset()
	errOut.Reset()
	// Without --json, --database takes its value as it always did (here the
	// configuration fails first).
	code = command([]string{"log", "--database", "--limit", "3"}, none, &out, &errOut)
	if code != 1 || out.Len() != 0 || strings.Contains(errOut.String(), "needs a value") || !strings.HasPrefix(errOut.String(), "plain-server: ") {
		t.Fatalf("plain: %d %q %q", code, out.String(), errOut.String())
	}
}

// Without a bucket a ban or an unban is refused at the command's words,
// whatever the flag order, in both modes; reads still run. Outside dev no
// stand-in exists: production's configuration refuses to load without one.
func TestNoBucketAtTheEntryPoint(t *testing.T) {
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	env := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": testpg.URL(t), "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key}
	getenv := func(k string) string { return env[k] }
	token := time.Now().UTC().Format("20060102") + "-nobucket00000000"
	for _, args := range [][]string{
		{"--json", "--op", token, "--rule", "3", "ban", "@ana", "--reason", "account"},
		{"--rule", "3", "--reason", "account", "ban", "@ana"},
		{"--json", "--op", token, "unban", "@ana"},
		{"unban", "@ana"},
	} {
		var out, errOut bytes.Buffer
		code := command(args, getenv, &out, &errOut)
		if args[0] == "--json" {
			if code != 1 || !strings.Contains(out.String(), `"code":"refused"`) || !strings.Contains(out.String(), `"changed":false`) || errOut.Len() != 0 {
				t.Fatalf("%v: %d %q %q", args, code, out.String(), errOut.String())
			}
		} else if code != 1 || out.Len() != 0 || !strings.Contains(errOut.String(), "need the bucket") {
			t.Fatalf("%v: %d %q %q", args, code, out.String(), errOut.String())
		}
	}
	var out, errOut bytes.Buffer
	if code := command([]string{"capabilities", "--json"}, getenv, &out, &errOut); code != 0 || !strings.Contains(out.String(), `"capabilities"`) {
		t.Fatalf("a read: %d %q %q", code, out.String(), errOut.String())
	}
	out.Reset()
	errOut.Reset()
	if code := command([]string{"capabilities", "--json", "--database", "--note"}, getenv, &out, &errOut); code != 1 || errOut.String() != "plain-server: --database needs a value\n" {
		t.Fatalf("a read's --database with --json: %d %q %q", code, out.String(), errOut.String())
	}
	env["PLAIN_ENV"] = "prod"
	for _, args := range [][]string{{"--json", "--op", token, "ban", "@ana", "--rule", "3", "--reason", "account"}, {"ban", "@ana", "--rule", "3", "--reason", "account"}} {
		out.Reset()
		errOut.Reset()
		code := command(args, getenv, &out, &errOut)
		refused := strings.Contains(errOut.String(), "PLAIN_BUCKET_*")
		if args[0] == "--json" {
			refused = errOut.Len() == 0 && strings.Contains(out.String(), `"ok":false`)
		}
		if code != 1 || !refused {
			t.Fatalf("prod without a bucket %v: %d %q %q", args, code, out.String(), errOut.String())
		}
	}
	if noBucketStore := (noBucket{}); noBucketStore.Put(context.Background(), "banned/x.json", nil) == nil {
		t.Fatal("the closed bucket wrote")
	}
}
