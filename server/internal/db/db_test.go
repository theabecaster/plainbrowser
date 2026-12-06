package db_test

import (
	"context"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/testpg"
)

func TestEmbeddedMigrationsLoad(t *testing.T) {
	ms, err := db.Migrations()
	if err != nil || len(ms) == 0 {
		t.Fatalf("%v, %d", err, len(ms))
	}
	for i, m := range ms {
		if m.Version != i+1 || m.SQL == "" || len(m.Sum) != 64 {
			t.Fatalf("migration %d: %+v", i, m.Version)
		}
	}
}

func TestLoadMigrationsRefusesGapsAndBadNames(t *testing.T) {
	file := &fstest.MapFile{Data: []byte("SELECT 1")}
	for name, fsys := range map[string]fstest.MapFS{
		"gap":       {"0001_a.sql": file, "0003_b.sql": file},
		"duplicate": {"0001_a.sql": file, "0001_b.sql": file},
		"from zero": {"0000_a.sql": file},
		"bad name":  {"1_a.sql": file},
		"not sql":   {"0001_a.sql": file, "README.md": file},
	} {
		if _, err := db.LoadMigrations(fsys); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func load(t *testing.T, files map[string]string) []db.Migration {
	t.Helper()
	fsys := fstest.MapFS{}
	for n, s := range files {
		fsys[n] = &fstest.MapFile{Data: []byte(s)}
	}
	ms, err := db.LoadMigrations(fsys)
	if err != nil {
		t.Fatal(err)
	}
	return ms
}

func TestMigrateOrderedTransactionalAndRepeatable(t *testing.T) {
	ctx := context.Background()
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()

	// The second step depends on the first: order matters. The third fails
	// half-way: its first statement must roll back with it.
	ms := load(t, map[string]string{
		"0001_a.sql": `CREATE TABLE a (id int PRIMARY KEY);`,
		"0002_b.sql": `CREATE TABLE b (a_id int REFERENCES a(id)); INSERT INTO a VALUES (1); INSERT INTO b VALUES (1);`,
		"0003_c.sql": `CREATE TABLE c (id int); SELECT 1/0;`,
	})
	err = db.Migrate(ctx, pool, ms)
	if err == nil || !strings.Contains(err.Error(), "0003_c") {
		t.Fatalf("want failure naming 0003_c, got %v", err)
	}
	var n int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&n); err != nil || n != 2 {
		t.Fatalf("applied %d, %v", n, err)
	}
	var exists bool
	_ = pool.QueryRow(ctx, `SELECT to_regclass('c') IS NOT NULL`).Scan(&exists)
	if exists {
		t.Fatal("a failed migration left its table behind")
	}

	// Running again applies nothing twice.
	if err := db.Migrate(ctx, pool, ms[:2]); err != nil {
		t.Fatal(err)
	}
	_ = pool.QueryRow(ctx, `SELECT count(*) FROM b`).Scan(&n)
	if n != 1 {
		t.Fatalf("migration ran twice: %d rows", n)
	}

	// An applied migration whose text changed is refused.
	changed := load(t, map[string]string{
		"0001_a.sql": `CREATE TABLE a (id bigint PRIMARY KEY);`,
		"0002_b.sql": ms[1].SQL,
	})
	if err := db.Migrate(ctx, pool, changed); err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatalf("changed migration: %v", err)
	}

	// A database ahead of the binary is refused.
	if err := db.Migrate(ctx, pool, ms[:1]); !errors.Is(err, db.ErrSchemaAhead) {
		t.Fatalf("schema ahead: %v", err)
	}
}

func TestMigrateConcurrentProcesses(t *testing.T) {
	ctx := context.Background()
	url := testpg.EmptyURL(t)
	ms := load(t, map[string]string{
		"0001_a.sql": `CREATE TABLE a (id int PRIMARY KEY); INSERT INTO a VALUES (1);`,
		"0002_b.sql": `SELECT pg_sleep(0.2); INSERT INTO a VALUES (2);`,
	})
	var wg sync.WaitGroup
	errs := make([]error, 4)
	for i := range errs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			pool, err := db.Open(ctx, url, 2)
			if err != nil {
				errs[i] = err
				return
			}
			defer pool.Close()
			errs[i] = db.Migrate(ctx, pool, ms)
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	pool, _ := db.Open(ctx, url, 2)
	defer pool.Close()
	var n int
	_ = pool.QueryRow(ctx, `SELECT count(*) FROM a`).Scan(&n)
	if n != 2 {
		t.Fatalf("rows: %d", n)
	}
}

