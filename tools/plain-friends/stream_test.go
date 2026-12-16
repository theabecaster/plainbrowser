package main

// The receiver against a fake server (stream.go; messages-api §6): paging
// on start, rows over the stream, resync, reconnects, replaced, revoked,
// and the fallback poll. Rows are `void` rows, which process takes as
// processed without acting.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
)

// fakeServer is the queue, the acknowledgement and the event stream of one
// device. Each GET /v1/events runs the next conn script (the last one
// repeats).
type fakeServer struct {
	t     *testing.T
	mu    sync.Mutex
	rows  []int64 // the queue's row numbers, ascending, not yet acknowledged
	head  int64
	acked int64
	// queueStatus, when set, answers GET /v1/queue with this status.
	queueStatus int
	queueCalls  []int64 // the after of each GET /v1/queue
	ackAhead    bool    // GET /v1/events answers 400 ack_ahead (a restore)
	cursors     []string
	conns       []func(w *sse, after int64)
	connAt      []time.Time
	srv         *httptest.Server
}

// sse writes events to one stream.
type sse struct {
	w   http.ResponseWriter
	ctx context.Context
}

func (s *sse) event(name, id, data string) {
	if id != "" {
		fmt.Fprintf(s.w, "event: %s\nid: %s\ndata: %s\n\n", name, id, data)
	} else {
		fmt.Fprintf(s.w, "event: %s\ndata: %s\n\n", name, data)
	}
	s.w.(http.Flusher).Flush()
}

func (s *sse) row(q int64) { s.event("row", strconv.FormatInt(q, 10), voidRow(q)) }
func (s *sse) meta(head int64) {
	s.event("meta", "", fmt.Sprintf(`{"head":%d,"expired_through":0,"retired_prekeys":[],"generation":1}`, head))
}
func (s *sse) hold() { <-s.ctx.Done() }

func voidRow(q int64) string { return fmt.Sprintf(`{"kind":"void","q":%d,"at":1}`, q) }

