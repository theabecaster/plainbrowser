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
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/testpg"
)

// ids prints a 16-byte id as a UUID string.
func ids(b [16]byte) string {
	const hex = "0123456789abcdef"
	out := make([]byte, 0, 36)
	for i, c := range b {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out = append(out, '-')
		}
		out = append(out, hex[c>>4], hex[c&15])
	}
	return string(out)
}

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
		"same name": {"0001_a.sql": file, "0002_a.sql": file},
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

// modNoticesAt is the index of the moderation notices migration (named
// mod_notices, whatever its number): the tests of that migration run
// everything before it, then it. Renumbering it needs no change here.
func modNoticesAt(t *testing.T, ms []db.Migration) int {
	t.Helper()
	for i, m := range ms {
		if m.Name == "mod_notices" {
			return i
		}
	}
	t.Fatal("no mod_notices migration")
	return 0
}

// prodVersion is the migration production stands at (docs/messages-prod-deploy.md §9):
// server-prod = 396340608 (2026-12-28; 0051 site claims and 0052 site claim tools promoted). Move it, and productionSums, after each promotion.
const prodVersion = 52

// The promotion's dry run (docs/messages-prod-deploy.md §9): from production's schema state
// (migrations 1 to prodVersion, the same files, checksums enforced), every later migration applies; the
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
		t.Skipf("no migrations past production's %04d to dry-run", prodVersion)
	}
	openAt := func(version int) *pgxpool.Pool {
		pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(pool.Close)
		if err := db.Migrate(ctx, pool, ms[:version]); err != nil {
			t.Fatalf("schema at %04d: %v", version, err)
		}
		return pool
	}
	open := func() *pgxpool.Pool { return openAt(prodVersion) }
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

	// 0018's fix is needed: at 0017 alone, a pre-0017 build's delete fails on the new foreign
	// keys. (Production passed 0018 on 2026-12-06; this keeps the reason checked.)
	before := openAt(17)
	withData(before)
	if err := oldDelete(before); err == nil || !strings.Contains(err.Error(), "23503") {
		t.Fatalf("at 0017 the old delete: %v", err)
	}

	// History already stored when 0020 runs is charged its rows, and the running total starts
	// at the sum (review round 2: caps count per-row overhead; no global lock).
	// Only while production is before 0020; once it has run there, the upgrade never meets it.
	if len(ms) >= 20 && prodVersion < 20 {
		charged := open()
		withData(charged)
		if err := db.Migrate(ctx, charged, ms); err != nil {
			t.Fatalf("upgrade with history: %v", err)
		}
		var bytes, space int64
		if err := charged.QueryRow(ctx, `SELECT (SELECT bytes FROM history_logs WHERE account_id = $1),
			(SELECT sum(bytes) FROM history_space)`, account).Scan(&bytes, &space); err != nil || bytes != 45+256 || space != bytes {
			t.Fatalf("0020 charged %d, total %d: %v", bytes, space, err)
		}
		// The previous build's delete during the overlap takes the total down with it.
		if err := oldDelete(charged); err != nil {
			t.Fatal(err)
		}
		if err := charged.QueryRow(ctx, `SELECT sum(bytes) FROM history_space`).Scan(&space); err != nil || space != 0 {
			t.Fatalf("total after the old delete: %d %v", space, err)
		}
	}

	pool := open()
	// 0032 (moderation decisions): what stands in production gets its
	// decision in the migration's backfill. A banned account, a held
	// comment and a comment removed yesterday, as the old build left them.
	// Only while production is before 0032; once it has run there, the
	// upgrade never meets it.
	banned, author := [16]byte{0xAC, 3}, [16]byte{0xAC, 4}
	held, removed := [16]byte{0xC0, 1}, [16]byte{0xC0, 2}
	modNotices := prodVersion < 32
	for _, st := range []struct {
		sql  string
		args []any
	}{
		{`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id, banned_at, ban_rule) VALUES ($1, now(), 'active', 'bad', $2, now(), 3)`, []any{banned, []byte("b")}},
		{`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, now())`, []any{banned}},
		{`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, now(), 'active', 'writer', $2)`, []any{author, []byte("w")}},
		{`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, 'example.com', $3, 'held text', '\x00', 'held', '\x00000000', now(), now(), now() + interval '1 year'),
			       ($2, 'example.com', $3, 'removed text', '\x00', 'removed', '\x00000000', now(), now(), now() + interval '1 year')`, []any{held, removed, author}},
		{`INSERT INTO ops_log (at, command, note) VALUES (now(), 'comments hold', $1)`, []any{ids(held)}},
		{`INSERT INTO ops_log (at, command, rule, note) VALUES (now() - interval '1 day', 'comments remove', 6, $1)`, []any{ids(removed)}},
	} {
		if !modNotices {
			break
		}
		if _, err := pool.Exec(ctx, st.sql, st.args...); err != nil {
			t.Fatalf("%s: %v", st.sql, err)
		}
	}
	// 0044 (tombstones keyed by tag and account): the tombstones production
	// holds, on the tag-only key, as its build wrote them: one banned
	// account's two tags. Only while production is before 0044.
	stoned, sharer := [16]byte{0xAC, 5}, [16]byte{0xAC, 6}
	tagA, tagB := []byte("tag-a"), []byte("tag-b")
	tombstoneKey := prodVersion < 44
	if tombstoneKey {
		if _, err := pool.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $3, now()), ($2, $3, now())`, tagA, tagB, stoned); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatalf("upgrade from %04d: %v", prodVersion, err)
	}
	if modNotices {
		checkModNoticesBackfill(t, pool, banned, author, held, removed)
	}
	// 0033 during the overlap: the previous build's log rows name no op and
	// count as changes; any number of them coexist, and an op's token is
	// taken once.
	for i := 0; i < 2; i++ {
		if _, err := pool.Exec(ctx, `INSERT INTO ops_log (at, command, account_id, report_id, rule, note) VALUES (now(), 'gate off', NULL, NULL, NULL, NULL)`); err != nil {
			t.Fatalf("the previous build's log row: %v", err)
		}
	}
	var unmarked int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM ops_log WHERE command = 'gate off' AND op_id IS NULL AND changed`).Scan(&unmarked); err != nil || unmarked != 2 {
		t.Fatalf("the previous build's rows after 0033: %d %v", unmarked, err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO ops_log (at, command, op_id) VALUES (now(), 'ban', 'op-0123456789abcdef')`); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO ops_log (at, command, op_id) VALUES (now(), 'unban', 'op-0123456789abcdef')`); !db.IsUnique(err, "ops_log_op_id") {
		t.Fatalf("an op's token used twice: %v", err)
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
	// 0019 during the overlap: the old build's pending case (handle as text, no handle_tag)
	// still writes, and its delete is not held by group_declines (no foreign keys).
	other := [16]byte{0xAC, 2}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		other, make([]byte, 16)); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO group_declines (account_id, requester, n) VALUES ($1, $1, 1)`, other); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO pending_cases (account_id, tags, handle, created_at) VALUES ($1, '{}', 'ana', now())`, other); err != nil {
		t.Fatalf("the old build's pending case: %v", err)
	}
	if _, err := pool.Exec(ctx, `DELETE FROM accounts WHERE id = $1`, other); err != nil {
		t.Fatalf("the old build's delete with group_declines rows: %v", err)
	}
	// 0036 during the overlap (a new device's journey): the old build's enrollment insert leaves
	// supports_joins at its default, and a Start Fresh notice or a join of an account never holds
	// the old build's delete (no foreign keys; the new build's delete removes them).
	third := [16]byte{0xAC, 3}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		third, append(make([]byte, 15), 3)); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO devices (device_id, account_id, device_key, added_in) VALUES ($1, $2, $3, 1)`,
		[16]byte{0xDE, 3}, third, make([]byte, 32)); err != nil {
		t.Fatalf("the old build's enrollment insert: %v", err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO start_fresh_mail (account_id, started_at) VALUES ($1, now())`, third); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO device_joins (join_id, account_id, session_id, kind, commit, created_at, expires_at)
		VALUES ($1, $2, $2, 1, $3, now(), now() + interval '10 minutes')`, make([]byte, 16), third, make([]byte, 32)); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `DELETE FROM devices WHERE account_id = $1`, third); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `DELETE FROM accounts WHERE id = $1`, third); err != nil {
		t.Fatalf("the old build's delete with a notice and a join: %v", err)
	}
	// 0037 during the overlap (reset-extra): production's build writes ended sessions and retired
	// keys without the new columns (auth/session.go, devices/devices.go at d555a500a); they take
	// their defaults, so its sessions never count as bound and its Start Freshes never as the
	// extra one.
	// Only while production is before 0037; once it has run there, the upgrade never meets it.
	if prodVersion < 37 {
		fourth := [16]byte{0xAC, 4}
		if _, err := pool.Exec(ctx, `INSERT INTO ended_sessions (token_hash, reason, ended_at, account_id) VALUES ($1, 'device_replaced', now(), $2)`,
			[]byte{0xE0, 4}, fourth); err != nil {
			t.Fatalf("the old build's ended session after 0037: %v", err)
		}
		if _, err := pool.Exec(ctx, `INSERT INTO retired_account_keys (account_key, account_id, retired_at) VALUES ($1, $2, now())`,
			make([]byte, 32), fourth); err != nil {
			t.Fatalf("the old build's retired key after 0037: %v", err)
		}
		var bound, extra bool
		if err := pool.QueryRow(ctx, `SELECT (SELECT bound FROM ended_sessions WHERE token_hash = $1), (SELECT extra FROM retired_account_keys WHERE account_id = $2)`,
			[]byte{0xE0, 4}, fourth).Scan(&bound, &extra); err != nil || bound || extra {
			t.Fatalf("0037's defaults for the old build's rows: bound %v extra %v: %v", bound, extra, err)
		}
	}
	if tombstoneKey {
		checkTombstoneKey(t, pool, stoned, sharer, tagA, tagB)
	}
	checkAttachmentParts(t, pool)
}

// checkAttachmentParts is TestUpgradeFromProduction's check of 0053 during
// the overlap: production's build (its statements, devices/attachments.go,
// attachments_jobs.go and devices.go at ecb52de25) reserves without the new
// columns, and its Delete Account and cleanup go through on an upload in
// parts, whose ranges leave with the row.
func checkAttachmentParts(t *testing.T, pool *pgxpool.Pool) {
	t.Helper()
	ctx := context.Background()
	account, device, conv := [16]byte{0xAC, 7}, [16]byte{0xDE, 7}, [16]byte{0xC0, 7}
	direct, parts := [16]byte{0xA7, 1}, [16]byte{0xA7, 2}
	run := func(what, sql string, args ...any) int64 {
		t.Helper()
		tag, err := pool.Exec(ctx, sql, args...)
		if err != nil {
			t.Fatalf("%s: %v", what, err)
		}
		return tag.RowsAffected()
	}
	insert := `INSERT INTO attachments (id, account_id, device_id, conversation_id, kind, size, sha256, staging_key, state, reserved_at, request_generation)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'reserved', $9, $10)`
	now := time.Now()
	run("the old build's account", `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`, account, append(make([]byte, 15), 7))
	run("the old build's reserve", insert, direct, account, device, conv, "image", 10, []byte{1}, "staging/a", now, nil)
	var plain bool
	if err := pool.QueryRow(ctx, `SELECT parts_unit IS NULL AND parts_bytes = 0 AND ends_at IS NULL FROM attachments WHERE id = $1`, direct).Scan(&plain); err != nil || !plain {
		t.Fatalf("the old build's row reads as an upload in parts: %v", err)
	}
	run("a reserve in parts", insert, parts, account, device, conv, "image", 8192, []byte{2}, "staging/b", now, nil)
	run("its columns", `UPDATE attachments SET parts_unit = 4096, parts_bytes = 4096, ends_at = now() + interval '1 day' WHERE id = $1`, parts)
	run("its part", `INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at, stored_at) VALUES ($1, 0, 4096, $2, $1, now(), now())`, parts, []byte{3})
	// Delete Account.
	if n := run("the old Delete Account's attachments", `UPDATE attachments SET state = 'failed', failed_at = coalesce(failed_at, $2), account_id = NULL
		WHERE account_id = $1`, account, now); n != 2 {
		t.Fatalf("%d rows failed", n)
	}
	run("the old Delete Account's counters", `DELETE FROM upload_counters WHERE account_id = $1`, account)
	run("the old Delete Account's account", `DELETE FROM accounts WHERE id = $1`, account)
	// Its cleanup job, a day later.
	run("the old build's objects step", `UPDATE attachments SET objects_gone_at = $2 WHERE id = ANY($1) AND state = 'failed'`, [][16]byte{direct, parts}, now)
	if n := run("the old build's rows step", `DELETE FROM attachments WHERE id IN (SELECT id FROM attachments
		WHERE state = 'failed' AND objects_gone_at < $1 LIMIT $2)`, now.Add(time.Second), 500); n != 2 {
		t.Fatalf("%d rows deleted", n)
	}
	var left int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM attachment_parts`).Scan(&left); err != nil || left != 0 {
		t.Fatalf("%d ranges outlived their row: %v", left, err)
	}
}

