package main

// The replica gate (docs/research/team-friend-design.md §8.2): what the bot
// committed to its SQLite file counts as safe only once Litestream 0.3 has
// shipped it to the bucket. Queue rows are acknowledged, welcomes and
// Abe's replies sent, and an operator's reply answered "accepted" only
// behind it.
//
// Litestream 0.3 keeps no file with the replica's position, but it
// publishes it: with `addr` set it serves Prometheus metrics, among them
// litestream_sync_count{db} (incremented at the end of every copy of the
// WAL into the shadow WAL) and litestream_replica_wal_index and
// litestream_replica_wal_offset{db,name} (the position the replica last
// wrote, in shadow WAL coordinates: the WAL file's index and the byte
// offset in it). The shadow WAL is on the volume, next to the database:
// .<db>-litestream/generation names the generation, and
// generations/<g>/wal/<index>.wal are its files.
//
// A ticket is taken at time T (after the commits it covers). Once two more
// syncs have ended (the second began after T, so it copied every frame
// committed before T), the shadow WAL's end (index, size) is the target.
// When the replica's position reaches the target in the same generation,
// everything committed before T is in the bucket. A new generation (a
// lost WAL continuity) takes the ticket again. Without metrics nothing is
// confirmed: rows stay unacknowledged on the server, which is the safe way
// to fail.

import (
	"bufio"
	"context"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

type walPos struct {
	gen    string
	index  int64
	offset int64
}

type replicaTicket struct {
	at     time.Time
	sync0  float64
	target *walPos
}

type replicaGate struct {
	metricsURL string
	dbPath     string
	hc         *http.Client
	now        func() time.Time
	every      time.Duration

	mu        sync.Mutex
	tickets   []replicaTicket
	confirmed time.Time
	polled    time.Time
	lastErr   string
	// gen is the generation last seen; after it changes, the replica's
	// gauges still hold the old generation's position until it writes in
	// the new one, so the pair seen at the change does not count.
	gen   string
	stale *[2]int64
}

func newReplicaGate(metricsURL, dbPath string) *replicaGate {
	return &replicaGate{metricsURL: metricsURL, dbPath: dbPath, hc: &http.Client{Timeout: 500 * time.Millisecond},
		now: time.Now, every: 200 * time.Millisecond}
}

// Confirmed is the time before which every commit is in the replica.
func (g *replicaGate) Confirmed() time.Time {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.confirmed
}

// Err is the last reason the gate could not move ("" when it could).
func (g *replicaGate) Err() string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.lastErr
}

type liteMetrics struct {
	sync              float64
	repIndex          float64
	repOffset         float64
	haveSync, haveRep bool
}

// metrics reads Litestream's metrics for this database.
func (g *replicaGate) metrics(ctx context.Context) (liteMetrics, error) {
	var m liteMetrics
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, g.metricsURL, nil)
	if err != nil {
		return m, err
	}
	res, err := g.hc.Do(req)
	if err != nil {
		return m, err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return m, fmt.Errorf("litestream metrics: %d", res.StatusCode)
	}
	dbLabel := `db="` + g.dbPath + `"`
	sc := bufio.NewScanner(res.Body)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "#") || !strings.Contains(line, dbLabel) {
			continue
		}
		name, rest, ok := strings.Cut(line, "{")
		if !ok {
			continue
		}
		_, val, ok := strings.Cut(rest, "} ")
		if !ok {
			continue
		}
		v, err := strconv.ParseFloat(strings.Fields(val)[0], 64)
		if err != nil {
			continue
		}
		switch name {
		case "litestream_sync_count":
			m.sync, m.haveSync = v, true
		case "litestream_replica_wal_index":
			m.repIndex, m.haveRep = v, true
		case "litestream_replica_wal_offset":
			m.repOffset = v
		}
	}
	if err := sc.Err(); err != nil {
		return m, err
	}
	if !m.haveSync {
		return m, fmt.Errorf("litestream metrics: no sync count for %s", g.dbPath)
	}
	return m, nil
}

// shadowEnd is the shadow WAL's end: the generation, the highest WAL
// file's index and its size.
func (g *replicaGate) shadowEnd() (walPos, error) {
	meta := filepath.Join(filepath.Dir(g.dbPath), "."+filepath.Base(g.dbPath)+"-litestream")
	b, err := os.ReadFile(filepath.Join(meta, "generation"))
	if err != nil {
		return walPos{}, err
	}
	gen := strings.TrimSpace(string(b))
	ents, err := os.ReadDir(filepath.Join(meta, "generations", gen, "wal"))
	if err != nil {
		return walPos{}, err
	}
	p := walPos{gen: gen, index: -1}
	for _, e := range ents {
		name := e.Name()
		if !strings.HasSuffix(name, ".wal") {
			continue
		}
		idx, err := strconv.ParseInt(strings.TrimSuffix(name, ".wal"), 16, 64)
		if err != nil || idx < p.index {
			continue
		}
		info, err := e.Info()
		if err != nil {
			return walPos{}, err
		}
		p.index, p.offset = idx, info.Size()
	}
	if p.index < 0 {
		return walPos{}, fmt.Errorf("no shadow WAL in generation %s", gen)
	}
	return p, nil
}

// Poll reads the metrics (at most every 200 ms), takes a ticket and moves
// the confirmed time as far as the replica allows.
func (g *replicaGate) Poll(ctx context.Context) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	if now.Sub(g.polled) < g.every {
		return
	}
	g.polled = now
	m, err := g.metrics(ctx)
	if err != nil {
		g.lastErr = err.Error()
		return
	}
	if len(g.tickets) < 200 {
		g.tickets = append(g.tickets, replicaTicket{at: now, sync0: m.sync})
	}
	if end, err := g.shadowEnd(); err == nil && end.gen != g.gen {
		if g.gen != "" {
			g.stale = &[2]int64{int64(m.repIndex), int64(m.repOffset)}
		}
		g.gen = end.gen
	}
	if g.stale != nil && (int64(m.repIndex) != g.stale[0] || int64(m.repOffset) != g.stale[1]) {
		g.stale = nil
	}
	for len(g.tickets) > 0 {
		tk := &g.tickets[0]
		if tk.target == nil {
			if m.sync < tk.sync0+2 {
				break
			}
			end, err := g.shadowEnd()
			if err != nil {
				g.lastErr = err.Error()
				break
			}
			tk.target = &end
		}
		cur, err := g.shadowEnd()
		if err != nil {
			g.lastErr = err.Error()
			break
		}
		if cur.gen != tk.target.gen || cur.index < tk.target.index {
			// A new generation: take the ticket again in it.
			tk.target, tk.sync0 = nil, m.sync
			break
		}
		if !m.haveRep || g.stale != nil || int64(m.repIndex) < tk.target.index ||
			(int64(m.repIndex) == tk.target.index && int64(m.repOffset) < tk.target.offset) {
			g.lastErr = "replica behind"
			break
		}
		g.confirmed = tk.at
		g.lastErr = ""
		g.tickets = g.tickets[1:]
	}
}

// Wait polls until every commit before t is replicated or ctx ends.
func (g *replicaGate) Wait(ctx context.Context, t time.Time) bool {
	for {
		g.Poll(ctx)
		if !g.Confirmed().Before(t) {
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(g.every):
		}
	}
}
