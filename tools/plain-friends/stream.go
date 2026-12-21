package main

// Receiving: the queue and the event stream (docs/messages-api.md §6), the
// way the app does it. On start and after `resync` the friend pages the
// queue to its head; then it holds one event stream and processes each
// `row` event like a queue row. It never polls the queue on a timer while
// the stream is up: a slow safety poll (one catch-up every 5 minutes) runs
// only while no stream can be established.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"os"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/api"
)

// timing is the receiver's clock: the documented values, shortened by tests.
type timing struct {
	tick        time.Duration   // how often jobs run while waiting for events
	backoff     []time.Duration // reconnect delays (wire §6 client rule 6)
	stableAfter time.Duration   // a stream up this long resets the backoff
	idle        time.Duration   // no byte for this long: the stream is dead
	fallback    time.Duration   // without a stream, one catch-up this often
	revokedWait time.Duration   // `revoked` while the queue still answers
	heartbeat   time.Duration   // how often the heartbeat file is written
	catchUpMax  time.Duration   // the longest wait between failing catch-ups
	quickEnd    time.Duration   // rollover or resync sooner than this after a connect: back off
}

var defaultTiming = timing{
	tick:        250 * time.Millisecond,
	backoff:     []time.Duration{500 * time.Millisecond, time.Second, 2 * time.Second, 5 * time.Second, 15 * time.Second, 30 * time.Second},
	stableAfter: 60 * time.Second,
	idle:        60 * time.Second,
	fallback:    5 * time.Minute,
	revokedWait: 5 * time.Minute,
	heartbeat:   time.Minute,
	catchUpMax:  time.Minute,
	quickEnd:    10 * time.Second,
}

// errHalted: the friend stopped after the server's queue fell behind its
// cursor (a database restore). It stays stopped across restarts, making no
// requests, until an operator runs new-device (State.Halted).
var errHalted = errors.New("halted: the server's queue is behind this bot's cursor (a database restore?); run launchagent.sh new-device")

// errReplaced: a newer stream for this device opened somewhere else, so
// another instance of the bot runs with this state. The process exits.
var errReplaced = errors.New("replaced: another instance holds this device's event stream")

// errRowLater is a row that failed for now (a network error, a 5xx); it
// and the rows after it come again.
type errRowLater struct{ err error }

func (e errRowLater) Error() string { return "row: " + e.err.Error() }
func (e errRowLater) Unwrap() error { return e.err }

// streamConn is one GET /v1/events. Its reader goroutine sends each event
// on events and closes it at the end, after setting err.
type streamConn struct {
	events chan api.Event
	err    error
	cancel context.CancelFunc
	upAt   time.Time // the first event arrived (zero: not up yet)
}

// receiver is the friend's receiving state.
type receiver struct {
	sc             *streamConn
	needCatchUp    bool
	catchUpAt      time.Time
	catchUpWait    time.Duration
	connectAt      time.Time
	everUp         bool
	fails          int       // stream failures since the last stable stream
	lastSync       time.Time // the queue was last known read: a catch-up or a stream event
	fallbackAt     time.Time
	acked          int64 // the last acknowledgement the server answered
	connectedSince time.Time
	lastRow        time.Time
	lastErr        string
	lastErrAt      time.Time
	lastLogged     string
	lastLoggedAt   time.Time
	// halted: the server's queue is behind the cursor (a database restore);
	// State.Halted keeps it across restarts (errHalted).
	halted bool
	state  string
}

// streamHTTP has no overall timeout: a stream lasts up to 14 minutes, and
// the idle watchdog ends a silent one.
var streamHTTP = &http.Client{}