// checkTombstoneKey is TestUpgradeFromProduction's check of 0044, for a
// production before 0044: the rows production held are kept; the previous
// build's reads and its unban's delete work on the new key, and the two
// inserts it names ON CONFLICT (tag) on (the ban command and the restore
// step) are refused before they write anything (§9 step 6; the restore step
// runs only at a start, which the previous build cannot make on this schema).
func checkTombstoneKey(t *testing.T, pool *pgxpool.Pool, stoned, sharer [16]byte, tagA, tagB []byte) {
	t.Helper()
	ctx := context.Background()
	var rows int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE account_id = $1 AND tag = ANY($2)`, stoned, [][]byte{tagA, tagB}).Scan(&rows); err != nil || rows != 2 {
		t.Fatalf("0044 kept %d of production's 2 tombstones: %v", rows, err)
	}
	// The new build's ban of a second account with one of those tags: its own row.
	if _, err := pool.Exec(ctx, `INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now()) ON CONFLICT (tag, account_id) DO NOTHING`, tagA, sharer); err != nil {
		t.Fatalf("a second ban's row of a shared tag: %v", err)
	}
	// The previous build's ban and restore inserts: refused, nothing written.
	for _, q := range []string{
		`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now()) ON CONFLICT (tag) DO NOTHING`,
		`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now()) ON CONFLICT (tag) DO UPDATE SET account_id = $2`,
	} {
		var pgErr *pgconn.PgError
		if _, err := pool.Exec(ctx, q, []byte("tag-c"), sharer); !errors.As(err, &pgErr) || pgErr.Code != "42P10" {
			t.Fatalf("the previous build's insert on the new key: %v", err)
		}
	}
	// The previous build's sign-in check, its per-account reads, and its
	// unban: deleting one account's rows leaves the other's block.
	exists := func(tag []byte) bool {
		t.Helper()
		var ok bool
		if err := pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM tombstones WHERE tag = $1)`, tag).Scan(&ok); err != nil {
			t.Fatal(err)
		}
		return ok
	}
	var tags, accounts int
	if err := pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM tombstones WHERE account_id = $1),
		(SELECT count(DISTINCT account_id) FROM tombstones)`, stoned).Scan(&tags, &accounts); err != nil || tags != 2 || accounts != 2 {
		t.Fatalf("per-account reads on the new key: %d tags, %d accounts: %v", tags, accounts, err)
	}
	if !exists(tagA) || !exists(tagB) || exists([]byte("tag-c")) {
		t.Fatal("the tag lookup on the new key")
	}
	if _, err := pool.Exec(ctx, `DELETE FROM tombstones WHERE account_id = $1`, stoned); err != nil {
		t.Fatalf("the previous build's unban on the new key: %v", err)
	}
	if !exists(tagA) || exists(tagB) {
		t.Fatal("an unban took another ban's row of a shared tag, or left its own")
	}
	// A lookup by tag uses the key's index, and a per-account read its own.
	conn, err := pool.Acquire(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Release()
	if _, err := conn.Exec(ctx, `SET enable_seqscan = off`); err != nil {
		t.Fatal(err)
	}
	defer conn.Exec(ctx, `RESET enable_seqscan`)
	for q, index := range map[string]string{
		`SELECT 1 FROM tombstones WHERE tag = '\x01'`:                                        "tombstones_pkey",
		`SELECT 1 FROM tombstones WHERE account_id = '00000000-0000-0000-0000-000000000001'`: "tombstones_account",
	} {
		rows, err := conn.Query(ctx, `EXPLAIN `+q)
		if err != nil {
			t.Fatal(err)
		}
		lines, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if plan := strings.Join(lines, "\n"); err != nil || !strings.Contains(plan, index) {
			t.Fatalf("%s: plan %q: %v", q, plan, err)
		}
	}
}

// checkModNoticesBackfill is TestUpgradeFromProduction's check of 0032's
// backfill, for a production before 0032.
func checkModNoticesBackfill(t *testing.T, pool *pgxpool.Pool, banned, author, held, removed [16]byte) {
	t.Helper()
	ctx := context.Background()
	var bans, holds, removals int
	if err := pool.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM mod_events WHERE account_id = $1 AND kind = 'ban' AND state = 'active' AND rule = 3 AND toast_rev = 0),
		(SELECT count(*) FROM mod_events WHERE comment_id = $2 AND phase = 'hidden' AND state = 'active'),
		(SELECT count(*) FROM mod_events WHERE comment_id = $3 AND phase = 'removed' AND rule = 6)`, banned, held, removed).Scan(&bans, &holds, &removals); err != nil ||
		bans != 1 || holds != 1 || removals != 1 {
		t.Fatalf("0032's backfill: bans %d holds %d removals %d: %v", bans, holds, removals, err)
	}
	// During the overlap the old build's Delete Account deletes an account
	// that has decisions (no foreign key holds it); the decisions it leaves
	// are removed by the next retention run or backfill.
	if _, err := pool.Exec(ctx, `DELETE FROM comments WHERE account_id = $1`, author); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `DELETE FROM accounts WHERE id = $1`, author); err != nil {
		t.Fatalf("the old build's delete with decisions: %v", err)
	}
	if err := modevents.Expire(ctx, pool, time.Now()); err != nil {
		t.Fatal(err)
	}
	var orphans int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM mod_events WHERE account_id = $1`, author).Scan(&orphans); err != nil || orphans != 0 {
		t.Fatalf("%d decisions outlived their account: %v", orphans, err)
	}
}

// productionSums are the checksums of migrations 1 to 52 as production applied them
// (server-prod = 396340608). The dry run above builds production's state from this tree's files;
// this pins those files to what production ran, so an edited applied migration (which
// production would refuse at start) fails here first.
var productionSums = map[int]string{
	1:  "227a3ce536d6241491f8f3a5612c5423157d7992f5107b4b936462e3c7f0786c",
	2:  "3dacd39a2117c777f6f6e87ee4b4c23e2ef40d176c7ea91a34cb0e9fc7feae39",
	3:  "d4a97bc78f4a19a96b1b1368f36ee7004ffa66d305f624063863788b04bd94a8",
	4:  "07d7adc879b9d5b4b635d02c66e5931596c0855d60f0d6d386a6c07287294aec",
	5:  "6aeb6163d9ce91dbab226f9f0c5727d9255200fbbc3e0fc1f4a039c97042fcd0",
	6:  "4e33d168d00abf196991751be272539b12a5d2da0f734f8ba878111c62bf1b4d",
	7:  "164b5138f32473e1714b28f55dd4049900430b8641c62135beee4c027886c08e",
	8:  "b217de23c905955e36b0c4099d0fe75d89f06ee1bd83d3c750c27994c6a247b0",
	9:  "d3232c446103d08d39d6f188721a3bff0ad27318cfd41476bb2785873206726e",
	10: "091da88fe23fed8af695396c6528d2322cfb64a5c9138a07cccd474d171f4538",
	11: "adfd1de9d3371b4fe35a4b27b6a99546eb9902cffcb0b40b61a456a2f6a6cb9b",
	12: "915081fd4779e04052839f4f6ddaa00fc2b48ba8cb5832c7ee445b136364671a",
	13: "a4e39a9790c0ed999afab9127339ebcc72d38d864054c62b1d83cf39b47b2ad6",
	14: "84c7f0bd14bd59efcd9b7fc35fbed7dae8326d986c12b25015632500b325a1a9",
	15: "8c48b10ab4a7d0f1911b2934f5e14d06458313d9a714a428bda98f754dbd04ef",
	16: "7e66cd42ec643c48c304198d9987b4fee9560915f57910b51b13b6cfdd869488",
	17: "8a5d12a287da22ac93a864c1d986eccd5c819e82437a1b616a9f02bc1df3ef7a",
	18: "96d2bffc3f88176678ccb57ea9a8d8c30099c6e65666fe1f782a229fd474615d",
	19: "63e08da5cb3e6ee85d1af7c4a29db96bf82f8fa6fb26e81eed42c418940376e5",
	20: "5b69089e9e22a1957692ff1d4488ee3e9376ef74f7e9a006a4d67823ec235efa",
	21: "54ba4912e6cbbe00941367fc78652c90a4325d84cafeca4c1b8895ac82dd04ae",
	22: "1ff662f3b863e71afdf912c5c7f69e06112a7c3dbc81efe08112356d12a6f356",
	23: "0f53f59357b4f1258a87e09cf6ee42243320773d3ff4633a6f2975e7e8a2c36b",
	24: "89adcd0cb5f6a0d88181935025da2c325d2bafe909d33678dddb550412c7cd1a",
	25: "9362614902ca3b758dd696540687f0a32474bd7d7587d46d57e3d6d386b816cc",
	26: "de924381d1057794793e6a7cc72a9d7324e57db23272a1101e5bcffabb83672f",
	27: "99ed11c4361ef42e5ede832ef698373fa7c542e173f20e576666f431081cdc12",
	28: "360eb2f0e4f1f0512fed99b73b9f1d49fd7ed5465cc9347f7a193655c149882a",
	29: "fd99606fcf28231536be2ce3654c8b9d7e6984a5ba4f46ecc517114d17dc0e9d",
	30: "c8e65d77e8df0d30c0915560632943ba34817d9ac954f528403af6687f83720f",
	31: "552adc825c452d7369525bfd588831cac77e822ca1d5694e139f4a9c9c1ec1e2",
	32: "af5c87a907ee56fa7706129f7744c1490a6581b08281f2f6c8b06dbbc2e51659",
	33: "d77fcd4b959a2e963a1a83bce2df506e5340ec017efec527544cabb626aa40d2",
	34: "a9f68f30bb506f97460c13abda3d4eefdcc5697a2aedc478c94a18aaac121a86",
	35: "3897c52c2eb66dde40c334e6308762455f437396e1e7bc22c711aaa730b825d4",
	36: "cb9779d4d13016f3da8f147c7648cda357dbd5af978dee3cbdcbc085823e71aa",
	37: "ab5e07219774c6fb80d1cf041b839a6b5f5173fd56b5a17c050e0acbd5eae2cd",
	38: "85b8cc647909dd0b12dff703d36113fdc2dca1cdd845233bf7410ad127824637",
	39: "ed4d90fbed9cb71393d332c144b3a0fbf1e303ee6f5b9871974cc378b443fd2b",
	40: "10e4a781b5084e75bc094b53dfb2a06f49df1e1a90c8ecdb7c8ab51e588d3f30",
	41: "3536abe950ffb7685a6da39f79798dd0b24cf0586979eebf22d80627bf641baa",
	42: "94d71c91e6e7a06eac3f3cf90fccdda0dcf80d234bda86beceae12d15685f163",
	43: "c3198899ca26c6cd1ec09abb2ffcd2dd4925baae5f26b37bba3ac246c2d8e30f",
	44: "0b9c32800d90880dda07e7ce2e078e38b8e8ee9ea17116f31d45b752d5188d11",
	45: "ace2947ad0dea0e3f9bb1218fa08602fa26be15310674c6ce361c73c83c01e20",
	46: "eedbbf0f0ef06f5cbc2ea57b0ac07181bfdfe76a086d0b57357b5f4472cf863d",
	47: "1eb8e03328259ee5e38ff5a3b12c7d0f1e1714ed07947a446328fabe7c5b2d4f",
	48: "9bdb8fcb27fc07a4a6093c381895ad0a64d233bfbf7f425ce3516b916e236b0d",
	49: "be02462454f16491066f9c570f405bee048f8545d18ed1aaeee4f75e368138d4",
	50: "a1367ca3627eb2d3c51c1b11b993574068fd02c16ca8be9400610bb2f0dd27d2",
	51: "707d3eab295dd87cf4b7b2f8c5893c970c29c5e38b1ebf7d2e77162f847fed04",
	52: "a60517dc274f1183dba39e46720f2785998b8de2b28abdc6671db22051cd7eea",
}

func TestProductionMigrationsUnchanged(t *testing.T) {
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	if len(productionSums) != prodVersion {
		t.Fatalf("%d pinned sums for production at %04d", len(productionSums), prodVersion)
	}
	for _, m := range ms[:prodVersion] {
		if m.Sum != productionSums[m.Version] {
			t.Errorf("%04d_%s differs from what production applied", m.Version, m.Name)
		}
	}
}

// 0032 takes no table lock an old build's write holds: with a write open on
// accounts, the migration goes through at once.
func TestModNoticesMigrationTakesNoTableLock(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	account := [16]byte{0xAC, 9}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		account, []byte("w")); err != nil {
		t.Fatal(err)
	}
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1 WHERE id = $1`, account); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatalf("0032 behind an account write: %v", err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Fatalf("0032 waited %v behind a row write", took)
	}
}

