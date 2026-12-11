// Package jobs is the runner of operations 5.4: one scheduler goroutine
// wakes every 60 seconds and runs each job whose interval has passed. Each
// job takes pg_try_advisory_lock on its own key, so a deploy overlap or a
// second replica never doubles it, and records job_runs.
package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/clock"
)

// Job is one named, idempotent task.
type Job struct {
	Name     string
	Interval time.Duration
	Run      func(ctx context.Context) error
}

// Runner schedules jobs.
type Runner struct {
	Pool  *pgxpool.Pool
	Clock clock.Clock
	Log   *slog.Logger

	mu      sync.Mutex
	jobs    []Job
	lastRun map[string]time.Time
	wake    chan string
}

// New returns a runner with no jobs.
func New(pool *pgxpool.Pool, c clock.Clock, log *slog.Logger) *Runner {
	return &Runner{Pool: pool, Clock: c, Log: log, lastRun: map[string]time.Time{}, wake: make(chan string, 64)}
}

// Add registers a job. Call before Run.
func (r *Runner) Add(j Job) {
	r.mu.Lock()
	r.jobs = append(r.jobs, j)
	r.mu.Unlock()
}

// Wake asks for a job to run at once. It never blocks.
func (r *Runner) Wake(name string) {
	select {
	case r.wake <- name:
	default:
	}
}

// Run is the scheduler loop. It returns when ctx ends.
func (r *Runner) Run(ctx context.Context) {
	t := time.NewTicker(60 * time.Second)
	defer t.Stop()
	r.Tick(ctx)
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			r.Tick(ctx)
		case name := <-r.wake:
			_ = r.RunNow(ctx, name)
		}
	}
}

// Tick runs every job whose interval has passed since this process last
// ran it.
func (r *Runner) Tick(ctx context.Context) {
	r.mu.Lock()
	jobs := append([]Job(nil), r.jobs...)
	r.mu.Unlock()
	now := r.Clock.Now()
	for _, j := range jobs {
		r.mu.Lock()
		last, ran := r.lastRun[j.Name]
		r.mu.Unlock()
		if ran && now.Sub(last) < j.Interval {
			continue
		}
		_ = r.runJob(ctx, j)
	}
}

// RunNow runs one job by name, whatever its interval.
func (r *Runner) RunNow(ctx context.Context, name string) error {
	r.mu.Lock()
	var job *Job
	for i := range r.jobs {
		if r.jobs[i].Name == name {
			job = &r.jobs[i]
		}
	}
	r.mu.Unlock()
	if job == nil {
		return fmt.Errorf("jobs: no job %q", name)
	}
	return r.runJob(ctx, *job)
}

func lockKey(name string) int64 {
	h := sha256.Sum256([]byte("plain-job\x00" + name))
	return int64(binary.BigEndian.Uint64(h[:8]))
}

func (r *Runner) runJob(ctx context.Context, j Job) error {
	conn, err := r.Pool.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	var got bool
	if err := conn.QueryRow(ctx, `SELECT pg_try_advisory_lock($1)`, lockKey(j.Name)).Scan(&got); err != nil {
		return err
	}
	if !got {
		return nil // another process is running it
	}
	defer func() {
		if _, err := conn.Exec(context.WithoutCancel(ctx), `SELECT pg_advisory_unlock($1)`, lockKey(j.Name)); err != nil {
			_ = conn.Conn().Close(context.WithoutCancel(ctx))
		}
	}()
	r.mu.Lock()
	r.lastRun[j.Name] = r.Clock.Now()
	r.mu.Unlock()
	runErr := safely(ctx, j.Run)
	now := r.Clock.Now()
	wctx := context.WithoutCancel(ctx)
	if runErr != nil {
		// The error's class only: its text may quote data.
		r.Log.Error("job failed", slog.String("job", j.Name))
		_, _ = r.Pool.Exec(wctx, `INSERT INTO job_runs (name, last_run_at, last_error) VALUES ($1, $2, $3)
			ON CONFLICT (name) DO UPDATE SET last_run_at = $2, last_error = $3`, j.Name, now, classOf(runErr))
		return runErr
	}
	_, err = r.Pool.Exec(wctx, `INSERT INTO job_runs (name, last_ok_at, last_run_at, last_error) VALUES ($1, $2, $2, NULL)
		ON CONFLICT (name) DO UPDATE SET last_ok_at = $2, last_run_at = $2, last_error = NULL`, j.Name, now)
	return err
}

func safely(ctx context.Context, fn func(context.Context) error) (err error) {
	defer func() {
		if p := recover(); p != nil {
			err = fmt.Errorf("jobs: panic %T", p)
		}
	}()
	return fn(ctx)
}

func classOf(err error) string {
	var pg interface{ SQLState() string }
	if asPG(err, &pg) {
		return "sqlstate:" + pg.SQLState()
	}
	return fmt.Sprintf("%T", err)
}

// HealthCheck reports "job" when a job's last_ok_at is older than 3 times
// its interval plus 5 minutes (operations 9.2). A job that has never
// succeeded counts from the runner's start.
func (r *Runner) HealthCheck(started time.Time) func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		r.mu.Lock()
		jobs := append([]Job(nil), r.jobs...)
		r.mu.Unlock()
		now := r.Clock.Now()
		rows, err := r.Pool.Query(ctx, `SELECT name, last_ok_at FROM job_runs`)
		if err != nil {
			return nil // the db check reports the database
		}
		defer rows.Close()
		ok := map[string]time.Time{}
		for rows.Next() {
			var name string
			var at *time.Time
			if rows.Scan(&name, &at) == nil && at != nil {
				ok[name] = *at
			}
		}
		for _, j := range jobs {
			last, has := ok[j.Name]
			if !has {
				last = started
			}
			if now.Sub(last) > 3*j.Interval+5*time.Minute {
				return []string{"job"}
			}
		}
		return nil
	}
}