// serve receives until ctx ends, the session ends (an error with code
// session_invalid) or another instance takes over (errReplaced).
func (f *Friend) serve(ctx context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	r := &f.rx
	// acked starts at 0: an acknowledgement lost before a restart goes
	// again before the first connect.
	*r = receiver{needCatchUp: true, catchUpWait: time.Second, state: "catching up",
		lastErr: r.lastErr, lastErrAt: r.lastErrAt, lastRow: r.lastRow}
	defer f.endStream()
	lastTopUp := time.Now()
	for ctx.Err() == nil {
		if r.halted {
			return errHalted
		}
		if fatal.isStopping() {
			f.endStream()
			return f.park(ctx)
		}
		now := time.Now()
		if r.needCatchUp && !now.Before(r.catchUpAt) {
			r.state = "catching up"
			if done, err := f.pageToHead(ctx); err != nil {
				if dead(ctx, err) {
					return err
				}
				f.failed("queue", err)
				r.catchUpAt = now.Add(r.catchUpWait)
				r.catchUpWait = min(r.catchUpWait*2, f.tm.catchUpMax)
			} else if done {
				r.needCatchUp, r.catchUpWait, r.lastSync = false, time.Second, time.Now()
			}
		}
		if !r.needCatchUp && r.sc == nil && !now.Before(r.connectAt) {
			if err := f.ackPending(ctx); dead(ctx, err) {
				return err
			}
			r.sc = f.openStream(ctx, f.st.LastQ)
			if r.connectedSince.IsZero() {
				r.state = "connecting"
			}
		}
		// The safety poll: only while no stream is up.
		if !r.needCatchUp && (r.sc == nil || r.sc.upAt.IsZero()) &&
			now.Sub(r.lastSync) >= f.tm.fallback && !now.Before(r.fallbackAt) {
			r.state = "fallback poll"
			f.logf("no event stream for %s: reading the queue (fallback)", now.Sub(r.lastSync).Round(time.Second))
			if done, err := f.pageToHead(ctx); err != nil {
				if dead(ctx, err) {
					return err
				}
				f.failed("queue", err)
				r.fallbackAt = now.Add(f.tm.fallback)
			} else {
				r.lastSync = time.Now()
				if !done {
					// A long backlog: read the rest before the next connect.
					r.needCatchUp, r.catchUpAt = true, time.Now()
					f.endStream()
				}
			}
		}
		if err := f.wait(ctx); err != nil {
			return err
		}
		f.runJobs(ctx)
		if f.cfg.Review != nil && f.observe == nil {
			f.reviewTick(ctx)
		}
		if f.team != nil && f.observe == nil {
			if err := f.team.tick(ctx, f); dead(ctx, err) {
				return err
			}
		}
		if time.Since(lastTopUp) > 6*time.Hour {
			lastTopUp = time.Now()
			if err := f.topUp(ctx); err != nil {
				f.logf("%v", err)
			}
			f.pruneReplay()
		}
		f.beat(false)
	}
	return nil
}

// dead reports whether err ends serve: the session ended, or ctx did.
func dead(ctx context.Context, err error) bool {
	return err != nil && (ctx.Err() != nil || api.Code(err) == "session_invalid")
}

// wait takes the events that arrive within one tick.
func (f *Friend) wait(ctx context.Context) error {
	r := &f.rx
	if r.sc == nil {
		f.mu.Unlock()
		sleep(ctx, f.tm.tick)
		f.mu.Lock()
		return nil
	}
	t := time.NewTimer(f.tm.tick)
	defer t.Stop()
	events := r.sc.events
	f.mu.Unlock() // workers may take the state while the loop waits
	var ev api.Event
	var ok, got bool
	select {
	case <-ctx.Done():
	case <-t.C:
	case ev, ok = <-events:
		got = true
	}
	f.mu.Lock()
	if !got {
		return nil
	}
	if !ok {
		return f.streamEnded(ctx)
	}
	return f.onEvent(ctx, ev)
}

// openStream connects in the background, from the cursor after.
func (f *Friend) openStream(ctx context.Context, after int64) *streamConn {
	sctx, cancel := context.WithCancel(ctx)
	sc := &streamConn{events: make(chan api.Event, 64), cancel: cancel}
	idle := f.tm.idle
	req, reqErr := f.c.EventsRequest(sctx, after)
	go func() {
		defer close(sc.events)
		if reqErr != nil {
			sc.err = reqErr
			return
		}
		// No byte for idle, from the connect on: the stream is dead (client
		// rule 6). The watchdog is off while an event waits to be taken.
		watch := time.AfterFunc(idle, cancel)
		s, err := f.c.OpenEvents(streamHTTP, req)
		if err != nil {
			watch.Stop()
			sc.err = err
			return
		}
		defer s.Close()
		for {
			watch.Reset(idle)
			ev, err := s.Next()
			watch.Stop()
			if err != nil {
				if sctx.Err() != nil && ctx.Err() == nil {
					err = fmt.Errorf("no data for %s", idle)
				}
				sc.err = err
				return
			}
			select {
			case sc.events <- ev:
			case <-sctx.Done():
				sc.err = sctx.Err()
				return
			}
		}
	}()
	return sc
}

// endStream drops the stream; its reader stops on its own.
func (f *Friend) endStream() {
	r := &f.rx
	if r.sc == nil {
		return
	}
	r.sc.cancel()
	if !r.sc.upAt.IsZero() && time.Since(r.sc.upAt) >= f.tm.stableAfter {
		r.fails = 0
	}
	r.sc = nil
}

