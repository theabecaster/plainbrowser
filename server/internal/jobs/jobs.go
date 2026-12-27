// Package jobs is the runner of operations 5.4: one scheduler goroutine
// wakes every 60 seconds and runs each job whose interval has passed. Each
// job takes pg_try_advisory_lock on its own key, so a deploy overlap or a
// second replica never doubles it, and records job_runs.
package jobs

import (
	"context"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
)

// Job is one named, idempotent task.
type Job struct {
	Name     string
	Interval time.Duration
	Run      func(ctx context.Context) error
	// Leased says the job leases its own work in the database and waits on
	// the network. It runs beside the other jobs, one run at a time in this
	// process, and holds no connection and no advisory lock while it runs:
	// its leases are what keeps a second replica from doubling the work.
	Leased bool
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
	// beside holds the leased jobs now running; true: woken meanwhile, so
	// it runs once more.
	beside map[string]bool
	wg     sync.WaitGroup
}

// New returns a runner with no jobs.
func New(pool *pgxpool.Pool, c clock.Clock, log *slog.Logger) *Runner {
	return &Runner{Pool: pool, Clock: c, Log: log, lastRun: map[string]time.Time{}, wake: make(chan string, 64), beside: map[string]bool{}}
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

// Run is the scheduler loop. It returns when ctx ends and the leased jobs
// have stopped.
func (r *Runner) Run(ctx context.Context) {
	t := time.NewTicker(60 * time.Second)
	defer t.Stop()
	defer r.wg.Wait()
	r.Tick(ctx)
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			r.Tick(ctx)
		case name := <-r.wake:
			if j := r.job(name); j != nil && j.Leased {
				r.start(ctx, *j)
			} else {
				_ = r.RunNow(ctx, name)
			}
		}
	}
}

// start runs a leased job on its own goroutine. While one runs, any number
// of starts add one run after it.
func (r *Runner) start(ctx context.Context, j Job) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, running := r.beside[j.Name]; running {
		r.beside[j.Name] = true
		return
	}
	r.beside[j.Name] = false
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		for {
			_ = r.runJob(ctx, j)
			r.mu.Lock()
			if !r.beside[j.Name] || ctx.Err() != nil {
				delete(r.beside, j.Name)
				r.mu.Unlock()
				return
			}
			r.beside[j.Name] = false
			r.mu.Unlock()
		}
	}()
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
		if j.Leased {
			r.start(ctx, j)
			continue
		}
		_ = r.runJob(ctx, j)
	}
}

func (r *Runner) job(name string) *Job {
	r.mu.Lock()
	defer r.mu.Unlock()
	for i := range r.jobs {
		if r.jobs[i].Name == name {
			j := r.jobs[i]
			return &j
		}
	}
	return nil
}

// RunNow runs one job by name, whatever its interval, and waits for it.
func (r *Runner) RunNow(ctx context.Context, name string) error {
	job := r.job(name)
	if job == nil {
		return fmt.Errorf("jobs: no job %q", name)
	}
	return r.runJob(ctx, *job)
}

func lockKey(name string) int64 {
	return db.AdvisoryKey(db.AdvisoryPrefixJob, []byte(name))
}

func (r *Runner) runJob(ctx context.Context, j Job) error {
	if j.Leased {
		return r.record(ctx, j)
	}
	conn, err := r.Pool.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	key := lockKey(j.Name)
	got, err := db.TrySessionLockKey(ctx, conn, key)
	if err != nil {
		return err
	}
	if !got {
		return nil // another process is running it
	}
	defer func() {
		if err := db.SessionUnlockKey(context.WithoutCancel(ctx), conn, key); err != nil {
			_ = conn.Conn().Close(context.WithoutCancel(ctx))
		}
	}()
	return r.record(ctx, j)
}

// record runs the job and writes its job_runs row.
func (r *Runner) record(ctx context.Context, j Job) error {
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
	_, err := r.Pool.Exec(wctx, `INSERT INTO job_runs (name, last_ok_at, last_run_at, last_error) VALUES ($1, $2, $2, NULL)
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
