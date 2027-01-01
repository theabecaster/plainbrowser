package db_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/testpg"
)

// stuckConn is a connection whose writes go nowhere while stuck is set.
type stuckConn struct {
	net.Conn
	stuck *atomic.Bool
}

func (c stuckConn) Write(p []byte) (int, error) {
	if c.stuck.Load() {
		return len(p), nil
	}
	return c.Conn.Write(p)
}

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.b.Write(p)
}

func (b *lockedBuffer) count(s string) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return strings.Count(b.b.String(), s)
}

// notes is a pool with a notifier, what this process heard, and the ear of
// another one.
type notes struct {
	t           *testing.T
	ctx         context.Context
	pool        *pgxpool.Pool
	n           *db.Notifier
	ear         *pgx.Conn
	stuck, gone atomic.Bool
	log         lockedBuffer
	mu          sync.Mutex
	local       []string
	onLocal     func(payload string)
	onConnect   func()
	stop        func()
}

func newNotes(t *testing.T) *notes {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	t.Cleanup(cancel)
	e := &notes{t: t, ctx: ctx, pool: testpg.Pool(t)}
	connect := func(ctx context.Context) (*pgx.Conn, error) {
		if e.gone.Load() {
			return nil, errors.New("gone")
		}
		cfg := e.pool.Config().ConnConfig.Copy()
		dial := cfg.DialFunc
		cfg.DialFunc = func(ctx context.Context, network, addr string) (net.Conn, error) {
			c, err := dial(ctx, network, addr)
			return stuckConn{c, &e.stuck}, err
		}
		if e.onConnect != nil {
			e.onConnect()
		}
		return pgx.ConnectConfig(ctx, cfg)
	}
	var err error
	if e.ear, err = pgx.ConnectConfig(ctx, e.pool.Config().ConnConfig.Copy()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = e.ear.Close(context.Background()) })
	if _, err := e.ear.Exec(ctx, `LISTEN test_notes`); err != nil {
		t.Fatal(err)
	}
	e.n = db.NewNotifier(e.pool, connect, func(_, payload string) {
		e.mu.Lock()
		e.local = append(e.local, payload)
		f := e.onLocal
		e.mu.Unlock()
		if f != nil {
			f(payload)
		}
	}, slog.New(slog.NewTextHandler(&e.log, nil)))
	t.Cleanup(func() { db.Forget(e.pool) })
	return e
}

// run starts the notifier's own goroutine.
func (e *notes) run() {
	ctx, cancel := context.WithCancel(e.ctx)
	done := make(chan struct{})
	go func() { defer close(done); e.n.Run(ctx, e.pool) }()
	e.stop = func() { cancel(); <-done }
	e.t.Cleanup(e.stop)
}

func (e *notes) notify(ctx context.Context, q db.Querier, payloads ...string) {
	e.t.Helper()
	if err := db.Notify(ctx, q, "test_notes", payloads...); err != nil {
		e.t.Fatal(err)
	}
}

// logged waits until the log has kind n times.
func (e *notes) logged(kind string, n int) {
	e.t.Helper()
	for e.log.count(kind) < n {
		time.Sleep(10 * time.Millisecond)
		if e.ctx.Err() != nil {
			e.t.Fatalf("%s: logged %d times, want %d", kind, e.log.count(kind), n)
		}
	}
	if got := e.log.count(kind); got != n {
		e.t.Errorf("%s: logged %d times, want %d", kind, got, n)
	}
}

func (e *notes) heard(want ...string) {
	e.t.Helper()
	e.mu.Lock()
	defer e.mu.Unlock()
	if !slices.Equal(e.local, want) {
		e.t.Errorf("this process heard %q, want %q", e.local, want)
	}
	e.local = nil
}

func (e *notes) otherHears(want ...string) {
	e.t.Helper()
	for _, w := range want {
		got, err := e.ear.WaitForNotification(e.ctx)
		if err != nil {
			e.t.Fatalf("waiting for %q: %v", w, err)
		}
		if got.Payload != w || !e.n.Own(got.PID) {
			e.t.Fatalf("another process heard %q (own %v), want %q from the notifier", got.Payload, e.n.Own(got.PID), w)
		}
	}
}