// retry schedules the next connect after a failure (client rule 6).
func (f *Friend) retry(at time.Duration) {
	r := &f.rx
	d := f.backoff(r.fails)
	r.fails++
	r.connectAt = time.Now().Add(max(d, at))
	r.state, r.connectedSince = "reconnecting", time.Time{}
}

// backoff is the n-th reconnect delay, ±20 % random jitter.
func (f *Friend) backoff(n int) time.Duration {
	b := f.tm.backoff
	d := b[min(n, len(b)-1)]
	return time.Duration(float64(d) * (0.8 + 0.4*rand.Float64()))
}

// onEvent handles one event and any rows already waiting behind it.
func (f *Friend) onEvent(ctx context.Context, ev api.Event) error {
	r := &f.rx
	if r.sc == nil {
		return nil // the stream was dropped while the events before this one were handled
	}
	now := time.Now()
	r.lastSync = now
	if r.sc.upAt.IsZero() {
		r.sc.upAt = now
		if r.connectedSince.IsZero() {
			r.connectedSince = now
		}
		if !r.everUp || r.fails > 0 {
			f.logf("event stream connected")
			r.lastLogged = ""
		}
		r.everUp, r.state = true, "connected"
	}
	// A stream that ends with rollover or resync within seconds of its
	// connect is a loop on the server's side: back off, never hammer.
	quick := now.Sub(r.sc.upAt) < f.tm.quickEnd
	if now.Sub(r.sc.upAt) >= f.tm.stableAfter {
		r.fails = 0
	}
	switch ev.Name {
	case "meta":
		var m struct {
			ExpiredThrough int64 `json:"expired_through"`
		}
		if json.Unmarshal(ev.Data, &m) == nil {
			f.skipExpired(m.ExpiredThrough)
		}
	case "row":
		rows, next := f.gatherRows(ev)
		err := f.take(ctx, rows)
		if dead(ctx, err) {
			return err
		}
		var later errRowLater
		if errors.As(err, &later) {
			// The stream already sent the rows after this one: drop it and
			// connect again from the last processed row.
			f.failed("stream", err)
			f.endStream()
			f.retry(0)
			return nil
		}
		if err != nil {
			f.failed("ack", err) // it goes again with the next batch
		}
		if next != nil {
			return f.onEvent(ctx, *next)
		}
	case "rollover":
		// The server closes at 14 minutes or on a deploy: again at once.
		// Still "connected" for the heartbeat: nothing was missed.
		f.endStream()
		r.connectAt = time.Now()
		if quick {
			f.retry(0)
		}
	case "resync":
		// The stream fell behind: page the queue to head, then connect.
		f.logf("event stream: resync; reading the queue to its head")
		f.endStream()
		r.needCatchUp, r.catchUpAt, r.connectAt, r.connectedSince = true, time.Now(), time.Time{}, time.Time{}
		if quick {
			f.retry(0)
		}
	case "replaced":
		f.endStream()
		return errReplaced
	case "revoked":
		// Never back on the stream with this session. The catch-up's queue
		// request tells: 401 signs in again (run); an answer means the
		// queue still works, so the stream is tried again later.
		f.logf("event stream: revoked")
		f.endStream()
		r.needCatchUp, r.catchUpAt, r.connectAt, r.connectedSince = true, time.Now(), time.Now().Add(f.tm.revokedWait), time.Time{}
		r.lastErr, r.lastErrAt = "event stream: revoked", time.Now()
	}
	// typing, read, settings, history, profile, heartbeats: nothing to do.
	return nil
}

// gatherRows takes the row events already waiting behind ev, so one
// acknowledgement covers them. A waiting event that is not a row comes
// back as next.
func (f *Friend) gatherRows(ev api.Event) (rows []api.Row, next *api.Event) {
	add := func(ev api.Event) {
		var row api.Row
		if err := json.Unmarshal(ev.Data, &row); err != nil || row.Q <= 0 {
			f.logf("event stream: unreadable row %q", ev.ID)
			return
		}
		rows = append(rows, row)
	}
	add(ev)
	for len(rows) < 200 {
		select {
		case more, ok := <-f.rx.sc.events:
			if !ok {
				return rows, nil // the end shows on the next wait
			}
			if more.Name != "row" {
				return rows, &more
			}
			add(more)
		default:
			return rows, nil
		}
	}
	return rows, nil
}

