package health

import (
	"context"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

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