// 0033 (ops_log's columns, ACCESS EXCLUSIVE) and 0034 (the op token's index,
// SHARE while it builds) cap their lock waits at 3 seconds: while the
// previous build holds a command's log write open (here 4 seconds), each
// times out, rolls back and is tried again, and that write commits first.
func TestOpsLogMigrationsWaitOutALogWrite(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"ops_log_ops", "ops_log_op_index"} {
		at := -1
		for i, m := range ms {
			if m.Name == name {
				at = i
			}
		}
		if at < 0 {
			t.Fatalf("no %s migration", name)
		}
		pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
		if err != nil {
			t.Fatal(err)
		}
		if err := db.Migrate(ctx, pool, ms[:at]); err != nil {
			t.Fatal(err)
		}
		tx, err := pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := tx.Exec(ctx, `INSERT INTO ops_log (at, command, account_id, report_id, rule, note) VALUES (now(), 'gate off', NULL, NULL, NULL, NULL)`); err != nil {
			t.Fatal(err)
		}
		go func() {
			time.Sleep(4 * time.Second)
			_ = tx.Commit(ctx)
		}()
		start := time.Now()
		if err := db.Migrate(ctx, pool, ms[:at+1]); err != nil {
			t.Fatalf("%s behind a log write: %v", name, err)
		}
		if took := time.Since(start); took < 3*time.Second {
			t.Fatalf("%s took %v: the lock was never waited for", name, took)
		}
		if err := db.Migrate(ctx, pool, ms); err != nil {
			t.Fatal(err)
		}
		var n int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM ops_log WHERE command = 'gate off' AND op_id IS NULL AND changed`).Scan(&n); err != nil || n != 1 {
			t.Fatalf("%s: the previous build's row: %d %v", name, n, err)
		}
		pool.Close()
	}
}

// 0018 caps its wait for the accounts lock at 3 seconds; while the old build holds a write on
// accounts (here 4 seconds), the migration times out, rolls back and is tried again, and the
// deploy goes on instead of failing half-way.
func TestMigrationWaitsOutAnAccountWrite(t *testing.T) {
	ctx := context.Background()
	ms, _ := db.Migrations()
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:17]); err != nil {
		t.Fatal(err)
	}
	account := [16]byte{0xAC, 2}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		account, []byte("w")); err != nil {
		t.Fatal(err)
	}
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `UPDATE accounts SET auth_version = auth_version + 1 WHERE id = $1`, account); err != nil {
		t.Fatal(err)
	}
	go func() {
		time.Sleep(4 * time.Second)
		_ = tx.Commit(ctx)
	}()
	start := time.Now()
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatalf("migrate behind an account write: %v", err)
	}
	if took := time.Since(start); took < 3*time.Second {
		t.Fatalf("took %v: the lock was never waited for", took)
	}
	var n int
	_ = pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&n)
	if n != len(ms) {
		t.Fatalf("applied %d of %d", n, len(ms))
	}
}

// 0032 beside the previous build's expire_reports: a report that build is
// deleting (its DELETE not yet committed) when the migration reads the
// reports gets no hold, so no decision rests on a report that is gone; a
// report it did not delete keeps its hold.
func TestModNoticesMigrationHoldsOnlyReportsThatStay(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	author, reporter := [16]byte{0xAC, 3}, [16]byte{0xAC, 4}
	comment := [16]byte{0xC0, 1}
	going, staying := [16]byte{0x5E, 1}, [16]byte{0x5E, 2}
	for _, a := range [][16]byte{author, reporter} {
		if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
			a, a[:]); err != nil {
			t.Fatal(err)
		}
	}
	// A held comment (a decision the migration backfills) with two old
	// reports, past the previous build's 90 days.
	if _, err := pool.Exec(ctx, `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'held', '\x00000000', now() - interval '100 days', now() - interval '100 days', now() + interval '200 days')`,
		comment, author); err != nil {
		t.Fatal(err)
	}
	for i, r := range [][16]byte{going, staying} {
		if _, err := pool.Exec(ctx, `INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
			VALUES ($1, $2, $3, 4, 'example.org', $4, 'x', now() - interval '100 days' + $5 * interval '1 second')`,
			r, comment, [16]byte{0xAC, 4, byte(i)}, author, i); err != nil {
			t.Fatal(err)
		}
	}
	// The previous build's retention, mid-run: one report deleted, not yet
	// committed.
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `DELETE FROM comment_reports WHERE id = $1`, going); err != nil {
		t.Fatal(err)
	}
	// One try: a try that timed out would be retried after the delete
	// committed and pass whatever 0032 does, so a timeout fails the test
	// instead.
	defer db.SetLockRetries(1)()
	done := make(chan error, 1)
	go func() { done <- db.Migrate(ctx, pool, ms) }()
	// The migration reaches the deleted row and waits for it.
	waited := false
	for i := 0; i < 500 && !waited; i++ {
		var n int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND wait_event_type = 'Lock' AND pid <> pg_backend_pid()`).Scan(&n); err != nil {
			t.Fatal(err)
		}
		waited = n > 0
		if !waited {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if !waited {
		t.Fatal("the migration never waited for the report being deleted")
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	var dangling, held int
	if err := pool.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM report_holds h WHERE NOT EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = h.report_id)),
		(SELECT count(*) FROM report_holds h WHERE h.kind = 'comment' AND h.report_id = $1)`, staying).Scan(&dangling, &held); err != nil {
		t.Fatal(err)
	}
	if dangling != 0 || held != 1 {
		t.Fatalf("holds on deleted reports %d (want 0), on the staying report %d (want 1)", dangling, held)
	}
}

// 0032 and a ban the previous build made on a report id that both report
// tables hold (a client picks report ids): the sanction does not say
// which, so both reports are held.
func TestModNoticesMigrationHoldsBothReportsOfAnAmbiguousBan(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	banned, reporter := [16]byte{0xAC, 5}, [16]byte{0xAC, 6}
	comment, x := [16]byte{0xC0, 2}, [16]byte{0x5E, 3}
	for _, a := range [][16]byte{banned, reporter} {
		if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
			a, a[:]); err != nil {
			t.Fatal(err)
		}
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := pool.Exec(ctx, q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'visible', '\x00000000', now(), now(), now() + interval '300 days')`, comment, banned)
	exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, 'example.org', $4, 'x', now())`, x, comment, reporter, banned)
	exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $1, $3, 4, '\x00', '{}', ARRAY[$4]::uuid[], 1, now())`, reporter, x, comment, banned)
	exec(`UPDATE accounts SET banned_at = now(), ban_rule = 3 WHERE id = $1`, banned)
	exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 3, $2, now())`, banned, x)
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatal(err)
	}
	var kinds string
	if err := pool.QueryRow(ctx, `SELECT string_agg(kind, ',' ORDER BY kind) FROM report_holds WHERE report_id = $1`, x).Scan(&kinds); err != nil {
		t.Fatal(err)
	}
	if kinds != "comment,message" {
		t.Fatalf("holds %q, want both kinds", kinds)
	}
}

// Review 91-3: a ban the previous build makes after 0031, while 0032 has
// not committed (its report_keeps not visible yet to other transactions),
// keeps its report at once all the same: report_keeps comes with 0031, so
// 0031's sanctions_kept works from 0031's commit on. 0032 then takes that
// keep as its own.
func TestABanBetweenTheMigrationsKeepsItsReport(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := pool.Exec(ctx, q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	banned, reporter, report := [16]byte{0xAF, 1}, [16]byte{0xAF, 2}, [16]byte{0x5E, 9}
	for _, a := range [][16]byte{banned, reporter} {
		exec(`INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`, a, a[:])
	}
	exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $1, $3, 4, '\x00', '{}', ARRAY[$4]::uuid[], 1, now() - interval '100 days')`, reporter, report, reporter, banned)
	exec(`UPDATE accounts SET banned_at = now(), ban_rule = 3 WHERE id = $1`, banned)
	exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 3, $2, now())`, banned, report)
	var kept int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM reports r JOIN report_keeps k ON k.kind = 'message' AND k.report_id = r.report_id
		WHERE r.report_id = $1 AND r.hold_released_at = k.kept_until AND r.hold_released_at > now()`, report).Scan(&kept); err != nil || kept != 1 {
		t.Fatalf("the ban's report is not kept before 0032: %d %v", kept, err)
	}
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatal(err)
	}
	var held int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM report_holds WHERE kind = 'message' AND report_id = $1`, report).Scan(&held); err != nil || held != 1 {
		t.Fatalf("0032 holds the ban's report %d times: %v", held, err)
	}
}

// Review 99-2: 0032 locks the reports of the held and removed comments
// before it makes their decisions, whose trigger touches those reports'
// keeps: the previous build's release of a report (report row, then its
// keep, by report_kept) never waits in a cycle with it. While the migration
// waits for a report row the release holds, it holds no keep row.
func TestModNoticesMigrationLocksReportsBeforeKeeps(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 6)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := pool.Exec(ctx, q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	author, reporter, comment, report := [16]byte{0xB0, 1}, [16]byte{0xB0, 2}, [16]byte{0xC0, 21}, [16]byte{0x5E, 21}
	for _, a := range [][16]byte{author, reporter} {
		exec(`INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`, a, a[:])
	}
	exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'visible', '\x00000000', now(), now(), now() + interval '300 days')`, comment, author)
	exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, 'example.org', $4, 'x', now())`, report, comment, reporter, author)
	// The previous build holds the comment (comments_kept keeps the report).
	exec(`UPDATE comments SET state = 'held' WHERE id = $1`, comment)
	// The previous build's release of that report, under way: its row held.
	release, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer release.Rollback(ctx)
	if _, err := release.Exec(ctx, `SELECT 1 FROM comment_reports WHERE id = $1 FOR UPDATE`, report); err != nil {
		t.Fatal(err)
	}
	migrated := make(chan error, 1)
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	for deadline := time.Now().Add(10 * time.Second); ; {
		var blocked int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0`).Scan(&blocked); err != nil {
			t.Fatal(err)
		}
		if blocked > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the migration never waited behind the release")
		}
		time.Sleep(20 * time.Millisecond)
	}
	// The migration waits for the report; it must hold no keep row then.
	probe, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	_, keepErr := probe.Exec(ctx, `SELECT 1 FROM report_keeps WHERE kind = 'comment' AND report_id = $1 FOR UPDATE NOWAIT`, report)
	_ = probe.Rollback(ctx)
	// The release goes on: its keep write, then its commit.
	if _, err := release.Exec(ctx, `UPDATE comment_reports SET hold = false, hold_released_at = now() WHERE id = $1`, report); err != nil {
		t.Fatalf("the release failed beside the migration: %v", err)
	}
	if err := release.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-migrated; err != nil {
		t.Fatal(err)
	}
	if keepErr != nil {
		t.Fatalf("the migration held the report's keep while it waited for the report: %v", keepErr)
	}
}