func TestEmbeddedMigrationsApply(t *testing.T) {
	pool := testpg.Pool(t)
	var n int
	if err := pool.QueryRow(context.Background(), `SELECT count(*) FROM schema_migrations`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	ms, _ := db.Migrations()
	if n != len(ms) {
		t.Fatalf("applied %d of %d", n, len(ms))
	}
	// Idempotent on a migrated database.
	if err := db.Migrate(context.Background(), pool, ms); err != nil {
		t.Fatal(err)
	}
}

func TestTxRollsBackOnError(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	if _, err := pool.Exec(ctx, `CREATE TABLE x (id int PRIMARY KEY)`); err != nil {
		t.Fatal(err)
	}
	boom := errors.New("boom")
	err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO x VALUES (1)`); err != nil {
			return err
		}
		return boom
	})
	if err != boom {
		t.Fatalf("%v", err)
	}
	var n int
	_ = pool.QueryRow(ctx, `SELECT count(*) FROM x`).Scan(&n)
	if n != 0 {
		t.Fatal("not rolled back")
	}
}

// Two transactions that lock two rows in opposite orders deadlock; Postgres
// aborts one, and Tx runs it again so both commit.
func TestTxRetriesDeadlock(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	if _, err := pool.Exec(ctx, `CREATE TABLE x (id int PRIMARY KEY, n int NOT NULL); INSERT INTO x VALUES (1,0),(2,0)`); err != nil {
		t.Fatal(err)
	}
	var runs atomic.Int32
	var ready sync.WaitGroup
	ready.Add(2)
	var once [2]sync.Once
	work := func(i, first, second int) error {
		return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			runs.Add(1)
			if _, err := tx.Exec(ctx, `UPDATE x SET n = n + 1 WHERE id = $1`, first); err != nil {
				return err
			}
			once[i].Do(ready.Done)
			ready.Wait() // both hold their first row before either asks for its second
			_, err := tx.Exec(ctx, `UPDATE x SET n = n + 1 WHERE id = $1`, second)
			return err
		})
	}
	var wg sync.WaitGroup
	errs := make([]error, 2)
	wg.Add(2)
	go func() { defer wg.Done(); errs[0] = work(0, 1, 2) }()
	go func() { defer wg.Done(); errs[1] = work(1, 2, 1) }()
	wg.Wait()
	if errs[0] != nil || errs[1] != nil {
		t.Fatalf("%v / %v", errs[0], errs[1])
	}
	if runs.Load() < 3 {
		t.Fatalf("no retry happened: %d runs", runs.Load())
	}
	var sum int
	_ = pool.QueryRow(ctx, `SELECT sum(n) FROM x`).Scan(&sum)
	if sum != 4 {
		t.Fatalf("sum %d", sum)
	}
}

func TestTxGivesUpAfterThreeRetries(t *testing.T) {
	ctx := context.Background()
	pool := testpg.Pool(t)
	var runs int
	err := db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		runs++
		_, err := tx.Exec(ctx, `DO $$ BEGIN RAISE EXCEPTION 'x' USING ERRCODE = '40001'; END $$`)
		return err
	})
	if !errors.Is(err, db.ErrRetriesExhausted) || runs != 1+db.MaxRetries {
		t.Fatalf("%v after %d runs", err, runs)
	}
}

func TestOpenErrorHidesURL(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_, err := db.Open(ctx, "postgres://user:hunter2secret@127.0.0.1:1/x?sslmode=disable&connect_timeout=1", 2)
	if err == nil || strings.Contains(err.Error(), "hunter2secret") {
		t.Fatalf("%v", err)
	}
	_, err = db.Open(ctx, "postgres://user:hunter2secret@127.0.0.1:port/x", 2)
	if err == nil || strings.Contains(err.Error(), "hunter2secret") {
		t.Fatalf("%v", err)
	}
}

// A panic inside the callback must still return the connection: a pool of
// one would hang on the next use otherwise.
func TestTxPanicReleasesConnection(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	pool, err := db.Open(ctx, testpg.URL(t), 2)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	for i := 0; i < 5; i++ {
		func() {
			defer func() { _ = recover() }()
			_ = db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				if _, err := tx.Exec(ctx, `SELECT 1`); err != nil {
					t.Fatal(err)
				}
				panic("boom")
			})
		}()
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("%d connections leaked", st.AcquiredConns())
	}
	var one int
	if err := pool.QueryRow(ctx, `SELECT 1`).Scan(&one); err != nil {
		t.Fatal(err)
	}
}

func TestRetriesExhaustedIsUnavailable(t *testing.T) {
	var u interface{ Unavailable() bool }
	if !errors.As(db.ErrRetriesExhausted, &u) || !u.Unavailable() {
		t.Fatal("not marked unavailable")
	}
}

// prodVersion is the migration production stands at before the round-2 promotion
// (docs/messages-prod-deploy.md §9): server-prod = e7990a79.
const prodVersion = 15

// The promotion's dry run (docs/messages-prod-deploy.md §9): from production's schema state
// (migrations 1 to 15, the same files, checksums enforced), every later migration applies; the
// old build then refuses to start rather than serve a schema it does not know; and while it
// still serves during the deploy overlap, its Delete Account (which knows nothing of 0017's
// tables) still deletes an account that has history and settings.
func TestUpgradeFromProduction(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	if len(ms) <= prodVersion {
		t.Fatalf("only %d migrations", len(ms))
	}
	open := func() *pgxpool.Pool {
		pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(pool.Close)
		if err := db.Migrate(ctx, pool, ms[:prodVersion]); err != nil {
			t.Fatalf("production's state: %v", err)
		}
		return pool
	}
	// An account with account data, as the new build writes it once it serves.
	account := [16]byte{0xAC, 1}
	withData := func(pool *pgxpool.Pool) {
		t.Helper()
		blob := make([]byte, 45)
		blob[0] = 1
		id, forgotten := make([]byte, 16), append(make([]byte, 15), 1)
		for _, st := range []struct {
			sql  string
			args []any
		}{
			{`INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`, []any{account, id}},
			{`INSERT INTO account_settings (account_id, revision, blob, updated_at) VALUES ($1, 1, $2, now())`, []any{account, blob}},
			{`INSERT INTO history_logs (account_id, head, bytes) VALUES ($1, 1, 45)`, []any{account}},
			{`INSERT INTO history_records (account_id, pos, record_id, blob) VALUES ($1, 1, $2, $3)`, []any{account, id, blob}},
			{`INSERT INTO history_forgotten (account_id, record_id) VALUES ($1, $2)`, []any{account, forgotten}},
		} {
			if _, err := pool.Exec(ctx, st.sql, st.args...); err != nil {
				t.Fatalf("%s: %v", st.sql, err)
			}
		}
	}
	// The old build's last step of Delete Account (auth/delete.go at e7990a79).
	oldDelete := func(pool *pgxpool.Pool) error {
		_, err := pool.Exec(ctx, `DELETE FROM accounts WHERE id = $1`, account)
		return err
	}

	// The fix is needed: at 0017 alone, the old build's delete fails on the new foreign keys.
	before := open()
	if err := db.Migrate(ctx, before, ms[:17]); err != nil {
		t.Fatal(err)
	}
	withData(before)
	if err := oldDelete(before); err == nil || !strings.Contains(err.Error(), "23503") {
		t.Fatalf("at 0017 the old delete: %v", err)
	}

	pool := open()
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatalf("upgrade from %04d: %v", prodVersion, err)
	}
	var n int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&n); err != nil || n != len(ms) {
		t.Fatalf("applied %d of %d: %v", n, len(ms), err)
	}
	// The old build cannot start again on this schema: fix forward, never restart it.
	if err := db.Migrate(ctx, pool, ms[:prodVersion]); !errors.Is(err, db.ErrSchemaAhead) {
		t.Fatalf("old build on the new schema: %v", err)
	}
	// During the overlap the old build's Delete Account still works, and takes the data along.
	withData(pool)
	if err := oldDelete(pool); err != nil {
		t.Fatalf("old delete after the upgrade: %v", err)
	}
	for _, table := range []string{"account_settings", "history_logs", "history_records", "history_forgotten"} {
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM `+table+` WHERE account_id = $1`, account).Scan(&n); err != nil || n != 0 {
			t.Errorf("%s kept %d rows: %v", table, n, err)
		}
	}
}
