package main

import (
	"context"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/testpg"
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
		"PLAIN_MAIL": "", "PLAIN_RESEND_API_KEY": "",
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
