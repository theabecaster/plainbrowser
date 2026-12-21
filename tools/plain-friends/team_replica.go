package main

// The replica gate (docs/research/team-friend-design.md §8.2): what the bot
// committed to its SQLite file counts as safe only once Litestream 0.3 has
// shipped it to the bucket. Queue rows are acknowledged, welcomes and
// Abe's replies sent, a mail handed to Resend, and an operator's reply
// answered "accepted" only behind it.
//
// Litestream 0.3 keeps no file with the replica's position, but it
// publishes it: with `addr` set it serves Prometheus metrics, among them
// litestream_replica_wal_index and litestream_replica_wal_offset{db,name},
// the position the replica last wrote successfully (set only after an
// upload succeeds), in shadow WAL coordinates: the WAL file's index and
// the byte offset in it. The shadow WAL is on the volume, next to the
// database: .<db>-litestream/generation names the generation, and
// generations/<g>/wal/<index>.wal are its files, raw WAL frames.
//
// A ticket is taken at time T, then a marker is committed: a random value
// written to team_meta. SQLite's WAL is one ordered log, so every commit
// before T is in frames before the marker's. Once Litestream copies the
// marker into the shadow WAL, the frame that holds it is the target; when
// the replica's position passes that frame in the same generation,
// everything committed before T is in the bucket. No sync counter is
// trusted (a failed sync counts too); only the marker's own place. A new
// generation (lost WAL continuity) writes a new marker in it, and the
// replica's gauges from the old one do not count until they move. Without
// metrics nothing is confirmed: rows stay unacknowledged on the server,
// which is the safe way to fail.

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type walPos struct {
	gen    string
	index  int64
	offset int64
}

type replicaTicket struct {
	at      time.Time // every commit before this is covered
	marker  []byte    // the value committed after at
	gen     string    // the generation the marker was written in
	from    int64     // the shadow WAL's highest index then: the marker is at or after it
	written time.Time
	target  *walPos
}

type replicaGate struct {
	metricsURL  string
	dbPath      string
	db          *sql.DB
	hc          *http.Client
	now         func() time.Time
	every       time.Duration
	remarkAfter time.Duration

	// want: something waits for the replica (the receive loop sets it).
	want atomic.Bool

	mu        sync.Mutex
	tickets   []replicaTicket
	confirmed time.Time
	polled    time.Time
	lastErr   string
	gen       string
	stale     *[2]int64
}

func newReplicaGate(metricsURL, dbPath string, db *sql.DB) *replicaGate {
	return &replicaGate{metricsURL: metricsURL, dbPath: dbPath, db: db, hc: &http.Client{Timeout: 500 * time.Millisecond},
		now: time.Now, every: 200 * time.Millisecond, remarkAfter: 10 * time.Second}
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
	repIndex, repOffset float64
	haveRep             bool
}

// metrics reads the replica's position for this database.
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
	var idx, off bool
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
		case "litestream_replica_wal_index":
			m.repIndex, idx = v, true
		case "litestream_replica_wal_offset":
			m.repOffset, off = v, true
		}
	}
	if err := sc.Err(); err != nil {
		return m, err
	}
	m.haveRep = idx && off
	return m, nil
}

func (g *replicaGate) metaDir() string {
	return filepath.Join(filepath.Dir(g.dbPath), "."+filepath.Base(g.dbPath)+"-litestream")
}

type walFile struct {
	index int64
	path  string
}

// shadow is the current generation and its WAL files, by index.
func (g *replicaGate) shadow() (string, []walFile, error) {
	b, err := os.ReadFile(filepath.Join(g.metaDir(), "generation"))
	if err != nil {
		return "", nil, err
	}
	gen := strings.TrimSpace(string(b))
	dir := filepath.Join(g.metaDir(), "generations", gen, "wal")
	ents, err := os.ReadDir(dir)
	if err != nil {
		return gen, nil, err
	}
	var files []walFile
	for _, e := range ents {
		name := e.Name()
		if !strings.HasSuffix(name, ".wal") {
			continue
		}
		idx, err := strconv.ParseInt(strings.TrimSuffix(name, ".wal"), 16, 64)
		if err != nil {
			continue
		}
		files = append(files, walFile{idx, filepath.Join(dir, name)})
	}
	sort.Slice(files, func(i, j int) bool { return files[i].index < files[j].index })
	return gen, files, nil
}