// Only what committed is sent, once: not a rollback's, not a rolled back
// savepoint's, not those of a try that is run again.
func TestNotifierSendsWhatCommitted(t *testing.T) {
	e := newNotes(t)
	e.run()
	failed := errors.New("no")
	if err := db.Tx(e.ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		e.notify(e.ctx, tx, "rolled back")
		return failed
	}); !errors.Is(err, failed) {
		t.Fatal(err)
	}
	if err := db.Tx(db.WithFinish(e.ctx, func(context.Context, pgx.Tx) (bool, error) { return true, nil }), e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		e.notify(e.ctx, tx, "dry run")
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	e.heard()

	tries := 0
	if err := db.Tx(e.ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		tries++
		for _, keep := range []bool{false, true} {
			sp, err := tx.Begin(e.ctx)
			if err != nil {
				return err
			}
			if keep {
				e.notify(e.ctx, sp, "released")
				err = sp.Commit(e.ctx)
			} else {
				e.notify(e.ctx, sp, "savepoint rolled back")
				err = sp.Rollback(e.ctx)
			}
			if err != nil {
				return err
			}
		}
		e.notify(e.ctx, tx, "a", "b")
		e.heard()
		if tries == 1 {
			_, err := tx.Exec(e.ctx, `DO $$ BEGIN RAISE EXCEPTION USING ERRCODE = '40001'; END $$`)
			return err
		}
		return nil
	}); err != nil || tries != 2 {
		t.Fatal(err, tries)
	}
	e.heard("released", "a", "b")
	e.notify(e.ctx, e.pool, "at once")
	e.heard("at once")
	e.otherHears("released", "a", "b", "at once")

	if err := db.Notify(e.ctx, e.pool, "test_notes", strings.Repeat("x", db.NotifyMax+1)); err == nil {
		t.Error("a payload over Postgres's limit was taken")
	}
	longest := strings.Repeat("x", db.NotifyMax)
	e.notify(e.ctx, e.pool, longest)
	e.otherHears(longest)
}

// One statement sends at most notifyRound; the rest follows in the next ones,
// in order.
func TestNotifierRounds(t *testing.T) {
	e := newNotes(t)
	many := make([]string, 2*db.NotifyRound+500)
	for i := range many {
		many[i] = fmt.Sprint(i)
	}
	e.notify(e.ctx, e.pool, many...)
	for _, want := range []int{db.NotifyRound, db.NotifyRound, 500, 0} {
		if got := e.n.TakeRound(); got != want {
			t.Fatalf("a round of %d, want %d", got, want)
		}
	}
	e.notify(e.ctx, e.pool, many...)
	e.run()
	e.otherHears(many...)
}

// This process hears of a commit once it can be seen, and whoever asked for it
// may be gone by then.
func TestNotifierAfterTheCommit(t *testing.T) {
	e := newNotes(t)
	e.run()
	if _, err := e.pool.Exec(e.ctx, `CREATE TABLE test_rows (n int)`); err != nil {
		t.Fatal(err)
	}
	hangUp := func() {}
	e.onLocal = func(payload string) {
		hangUp()
		var seen bool
		if err := e.pool.QueryRow(e.ctx, `SELECT EXISTS (SELECT 1 FROM test_rows WHERE n = $1::text::int)`, payload).Scan(&seen); err != nil || !seen {
			t.Errorf("woken for %s before it can be seen (%v)", payload, err)
		}
	}
	for i := range 200 {
		ctx, cancel := context.WithCancel(e.ctx)
		hangUp = cancel
		n := fmt.Sprint(i)
		if err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `INSERT INTO test_rows VALUES ($1::text::int)`, n); err != nil {
				return err
			}
			return db.Notify(ctx, tx, "test_notes", n)
		}); err != nil {
			t.Fatal(err)
		}
		e.otherHears(n)
	}
}

// Once the listener was lost nothing is the notifier's own until it has a new
// connection, and one it was just opening does not count as new.
func TestNotifierListenerLost(t *testing.T) {
	e := newNotes(t)
	opened := 0
	e.onConnect = func() {
		if opened++; opened == 1 {
			e.n.ListenerLost()
		}
	}
	hear := func(payload string, own bool) uint32 {
		t.Helper()
		got, err := e.ear.WaitForNotification(e.ctx)
		if err != nil || got.Payload != payload || e.n.Own(got.PID) != own {
			t.Fatalf("%+v, %v; want %q, own %v", got, err, payload, own)
		}
		return got.PID
	}
	send := func(payload string, own bool) uint32 {
		t.Helper()
		e.notify(e.ctx, e.pool, payload)
		return hear(payload, own)
	}
	// It waits before the first connection opens, so it goes out on that one.
	e.notify(e.ctx, e.pool, "lost while it connects")
	e.run()
	first := hear("lost while it connects", false)
	second := send("next round", true)
	if third := send("same connection", true); first == second || second != third {
		t.Errorf("connections %d, %d, %d", first, second, third)
	}
	e.n.ListenerLost()
	if e.n.Own(second) {
		t.Error("the old connection still counts as its own")
	}
	if fourth := send("after the loss", true); fourth == second {
		t.Error("no new connection after the loss")
	}
}