// 0032 and bans the previous build made on report ids alone (a client picks
// report ids): a report about someone else, or one received after the ban,
// is not held as its evidence; the ban's own report is.
func TestModNoticesMigrationHoldsOnlyTheBansOwnReport(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := pool.Exec(ctx, q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	ben, cat, dan, author := [16]byte{0xAD, 1}, [16]byte{0xAD, 2}, [16]byte{0xAD, 3}, [16]byte{0xAD, 4}
	for _, a := range [][16]byte{ben, cat, dan, author} {
		exec(`INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`, a, a[:])
	}
	other, later, own, comment := [16]byte{0x5E, 4}, [16]byte{0x5E, 5}, [16]byte{0x5E, 6}, [16]byte{0xC0, 3}
	exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'visible', '\x00000000', now(), now(), now() + interval '300 days')`, comment, author)
	exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, 'example.org', $4, 'x', now() - interval '1 hour')`, other, comment, dan, author)
	for _, r := range []struct {
		id, about [16]byte
		at        string
	}{{later, cat, "now() + interval '1 hour'"}, {own, dan, "now() - interval '1 hour'"}} {
		exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
			VALUES ($1, $2, $1, $3, 4, '\x00', '{}', ARRAY[$4]::uuid[], 1, `+r.at+`)`, author, r.id, comment, r.about)
	}
	for _, b := range []struct{ account, report [16]byte }{{ben, other}, {cat, later}, {dan, own}} {
		exec(`UPDATE accounts SET banned_at = now(), ban_rule = 3 WHERE id = $1`, b.account)
		exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 3, $2, now())`, b.account, b.report)
	}
	if err := db.Migrate(ctx, pool, ms); err != nil {
		t.Fatal(err)
	}
	var stray, held int
	var bases string
	if err := pool.QueryRow(ctx, `SELECT
			(SELECT count(*) FROM report_holds WHERE report_id = ANY($1)),
			(SELECT count(*) FROM report_holds WHERE report_id = $2 AND kind = 'message'),
			(SELECT string_agg(coalesce(basis, '-'), ',' ORDER BY account_id) FROM mod_events WHERE kind = 'ban')`,
		[][16]byte{other, later}, own).Scan(&stray, &held, &bases); err != nil {
		t.Fatal(err)
	}
	if stray != 0 || held != 1 || bases != "-,-,messages" {
		t.Fatalf("holds on other reports %d (want 0), on the ban's own %d (want 1), bases %q", stray, held, bases)
	}
}