// mark commits a new marker for tk.
func (g *replicaGate) mark(ctx context.Context, tk *replicaTicket) error {
	gen, files, err := g.shadow()
	if err != nil {
		return err
	}
	from := int64(0)
	if len(files) > 0 {
		from = files[len(files)-1].index
	}
	b := make([]byte, 16)
	rand.Read(b)
	marker := []byte("replica-marker-" + hex.EncodeToString(b))
	if _, err := g.db.ExecContext(ctx, `INSERT INTO team_meta (k, v) VALUES ('replica_marker', ?)
		ON CONFLICT (k) DO UPDATE SET v = excluded.v`, string(marker)); err != nil {
		return err
	}
	tk.marker, tk.gen, tk.from, tk.written, tk.target = marker, gen, from, g.now(), nil
	return nil
}

// find is where the marker's frame ends in the shadow WAL, if it is there.
func (g *replicaGate) find(tk *replicaTicket, files []walFile) (*walPos, error) {
	for _, f := range files {
		if f.index < tk.from {
			continue
		}
		data, err := os.ReadFile(f.path)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		at := bytes.Index(data, tk.marker)
		if at < 0 || len(data) < 32 {
			continue
		}
		page := int64(binary.BigEndian.Uint32(data[8:12]))
		if page == 1 {
			page = 65536
		}
		frame := 24 + page
		if int64(at) < 32 || page < 512 {
			continue
		}
		end := 32 + ((int64(at)-32)/frame+1)*frame
		return &walPos{gen: tk.gen, index: f.index, offset: end}, nil
	}
	return nil, nil
}

// Poll reads the replica's position (at most every 200 ms), takes a ticket
// when something waits, and moves the confirmed time as far as the replica
// allows. It never waits for another caller's poll.
func (g *replicaGate) Poll(ctx context.Context, want bool) {
	if !g.mu.TryLock() {
		return
	}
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
	gen, files, err := g.shadow()
	if err != nil {
		g.lastErr = err.Error()
		return
	}
	if gen != g.gen {
		if g.gen != "" {
			// The replica's gauges still hold the old generation's place.
			g.stale = &[2]int64{int64(m.repIndex), int64(m.repOffset)}
		}
		g.gen = gen
	}
	if g.stale != nil && (int64(m.repIndex) != g.stale[0] || int64(m.repOffset) != g.stale[1]) {
		g.stale = nil
	}
	if (want || g.want.Load()) && len(g.tickets) < 100 &&
		(len(g.tickets) == 0 || now.Sub(g.tickets[len(g.tickets)-1].at) >= 2*g.every) {
		tk := replicaTicket{at: now}
		if err := g.mark(ctx, &tk); err != nil {
			g.lastErr = err.Error()
			return
		}
		g.tickets = append(g.tickets, tk)
	}
	for len(g.tickets) > 0 {
		tk := &g.tickets[0]
		if tk.gen != gen || (tk.target == nil && now.Sub(tk.written) >= g.remarkAfter) {
			// Another generation, or the marker's file went before it was
			// seen: write a new marker (still after the ticket's commits).
			if err := g.mark(ctx, tk); err != nil {
				g.lastErr = err.Error()
			}
			break
		}
		if tk.target == nil {
			pos, err := g.find(tk, files)
			if err != nil {
				g.lastErr = err.Error()
				break
			}
			if pos == nil {
				g.lastErr = "the marker is not in the shadow WAL yet"
				break
			}
			tk.target = pos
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
		g.Poll(ctx, true)
		if !g.Confirmed().Before(t) {
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(max(g.every, 20*time.Millisecond)):
		}
	}
}
