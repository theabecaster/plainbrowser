package health

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/httpx"
)

func ready(h *Health) (int, map[string]any) {
	rec := httptest.NewRecorder()
	h.Readyz(rec, httptest.NewRequest("GET", "/readyz", nil))
	var body map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &body)
	return rec.Code, body
}

func TestHealthzAlwaysOK(t *testing.T) {
	h := New()
	rec := httptest.NewRecorder()
	h.Healthz(rec, httptest.NewRequest("GET", "/healthz", nil))
	if rec.Code != 200 || rec.Body.String() != "ok" {
		t.Fatalf("%d %q", rec.Code, rec.Body)
	}
}

func TestReadyzStates(t *testing.T) {
	h := New()
	code, body := ready(h)
	if code != 503 || body["status"] != "fail" || !reflect.DeepEqual(body["codes"], []any{"starting"}) {
		t.Fatalf("before open: %d %v", code, body)
	}
	failing := true
	h.Register(func(context.Context) []string {
		if failing {
			return []string{"db"}
		}
		return nil
	})
	h.Register(func(context.Context) []string { return nil })
	h.APIOpen()
	h.Evaluate(context.Background())
	code, body = ready(h)
	if code != 503 || !reflect.DeepEqual(body["codes"], []any{"db"}) {
		t.Fatalf("db failing: %d %v", code, body)
	}
	// The answer is the last evaluation's, not a live probe.
	failing = false
	if code, _ = ready(h); code != 503 {
		t.Fatal("readyz ran a check itself")
	}
	h.Evaluate(context.Background())
	code, body = ready(h)
	if code != 200 || body["status"] != "ok" || len(body) != 1 {
		t.Fatalf("healthy: %d %v", code, body)
	}
	h.APIClosed()
	if code, _ = ready(h); code != 503 {
		t.Fatal("closed API still ready")
	}
}

type pinger struct {
	err   error
	delay time.Duration
}