// 0031's trigger on comments waits at most 3 seconds for the table: while
// the old build holds a write on a comment, the migration's queued lock holds
// every other comment write behind it; it gives up after 3 seconds instead,
// rolls back and is tried again, so another comment write goes through, and
// the deploy goes on once the old write ends. Once in, a change of the
// comment's state is counted for it.
func TestReportRevisionsMigrationWaitsOutACommentWrite(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 6)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	at := -1
	for i, m := range ms {
		if m.Name == "report_revisions" {
			at = i
		}
	}
	if at < 0 {
		t.Fatal("no report_revisions migration")
	}
	if err := db.Migrate(ctx, pool, ms[:at]); err != nil {
		t.Fatal(err)
	}
	author := [16]byte{0xAE, 1}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		author, author[:]); err != nil {
		t.Fatal(err)
	}
	held, other := [16]byte{0xC0, 9}, [16]byte{0xC0, 10}
	for _, c := range [][16]byte{held, other} {
		if _, err := pool.Exec(ctx, `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, 'example.org', $2, 'x', '\x00', 'held', '\x00000000', now(), now(), now() + interval '300 days')`, c, author); err != nil {
			t.Fatal(err)
		}
	}
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `UPDATE comments SET like_count = like_count + 1 WHERE id = $1`, held); err != nil {
		t.Fatal(err)
	}
	migrated := make(chan error, 1)
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	// The migration's lock on comments is queued (not granted).
	for deadline := time.Now().Add(10 * time.Second); ; {
		var queued int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_locks WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database()) AND relation = 'comments'::regclass AND NOT granted`).Scan(&queued); err != nil {
			t.Fatal(err)
		}
		if queued > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the migration never queued for the comments table")
		}
		time.Sleep(20 * time.Millisecond)
	}
	// Another comment write, while the old write still holds: it goes through once the
	// migration gives up its wait (3 s), never behind it until the old write ends.
	wctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	_, werr := pool.Exec(wctx, `UPDATE comments SET like_count = like_count + 1 WHERE id = $1`, other)
	cancel()
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if werr != nil {
		t.Fatalf("another comment write waited behind the migration's queued lock: %v", werr)
	}
	if err := <-migrated; err != nil {
		t.Fatalf("migrate behind a comment write: %v", err)
	}
	if _, err := pool.Exec(ctx, `UPDATE comments SET state = 'visible' WHERE id = $1`, held); err != nil {
		t.Fatal(err)
	}
	var n int
	if err := pool.QueryRow(ctx, `SELECT n FROM target_changes WHERE target = 'c:' || $1::uuid`, held).Scan(&n); err != nil || n != 1 {
		t.Fatalf("changes %d: %v", n, err)
	}
}

// report_revisions' id triggers let every insert through until mod_notices
// has made its tables, then refuse a new comment whose id a decision names
// with the unique violation the old handler answers as a reused id; any
// other id goes in.
func TestTheIDTriggersGuardOnceDecisionsExist(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 4)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	revisions, notices := -1, -1
	for i, m := range ms {
		switch m.Name {
		case "report_revisions":
			revisions = i
		case "mod_notices":
			notices = i
		}
	}
	if revisions < 0 || notices < revisions {
		t.Fatal("no report_revisions before mod_notices")
	}
	if err := db.Migrate(ctx, pool, ms[:revisions+1]); err != nil {
		t.Fatal(err)
	}
	author := [16]byte{0xAE, 2}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		author, author[:]); err != nil {
		t.Fatal(err)
	}
	const insert = `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'visible', '\x00000000', now(), now(), now() + interval '300 days')`
	// Before mod_notices: nothing names an id, every insert goes in.
	if _, err := pool.Exec(ctx, insert, [16]byte{0xC1, 1}, author); err != nil {
		t.Fatalf("a comment before mod_notices: %v", err)
	}
	if err := db.Migrate(ctx, pool, ms[:notices+1]); err != nil {
		t.Fatal(err)
	}
	// A decision on a comment whose thread expired (its row gone).
	decided := [16]byte{0xC1, 3}
	if _, err := pool.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, phase, rule, at, source, comment_id, host, body, state, rev, toast_rev, changed_at)
		VALUES (gen_random_uuid(), $1, 'comment', 'removed', 6, now(), 'own', $2, 'example.org', 'x', 'active', 1, 1, now())`, author, decided); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, insert, decided, author); !db.IsUnique(err, "comments_pkey") {
		t.Fatalf("a comment with a decided id: %v", err)
	}
	if _, err := pool.Exec(ctx, insert, [16]byte{0xC1, 4}, author); err != nil {
		t.Fatalf("a comment with a free id: %v", err)
	}
}