func newFakeServer(t *testing.T) *fakeServer {
	fs := &fakeServer{t: t}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/queue", func(w http.ResponseWriter, r *http.Request) {
		after, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		fs.mu.Lock()
		defer fs.mu.Unlock()
		fs.queueCalls = append(fs.queueCalls, after)
		if fs.queueStatus != 0 {
			w.WriteHeader(fs.queueStatus)
			fmt.Fprint(w, `{"error":"session_invalid"}`)
			return
		}
		var rows []string
		for _, q := range fs.rows {
			if q > after && len(rows) < limit {
				rows = append(rows, voidRow(q))
			}
		}
		fmt.Fprintf(w, `{"rows":[%s],"head":%d,"expired_through":0,"retired_prekeys":[]}`, strings.Join(rows, ","), fs.head)
	})
	mux.HandleFunc("POST /v1/queue/ack", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Through int64 }
		json.NewDecoder(r.Body).Decode(&in)
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if in.Through > fs.head {
			t.Errorf("ack %d above head %d", in.Through, fs.head)
		}
		if in.Through > fs.acked {
			fs.acked = in.Through
		}
		var keep []int64
		for _, q := range fs.rows {
			if q > in.Through {
				keep = append(keep, q)
			}
		}
		fs.rows = keep
		fmt.Fprintf(w, `{"acked_through":%d}`, fs.acked)
	})
	mux.HandleFunc("GET /v1/events", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" || r.Header.Get("Accept") != "text/event-stream" {
			t.Errorf("events: headers %v", r.Header)
		}
		after, _ := strconv.ParseInt(r.Header.Get("Last-Event-ID"), 10, 64)
		fs.mu.Lock()
		fs.cursors = append(fs.cursors, r.Header.Get("Last-Event-ID"))
		fs.connAt = append(fs.connAt, time.Now())
		n := len(fs.cursors)
		var script func(*sse, int64)
		if len(fs.conns) > 0 {
			script = fs.conns[min(n, len(fs.conns))-1]
		}
		fs.mu.Unlock()
		if fs.ackAhead {
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"ack_ahead"}`)
			return
		}
		if script == nil {
			http.Error(w, `{"error":"unavailable"}`, http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		script(&sse{w: w, ctx: r.Context()}, after)
	})
	fs.srv = httptest.NewServer(mux)
	t.Cleanup(fs.srv.Close)
	return fs
}

// add queues rows up to q.
func (fs *fakeServer) add(through int64) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	for q := fs.head + 1; q <= through; q++ {
		fs.rows = append(fs.rows, q)
	}
	fs.head = max(fs.head, through)
}

func (fs *fakeServer) snapshot() (queueCalls []int64, cursors []string, acked int64) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	return append([]int64(nil), fs.queueCalls...), append([]string(nil), fs.cursors...), fs.acked
}

// testFriend is a bound friend on the fake server, with a fast clock.
type testFriend struct {
	*Friend
	mu   sync.Mutex
	seen []int64
	done chan error
}

func startFriend(t *testing.T, fs *fakeServer, tune func(*timing)) (*testFriend, context.CancelFunc) {
	return startFriendWith(t, fs, tune, 0)
}

func startFriendWith(t *testing.T, fs *fakeServer, tune func(*timing), lastQ int64) (*testFriend, context.CancelFunc) {
	t.Helper()
	f, err := newFriend(&Config{Server: fs.srv.URL}, t.TempDir(), "t", 0)
	if err != nil {
		t.Fatal(err)
	}
	f.st.LastQ = lastQ
	f.st.Session, f.st.Bound = "tok", true
	f.c.Token = "tok"
	f.log = log.New(io.Discard, "", 0)
	if testing.Verbose() {
		f.log = log.New(os.Stderr, "[t] ", log.Lmicroseconds)
	}
	f.tm = timing{
		tick:        10 * time.Millisecond,
		backoff:     []time.Duration{20 * time.Millisecond, 40 * time.Millisecond},
		stableAfter: time.Minute,
		idle:        time.Minute,
		fallback:    time.Hour,
		revokedWait: time.Hour,
		heartbeat:   20 * time.Millisecond,
		catchUpMax:  50 * time.Millisecond,
		quickEnd:    0,
	}
	if tune != nil {
		tune(&f.tm)
	}
	tf := &testFriend{Friend: f, done: make(chan error, 1)}
	f.seenRow = func(r api.Row) {
		tf.mu.Lock()
		tf.seen = append(tf.seen, r.Q)
		tf.mu.Unlock()
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { tf.done <- f.serve(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-tf.done:
		case <-time.After(5 * time.Second):
			t.Error("serve did not stop")
		}
	})
	return tf, cancel
}

func (tf *testFriend) seenRows() []int64 {
	tf.mu.Lock()
	defer tf.mu.Unlock()
	return append([]int64(nil), tf.seen...)
}

// eventually waits for cond, up to 5 s.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func upTo(n int64) []int64 {
	var out []int64
	for q := int64(1); q <= n; q++ {
		out = append(out, q)
	}
	return out
}

func equal(a, b []int64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// On start the friend pages the queue to its head, then holds one stream
// from there and stops reading the queue.
func TestStartPagesThenStreams(t *testing.T) {
	fs := newFakeServer(t)
	fs.add(450)
	fs.conns = []func(*sse, int64){func(s *sse, after int64) { s.meta(450); s.hold() }}
	tf, _ := startFriend(t, fs, nil)
	eventually(t, "the stream", func() bool { _, c, _ := fs.snapshot(); return len(c) == 1 })
	time.Sleep(200 * time.Millisecond) // many ticks: no queue reads while the stream is up
	calls, cursors, acked := fs.snapshot()
	if !equal(calls, []int64{0, 200, 400}) {
		t.Errorf("queue reads %v, want after=0, 200, 400", calls)
	}
	if cursors[0] != "450" || acked != 450 {
		t.Errorf("stream cursor %s, acked %d; want 450, 450", cursors[0], acked)
	}
	if got := tf.seenRows(); !equal(got, upTo(450)) {
		t.Errorf("processed %d rows, want 1..450 once each", len(got))
	}
}

// Rows on the stream are processed like queue rows; a repeated q is skipped.
func TestStreamRows(t *testing.T) {
	fs := newFakeServer(t) // the rows arrive only on the stream
	fs.conns = []func(*sse, int64){func(s *sse, after int64) {
		fs.add(4)
		s.meta(4)
		s.row(1)
		s.row(2)
		s.row(2)
		s.row(1)
		time.Sleep(30 * time.Millisecond)
		s.row(3)
		s.row(4)
		s.hold()
	}}
	tf, _ := startFriend(t, fs, nil)
	eventually(t, "rows acknowledged", func() bool { _, _, a := fs.snapshot(); return a == 4 })
	time.Sleep(50 * time.Millisecond)
	if got := tf.seenRows(); !equal(got, upTo(4)) {
		t.Errorf("processed %v, want [1 2 3 4]", got)
	}
	calls, cursors, acked := fs.snapshot()
	if len(calls) != 1 || len(cursors) != 1 || acked != 4 {
		t.Errorf("queue reads %v, connects %v, acked %d; want one, one, 4", calls, cursors, acked)
	}
}

// After resync the friend pages the queue to head, then connects from there.
func TestResync(t *testing.T) {
	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){
		func(s *sse, after int64) {
			fs.add(300)
			s.meta(300)
			s.event("resync", "", `{"head":300}`)
		},
		func(s *sse, after int64) { s.meta(300); s.hold() },
	}
	tf, _ := startFriend(t, fs, nil)
	eventually(t, "the second connect", func() bool { _, c, _ := fs.snapshot(); return len(c) == 2 })
	calls, cursors, acked := fs.snapshot()
	if !equal(calls, []int64{0, 0, 200}) || cursors[0] != "0" || cursors[1] != "300" || acked != 300 {
		t.Errorf("queue reads %v, cursors %v, acked %d", calls, cursors, acked)
	}
	if got := tf.seenRows(); !equal(got, upTo(300)) {
		t.Errorf("processed %d rows, want 1..300", len(got))
	}
}

// A stream that drops, or goes silent, is opened again from the last
// processed row, after the backoff.
func TestReconnectAfterDrop(t *testing.T) {
	for _, silent := range []bool{false, true} {
		t.Run(map[bool]string{false: "dropped", true: "silent"}[silent], func(t *testing.T) {
			fs := newFakeServer(t)
			fs.conns = []func(*sse, int64){
				func(s *sse, after int64) {
					fs.add(1)
					s.meta(1)
					s.row(1)
					if silent {
						s.hold() // no heartbeat: the idle watchdog ends it
					}
				},
				func(s *sse, after int64) {
					fs.add(2)
					s.row(2)
					s.hold()
				},
			}
			tf, _ := startFriend(t, fs, func(tm *timing) { tm.idle = 150 * time.Millisecond })
			eventually(t, "row 2 acknowledged", func() bool { _, _, a := fs.snapshot(); return a == 2 })
			_, cursors, acked := fs.snapshot()
			if !equal(tf.seenRows(), []int64{1, 2}) || len(cursors) != 2 || cursors[1] != "1" || acked != 2 {
				t.Errorf("processed %v, cursors %v, acked %d", tf.seenRows(), cursors, acked)
			}
			fs.mu.Lock()
			gap := fs.connAt[1].Sub(fs.connAt[0])
			fs.mu.Unlock()
			if gap < 15*time.Millisecond {
				t.Errorf("reconnected after %s, before the backoff", gap)
			}
		})
	}
}

// rollover reconnects at once; a rollover that comes right after the
// connect backs off.
func TestRollover(t *testing.T) {
	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){
		func(s *sse, after int64) { s.meta(0); s.event("rollover", "", "{}") },
		func(s *sse, after int64) { s.meta(0); s.hold() },
	}
	startFriend(t, fs, func(tm *timing) { tm.backoff = []time.Duration{time.Hour} })
	eventually(t, "the reconnect", func() bool { _, c, _ := fs.snapshot(); return len(c) == 2 })

	fs2 := newFakeServer(t)
	fs2.conns = []func(*sse, int64){func(s *sse, after int64) { s.meta(0); s.event("rollover", "", "{}") }}
	startFriend(t, fs2, func(tm *timing) { tm.quickEnd = time.Minute; tm.backoff = []time.Duration{100 * time.Millisecond} })
	time.Sleep(250 * time.Millisecond)
	if _, c, _ := fs2.snapshot(); len(c) > 4 {
		t.Errorf("%d connects in 250 ms: a rollover loop is not backed off", len(c))
	}
}

// replaced stops the friend: serve returns errReplaced and never connects again.
func TestReplaced(t *testing.T) {
	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){func(s *sse, after int64) {
		s.meta(0)
		s.event("replaced", "", `{"generation":2}`)
	}}
	tf, _ := startFriend(t, fs, nil)
	select {
	case err := <-tf.done:
		if !errors.Is(err, errReplaced) {
			t.Fatalf("serve returned %v, want errReplaced", err)
		}
		tf.done <- err // for the cleanup
	case <-time.After(5 * time.Second):
		t.Fatal("serve did not stop on replaced")
	}
	time.Sleep(50 * time.Millisecond)
	if _, c, _ := fs.snapshot(); len(c) != 1 {
		t.Errorf("%d connects, want 1", len(c))
	}
}

// revoked: the stream is not opened again; the queue's 401 ends the
// session, which run answers by signing in again.
func TestRevoked(t *testing.T) {
	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){func(s *sse, after int64) {
		fs.mu.Lock()
		fs.queueStatus = http.StatusUnauthorized
		fs.mu.Unlock()
		s.meta(0)
		s.event("revoked", "", "{}")
	}}
	tf, _ := startFriend(t, fs, nil)
	select {
	case err := <-tf.done:
		if api.Code(err) != "session_invalid" {
			t.Fatalf("serve returned %v, want session_invalid", err)
		}
		tf.done <- err
	case <-time.After(5 * time.Second):
		t.Fatal("serve did not stop on revoked")
	}
	if _, c, _ := fs.snapshot(); len(c) != 1 {
		t.Errorf("%d connects, want 1", len(c))
	}
}

// While no stream can be established, the queue is read once per
// fallback interval, never faster; connects follow the backoff.
func TestFallbackPoll(t *testing.T) {
	fs := newFakeServer(t) // no conns: every connect is 503
	start := time.Now()
	tf, _ := startFriend(t, fs, func(tm *timing) {
		tm.fallback = 150 * time.Millisecond
		tm.backoff = []time.Duration{50 * time.Millisecond}
	})
	time.Sleep(100 * time.Millisecond)
	fs.add(2)
	eventually(t, "the fallback poll", func() bool { _, _, a := fs.snapshot(); return a == 2 })
	if got := tf.seenRows(); !equal(got, upTo(2)) {
		t.Errorf("processed %v, want [1 2]", got)
	}
	time.Sleep(500 * time.Millisecond)
	calls, cursors, acked := fs.snapshot()
	elapsed := time.Since(start)
	if max := int(elapsed/(150*time.Millisecond)) + 2; len(calls) > max {
		t.Errorf("%d queue reads in %s, want at most %d", len(calls), elapsed, max)
	}
	if max := int(elapsed/(40*time.Millisecond)) + 2; len(cursors) > max {
		t.Errorf("%d connects in %s, want at most %d (backoff)", len(cursors), elapsed, max)
	}
	if acked != 2 {
		t.Errorf("acked %d, want 2", acked)
	}
}

// The heartbeat file says connected, and holds no token.
func TestHeartbeat(t *testing.T) {
	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){func(s *sse, after int64) { s.meta(0); s.hold() }}
	tf, _ := startFriend(t, fs, nil)
	var hb heartbeatFile
	eventually(t, "a connected heartbeat", func() bool {
		b, err := os.ReadFile(tf.heartbeatPath)
		if err != nil || json.Unmarshal(b, &hb) != nil {
			return false
		}
		if strings.Contains(string(b), "tok") {
			t.Fatalf("the heartbeat holds the session token: %s", b)
		}
		return hb.State == "connected" && hb.ConnectedSince != nil
	})
	if hb.PID != os.Getpid() || hb.RequestsLastHour < 2 {
		t.Errorf("heartbeat %+v", hb)
	}
}

// A cursor that can't be saved is never acknowledged; once the disk works
// again, the rows come again and are acknowledged.
func TestNoAckPastSavedCursor(t *testing.T) {
	fs := newFakeServer(t)
	fs.add(3)
	dir := t.TempDir()
	f, err := newFriend(&Config{Server: fs.srv.URL}, dir, "t", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.st.save(); err != nil {
		t.Fatal(err)
	}
	stopped := 0
	saveFailed = func(*Friend, error) { stopped++ }
	t.Cleanup(func() { saveFailed = exitOnSaveFailure })
	os.Chmod(dir, 0o500) // the next save fails
	t.Cleanup(func() { os.Chmod(dir, 0o700) })
	f.c.Token = "tok"
	f.log = log.New(io.Discard, "", 0)
	f.heartbeatPath = ""
	if err := f.poll(context.Background()); err == nil {
		t.Fatal("poll: no error with a read-only state directory")
	}
	if _, _, acked := fs.snapshot(); acked != 0 || f.st.LastQ != 0 || stopped != 1 {
		t.Fatalf("acked %d, cursor %d, stops %d after a failed save; want 0, 0, 1", acked, f.st.LastQ, stopped)
	}
	os.Chmod(dir, 0o700)
	if err := f.poll(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, _, acked := fs.snapshot(); acked != 3 {
		t.Fatalf("acked %d, want 3", acked)
	}
}

// ack_ahead (the server's queue is behind the cursor: a database restore)
// stops the friend and is saved: a restart makes no request at all until
// new-device clears it.
func TestAckAheadHalts(t *testing.T) {
	fs := newFakeServer(t)
	fs.ackAhead = true
	tf, _ := startFriend(t, fs, func(tm *timing) { tm.fallback = 30 * time.Millisecond })
	select {
	case err := <-tf.done:
		if !errors.Is(err, errHalted) {
			t.Fatalf("serve returned %v, want errHalted", err)
		}
		tf.done <- err
	case <-time.After(5 * time.Second):
		t.Fatal("serve did not stop on ack_ahead")
	}
	time.Sleep(100 * time.Millisecond)
	calls, cursors, _ := fs.snapshot()
	if len(calls) != 1 || len(cursors) != 1 {
		t.Errorf("after ack_ahead: %d queue reads, %d connects; want 1, 1", len(calls), len(cursors))
	}

	// A restart: run returns at once, without a request.
	dir := filepath.Dir(tf.st.path)
	again, err := newFriend(&Config{Server: fs.srv.URL}, dir, "t", 0)
	if err != nil {
		t.Fatal(err)
	}
	again.log = log.New(io.Discard, "", 0)
	if again.st.Halted == "" {
		t.Fatal("the halt was not saved")
	}
	if err := again.run(context.Background()); !errors.Is(err, errHalted) {
		t.Fatalf("run after a restart returned %v, want errHalted", err)
	}
	if c, s, _ := fs.snapshot(); len(c) != 1 || len(s) != 1 || again.c.Requests.Load() != 0 {
		t.Errorf("a halted start made requests: %d queue reads, %d connects, %d in all", len(c), len(s), again.c.Requests.Load())
	}
	b, _ := os.ReadFile(again.heartbeatPath)
	if !strings.Contains(string(b), "halted: restore, run new-device") {
		t.Errorf("heartbeat %s", b)
	}

	// new-device clears it, with the session; the keys stay.
	seedBefore := again.st.AccountKeySeed
	if err := forgetSessions(dir, []string{"t"}); err != nil {
		t.Fatal(err)
	}
	st, err := loadState(dir, "t")
	if err != nil {
		t.Fatal(err)
	}
	if st.Halted != "" || st.Session != "" || st.Bound || string(st.AccountKeySeed) != string(seedBefore) {
		t.Errorf("after new-device: halted %q, session %q, bound %v", st.Halted, st.Session, st.Bound)
	}
}

// A failed save stops the whole process: every friend stops taking rows
// and sends only its replies already due, then the process exits 1.
func TestFatalStopsEveryFriend(t *testing.T) {
	fatal = newFatalState()
	fatal.friends = 2
	exited := make(chan int, 1)
	osExit = func(code int) { exited <- code }
	t.Cleanup(func() { fatal, osExit = newFatalState(), os.Exit })

	fs := newFakeServer(t)
	fs.conns = []func(*sse, int64){func(s *sse, after int64) { s.meta(0); s.hold() }}
	b, err := newFriend(&Config{Server: fs.srv.URL}, t.TempDir(), "b", 1)
	if err != nil {
		t.Fatal(err)
	}
	b.st.Session, b.st.Bound, b.c.Token = "tok", true, "tok"
	b.log = log.New(io.Discard, "", 0)
	b.tm.tick = 10 * time.Millisecond
	var mu sync.Mutex
	ran := map[string]bool{}
	note := func(k string) func(context.Context) error {
		return func(context.Context) error { mu.Lock(); ran[k] = true; mu.Unlock(); return nil }
	}
	b.jobs = []job{{at: time.Now().Add(time.Hour), fn: note("later"), do: "later"}}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- b.serve(ctx) }()
	t.Cleanup(func() { cancel(); <-done })
	eventually(t, "b's stream", func() bool { _, c, _ := fs.snapshot(); return len(c) == 1 })

	a, err := newFriend(&Config{Server: fs.srv.URL}, t.TempDir(), "a", 0)
	if err != nil {
		t.Fatal(err)
	}
	a.log = log.New(io.Discard, "", 0)
	a.jobs = []job{{at: time.Now(), fn: note("a due"), do: "a due"}, {at: time.Now(), fn: note("hello"), do: helloJob}}
	start := time.Now()
	go exitOnSaveFailure(a, errors.New("disk full"))
	select {
	case code := <-exited:
		if code != 1 {
			t.Errorf("exit %d, want 1", code)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("no exit")
	}
	if took := time.Since(start); took > fatalDrain+time.Second {
		t.Errorf("the stop took %s", took)
	}
	mu.Lock()
	defer mu.Unlock()
	if !ran["a due"] || ran["later"] || ran["hello"] {
		t.Errorf("jobs run: %v; want a's due reply, not b's later one nor a hello", ran)
	}
	// b parked: it reads no more rows, and stops with errStopping.
	calls, _, _ := fs.snapshot()
	time.Sleep(100 * time.Millisecond)
	if again, _, _ := fs.snapshot(); len(again) != len(calls) {
		t.Errorf("b read the queue after the stop")
	}
	cancel()
	if err := <-done; !errors.Is(err, errStopping) {
		t.Errorf("b's serve returned %v, want errStopping", err)
	}
	done <- errStopping
}

// A question that reaches the queue while the stream is cut (dev, 2026-12-16:
// "connection reset by peer" twice, 2 s apart) is taken at the reconnect, from
// the stream's replay after the cursor: after the backoff, never at the
// fallback poll. Two cuts in a row wait the second backoff step.
func TestARowQueuedWhileTheStreamIsCutComesAtTheReconnect(t *testing.T) {
	fs := newFakeServer(t)
	// The server's stream: rows after the cursor, ascending, then live ones (messages-api §6).
	replay := func(s *sse, after int64) {
		fs.mu.Lock()
		var rows []int64
		for _, q := range fs.rows {
			if q > after {
				rows = append(rows, q)
			}
		}
		head := fs.head
		fs.mu.Unlock()
		s.meta(head)
		for _, q := range rows {
			s.row(q)
		}
	}
	var cutAt [2]time.Time
	fs.conns = []func(*sse, int64){
		func(s *sse, after int64) {
			fs.add(1)
			replay(s, after)
			fs.add(2) // queued as the stream is cut: never sent on this one
			fs.mu.Lock()
			cutAt[0] = time.Now()
			fs.mu.Unlock()
		},
		func(s *sse, after int64) {
			replay(s, after)
			fs.add(3) // the second cut, right after the reconnect
			fs.mu.Lock()
			cutAt[1] = time.Now()
			fs.mu.Unlock()
		},
		func(s *sse, after int64) { replay(s, after); s.hold() },
	}
	const step0, step1 = 200 * time.Millisecond, 400 * time.Millisecond
	tf, _ := startFriend(t, fs, func(tm *timing) {
		tm.backoff = []time.Duration{step0, step1}
		tm.tick = 20 * time.Millisecond
	})
	var seenAt [4]time.Time
	eventually(t, "row 3 processed", func() bool {
		for _, q := range tf.seenRows() {
			if q <= 3 && seenAt[q].IsZero() {
				seenAt[q] = time.Now()
			}
		}
		return !seenAt[3].IsZero()
	})
	if got := tf.seenRows(); !equal(got, upTo(3)) {
		t.Fatalf("processed %v, want [1 2 3] once each", got)
	}
	calls, cursors, _ := fs.snapshot()
	if len(calls) != 1 || len(cursors) != 3 || cursors[1] != "1" || cursors[2] != "2" {
		t.Fatalf("queue reads %v, connects %v: want the start's read only, and reconnects from 1 and 2", calls, cursors)
	}
	// Each row comes one backoff step (±20 %) and at most a tick or two after its cut.
	fs.mu.Lock()
	cuts := cutAt
	fs.mu.Unlock()
	for i, x := range []struct {
		row  int
		step time.Duration
	}{{2, step0}, {3, step1}} {
		d := seenAt[x.row].Sub(cuts[i])
		if d < x.step*8/10 || d > x.step*12/10+150*time.Millisecond {
			t.Errorf("row %d came %s after its cut, want about %s", x.row, d.Round(time.Millisecond), x.step)
		}
	}
}
