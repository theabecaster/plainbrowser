// Package testpg gives each test its own migrated database inside the
// throwaway Postgres cluster that scripts/test.sh starts.
package testpg

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/url"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/db"
)

// EnvURL names the admin connection string of the throwaway cluster.
const EnvURL = "PLAIN_TEST_DATABASE_URL"

var (
	templateOnce sync.Once
	templateName string
	templateErr  error
)

// URL returns the connection string of a fresh, migrated database that is
// dropped when the test ends. Without a cluster the test is skipped, or
// fails when PLAIN_TEST_REQUIRE_DB=1 (set by scripts/test.sh, so a full run
// can never pass by skipping).
func URL(t testing.TB) string {
	t.Helper()
	admin := os.Getenv(EnvURL)
	if admin == "" {
		if os.Getenv("PLAIN_TEST_REQUIRE_DB") == "1" {
			t.Fatalf("%s is not set", EnvURL)
		}
		t.Skipf("%s is not set; run server/scripts/test.sh", EnvURL)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	templateOnce.Do(func() { templateName, templateErr = makeTemplate(ctx, admin) })
	if templateErr != nil {
		t.Fatalf("testpg: template: %v", templateErr)
	}
	name := "t_" + randomName()
	conn, err := pgx.Connect(ctx, admin)
	if err != nil {
		t.Fatalf("testpg: connect: %v", err)
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, fmt.Sprintf(`CREATE DATABASE %s TEMPLATE %s`, name, templateName)); err != nil {
		t.Fatalf("testpg: create: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		c, err := pgx.Connect(ctx, admin)
		if err != nil {
			return
		}
		defer c.Close(ctx)
		_, _ = c.Exec(ctx, fmt.Sprintf(`DROP DATABASE IF EXISTS %s WITH (FORCE)`, name))
	})
	return withDatabase(t, admin, name)
}

// Pool returns a pool on a fresh, migrated database.
func Pool(t testing.TB) *pgxpool.Pool {
	t.Helper()
	pool, err := db.Open(context.Background(), URL(t), 10)
	if err != nil {
		t.Fatalf("testpg: open: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

// EmptyURL returns a fresh database with no migrations applied.
func EmptyURL(t testing.TB) string {
	t.Helper()
	admin := os.Getenv(EnvURL)
	if admin == "" {
		if os.Getenv("PLAIN_TEST_REQUIRE_DB") == "1" {
			t.Fatalf("%s is not set", EnvURL)
		}
		t.Skipf("%s is not set; run server/scripts/test.sh", EnvURL)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	name := "e_" + randomName()
	conn, err := pgx.Connect(ctx, admin)
	if err != nil {
		t.Fatalf("testpg: connect: %v", err)
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, `CREATE DATABASE `+name); err != nil {
		t.Fatalf("testpg: create: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		c, err := pgx.Connect(ctx, admin)
		if err != nil {
			return
		}
		defer c.Close(ctx)
		_, _ = c.Exec(ctx, fmt.Sprintf(`DROP DATABASE IF EXISTS %s WITH (FORCE)`, name))
	})
	return withDatabase(t, admin, name)
}

func makeTemplate(ctx context.Context, admin string) (string, error) {
	name := "tmpl_" + randomName()
	conn, err := pgx.Connect(ctx, admin)
	if err != nil {
		return "", err
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, `CREATE DATABASE `+name); err != nil {
		return "", err
	}
	u, err := url.Parse(admin)
	if err != nil {
		return "", err
	}
	u.Path = "/" + name
	pool, err := db.Open(ctx, u.String(), 2)
	if err != nil {
		return "", err
	}
	defer pool.Close()
	migrations, err := db.Migrations()
	if err != nil {
		return "", err
	}
	if err := db.Migrate(ctx, pool, migrations); err != nil {
		return "", err
	}
	return name, nil
}

func withDatabase(t testing.TB, admin, name string) string {
	u, err := url.Parse(admin)
	if err != nil {
		t.Fatalf("testpg: %s does not parse", EnvURL)
	}
	u.Path = "/" + name
	return u.String()
}

func randomName() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}