// 0032's backfill waits behind an open transaction of the previous build
// that restored a held comment and held it again, then makes that comment's
// decision with the changes it counted: the decision is the hold in force.
func TestModNoticesMigrationWaitsForAnOpenRestore(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 6)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	author, comment := [16]byte{0xAE, 2}, [16]byte{0xC0, 11}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		author, author[:]); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, 'example.org', $2, 'x', '\x00', 'held', '\x00000000', now(), now(), now() + interval '300 days')`, comment, author); err != nil {
		t.Fatal(err)
	}
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	for _, state := range []string{"visible", "held"} {
		if _, err := tx.Exec(ctx, `UPDATE comments SET state = $2 WHERE id = $1`, comment, state); err != nil {
			t.Fatal(err)
		}
	}
	migrated := make(chan error, 1)
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	for deadline := time.Now().Add(10 * time.Second); ; {
		var blocked int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0`).Scan(&blocked); err != nil {
			t.Fatal(err)
		}
		if blocked > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the migration never waited behind the restore")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-migrated; err != nil {
		t.Fatal(err)
	}
	var seen, changes int
	if err := pool.QueryRow(ctx, `SELECT e.changes_seen, t.n FROM mod_events e JOIN target_changes t ON t.target = 'c:' || e.comment_id
		WHERE e.comment_id = $1 AND e.state = 'active'`, comment).Scan(&seen, &changes); err != nil {
		t.Fatal(err)
	}
	if seen != 2 || changes != 2 {
		t.Fatalf("the decision noted %d changes of %d: it is not the hold in force", seen, changes)
	}
}

