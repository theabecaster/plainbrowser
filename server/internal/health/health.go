// Package health serves /healthz and /readyz (operations 9.2).
package health

import (
	"context"
	"net/http"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"plainbrowser.com/server/internal/httpx"
)

// Interval is how often the checks are evaluated.
const Interval = 60 * time.Second

// Check returns the readiness codes whose condition holds now. Codes carry
// no user data.
type Check func(ctx context.Context) []string

// Health holds the last evaluation. /readyz answers from it and never runs
// a check itself, so the endpoint answers in every state.
type Health struct {
	apiOpen atomic.Bool
	last    atomic.Pointer[[]string]

	mu     sync.Mutex
	checks []Check
}

// New returns a Health that reports "starting" until APIOpen is called.
func New() *Health { return &Health{} }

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
	set := map[string]struct{}{}
	for _, c := range checks {
		for _, code := range c(ctx) {
			set[code] = struct{}{}
		}
	}
	codes := make([]string, 0, len(set))
	for c := range set {
		codes = append(codes, c)
	}
	sort.Strings(codes)
	h.last.Store(&codes)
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
// plus the last evaluation's.
func (h *Health) Codes() []string {
	var codes []string
	if !h.apiOpen.Load() {
		codes = append(codes, "starting")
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