// A commit gives its connection back before its notifications reach the
// notifier. One that stops just then still sends them.
func TestNotifierStopsDuringACommit(t *testing.T) {
	e := newNotes(t)
	committed, goOn := make(chan struct{}), make(chan struct{})
	e.onLocal = func(string) { close(committed); <-goOn }
	e.run()
	done := make(chan error, 1)
	go func() {
		done <- db.Tx(e.ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			return db.Notify(e.ctx, tx, "test_notes", "late")
		})
	}()
	<-committed
	e.pool.Close()
	stopped := make(chan struct{})
	go func() { e.stop(); close(stopped) }()
	select {
	case <-stopped:
		t.Error("it stopped before the commit was through")
	case <-time.After(200 * time.Millisecond):
	}
	close(goOn)
	<-stopped
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(e.ctx, 5*time.Second)
	defer cancel()
	if got, err := e.ear.WaitForNotification(ctx); err != nil || got.Payload != "late" {
		t.Fatalf("%+v, %v", got, err)
	}
}

// slowCommit makes a commit that inserted n into test_slow take n milliseconds.
func (e *notes) slowCommit() {
	e.t.Helper()
	for _, q := range []string{`CREATE TABLE test_slow (n int)`,
		`CREATE FUNCTION test_slow() RETURNS trigger AS $$ BEGIN PERFORM pg_sleep(NEW.n / 1000.0); RETURN NULL; END $$ LANGUAGE plpgsql`,
		`CREATE CONSTRAINT TRIGGER test_slow AFTER INSERT ON test_slow DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION test_slow()`} {
		if _, err := e.pool.Exec(e.ctx, q); err != nil {
			e.t.Fatal(err)
		}
	}
}

// committing waits until a commit is under way.
func (e *notes) committing() {
	for under := false; !under && e.ctx.Err() == nil; time.Sleep(5 * time.Millisecond) {
		if err := e.pool.QueryRow(e.ctx, `SELECT EXISTS (SELECT 1 FROM pg_stat_activity
			WHERE datname = current_database() AND state = 'active' AND lower(query) = 'commit')`).Scan(&under); err != nil {
			e.t.Error(err)
			return
		}
	}
}

// A caller that goes away while its transaction commits leaves the commit a
// short time to end, when it notifies, and none when it does not.
func TestNotifierHangUpDuringTheCommit(t *testing.T) {
	e := newNotes(t)
	e.run()
	e.slowCommit()
	commit := func(ms int, payloads ...string) (time.Duration, error) {
		ctx, hangUp := context.WithCancel(e.ctx)
		defer hangUp()
		gone := make(chan time.Time, 1)
		err := db.Tx(ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `INSERT INTO test_slow VALUES ($1)`, ms); err != nil {
				return err
			}
			go func() {
				e.committing()
				gone <- time.Now()
				hangUp()
			}()
			return db.Notify(ctx, tx, "test_notes", payloads...)
		})
		return time.Since(<-gone), err
	}
	if _, err := commit(1000, "committed"); err != nil {
		t.Fatal(err)
	}
	e.heard("committed")
	e.otherHears("committed")
	// A caller that stays waits as long as it takes.
	if err := db.Tx(e.ctx, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(e.ctx, `INSERT INTO test_slow VALUES (3000)`); err != nil {
			return err
		}
		return db.Notify(e.ctx, tx, "test_notes", "patient")
	}); err != nil {
		t.Fatal(err)
	}
	e.heard("patient")
	e.otherHears("patient")
	if held, err := commit(20000, "given up"); err == nil || held < time.Second || held > 6*time.Second {
		t.Errorf("a stuck commit was held for %v after its caller left: %v", held, err)
	}
	e.heard("given up") // how it ended is not known
	if held, err := commit(20000); err == nil || held > time.Second {
		t.Errorf("a stuck commit that notifies nobody was held for %v: %v", held, err)
	}

	// One that is gone before the commit gets a rollback, and nobody hears.
	gone, leave := context.WithCancel(e.ctx)
	if err := db.Tx(gone, e.pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		err := db.Notify(gone, tx, "test_notes", "rolled back")
		leave()
		return err
	}); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	e.heard()
}

