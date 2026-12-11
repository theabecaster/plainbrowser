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
	if code := checkConfig(get, &cc, &ccErr); code != 0 || cc.String() != "config ok\n"+want.Summary()+"\n" {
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

// check-config flags Plain Team's cloud answers that cannot run: with the
// account set and no processor name, a warning line (still exit 0: answers
// from the help alone are a valid setup). Without the account, no line.
func TestCheckConfigFlagsNoProcessorName(t *testing.T) {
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
	if code := checkConfig(get, &out, &errOut); code != 0 || !strings.Contains(out.String(), "plain team: warning: no processor name") {
		t.Fatalf("no name: %d %q", code, out.String())
	}
	vars["PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC"] = "Example Co."
	out.Reset()
	if code := checkConfig(get, &out, &errOut); code != 0 || !strings.Contains(out.String(), "plain team: processor names: anthropic") ||
		strings.Contains(out.String(), "Example Co.") {
		t.Fatalf("a name: %d %q", code, out.String())
	}
}