// 0032's decision inserts lock the comments they read, not only its first
// scan: a comment visible at that scan (here while the scan waits on another
// held comment's row), held right after, then restored in a transaction
// still open when the decisions are made, is waited for and read again.
// One restored and held again gets a decision that notes those changes; one left
// visible gets none.
func TestModNoticesMigrationLocksWhatEachDecisionReads(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 8)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	author := [16]byte{0xAE, 3}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		author, author[:]); err != nil {
		t.Fatal(err)
	}
	first, rehold, lifted := [16]byte{0xC0, 12}, [16]byte{0xC0, 13}, [16]byte{0xC0, 14}
	for c, state := range map[[16]byte]string{first: "held", rehold: "visible", lifted: "visible"} {
		if _, err := pool.Exec(ctx, `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, 'example.org', $2, 'x', '\x00', $3, '\x00000000', now(), now(), now() + interval '300 days')`, c, author, state); err != nil {
			t.Fatal(err)
		}
	}
	// waitBlockedBy waits until the migration waits on the given backend.
	waitBlockedBy := func(pid uint32, what string) {
		t.Helper()
		for deadline := time.Now().Add(2 * time.Second); ; {
			var n int
			if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity
				WHERE datname = current_database() AND $1::int = ANY(pg_blocking_pids(pid))`, int(pid)).Scan(&n); err != nil {
				t.Fatal(err)
			}
			if n > 0 {
				return
			}
			if time.Now().After(deadline) {
				t.Fatalf("the migration never waited on %s", what)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	// The first scan waits on the first held comment, open in another transaction.
	scanWait, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer scanWait.Rollback(ctx)
	if _, err := scanWait.Exec(ctx, `UPDATE comments SET like_count = like_count + 1 WHERE id = $1`, first); err != nil {
		t.Fatal(err)
	}
	migrated := make(chan error, 1)
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	waitBlockedBy(scanWait.Conn().PgConn().PID(), "the first held comment")
	// The two visible comments are held now, after the scan's snapshot.
	if _, err := pool.Exec(ctx, `UPDATE comments SET state = 'held' WHERE id = ANY($1)`, [][16]byte{rehold, lifted}); err != nil {
		t.Fatal(err)
	}
	// The previous build restores both, holds one again, and is still open.
	restore, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer restore.Rollback(ctx)
	for _, step := range []struct {
		id    [16]byte
		state string
	}{{rehold, "visible"}, {rehold, "held"}, {lifted, "visible"}} {
		if _, err := restore.Exec(ctx, `UPDATE comments SET state = $2 WHERE id = $1`, step.id, step.state); err != nil {
			t.Fatal(err)
		}
	}
	if err := scanWait.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	// The decisions wait on the restore (well inside 0032's 3-second cap: no retry).
	waitBlockedBy(restore.Conn().PgConn().PID(), "the open restore")
	if err := restore.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-migrated; err != nil {
		t.Fatal(err)
	}
	var seen, changes int
	if err := pool.QueryRow(ctx, `SELECT e.changes_seen, t.n FROM mod_events e JOIN target_changes t ON t.target = 'c:' || e.comment_id
		WHERE e.comment_id = $1 AND e.state = 'active'`, rehold).Scan(&seen, &changes); err != nil {
		t.Fatal(err)
	}
	if seen != 3 || changes != 3 {
		t.Fatalf("the decision noted %d changes of %d: it is not the hold in force", seen, changes)
	}
	var stale int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM mod_events WHERE comment_id = $1`, lifted).Scan(&stale); err != nil || stale != 0 {
		t.Fatalf("a restored comment got %d decisions: %v", stale, err)
	}
}

// 0032's ban decisions lock the banned accounts they read (review 61): a
// ban the previous build is replacing (ban A lifted, ban B under another
// rule and time, not yet committed) is waited for, and the decision is ban
// B's, with B's change count; an account that build is unbanning gets
// none. Without the lock the decision could pair A's rule and time with
// B's count, and Lock would take A for the ban in force.
func TestModNoticesMigrationWaitsForABanUnderWay(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 6)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	replaced, lifted := [16]byte{0xAE, 4}, [16]byte{0xAE, 5}
	banA := time.Now().Add(-2 * time.Hour).UTC().Truncate(time.Microsecond)
	for _, a := range [][16]byte{replaced, lifted} {
		if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id, banned_at, ban_rule)
			VALUES ($1, now(), 'pending_handle', $2, $3, 2)`, a, a[:], banA); err != nil {
			t.Fatal(err)
		}
		if _, err := pool.Exec(ctx, `INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 2, $2)`, a, banA); err != nil {
			t.Fatal(err)
		}
	}
	// The previous build, in one open transaction: lifts ban A and bans
	// again (B) under rule 3, and lifts the other account's ban.
	banB := banA.Add(time.Hour)
	prev, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer prev.Rollback(ctx)
	for _, step := range []struct {
		sql  string
		args []any
	}{
		{`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, []any{replaced}},
		{`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, []any{replaced, banB}},
		{`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, []any{replaced, banB}},
		{`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, []any{replaced, banB}},
		{`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, []any{lifted}},
		{`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, []any{lifted, banB}},
	} {
		if _, err := prev.Exec(ctx, step.sql, step.args...); err != nil {
			t.Fatal(err)
		}
	}
	migrated := make(chan error, 1)
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	pid := prev.Conn().PgConn().PID()
	for deadline := time.Now().Add(2 * time.Second); ; {
		var n int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity
			WHERE datname = current_database() AND $1::int = ANY(pg_blocking_pids(pid))`, int(pid)).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the migration never waited on the ban under way")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := prev.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-migrated; err != nil {
		t.Fatal(err)
	}
	var rule, seen, changes int
	var at time.Time
	if err := pool.QueryRow(ctx, `SELECT e.rule, e.at, e.changes_seen, t.n FROM mod_events e JOIN target_changes t ON t.target = 'b:' || e.account_id
		WHERE e.account_id = $1 AND e.kind = 'ban' AND e.state = 'active'`, replaced).Scan(&rule, &at, &seen, &changes); err != nil {
		t.Fatal(err)
	}
	if rule != 3 || !at.Equal(banB) || seen != changes {
		t.Fatalf("the decision is rule %d at %v noting %d changes of %d: not ban B (rule 3 at %v)", rule, at, seen, changes, banB)
	}
	var stale int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM mod_events WHERE account_id = $1`, lifted).Scan(&stale); err != nil || stale != 0 {
		t.Fatalf("a lifted ban got %d decisions: %v", stale, err)
	}
}

// 0032's ban insert locks the accounts it reads, not only its first scan
// (review 63-6): an account not banned at that scan (here while the scan
// waits on another banned account's row), banned right after, then given
// another ban by the previous build in a transaction still open when the
// decisions are made, is waited for and read again. Its decision is the ban
// in force (rule, time) with that ban's change count.
func TestModNoticesMigrationLocksEachBanItReads(t *testing.T) {
	ctx := context.Background()
	ms, err := db.Migrations()
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.Open(ctx, testpg.EmptyURL(t), 8)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	if err := db.Migrate(ctx, pool, ms[:modNoticesAt(t, ms)]); err != nil {
		t.Fatal(err)
	}
	first, late := [16]byte{0xAE, 6}, [16]byte{0xAE, 7}
	banA := time.Now().Add(-2 * time.Hour).UTC().Truncate(time.Microsecond)
	banB := banA.Add(time.Hour)
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id, banned_at, ban_rule)
		VALUES ($1, now(), 'pending_handle', $2, $3, 2)`, first, first[:], banA); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, now(), 'pending_handle', $2)`,
		late, late[:]); err != nil {
		t.Fatal(err)
	}
	// waitBlockedBy waits until the migration waits on the given backend,
	// and says false if the migration ended first.
	migrated := make(chan error, 1)
	done := false
	var migrateErr error
	waitBlockedBy := func(pid uint32, what string) bool {
		t.Helper()
		for deadline := time.Now().Add(2 * time.Second); ; {
			select {
			case migrateErr = <-migrated:
				done = true
				return false
			default:
			}
			var n int
			if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_stat_activity
				WHERE datname = current_database() AND $1::int = ANY(pg_blocking_pids(pid))`, int(pid)).Scan(&n); err != nil {
				t.Fatal(err)
			}
			if n > 0 {
				return true
			}
			if time.Now().After(deadline) {
				t.Fatalf("the migration never waited on %s", what)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	// The first scan waits on the banned account, open in another transaction.
	scanWait, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer scanWait.Rollback(ctx)
	if _, err := scanWait.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR NO KEY UPDATE`, first); err != nil {
		t.Fatal(err)
	}
	go func() { migrated <- db.Migrate(ctx, pool, ms) }()
	if !waitBlockedBy(scanWait.Conn().PgConn().PID(), "the banned account") {
		t.Fatalf("the migration ended before its first scan waited: %v", migrateErr)
	}
	// The other account is banned now (ban A), after the scan's snapshot.
	for _, step := range []struct {
		sql  string
		args []any
	}{
		{`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, []any{late, banA}},
		{`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 2, $2)`, []any{late, banA}},
	} {
		if _, err := pool.Exec(ctx, step.sql, step.args...); err != nil {
			t.Fatal(err)
		}
	}
	// The previous build lifts ban A and bans again (B, rule 3), still open.
	prev, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer prev.Rollback(ctx)
	for _, step := range []struct {
		sql  string
		args []any
	}{
		{`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, []any{late}},
		{`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, []any{late, banB}},
		{`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, []any{late, banB}},
		{`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, []any{late, banB}},
	} {
		if _, err := prev.Exec(ctx, step.sql, step.args...); err != nil {
			t.Fatal(err)
		}
	}
	if err := scanWait.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	// The ban insert waits on the replacement (well inside 0032's 3-second
	// cap: no retry). Without its lock it does not wait and reads ban A.
	waitBlockedBy(prev.Conn().PgConn().PID(), "the ban under way")
	if err := prev.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if !done {
		migrateErr = <-migrated
	}
	if migrateErr != nil {
		t.Fatal(migrateErr)
	}
	var rule, seen, changes int
	var at time.Time
	if err := pool.QueryRow(ctx, `SELECT e.rule, e.at, e.changes_seen, t.n FROM mod_events e JOIN target_changes t ON t.target = 'b:' || e.account_id
		WHERE e.account_id = $1 AND e.kind = 'ban' AND e.state = 'active'`, late).Scan(&rule, &at, &seen, &changes); err != nil {
		t.Fatal(err)
	}
	if rule != 3 || !at.Equal(banB) || seen != changes {
		t.Fatalf("the decision is rule %d at %v noting %d changes of %d: not ban B (rule 3 at %v)", rule, at, seen, changes, banB)
	}
}

