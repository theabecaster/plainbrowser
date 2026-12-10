package db

import (
	"context"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"regexp"
	"sort"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed migrations/*.sql
var embedded embed.FS

// Migration is one ordered schema step.
type Migration struct {
	Version int
	Name    string
	SQL     string
	Sum     string // hex SHA-256 of the SQL
}

var migrationName = regexp.MustCompile(`^(\d{4})_([a-z0-9_]+)\.sql$`)

// Migrations returns the embedded migrations in order.
func Migrations() ([]Migration, error) {
	sub, err := fs.Sub(embedded, "migrations")
	if err != nil {
		return nil, err
	}
	return LoadMigrations(sub)
}

// LoadMigrations reads NNNN_name.sql files from fsys. Versions must be
// unique and contiguous from 1, so a merge that adds two migrations with
// one number fails at start, not in production data. Names are unique too:
// code finds a migration by its name (schema_migrations.name), so a
// renumbering is a file rename.
func LoadMigrations(fsys fs.FS) ([]Migration, error) {
	entries, err := fs.ReadDir(fsys, ".")
	if err != nil {
		return nil, err
	}
	var out []Migration
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		m := migrationName.FindStringSubmatch(e.Name())
		if m == nil {
			return nil, fmt.Errorf("migrations: bad file name %q", e.Name())
		}
		v, _ := strconv.Atoi(m[1])
		b, err := fs.ReadFile(fsys, e.Name())
		if err != nil {
			return nil, err
		}
		sum := sha256.Sum256(b)
		out = append(out, Migration{Version: v, Name: m[2], SQL: string(b), Sum: hex.EncodeToString(sum[:])})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Version < out[j].Version })
	names := map[string]bool{}
	for _, m := range out {
		if names[m.Name] {
			return nil, fmt.Errorf("migrations: two migrations named %q", m.Name)
		}
		names[m.Name] = true
	}
	for i, m := range out {
		if m.Version != i+1 {
			return nil, fmt.Errorf("migrations: version %d where %d was expected", m.Version, i+1)
		}
	}
	return out, nil
}

// migrateLock is the advisory lock that serializes migration runs, so two
// processes of a deploy overlap never apply a step twice.
const migrateLock int64 = 0x706c61696e6d6967 // "plainmig"

// ErrSchemaAhead means the database holds a migration this binary does not
// know: an older binary must not run against a newer schema.
var ErrSchemaAhead = errors.New("migrations: database schema is newer than this binary")

// Migrate applies every pending migration, each in its own transaction with
// its bookkeeping row. It refuses to run when an applied migration's text
// differs from the embedded one.
func Migrate(ctx context.Context, pool *pgxpool.Pool, migrations []Migration) error {
	conn, err := pool.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock($1)`, migrateLock); err != nil {
		return err
	}
	defer func() {
		_, _ = conn.Exec(context.WithoutCancel(ctx), `SELECT pg_advisory_unlock($1)`, migrateLock)
	}()
	if _, err := conn.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version    integer PRIMARY KEY,
		name       text NOT NULL,
		sum        text NOT NULL,
		applied_at timestamptz NOT NULL DEFAULT now())`); err != nil {
		return err
	}
	applied := map[int]string{}
	rows, err := conn.Query(ctx, `SELECT version, sum FROM schema_migrations`)
	if err != nil {
		return err
	}
	for rows.Next() {
		var v int
		var sum string
		if err := rows.Scan(&v, &sum); err != nil {
			rows.Close()
			return err
		}
		applied[v] = sum
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	known := map[int]bool{}
	for _, m := range migrations {
		known[m.Version] = true
	}
	for v := range applied {
		if !known[v] {
			return ErrSchemaAhead
		}
	}
	for _, m := range migrations {
		if sum, ok := applied[m.Version]; ok {
			if sum != m.Sum {
				return fmt.Errorf("migrations: %04d_%s changed after it was applied", m.Version, m.Name)
			}
			continue
		}
		// A migration that caps its lock wait (SET LOCAL lock_timeout) and hits it is tried
		// again, so a busy live table delays the deploy instead of failing it half-way. A
		// deadlock with the previous build (0032 locks report rows its retention deletes) is
		// tried again too: the migration's transaction rolled back whole.
		for try := 1; ; try++ {
			err := apply(ctx, conn, m)
			if err == nil {
				break
			}
			var pgErr *pgconn.PgError
			if !errors.As(err, &pgErr) || (pgErr.Code != "55P03" && pgErr.Code != "40P01") || try == lockRetries {
				return err
			}
			select {
			case <-ctx.Done():
				return err
			case <-time.After(time.Duration(try) * lockRetryStep):
			}
		}
	}
	return nil
}

// A lock-timed-out migration is tried lockRetries times, waiting try × lockRetryStep between:
// with 0018's 3-second cap, under a minute in all, inside Railway's 300-second healthcheck.
var (
	lockRetries   = 8
	lockRetryStep = time.Second
)

// apply runs one migration and its bookkeeping row in one transaction.
func apply(ctx context.Context, conn *pgxpool.Conn, m Migration) error {
	tx, err := conn.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, m.SQL); err != nil {
		_ = tx.Rollback(context.WithoutCancel(ctx))
		return fmt.Errorf("migrations: %04d_%s: %w", m.Version, m.Name, err)
	}
	if _, err := tx.Exec(ctx, `INSERT INTO schema_migrations (version, name, sum) VALUES ($1, $2, $3)`,
		m.Version, m.Name, m.Sum); err != nil {
		_ = tx.Rollback(context.WithoutCancel(ctx))
		return err
	}
	return tx.Commit(ctx)
}