// streamEnded handles a stream that closed without a closing event.
func (f *Friend) streamEnded(ctx context.Context) error {
	r := &f.rx
	err := r.sc.err
	f.endStream()
	if ctx.Err() != nil {
		return nil
	}
	if api.Code(err) == "session_invalid" {
		return err
	}
	if api.Code(err) == "ack_ahead" {
		f.halt(err)
		return nil
	}
	var e *api.Error
	var wait time.Duration
	if errors.As(err, &e) {
		wait = e.RetryAfter
	}
	if err == nil || errors.Is(err, io.EOF) {
		err = errors.New("closed by the server")
	}
	f.failed("stream", err)
	f.retry(wait)
	return nil
}

// failed records an error for the heartbeat and logs it, the same error
// at most every 10 minutes.
func (f *Friend) failed(what string, err error) {
	r := &f.rx
	msg := what + ": " + err.Error()
	if len(msg) > 300 {
		msg = msg[:300]
	}
	r.lastErr, r.lastErrAt = msg, time.Now()
	if msg != r.lastLogged || time.Since(r.lastLoggedAt) >= 10*time.Minute {
		f.logf("%s", msg)
		r.lastLogged, r.lastLoggedAt = msg, time.Now()
	}
}

// catchUpPages is how many queue pages one pageToHead reads before it
// lets jobs and the heartbeat run.
const catchUpPages = 5

// pageToHead pages the queue towards its head (client rule 3), at most
// catchUpPages pages; done reports that it reached the head.
func (f *Friend) pageToHead(ctx context.Context) (done bool, err error) {
	for range catchUpPages {
		before := f.st.LastQ
		page, err := f.page(ctx)
		if err != nil {
			return false, err
		}
		if len(page.Rows) == 0 || f.st.LastQ >= page.Head {
			return true, nil
		}
		if f.st.LastQ == before {
			return false, fmt.Errorf("queue: no progress past row %d", before)
		}
		f.beat(false)
	}
	return false, nil
}

// poll reads one page of the queue, processes it and acknowledges.
func (f *Friend) poll(ctx context.Context) error {
	_, err := f.page(ctx)
	return err
}

func (f *Friend) page(ctx context.Context) (*api.Page, error) {
	page, err := f.c.Queue(ctx, f.st.LastQ)
	if err != nil {
		return nil, err
	}
	f.skipExpired(page.ExpiredThrough)
	return page, f.take(ctx, page.Rows)
}

// skipExpired moves the cursor past rows the server expired (wire §6
// rule 3), saved before anything acknowledges it.
func (f *Friend) skipExpired(through int64) {
	if through <= f.st.LastQ {
		return
	}
	before := f.st.LastQ
	f.st.LastQ = through
	if err := f.st.save(); err != nil {
		f.st.LastQ = before
		f.saveFailed(err)
	}
}

// saveFailed ends the process: what the friend did is ahead of its saved
// state (cursor, replay records, jobs), and only a restart from the disk
// can't answer a message twice. The LaunchAgent restarts it (exit 1).
var saveFailed = exitOnSaveFailure

func (f *Friend) saveFailed(err error) { saveFailed(f, err) }

// take processes rows in order, skipping any already processed, saves the
// cursor and acknowledges through it (wire §6 rule 1). It stops at a row
// that failed for now and returns errRowLater; the rows before it count.
func (f *Friend) take(ctx context.Context, rows []api.Row) error {
	done := f.st.LastQ
	var stop error
	for _, row := range rows {
		if row.Q <= done {
			continue // a repeated q
		}
		if fatal.isStopping() {
			break // another friend's save failed: the process stops
		}
		if err := f.process(ctx, row); err != nil {
			var later errRowLater
			if errors.As(err, &later) {
				stop = later // a team row whose work could not be saved, or must come again
				break
			}
			if api.Transient(err) || errors.Is(err, context.Canceled) || api.Code(err) == "session_invalid" {
				stop = errRowLater{err}
				break
			}
			var s errSkip
			if !errors.As(err, &s) {
				f.logf("row %d (%s): %v", row.Q, row.Kind, err)
			} else {
				f.logf("row %d: %s", row.Q, s.why)
			}
		}
		done = row.Q
		f.rx.lastRow = time.Now()
		f.beat(false)
		if f.seenRow != nil {
			f.seenRow(row)
		}
	}
	if done > f.st.LastQ {
		before := f.st.LastQ
		f.st.LastQ = done
		if err := f.st.save(); err != nil {
			// Never acknowledge past the saved cursor.
			f.st.LastQ = before
			f.saveFailed(err)
			return errRowLater{fmt.Errorf("save: %w", err)}
		}
		if f.gate != nil {
			f.saved = append(f.saved, savedQ{prev: before, q: done, at: time.Now()})
		}
	}
	if err := f.ackPending(ctx); err != nil && stop == nil {
		stop = err
	}
	return stop
}

