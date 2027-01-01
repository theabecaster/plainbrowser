package devices

import (
	"context"
	"io"
	"log/slog"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/testpg"
)

// After a restart of Postgres another process can get the pid that this one's
// idle notifier had. What that process sends arrives all the same.
func TestHubPidOfAnotherProcess(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool := testpg.Pool(t)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	connect := func(pid *atomic.Uint32) func(context.Context) (*pgx.Conn, error) {
		return func(ctx context.Context) (*pgx.Conn, error) {
			c, err := pgx.ConnectConfig(ctx, pool.Config().ConnConfig.Copy())
			if err == nil {
				pid.Store(c.PgConn().PID())
			}
			return c, err
		}
	}
	var listener, notifier atomic.Uint32
	h := NewHub(connect(&listener), log)
	n := db.NewNotifier(pool, connect(&notifier), h.Dispatch, log)
	other, err := pgx.ConnectConfig(ctx, pool.Config().ConnConfig.Copy())
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close(context.Background())
	// The other process's connection has the pid of the notifier's first one.
	var first uint32
	h.Own = func(pid uint32) bool {
		if pid == other.PgConn().PID() {
			pid = first
		}
		return n.Own(pid)
	}
	h.Lost = n.ListenerLost
	device := ids.NewV4()
	st := testStream(device, ids.NewV4(), 1)
	h.byDevice[device] = map[*stream]struct{}{st: {}}

	rctx, stop := context.WithCancel(ctx)
	done := make(chan struct{}, 2)
	until := func(what string, ok func() bool) {
		t.Helper()
		for !ok() {
			if ctx.Err() != nil {
				t.Fatal(what)
			}
			time.Sleep(5 * time.Millisecond)
		}
	}
	send := func(q db.Querier, data string) {
		t.Helper()
		if _, err := q.Exec(ctx, `SELECT pg_notify($1, $2)`, chanEphemeral, device.String()+" typing "+data); err != nil {
			t.Fatal(err)
		}
	}
	notify := func(data string) {
		t.Helper()
		if err := db.NotifyOnce(ctx, pool, chanEphemeral, device.String()+" typing "+data); err != nil {
			t.Fatal(err)
		}
	}
	want := func(data ...string) {
		t.Helper()
		for _, w := range data {
			select {
			case ev := <-st.events:
				if string(ev.data) != w {
					t.Fatalf("heard %s, want %s", ev.data, w)
				}
			case <-ctx.Done():
				t.Fatalf("never heard %s", w)
			}
		}
	}
	go func() { n.Run(rctx, pool); done <- struct{}{} }()
	notify("1")
	until("the notifier has no connection", func() bool { return n.Own(notifier.Load()) })
	first = notifier.Load()
	go func() { h.Run(rctx); done <- struct{}{} }()
	defer func() { stop(); <-done; <-done }()
	until("the hub does not listen", h.Listening)

	send(other, "taken for its own")
	send(pool, "2")
	want("1", "2")

	was := listener.Load()
	if _, err := pool.Exec(ctx, `SELECT pg_terminate_backend($1::int)`, int64(was)); err != nil {
		t.Fatal(err)
	}
	until("the hub does not listen again", func() bool { return listener.Load() != was && h.Listening() })
	send(other, "3")
	want("3")

	// The next round has a new connection, whose notifications are heard once.
	notify("4")
	until("the notifier kept its connection", func() bool { return notifier.Load() != first && n.Own(notifier.Load()) })
	// By then its round was sent: a second "4" would come before the "5".
	time.Sleep(100 * time.Millisecond)
	send(pool, "5")
	want("4", "5")
}
