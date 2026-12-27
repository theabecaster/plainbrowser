package jobs

import (
	"context"
	"io"
	"log/slog"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/testpg"
)

// A leased job that waits on the network delays no other job, holds no
// connection, runs once at a time, and any number of wakes during a run add
// one run after it.
func TestLeasedJobRunsBeside(t *testing.T) {
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	pool := testpg.Pool(t)
	r := New(pool, clock.System{}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	var runs, now, most atomic.Int32
	entered, release, other := make(chan struct{}, 8), make(chan struct{}), make(chan struct{}, 8)
	r.Add(Job{Name: "waits", Interval: time.Hour, Leased: true, Run: func(context.Context) error {
		runs.Add(1)
		if n := now.Add(1); n > most.Load() {
			most.Store(n)
		}
		entered <- struct{}{}
		<-release
		now.Add(-1)
		return nil
	}})
	r.Add(Job{Name: "other", Interval: time.Hour, Run: func(context.Context) error { other <- struct{}{}; return nil }})
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()
	wait := func(c chan struct{}, what string) {
		t.Helper()
		select {
		case <-c:
		case <-time.After(10 * time.Second):
			t.Fatal("no " + what)
		}
	}
	wait(entered, "first run")
	wait(other, "other job while the leased one waits")
	for range 5 {
		r.Wake("waits")
	}
	r.Wake("other")
	wait(other, "woken job after the wakes") // the five wakes are taken by now
	// The other job may still be writing its row: the leased one alone holds nothing.
	for i := 0; pool.Stat().AcquiredConns() != 0; i++ {
		if i == 100 {
			t.Fatalf("%d connections held while the leased job waits", pool.Stat().AcquiredConns())
		}
		time.Sleep(20 * time.Millisecond)
	}
	release <- struct{}{}
	wait(entered, "one more run")
	release <- struct{}{}
	stop()
	wait(done, "end")
	if runs.Load() != 2 || most.Load() != 1 {
		t.Fatalf("%d runs, %d at once", runs.Load(), most.Load())
	}
}