// The connection is lost during the commit, which goes through all the same:
// whoever has to look is woken, and an event that says something is not sent.
func TestNotifierCommitAnswerLost(t *testing.T) {
	e := newNotes(t)
	e.slowCommit()
	cfg := e.pool.Config()
	dial := cfg.ConnConfig.DialFunc
	var line net.Conn
	var cut atomic.Bool // the driver's request to cancel does not get through either
	cfg.ConnConfig.DialFunc = func(ctx context.Context, network, addr string) (c net.Conn, err error) {
		if cut.Load() {
			return nil, errors.New("cut")
		}
		c, err = dial(ctx, network, addr)
		line = c
		return c, err
	}
	cfg.MinConns, cfg.MaxConns = 0, 1
	pool, err := pgxpool.NewWithConfig(e.ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	var heard []string
	t.Cleanup(func() { db.Forget(pool) })
	db.NewNotifier(pool, nil, func(_, payload string) { heard = append(heard, payload) }, slog.New(slog.DiscardHandler))
	if err := db.Tx(e.ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(e.ctx, `INSERT INTO test_slow VALUES (1500)`); err != nil {
			return err
		}
		if err := db.NotifyOnce(e.ctx, tx, "test_notes", "typing"); err != nil {
			return err
		}
		go func() {
			e.committing()
			cut.Store(true)
			_ = line.Close()
		}()
		return db.Notify(e.ctx, tx, "test_notes", "look")
	}); err == nil {
		t.Fatal("the answer was not lost")
	}
	if !slices.Equal(heard, []string{"look"}) {
		t.Errorf("heard %q", heard)
	}
	for n := 0; n == 0; time.Sleep(20 * time.Millisecond) {
		if err := e.pool.QueryRow(e.ctx, `SELECT count(*) FROM test_slow`).Scan(&n); err != nil {
			t.Fatalf("it did not commit: %v", err)
		}
	}
}

// Without its connection the notifier holds up nobody, keeps a bounded number,
// forgets what is too old, says so once, and comes back by itself.
func TestNotifierWithoutConnection(t *testing.T) {
	e := newNotes(t)
	e.n.SetTimeout(time.Second)
	e.run()
	e.notify(e.ctx, e.pool, "first")
	e.otherHears("first")

	// The connection ends: what comes next goes out on a new one.
	var ended bool
	if err := e.pool.QueryRow(e.ctx, `SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity
		WHERE datname = current_database() AND query LIKE 'SELECT pg_notify(c, p)%' AND pid <> pg_backend_pid()`).Scan(&ended); err != nil || !ended {
		t.Fatal(err, ended)
	}
	e.notify(e.ctx, e.pool, "after the loss")
	e.otherHears("after the loss")
	e.logged("notify_back", 1)

	// It stands still, and no new one can be had.
	e.gone.Store(true)
	e.stuck.Store(true)
	e.notify(e.ctx, e.pool, "old")
	if err := db.NotifyOnce(e.ctx, e.pool, "test_notes", "typing while it sends"); err != nil {
		t.Fatal(err)
	}
	e.logged("notify_lost", 2)
	if n, _ := e.n.Waiting(); n != 1 {
		t.Errorf("%d wait without a connection, want only the wake-up", n)
	}
	// One that comes again counts from then on.
	e.notify(e.ctx, e.pool, "again")
	e.n.Age(time.Minute)
	e.notify(e.ctx, e.pool, "again", "kept")
	if err := db.NotifyOnce(e.ctx, e.pool, "test_notes", "typing without a connection"); err != nil {
		t.Fatal(err)
	}
	before, _ := e.n.Waiting()
	start := time.Now()
	for i := range 3000 {
		e.notify(e.ctx, e.pool, fmt.Sprintf("%06d", i)+strings.Repeat("x", 7000))
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("3,000 notifications took %v", took)
	}
	count, size := e.n.Waiting()
	if size > db.NotifyBounds || count >= 3000 || count < 2000 {
		t.Errorf("%d wait, %d bytes", count, size)
	}
	time.Sleep(1200 * time.Millisecond) // two more tries
	if n := e.log.count("notify_lost"); n != 2 {
		t.Errorf("the loss was logged %d times", n-1)
	}
	e.stuck.Store(false)
	e.gone.Store(false)
	e.otherHears("again", "kept")
	for i := range count - before {
		got, err := e.ear.WaitForNotification(e.ctx)
		if err != nil || !strings.HasPrefix(got.Payload, fmt.Sprintf("%06d", i)) {
			t.Fatalf("notification %d: %v", i, err)
		}
	}
	e.notify(e.ctx, e.pool, "back")
	e.otherHears("back")
	e.logged("notify_back", 2)

	// What waits at the end still goes out.
	e.notify(e.ctx, e.pool, "last")
	e.stop()
	if got, err := e.ear.WaitForNotification(e.ctx); err != nil || got.Payload != "last" {
		t.Fatalf("the last one: %v, %v", got, err)
	}
}