func (p pinger) Ping(ctx context.Context) error {
	select {
	case <-time.After(p.delay):
		return p.err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func TestDBCheck(t *testing.T) {
	if codes := DBCheck(pinger{})(context.Background()); codes != nil {
		t.Fatalf("%v", codes)
	}
	if codes := DBCheck(pinger{err: errors.New("down")})(context.Background()); !reflect.DeepEqual(codes, []string{"db"}) {
		t.Fatalf("%v", codes)
	}
}

func TestErrorsCheck(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	stats := &httpx.Stats{}
	check := ErrorsCheck(stats, func() time.Time { return now })
	record := func(n, status int) {
		for i := 0; i < n; i++ {
			stats.Record(now, status)
		}
	}
	record(50, 500)
	if check(context.Background()) != nil {
		t.Fatal("fired under 100 requests")
	}
	record(950, 200) // 50 of 1000 = exactly 5 %
	if check(context.Background()) != nil {
		t.Fatal("fired at exactly 5 %")
	}
	record(1, 503)
	if codes := check(context.Background()); !reflect.DeepEqual(codes, []string{"errors"}) {
		t.Fatalf("%v", codes)
	}
}

// Six failures in a hundred requests show, however many answers by design
// come between them.
func TestErrorsCheckMixedTraffic(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	stats := &httpx.Stats{}
	var answer error
	mw := &httpx.Middleware{Log: slog.New(slog.DiscardHandler), Now: func() time.Time { return now }, Stats: stats}
	h := mw.Wrap(httpx.Handler(func(w http.ResponseWriter, _ *http.Request) error {
		if answer == nil {
			w.WriteHeader(http.StatusNoContent)
		}
		return answer
	}))
	send := func(n int, err error) {
		answer = err
		for range n {
			h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/x", nil))
		}
	}
	byDesign := &httpx.Error{Status: 503, Code: "not_ready", Expected: true}
	check := ErrorsCheck(stats, func() time.Time { return now })
	send(1000, byDesign)
	if codes := check(context.Background()); codes != nil {
		t.Fatalf("answers by design alone: %v", codes)
	}
	send(94, nil)
	send(6, httpx.ErrInternal)
	send(1000, byDesign)
	if codes := check(context.Background()); !reflect.DeepEqual(codes, []string{"errors"}) {
		t.Fatalf("%v", codes)
	}
}

func TestConsecutive(t *testing.T) {
	var err error = errors.New("down")
	c := Consecutive("bucket", 3, func(context.Context) error { return err })
	ctx := context.Background()
	if c(ctx) != nil || c(ctx) != nil {
		t.Fatal("fired before 3 failures in a row")
	}
	if codes := c(ctx); !reflect.DeepEqual(codes, []string{"bucket"}) {
		t.Fatalf("%v", codes)
	}
	err = nil
	if c(ctx) != nil {
		t.Fatal("did not clear")
	}
	err = errors.New("down")
	if c(ctx) != nil {
		t.Fatal("the count did not restart")
	}
}

// M33: the deploy check passes only once startup finished, and no other
// check's code fails it.
func TestStartz(t *testing.T) {
	h := New()
	h.Register(func(context.Context) []string { return []string{"bucket"} })
	h.Evaluate(context.Background())
	start := func() (int, string) {
		rec := httptest.NewRecorder()
		h.Startz(rec, httptest.NewRequest("GET", "/startz", nil))
		return rec.Code, rec.Body.String()
	}
	if code, body := start(); code != 503 || body != `{"status":"starting"}` {
		t.Fatalf("before open: %d %s", code, body)
	}
	h.APIOpen()
	if code, body := start(); code != 200 || body != `{"status":"ok"}` {
		t.Fatalf("open with a failing check: %d %s", code, body)
	}
	h.APIClosed()
	if code, _ := start(); code != 503 {
		t.Fatalf("closed: %d", code)
	}
}

type fakeRow struct {
	v   any
	err error
}

func (r fakeRow) Scan(dest ...any) error {
	if r.err != nil {
		return r.err
	}
	switch d := dest[0].(type) {
	case *int64:
		*d = r.v.(int64)
	case *bool:
		*d = r.v.(bool)
	}
	return nil
}

type fakeQuerier struct{ row fakeRow }

func (q *fakeQuerier) QueryRow(context.Context, string, ...any) pgx.Row { return q.row }

// M34: the disk check at 85 % of the volume.
func TestDiskCheck(t *testing.T) {
	q := &fakeQuerier{row: fakeRow{v: int64(850)}}
	if got := DiskCheck(q, 1000)(context.Background()); got != nil {
		t.Fatalf("at 85 %%: %v", got)
	}
	q.row.v = int64(851)
	if got := DiskCheck(q, 1000)(context.Background()); !reflect.DeepEqual(got, []string{"disk"}) {
		t.Fatalf("over 85 %%: %v", got)
	}
	if got := DiskCheck(q, 0)(context.Background()); got != nil {
		t.Fatalf("no volume size: %v", got)
	}
	q.row.err = errors.New("down")
	if got := DiskCheck(q, 1000)(context.Background()); got != nil {
		t.Fatalf("db down: %v", got)
	}
}

// M34: the archive check after 60 failing evaluations in a row.
func TestArchiveCheck(t *testing.T) {
	q := &fakeQuerier{row: fakeRow{v: true}}
	c := ArchiveCheck(q)
	for i := 1; i < 60; i++ {
		if got := c(context.Background()); got != nil {
			t.Fatalf("evaluation %d: %v", i, got)
		}
	}
	if got := c(context.Background()); !reflect.DeepEqual(got, []string{"archive"}) {
		t.Fatalf("evaluation 60: %v", got)
	}
	q.row.v = false
	if got := c(context.Background()); got != nil {
		t.Fatalf("recovered: %v", got)
	}
}

// Review round 2: a database that stalls without an error must not leave
// /readyz green. Each check gets its own deadline, so one that waits on its
// context ends; one that ignores it leaves the evaluation unfinished, and
// /readyz reports checks_stalled once the last finished one is too old.
func TestReadyzDuringAStall(t *testing.T) {
	now := time.Unix(1_000_000, 0)
	h := New()
	h.Now = func() time.Time { return now }
	h.Timeout = 20 * time.Millisecond
	h.done.Store(now.UnixNano())
	h.APIOpen()
	// A check that waits on its context: bounded by the deadline.
	h.Register(func(ctx context.Context) []string {
		<-ctx.Done()
		return []string{"db"}
	})
	start := time.Now()
	h.Evaluate(context.Background())
	if time.Since(start) > 2*time.Second {
		t.Fatal("a check ran past its deadline")
	}
	if code, body := ready(h); code != 503 || !reflect.DeepEqual(body["codes"], []any{"db"}) {
		t.Fatalf("%d %v", code, body)
	}
	// A check that never returns: the last answer goes stale.
	h2 := New()
	h2.Now = func() time.Time { return now }
	h2.APIOpen()
	h2.Evaluate(context.Background())
	if code, _ := ready(h2); code != 200 {
		t.Fatal("not ready after a clean evaluation")
	}
	block := make(chan struct{})
	defer close(block)
	h2.Register(func(context.Context) []string { <-block; return nil })
	go h2.Evaluate(context.Background())
	now = now.Add(StaleAfter)
	if code, _ := ready(h2); code != 200 {
		t.Fatal("stale before StaleAfter")
	}
	now = now.Add(time.Second)
	if code, body := ready(h2); code != 503 || !reflect.DeepEqual(body["codes"], []any{"checks_stalled"}) {
		t.Fatalf("a stuck evaluation left /readyz at %d %v", code, body)
	}
}
