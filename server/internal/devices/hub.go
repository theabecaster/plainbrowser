package devices

import (
	"context"
	"encoding/json"
	"log/slog"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// The channels the hub listens on. queue carries a device id (a row was
// queued), stream "<device id>:<generation>" (a newer stream opened),
// session_revoked a session id (auth §7.3), and ephemeral
// "<device id> <event> <json>" (typing and read events, which are never
// stored).
const (
	chanQueue     = "queue"
	chanStream    = "stream"
	chanRevoked   = "session_revoked"
	chanEphemeral = "ephemeral"
	// chanPush wakes the push worker: a job is due.
	chanPush = "push"
	// notifyMax is Postgres's payload limit, with room to spare.
	notifyMax = 7900
	// streamBuffer is each stream's event buffer (wire §6 server rule 2).
	streamBuffer = 256
	// hintBuffer is each stream's buffer of hints. One more is dropped: the
	// client asks later anyway.
	hintBuffer = 32
	// eventReady says an upload in parts became its object (assemble.go).
	eventReady = "attachment_ready"
)

// streamEvent is an event handed to a stream by the hub.
type streamEvent struct {
	name string // typing, read
	data []byte
}

// stream is one open event stream, as the hub sees it.
type stream struct {
	device  ids.ID
	session ids.ID
	gen     int64
	// kick asks the stream to read its queue, generation and session again.
	kick chan struct{}
	// events holds typing and read events. When it is full the stream is a slow
	// consumer: it closes with resync.
	events   chan streamEvent
	overflow atomic.Bool
	// hints holds attachment_ready events, apart, so they never take the
	// room of the others: a full one loses the hint, not the stream.
	hints chan streamEvent
}

func (st *stream) wake() {
	select {
	case st.kick <- struct{}{}:
	default:
	}
}

// Hub fans Postgres notifications out to this process's open streams. It
// listens on one connection of its own, never one of the pool's. Nothing in it
// blocks on a stream: a wake-up is a one-slot channel and an event that finds a
// full buffer marks the stream a slow consumer.
type Hub struct {
	// Connect opens the listening connection.
	Connect func(ctx context.Context) (*pgx.Conn, error)
	Log     *slog.Logger
	// Own reports a notification this process sent: Dispatch had it already.
	Own func(pid uint32) bool
	// Lost, when set, hears that the listening connection ended, before the
	// next one listens.
	Lost func()

	mu        sync.Mutex
	byDevice  map[ids.ID]map[*stream]struct{}
	bySession map[ids.ID]map[*stream]struct{}
	n         atomic.Int64
	listening atomic.Bool
	// ready is closed once the first LISTEN has succeeded (tests wait on it).
	ready     chan struct{}
	readyOnce sync.Once
	// pushWake wakes the push worker; one slot, never blocking.
	pushWake chan struct{}
	// countdownWake wakes the countdown worker on the same NOTIFY; one slot,
	// never blocking.
	countdownWake chan struct{}
}

// NewHub returns a hub that is not listening yet; Run starts it.
func NewHub(connect func(ctx context.Context) (*pgx.Conn, error), log *slog.Logger) *Hub {
	return &Hub{Connect: connect, Log: log, byDevice: map[ids.ID]map[*stream]struct{}{},
		bySession: map[ids.ID]map[*stream]struct{}{}, ready: make(chan struct{}), pushWake: make(chan struct{}, 1),
		countdownWake: make(chan struct{}, 1)}
}

// Ready is closed after the first successful LISTEN.
func (h *Hub) Ready() <-chan struct{} { return h.ready }

// Listening reports whether the listening connection is up. While it is down,
// streams still re-read on their own timer, so a lost notification only delays
// (wire §6 server rule 3).
func (h *Hub) Listening() bool { return h.listening.Load() }

// Streams is the number of open streams in this process (reserved slots).
func (h *Hub) Streams() int { return int(h.n.Load()) }

// reserve takes one of max stream slots, atomically; release gives it back.
func (h *Hub) reserve(max int) bool {
	if h.n.Add(1) > int64(max) {
		h.n.Add(-1)
		return false
	}
	return true
}

func (h *Hub) release() { h.n.Add(-1) }

// add registers a stream whose slot the caller reserved.
func (h *Hub) add(st *stream) {
	h.mu.Lock()
	defer h.mu.Unlock()
	put := func(m map[ids.ID]map[*stream]struct{}, k ids.ID) {
		set := m[k]
		if set == nil {
			set = map[*stream]struct{}{}
			m[k] = set
		}
		set[st] = struct{}{}
	}
	put(h.byDevice, st.device)
	put(h.bySession, st.session)
}

func (h *Hub) remove(st *stream) {
	h.mu.Lock()
	defer h.mu.Unlock()
	drop := func(m map[ids.ID]map[*stream]struct{}, k ids.ID) {
		set := m[k]
		delete(set, st)
		if len(set) == 0 {
			delete(m, k)
		}
	}
	drop(h.byDevice, st.device)
	drop(h.bySession, st.session)
}

// wakeAll makes every stream re-read: notifications may have been lost while
// the listening connection was down.
func (h *Hub) wakeAll() {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, set := range h.byDevice {
		for st := range set {
			st.wake()
		}
	}
}

// Dispatch takes a notification of this process, without the way through the
// database.
func (h *Hub) Dispatch(channel, payload string) { h.dispatch(channel, payload) }

// dispatch handles one notification. It never blocks.
func (h *Hub) dispatch(channel, payload string) {
	if channel == chanPush {
		select {
		case h.pushWake <- struct{}{}:
		default:
		}
		select {
		case h.countdownWake <- struct{}{}:
		default:
		}
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	switch channel {
	case chanQueue:
		if id, err := ids.Parse(payload); err == nil {
			for st := range h.byDevice[id] {
				st.wake()
			}
		}
	case chanStream:
		dev, gen, ok := strings.Cut(payload, ":")
		id, err := ids.Parse(dev)
		g, err2 := strconv.ParseInt(gen, 10, 64)
		if !ok || err != nil || err2 != nil {
			return
		}
		for st := range h.byDevice[id] {
			if st.gen < g {
				st.wake() // it reads the generation itself and closes
			}
		}
	case chanRevoked:
		if id, err := ids.Parse(payload); err == nil {
			for st := range h.bySession[id] {
				st.wake()
			}
		}
	case chanEphemeral:
		dev, rest, ok := strings.Cut(payload, " ")
		name, data, ok2 := strings.Cut(rest, " ")
		id, err := ids.Parse(dev)
		if !ok || !ok2 || err != nil || (name != "typing" && name != "read" && name != "history" && name != "settings" && name != "profile" && name != "join" && name != "join_ended" && name != eventReady) {
			return
		}
		for st := range h.byDevice[id] {
			if name == eventReady {
				select {
				case st.hints <- streamEvent{name: name, data: []byte(data)}:
				default:
				}
				continue
			}
			select {
			case st.events <- streamEvent{name: name, data: []byte(data)}:
			default:
				st.overflow.Store(true)
				st.wake()
			}
		}
	}
}

// Run listens until ctx ends, reconnecting with a growing pause. After
// every (re)connect each stream is woken once.
func (h *Hub) Run(ctx context.Context) {
	pause := 500 * time.Millisecond
	for ctx.Err() == nil {
		start := time.Now()
		h.listen(ctx)
		h.listening.Store(false)
		if ctx.Err() != nil {
			return
		}
		if time.Since(start) > time.Minute {
			pause = 500 * time.Millisecond
		}
		h.Log.Warn("hub", slog.String("kind", "listen_lost"))
		select {
		case <-ctx.Done():
			return
		case <-time.After(pause):
		}
		if pause *= 2; pause > 5*time.Second {
			pause = 5 * time.Second
		}
	}
}

func (h *Hub) listen(ctx context.Context) {
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	conn, err := h.Connect(cctx)
	cancel()
	if err != nil {
		return
	}
	defer func() {
		if h.Lost != nil && ctx.Err() == nil {
			h.Lost()
		}
		cctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_ = conn.Close(cctx)
		cancel()
	}()
	for _, c := range []string{chanQueue, chanStream, chanRevoked, chanEphemeral, chanPush} {
		if _, err := conn.Exec(ctx, "LISTEN "+c); err != nil {
			return
		}
	}
	h.listening.Store(true)
	h.readyOnce.Do(func() { close(h.ready) })
	h.wakeAll()
	for {
		n, err := conn.WaitForNotification(ctx)
		if err != nil {
			return
		}
		if h.Own == nil || !h.Own(n.PID) {
			h.dispatch(n.Channel, n.Payload)
		}
	}
}

// HealthCheck reports "stream" while the listening connection is down.
func (h *Hub) HealthCheck() func(context.Context) []string {
	return func(context.Context) []string {
		if h.Listening() {
			return nil
		}
		return []string{"stream"}
	}
}

// ephemeral is one never-stored event (typing, read) for one device.
type ephemeral struct {
	device ids.ID
	name   string
	data   any
}

// publish sends never-stored events to the open streams of their devices, in
// every process. An event too large for a notification is
// dropped: nothing ephemeral is ever retried.
func publish(ctx context.Context, q db.Querier, events []ephemeral) error {
	payloads := make([]string, 0, len(events))
	for _, e := range events {
		raw, err := json.Marshal(e.data)
		if err != nil {
			return err
		}
		if p := e.device.String() + " " + e.name + " " + string(raw); len(p) <= notifyMax {
			payloads = append(payloads, p)
		}
	}
	return db.NotifyOnce(ctx, q, chanEphemeral, payloads...)
}
