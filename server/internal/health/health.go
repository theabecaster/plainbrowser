// Package health serves /healthz and /readyz (operations 9.2).
package health

import (
	"context"
	"errors"
	"net/http"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/httpx"
)

// Interval is how often the checks are evaluated.
const Interval = 60 * time.Second

// CheckTimeout bounds each check of an evaluation, and StaleAfter is how
// old the last finished evaluation may be before /readyz reports
// "checks_stalled" (review round 2): a database that stops answering
// without closing the connection must not leave the last green answer
// standing.
const (
	CheckTimeout = 10 * time.Second
	StaleAfter   = 3 * Interval
)

// Check returns the readiness codes whose condition holds now. Codes carry
// no user data.
type Check func(ctx context.Context) []string

// Health holds the last evaluation. /readyz answers from it and never runs
// a check itself, so the endpoint answers in every state.
type Health struct {
	apiOpen atomic.Bool
	last    atomic.Pointer[[]string]
	// done is when the last evaluation finished (unix nanoseconds); before
	// the first, when the Health was made.
	done atomic.Int64

	// Now and Timeout replace time.Now and CheckTimeout in tests.
	Now     func() time.Time
	Timeout time.Duration

	mu     sync.Mutex
	checks []Check
}

// New returns a Health that reports "starting" until APIOpen is called.
func New() *Health {
	h := &Health{}
	h.done.Store(h.now().UnixNano())
	return h
}

func (h *Health) now() time.Time {
	if h.Now != nil {
		return h.Now()
	}
	return time.Now()
}

// Register adds a check. Call before Run.
func (h *Health) Register(c Check) {
	h.mu.Lock()
	h.checks = append(h.checks, c)
	h.mu.Unlock()
}

// APIOpen records that the API listener serves requests.
func (h *Health) APIOpen() { h.apiOpen.Store(true) }

// APIClosed records that the API stopped serving (shutdown).
func (h *Health) APIClosed() { h.apiOpen.Store(false) }

// Evaluate runs every check once and stores the result.
func (h *Health) Evaluate(ctx context.Context) {
	h.mu.Lock()
	checks := append([]Check(nil), h.checks...)
	h.mu.Unlock()
	timeout := h.Timeout
	if timeout <= 0 {
		timeout = CheckTimeout
	}
	set := map[string]struct{}{}
	for _, c := range checks {
		cctx, cancel := context.WithTimeout(ctx, timeout)
		for _, code := range c(cctx) {
			set[code] = struct{}{}
		}
		cancel()
	}
	codes := make([]string, 0, len(set))
	for c := range set {
		codes = append(codes, c)
	}
	sort.Strings(codes)
	h.last.Store(&codes)
	h.done.Store(h.now().UnixNano())
}

// Run evaluates at once and then every Interval until ctx ends.
func (h *Health) Run(ctx context.Context) {
	t := time.NewTicker(Interval)
	defer t.Stop()
	for {
		h.Evaluate(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Codes returns the failing codes: "starting" while the API is not open,
// "checks_stalled" while no evaluation finished in StaleAfter (one is stuck
// on a dependency that never answers), plus the last evaluation's.
func (h *Health) Codes() []string {
	var codes []string
	if !h.apiOpen.Load() {
		codes = append(codes, "starting")
	}
	if h.now().Sub(time.Unix(0, h.done.Load())) > StaleAfter {
		codes = append(codes, "checks_stalled")
	}
	if last := h.last.Load(); last != nil {
		codes = append(codes, *last...)
	}
	return codes
}

// Healthz answers 200 "ok" while the process is up. No dependency.
func (h *Health) Healthz(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok"))
}

// Startz is the deploy health check (M33): 200 {"status":"ok"} once
// startup finished (migrations, the database check and any restore step
// done, the API open), else 503 {"status":"starting"}. It reads no other
// check, so a dependency's outage never fails a deploy, and a build that
// cannot migrate or start never takes traffic: Railway keeps the last
// good deployment serving.
func (h *Health) Startz(w http.ResponseWriter, _ *http.Request) {
	if h.apiOpen.Load() {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"status": "ok"})
		return
	}
	httpx.WriteJSON(w, http.StatusServiceUnavailable, map[string]any{"status": "starting"})
}

// Readyz answers 200 {"status":"ok"} or 503 {"status":"fail","codes":[…]}.
func (h *Health) Readyz(w http.ResponseWriter, _ *http.Request) {
	codes := h.Codes()
	if len(codes) == 0 {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"status": "ok"})
		return
	}
	httpx.WriteJSON(w, http.StatusServiceUnavailable, map[string]any{"status": "fail", "codes": codes})
}

// Pinger is the part of the pool the "db" check needs.
type Pinger interface {
	Ping(ctx context.Context) error
}

// DBCheck reports "db" when a ping fails or takes over 5 seconds.
func DBCheck(p Pinger) Check {
	return func(ctx context.Context) []string {
		ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		if err := p.Ping(ctx); err != nil {
			return []string{"db"}
		}
		return nil
	}
}

// ErrorsCheck reports "errors" when over 5 % of at least 100 API requests
// in the last 10 minutes answered 5xx.
func ErrorsCheck(stats *httpx.Stats, now func() time.Time) Check {
	return func(context.Context) []string {
		total, failed := stats.Last10Min(now())
		if total >= 100 && failed*20 > total {
			return []string{"errors"}
		}
		return nil
	}
}

// DiskCheck reports "disk" when the database is over 85 % of the volume
// (operations 9.2). volume 0: no check (the size is unknown).
func DiskCheck(q Querier, volume int64) Check {
	return func(ctx context.Context) []string {
		if volume <= 0 {
			return nil
		}
		ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		var size int64
		if err := q.QueryRow(ctx, `SELECT pg_database_size(current_database())`).Scan(&size); err != nil {
			return nil // the "db" check reports a database that does not answer
		}
		if size*100 > volume*85 {
			return []string{"disk"}
		}
		return nil
	}
}

// ArchiveCheck reports "archive" when Postgres's WAL archiving (the
// point-in-time backups) has failed more recently than it succeeded, at
// 60 evaluations in a row: about an hour (operations 9.2). A database that
// never archived (no PITR, as in local runs) reports nothing.
func ArchiveCheck(q Querier) Check {
	return Consecutive("archive", 60, func(ctx context.Context) error {
		ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		var failing bool
		err := q.QueryRow(ctx, `SELECT coalesce(last_failed_time > coalesce(last_archived_time, '-infinity'), false)
			FROM pg_stat_archiver`).Scan(&failing)
		if err != nil || !failing {
			return nil
		}
		return errArchiveFailing
	})
}

var errArchiveFailing = errors.New("health: WAL archiving is failing")

// Querier is the part of the pool the database checks need.
type Querier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// Consecutive wraps a probe so its code shows only after the probe failed
// at n evaluations in a row (the "bucket" check: 3).
func Consecutive(code string, n int, probe func(ctx context.Context) error) Check {
	var fails int
	var mu sync.Mutex
	return func(ctx context.Context) []string {
		err := probe(ctx)
		mu.Lock()
		defer mu.Unlock()
		if err == nil {
			fails = 0
			return nil
		}
		fails++
		if fails >= n {
			return []string{code}
		}
		return nil
	}
}