func TestWithSessionAdvisoryLockCleanupAndDestroyOnCancel(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	pool, err := db.Open(ctx, testpg.URL(t), 2)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()

	const key = "session-lock-cleanup-key"
	lockCount := func() int {
		t.Helper()
		var n int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM pg_locks
			WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database())
			  AND locktype = 'advisory' AND objsubid = 2
			  AND classid::int4 = $1 AND objid::int4 = hashtext($2::text) AND granted`,
			db.AdvisoryClassCountdownPublish, key).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	waitBackendGone := func(pid uint32, label string) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for {
			var alive bool
			if err := pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = $1)`, int32(pid)).Scan(&alive); err != nil {
				t.Fatal(err)
			}
			if !alive {
				return
			}
			if time.Now().After(deadline) {
				t.Fatalf("%s backend pid %d still alive in pg_stat_activity instead of destroyed", label, pid)
			}
			timer := time.NewTimer(10 * time.Millisecond)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				t.Fatalf("context done waiting for %s backend pid %d to exit: %v", label, pid, ctx.Err())
			}
		}
	}

	// Normal path unlocks and returns the connection to the pool.
	if err := db.WithSessionAdvisoryLock(ctx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		if n := lockCount(); n != 1 {
			t.Fatalf("locks while held = %d, want 1", n)
		}
		return false, nil
	}); err != nil {
		t.Fatal(err)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after normal return = %d, want 0", n)
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("acquired conns after normal return = %d, want 0", st.AcquiredConns())
	}

	// Cancelled while held: unlock runs with WithoutCancel and the connection is
	// destroyed rather than returned to the pool.
	runCtx, cancelRun := context.WithCancel(ctx)
	var firstPID uint32
	if err := db.WithSessionAdvisoryLock(runCtx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		firstPID = conn.Conn().PgConn().PID()
		cancelRun()
		return false, runCtx.Err()
	}); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled run err = %v, want context.Canceled", err)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after cancel = %d, want 0", n)
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("acquired conns after cancel = %d, want 0", st.AcquiredConns())
	}
	waitBackendGone(firstPID, "cancelled")

	// A second caller on the same key takes the lock immediately on a different
	// backend connection (the cancelled one was destroyed).
	nextCtx, nextCancel := context.WithTimeout(ctx, 2*time.Second)
	defer nextCancel()
	var secondPID uint32
	if err := db.WithSessionAdvisoryLock(nextCtx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		secondPID = conn.Conn().PgConn().PID()
		return false, nil
	}); err != nil {
		t.Fatalf("second lock after cancel: %v", err)
	}
	if secondPID == firstPID {
		t.Fatalf("cancelled connection (pid %d) was returned to the pool instead of destroyed", firstPID)
	}

	// Callback reports discard=true on a healthy parent ctx (e.g. a child call
	// context timed out, then the record transaction succeeded): the returned
	// nil error is preserved, the advisory lock is released, and the backend is
	// destroyed rather than returned to the pool.
	var discardPID uint32
	if err := db.WithSessionAdvisoryLock(ctx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		discardPID = conn.Conn().PgConn().PID()
		return true, nil
	}); err != nil {
		t.Fatalf("discard run: %v", err)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after discard = %d, want 0", n)
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("acquired conns after discard = %d, want 0", st.AcquiredConns())
	}
	waitBackendGone(discardPID, "discarded")

	// If unlock fails (simulated by closing the connection inside fn), the
	// connection is discarded cleanly, the pool slot is not leaked, and the
	// next caller acquires the lock immediately.
	if err := db.WithSessionAdvisoryLock(ctx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		return false, conn.Conn().Close(ctx)
	}); err != nil {
		t.Fatalf("closed-conn run: %v", err)
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("acquired conns after unlock failure = %d, want 0", st.AcquiredConns())
	}
	afterCloseCtx, afterCloseCancel := context.WithTimeout(ctx, 2*time.Second)
	defer afterCloseCancel()
	if err := db.WithSessionAdvisoryLock(afterCloseCtx, pool, db.AdvisoryClassCountdownPublish, key, func(*pgxpool.Conn) (bool, error) {
		return false, nil
	}); err != nil {
		t.Fatalf("lock after unlock failure: %v", err)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after unlock failure = %d, want 0", n)
	}

	// If deferred unlock returns false on a live, healthy connection (simulated
	// by releasing the lock inside fn while keeping the connection open),
	// WithSessionAdvisoryLock must still destroy the backend rather than
	// returning it to the pool. Removing !unlocked from the destroy check leaves
	// this live connection in pgxpool and fails waitBackendGone.
	var unlockFalsePID uint32
	if err := db.WithSessionAdvisoryLock(ctx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		unlockFalsePID = conn.Conn().PgConn().PID()
		if err := db.SessionUnlock(ctx, conn, db.AdvisoryClassCountdownPublish, key); err != nil {
			return false, err
		}
		return false, nil
	}); err != nil {
		t.Fatalf("unlock-false live-conn run: %v", err)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after unlock-false = %d, want 0", n)
	}
	if st := pool.Stat(); st.AcquiredConns() != 0 {
		t.Fatalf("acquired conns after unlock-false = %d, want 0", st.AcquiredConns())
	}
	waitBackendGone(unlockFalsePID, "unlock-false live")
	afterUnlockFalseCtx, afterUnlockFalseCancel := context.WithTimeout(ctx, 2*time.Second)
	defer afterUnlockFalseCancel()
	var nextPID uint32
	if err := db.WithSessionAdvisoryLock(afterUnlockFalseCtx, pool, db.AdvisoryClassCountdownPublish, key, func(conn *pgxpool.Conn) (bool, error) {
		nextPID = conn.Conn().PgConn().PID()
		return false, nil
	}); err != nil {
		t.Fatalf("lock after unlock-false: %v", err)
	}
	if nextPID == unlockFalsePID {
		t.Fatalf("unlock-false connection (pid %d) was returned to the pool instead of destroyed", unlockFalsePID)
	}
	if n := lockCount(); n != 0 {
		t.Fatalf("locks after post-unlock-false run = %d, want 0", n)
	}
}