// halt stops receiving after the server's queue fell behind the cursor:
// a database restore. The bot does not recover by itself; an operator
// moves it to a new device (docs/app-review-guide.md).
func (f *Friend) halt(err error) {
	f.rx.halted = true
	f.st.Halted = "ack_ahead at row " + fmt.Sprint(f.st.LastQ)
	if serr := f.st.save(); serr != nil {
		f.saveFailed(serr)
	}
	f.failed("queue", fmt.Errorf("%w: the server's queue is behind row %d (a database restore?); "+
		"stopped; run launchagent.sh new-device (docs/app-review-guide.md)", err, f.st.LastQ))
}

// ackPending acknowledges through the cursor if the server has not
// answered an acknowledgement that far (a lost answer goes again).
func (f *Friend) ackPending(ctx context.Context) error {
	through := f.ackable(time.Now())
	if through <= f.rx.acked {
		return nil
	}
	if err := f.c.Ack(ctx, through); err != nil {
		if api.Code(err) == "ack_ahead" {
			f.halt(err)
		}
		return err
	}
	f.rx.acked = through
	return nil
}

// savedQ is one cursor save: the cursor before and after it, and when
// (team mode's replica gate).
type savedQ struct {
	prev, q int64
	at      time.Time
}

// ackable is how far the friend may acknowledge now: the saved cursor, or
// with the replica gate (team mode, §8.2), the cursor before the oldest
// save the replica does not hold yet. At start the whole saved cursor
// waits for the replica too (team.go, newTeamFriend).
func (f *Friend) ackable(now time.Time) int64 {
	if f.gate == nil {
		return f.st.LastQ
	}
	conf := f.gate.Confirmed()
	for len(f.saved) > 0 && !f.saved[0].at.After(conf) {
		f.saved = f.saved[1:]
	}
	if len(f.saved) == 0 {
		return f.st.LastQ
	}
	return f.saved[0].prev
}

// Heartbeat: <state dir>/<name>.heartbeat.json, rewritten every minute so
// the lead can tell the bot is alive (launchagent.sh health). It holds no
// message content, keys, codes or tokens.
type heartbeatFile struct {
	Updated          time.Time  `json:"updated"`
	PID              int        `json:"pid"`
	State            string     `json:"state"`
	ConnectedSince   *time.Time `json:"connected_since"`
	LastRowAt        *time.Time `json:"last_row_at"`
	LastError        string     `json:"last_error"`
	LastErrorAt      *time.Time `json:"last_error_at"`
	RequestsLastHour int64      `json:"requests_last_hour"`
}

func timeOrNil(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

// nap sleeps for d, keeping the heartbeat fresh.
func (f *Friend) nap(ctx context.Context, d time.Duration) {
	end := time.Now().Add(d)
	for ctx.Err() == nil && time.Now().Before(end) {
		f.mu.Unlock()
		sleep(ctx, min(time.Until(end), f.tm.heartbeat))
		f.mu.Lock()
		f.beat(false)
	}
}

// beat writes the heartbeat when it is due, or now with force.
func (f *Friend) beat(force bool) {
	if f.heartbeatPath == "" || (!force && time.Since(f.beatAt) < f.tm.heartbeat) {
		return
	}
	f.beatAt = time.Now()
	n := f.c.Requests.Load()
	f.beatCounts = append(f.beatCounts, beatCount{f.beatAt, n})
	for len(f.beatCounts) > 1 && f.beatAt.Sub(f.beatCounts[0].at) > time.Hour {
		f.beatCounts = f.beatCounts[1:]
	}
	r := &f.rx
	hb := heartbeatFile{Updated: f.beatAt.UTC(), PID: os.Getpid(), State: r.state,
		ConnectedSince: timeOrNil(r.connectedSince), LastRowAt: timeOrNil(r.lastRow),
		LastError: r.lastErr, LastErrorAt: timeOrNil(r.lastErrAt), RequestsLastHour: n - f.beatCounts[0].n}
	b, _ := json.MarshalIndent(hb, "", "  ")
	tmp := f.heartbeatPath + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o644); err != nil {
		return
	}
	os.Rename(tmp, f.heartbeatPath)
}

type beatCount struct {
	at time.Time
	n  int64
}

// heartbeatPathFor is the heartbeat file next to a state file.
func heartbeatPathFor(statePath string) string {
	return strings.TrimSuffix(statePath, ".json") + ".heartbeat.json"
}
