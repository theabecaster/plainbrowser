// Package db owns the Postgres pool, the embedded migrations and the
// transaction helper every write uses.
package db

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Open connects a pool and checks it with a ping.
func Open(ctx context.Context, url string, maxConns int32) (*pgxpool.Pool, error) {
	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		// pgx quotes the URL in its error; the URL holds the password.
		return nil, errors.New("db: DATABASE_URL does not parse")
	}
	if maxConns > 0 {
		cfg.MaxConns = maxConns
	}
	cfg.MaxConnLifetime = time.Hour
	cfg.MaxConnIdleTime = 5 * time.Minute
	cfg.ConnConfig.ConnectTimeout = 5 * time.Second
	// Every session runs in UTC with bounded statements, so a stuck query
	// cannot hold a row lock for ever.
	if cfg.ConnConfig.RuntimeParams == nil {
		cfg.ConnConfig.RuntimeParams = map[string]string{}
	}
	cfg.ConnConfig.RuntimeParams["timezone"] = "UTC"
	cfg.ConnConfig.RuntimeParams["statement_timeout"] = "30000"
	cfg.ConnConfig.RuntimeParams["idle_in_transaction_session_timeout"] = "60000"
	cfg.ConnConfig.RuntimeParams["application_name"] = "plain-server"
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("db: pool: %w", scrub(err))
	}
	pctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := pool.Ping(pctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("db: ping: %w", scrub(err))
	}
	return pool, nil
}

// scrub keeps a connection error's class and drops text that could carry
// the connection string.
func scrub(err error) error {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		return fmt.Errorf("postgres error %s", pg.Code)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return context.DeadlineExceeded
	}
	return errors.New("connection failed")
}

// Beginner starts a transaction: a pool, or one connection of it (a caller
// that already holds a connection runs its transaction there, so it never
// needs a second one from the pool).
type Beginner interface {
	BeginTx(ctx context.Context, opts pgx.TxOptions) (pgx.Tx, error)
}

// ErrRetriesExhausted is returned by Tx after the third failed retry of a
// deadlock or serialization failure. The API answers it with 503
// unavailable (wire §5, "Locks").
var ErrRetriesExhausted error = retriesExhausted{}

type retriesExhausted struct{}

func (retriesExhausted) Error() string { return "db: transaction retries exhausted" }

// Unavailable marks the error as a 503 for the wire layer.
func (retriesExhausted) Unavailable() bool { return true }

// MaxRetries is how many times an aborted transaction is run again.
const MaxRetries = 3

// Tx runs fn in a transaction. A transaction that aborts on a deadlock or a
// serialization failure is retried up to 3 times; fn must therefore be safe
// to run again from the start. fn's own error rolls back and is returned as
// is.
func Tx(ctx context.Context, pool Beginner, opts pgx.TxOptions, fn func(pgx.Tx) error) error {
	for attempt := 0; ; attempt++ {
		err := runTx(ctx, pool, opts, fn)
		if err == nil || !Retryable(err) {
			return err
		}
		var pg interface{ SQLState() string }
		if errors.As(err, &pg) && pg.SQLState() == "40P01" {
			deadlocks.Add(1)
		}
		if attempt >= MaxRetries {
			return fmt.Errorf("%w: %w", ErrRetriesExhausted, err)
		}
		// A short growing pause lets the other transaction finish.
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt+1) * 5 * time.Millisecond):
		}
	}
}

func runTx(ctx context.Context, pool Beginner, opts pgx.TxOptions, fn func(pgx.Tx) error) (err error) {
	tx, err := pool.BeginTx(ctx, opts)
	if err != nil {
		return err
	}
	// Always roll back: after a commit it is a no-op, and it returns the
	// connection when fn fails or panics. The caller's context may be done,
	// so the rollback gets its own bounded one.
	defer func() {
		rctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		_ = tx.Rollback(rctx)
		cancel()
	}()
	if err = fn(tx); err != nil {
		return err
	}
	if f, ok := ctx.Value(finishKey{}).(Finish); ok {
		rollback, err := f(ctx, tx)
		if err != nil || rollback {
			return err
		}
	}
	return tx.Commit(ctx)
}

// Finish runs at the end of every transaction Tx runs with a context that
// carries it (WithFinish), once fn succeeded and before the commit. An
// error rolls the transaction back and is Tx's error; rollback rolls it
// back and Tx returns nil, as if it committed: a command run this way (a
// moderation write's dry run) goes through its whole path and keeps none
// of it.
type Finish func(ctx context.Context, tx pgx.Tx) (rollback bool, err error)

type finishKey struct{}

// WithFinish returns ctx carrying f for every transaction Tx runs with it.
func WithFinish(ctx context.Context, f Finish) context.Context {
	return context.WithValue(ctx, finishKey{}, f)
}

// deadlocks counts the transactions Tx ran again after Postgres broke a
// deadlock: zero on paths that keep modevents' lock order.
var deadlocks atomic.Int64

// Deadlocks is how many transactions Tx ran again after a deadlock since
// the process started. Tests read it before and after paths that must
// never deadlock.
func Deadlocks() int64 { return deadlocks.Load() }

// Retryable reports a deadlock (40P01) or serialization failure (40001).
func Retryable(err error) bool {
	// Anything that carries one of the two SQLSTATEs: a Postgres error, or
	// a caller's own "start over" error.
	var pg interface{ SQLState() string }
	return errors.As(err, &pg) && (pg.SQLState() == "40P01" || pg.SQLState() == "40001")
}

// IsUnique reports a unique violation, optionally of the named constraint.
func IsUnique(err error, constraint string) bool {
	var pg *pgconn.PgError
	if !errors.As(err, &pg) || pg.Code != "23505" {
		return false
	}
	return constraint == "" || pg.ConstraintName == constraint
}

// Querier is what a pool, a connection and a transaction share.
type Querier interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}
