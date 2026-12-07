package flowtest_test

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	mrand "math/rand/v2"
	"os"
	"runtime"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

func envInt(name string, def int) int {
	if n, err := strconv.Atoi(os.Getenv(name)); err == nil && n > 0 {
		return n
	}
	return def
}

// TestStreamSoak holds many simulated clients on the event stream while
// rows are queued to them, with short rollovers so every client resumes by
// cursor many times. Every client must see its queue exactly once, in
// order, with no gap. It prints delivery latency and the process's size.
//
//	PLAIN_SOAK_CLIENTS=1000 PLAIN_SOAK_SECONDS=60 PLAIN_SOAK_RATE=300 \
//	  scripts/test.sh -race -run TestStreamSoak -v ./internal/flowtest
//
// Without PLAIN_SOAK_CLIENTS it runs a few seconds with 50 clients.
func TestStreamSoak(t *testing.T) {
	clients := envInt("PLAIN_SOAK_CLIENTS", 50)
	seconds := envInt("PLAIN_SOAK_SECONDS", 3)
	rate := envInt("PLAIN_SOAK_RATE", 100) // rows a second, all clients together
	rollover := time.Duration(envInt("PLAIN_SOAK_ROLLOVER_MS", 1500)) * time.Millisecond
	e := newDeviceEnv(t)
	e.app.Devs.Stream = devices.StreamConfig{Heartbeat: time.Second, Rollover: rollover, Recheck: 5 * time.Second}
	ctx := context.Background()

	// The devices, written straight to the tables: sign-up is not under test.
	type client struct {
		device ids.ID
		token  string
		cursor atomic.Int64
		got    atomic.Int64
	}
	list := make([]*client, clients)
	now := e.clock.Now()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	for i := range list {
		c := &client{device: ids.NewV4()}
		raw := make([]byte, 32)
		_, _ = rand.Read(raw)
		c.token = enc.EncodeToString(raw)
		hash := sha256.Sum256(raw)
		account := ids.NewV4()
		for _, q := range []struct {
			sql  string
			args []any
		}{
			{`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id) VALUES ($1, $2, 'active', $3, $4)`,
				[]any{account, now, fmt.Sprintf("soak%d", i), account[:]}},
			{`INSERT INTO devices (device_id, account_id, device_key, added_in) VALUES ($1, $2, $3, 1)`, []any{c.device, account, raw}},
			{`INSERT INTO device_queues (device_id, account_id) VALUES ($1, $2)`, []any{c.device, account}},
			{`INSERT INTO sessions (id, token_hash, account_id, device_id, auth_method, created_at, last_seen_at, expires_at)
				VALUES ($1, $2, $3, $4, 'apple', $5, $5, $6)`, []any{ids.NewV4(), hash[:], account, c.device, now, now.Add(24 * time.Hour)}},
		} {
			if _, err := tx.Exec(ctx, q.sql, q.args...); err != nil {
				t.Fatal(err)
			}
		}
		list[i] = c
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}

	var (
		mu         sync.Mutex
		latencies  []time.Duration
		failures   []string
		reconnects atomic.Int64
		connected  atomic.Int64
		stop       = make(chan struct{})
		wg         sync.WaitGroup
	)
	fail := func(format string, args ...any) {
		mu.Lock()
		if len(failures) < 20 {
			failures = append(failures, fmt.Sprintf(format, args...))
		}
		mu.Unlock()
	}
	run := func(c *client) {
		defer wg.Done()
		first := true
		for {
			select {
			case <-stop:
				return
			default:
			}
			s, err := openStream(t, e.base, c.token, c.cursor.Load(), true)
			if err != nil {
				fail("connect: %v", err)
				time.Sleep(100 * time.Millisecond)
				continue
			}
			if s.status != 200 {
				fail("connect: %d %v", s.status, s.body)
				s.cancel()
				time.Sleep(100 * time.Millisecond)
				continue
			}
			if first {
				connected.Add(1)
				first = false
			} else {
				reconnects.Add(1)
			}
			var local []time.Duration
			ended := ""
		read:
			for {
				select {
				case <-stop:
					s.cancel()
					return
				case ev, ok := <-s.events:
					if !ok {
						break read
					}
					switch ev.Name {
					case "row":
						m := ev.json(t)
						q := int64(m["q"].(float64))
						if q != c.cursor.Load()+1 {
							fail("device %s: row %d after %d", c.device, q, c.cursor.Load())
						}
						c.cursor.Store(q)
						c.got.Add(1)
						if sent, ok := m["t"].(float64); ok {
							local = append(local, time.Since(time.Unix(0, int64(sent))))
						}
					case "meta", "":
					case "rollover":
						ended = ev.Name
					default:
						fail("device %s: event %s %s", c.device, ev.Name, ev.Data)
					}
				}
			}
			s.cancel()
			mu.Lock()
			latencies = append(latencies, local...)
			mu.Unlock()
			if ended != "rollover" {
				fail("device %s: stream ended without rollover", c.device)
				time.Sleep(50 * time.Millisecond)
			}
		}
	}
	start := time.Now()
	for _, c := range list {
		wg.Add(1)
		go run(c)
		if clients > 200 {
			time.Sleep(time.Millisecond) // a connect storm is not what this measures
		}
	}
	for connected.Load() < int64(clients) && time.Since(start) < 60*time.Second {
		time.Sleep(10 * time.Millisecond)
	}
	connectTime := time.Since(start)
	if connected.Load() < int64(clients) {
		t.Fatalf("%d of %d clients connected in %v: %v", connected.Load(), clients, connectTime, failures)
	}

	// The producer: single rows and, one time in ten, a fan-out to 50
	// devices in one transaction (a group message).
	sent := make([]int64, clients)
	var total int64
	peakGoroutines, peakStreams := 0, 0
	tick := time.NewTicker(time.Second / time.Duration(rate))
	deadline := time.After(time.Duration(seconds) * time.Second)
produce:
	for {
		select {
		case <-deadline:
			break produce
		case <-tick.C:
			targets := []int{mrand.IntN(clients)}
			if mrand.IntN(10) == 0 {
				for len(targets) < 50 && len(targets) < clients {
					targets = append(targets, mrand.IntN(clients))
				}
			}
			seen := map[int]bool{}
			var devs []ids.ID
			for _, i := range targets {
				if !seen[i] {
					seen[i] = true
					devs = append(devs, list[i].device)
					sent[i]++
					total++
				}
			}
			tx, err := e.app.Pool.Begin(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if err := e.app.Devs.Enqueue(ctx, tx, devs, devices.Row{Kind: "account_deleted", At: e.clock.Now(),
				Body: map[string]any{"account_id": devs[0], "t": time.Now().UnixNano()}}); err != nil {
				t.Fatal(err)
			}
			if err := tx.Commit(ctx); err != nil {
				t.Fatal(err)
			}
			if n := runtime.NumGoroutine(); n > peakGoroutines {
				peakGoroutines = n
			}
			if n := e.app.Devs.Hub.Streams(); n > peakStreams {
				peakStreams = n
			}
		}
	}
	tick.Stop()
	// Every client catches up.
	caught := func() bool {
		for i, c := range list {
			if c.got.Load() != sent[i] {
				return false
			}
		}
		return true
	}
	for end := time.Now().Add(30 * time.Second); !caught() && time.Now().Before(end); {
		time.Sleep(20 * time.Millisecond)
	}
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	close(stop)
	wg.Wait()
	for i, c := range list {
		if c.got.Load() != sent[i] {
			fail("device %s: got %d rows of %d", c.device, c.got.Load(), sent[i])
		}
	}
	for end := time.Now().Add(5 * time.Second); e.app.Devs.Hub.Streams() != 0 && time.Now().Before(end); {
		time.Sleep(20 * time.Millisecond)
	}
	if n := e.app.Devs.Hub.Streams(); n != 0 {
		fail("%d streams still registered after every client left", n)
	}
	sort.Slice(latencies, func(i, j int) bool { return latencies[i] < latencies[j] })
	pct := func(p float64) time.Duration {
		if len(latencies) == 0 {
			return 0
		}
		return latencies[int(float64(len(latencies)-1)*p)].Round(100 * time.Microsecond)
	}
	t.Logf("soak: %d clients, %d s, %d rows/s target: connected in %v; %d rows sent, %d timed; "+
		"latency p50 %v p95 %v p99 %v max %v; %d reconnects (rollover %v); peak %d streams, %d goroutines; heap %d MiB, sys %d MiB",
		clients, seconds, rate, connectTime.Round(time.Millisecond), total, len(latencies),
		pct(0.50), pct(0.95), pct(0.99), pct(1), reconnects.Load(), rollover, peakStreams, peakGoroutines,
		ms.HeapInuse>>20, ms.Sys>>20)
	if len(failures) > 0 {
		t.Fatalf("soak failures: %v", failures)
	}
	if len(latencies) == 0 {
		t.Fatal("no row was delivered")
	}
}
