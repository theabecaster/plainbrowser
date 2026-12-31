package devices

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
)

// StreamConfig holds the event stream's timings (wire §6, §15). The zero
// value means the spec's values; tests shorten them.
type StreamConfig struct {
	Heartbeat    time.Duration // after the last bytes written; 25 s
	Rollover     time.Duration // 14 min
	Recheck      time.Duration // queue, generation and session re-read; 30 s
	WriteTimeout time.Duration // one write to a client that does not read; 10 s
	MaxPending   int           // rows behind before resync; 256
	MaxStreams   int           // open streams in this process; 20000
}

func (c StreamConfig) withDefaults() StreamConfig {
	def := func(v *time.Duration, d time.Duration) {
		if *v <= 0 {
			*v = d
		}
	}
	def(&c.Heartbeat, 25*time.Second)
	def(&c.Rollover, 14*time.Minute)
	def(&c.Recheck, 30*time.Second)
	def(&c.WriteTimeout, 10*time.Second)
	if c.MaxPending <= 0 {
		c.MaxPending = streamBuffer
	}
	if c.MaxStreams <= 0 {
		c.MaxStreams = 20000
	}
	return c
}

// streamMeta is the meta event's data. Member order is the alphabetical
// one every other JSON answer has.
type streamMeta struct {
	ExpiredThrough int64           `json:"expired_through"`
	Generation     int64           `json:"generation"`
	Head           int64           `json:"head"`
	RetiredPrekeys []RetiredPrekey `json:"retired_prekeys"`
}

// sseWriter writes events to one client. Every write has its own deadline,
// so a client that stopped reading ends the stream instead of holding it.
type sseWriter struct {
	w       http.ResponseWriter
	rc      *http.ResponseController
	timeout time.Duration
	buf     bytes.Buffer
	last    time.Time // when bytes were last written
}

func (s *sseWriter) event(name, id string, data []byte) {
	s.buf.WriteString("event: ")
	s.buf.WriteString(name)
	s.buf.WriteByte('\n')
	if id != "" {
		s.buf.WriteString("id: ")
		s.buf.WriteString(id)
		s.buf.WriteByte('\n')
	}
	s.buf.WriteString("data: ")
	s.buf.Write(data)
	s.buf.WriteString("\n\n")
}

func (s *sseWriter) comment(text string) {
	s.buf.WriteString(": ")
	s.buf.WriteString(text)
	s.buf.WriteString("\n\n")
}

// flush sends what was buffered.
func (s *sseWriter) flush() error {
	if s.buf.Len() == 0 {
		return nil
	}
	_ = s.rc.SetWriteDeadline(time.Now().Add(s.timeout))
	_, err := s.w.Write(s.buf.Bytes())
	s.buf.Reset()
	if err != nil {
		return err
	}
	s.last = time.Now()
	err = s.rc.Flush()
	// The deadline is for this write only. Left armed, an idle HTTP/2
	// stream would be reset when it passes, before the next heartbeat.
	_ = s.rc.SetWriteDeadline(time.Time{})
	return err
}

// errStreamEnd ends a stream after its closing event was written.
var errStreamEnd = errors.New("stream: closed")

// parseCursor reads the stream's cursor: Last-Event-ID, else ?after=.
func parseCursor(r *http.Request) (int64, bool) {
	v := r.Header.Get("Last-Event-ID")
	if v == "" {
		v = r.URL.Query().Get("after")
	}
	if v == "" {
		return 0, true
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil || n < 0 || n > httpx.MaxSafeInt || strconv.FormatInt(n, 10) != v {
		return 0, false
	}
	return n, true
}

// streamState is what a stream re-reads on every wake-up and every 30 s.
type streamState struct {
	gen         int64
	live        bool // the session exists, is bound to this device, and the account is not banned
	queue       bool // the device still has a queue
	head        int64
	expired     int64
	retired     int64 // a fingerprint of the retired prekey list
	retiredLast int64
}

func (s *Service) streamState(ctx context.Context, sess *auth.Session, now time.Time) (st streamState, err error) {
	var gen, head, expired *int64
	err = s.Pool.QueryRow(ctx, `SELECT
			(SELECT stream_gen FROM devices WHERE device_id = $1 AND in_list AND signed_out_at IS NULL),
			EXISTS (SELECT 1 FROM sessions s JOIN accounts a ON a.id = s.account_id
				WHERE s.id = $2 AND s.device_id = $1 AND s.expires_at > $3 AND a.banned_at IS NULL AND a.state = 'active'),
			q.last_q, q.expired_through,
			(SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NOT NULL AND not_after > $4),
			(SELECT coalesce(max(not_before), 0) FROM prekeys WHERE device_id = $1 AND retired_at IS NOT NULL AND not_after > $4)
		FROM (SELECT 1) one LEFT JOIN device_queues q ON q.device_id = $1`,
		*sess.Device, sess.ID, now, now.Add(-retiredPrekeyLife).UnixMilli()).Scan(&gen, &st.live, &head, &expired, &st.retired, &st.retiredLast)
	if err != nil {
		return st, err
	}
	if gen != nil {
		st.gen = *gen
	} else {
		st.live = false
	}
	if head != nil && expired != nil {
		st.queue, st.head, st.expired = true, *head, *expired
	}
	return st, nil
}

// HandleEvents is GET /v1/events: the device's event stream (wire §6).
//
// The handler's goroutine is the stream's one goroutine: it reads the
// queue from Postgres and writes to the client. The hub only signals it.
func (s *Service) HandleEvents(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	cursor, ok := parseCursor(r)
	if !ok {
		return httpx.ErrMalformed
	}
	cfg := s.Stream.withDefaults()
	unavailable := func(after int) error {
		e := *httpx.ErrUnavailable
		e.RetryAfter = after
		return &e
	}
	if s.Hub == nil || s.Shutdown == nil {
		return unavailable(5)
	}
	select {
	case <-s.Shutdown.Done():
		return unavailable(1)
	default:
	}
	if !s.Hub.reserve(cfg.MaxStreams) {
		// The backoff hint for a full process: wait, then try again.
		return unavailable(15)
	}
	defer s.Hub.release()
	device := *sess.Device

	// The connect: a new generation, announced to every process.
	var gen int64
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `UPDATE devices SET stream_gen = stream_gen + 1
			WHERE device_id = $1 AND in_list AND signed_out_at IS NULL RETURNING stream_gen`, device).Scan(&gen)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrSessionInvalid
		}
		if err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, s.now()); err != nil {
			return err
		}
		// A refused connect must not close the stream the device holds: the
		// cursor is checked before the new generation commits. A cursor
		// above head names rows this server never numbered.
		var head int64
		err = tx.QueryRow(ctx, `SELECT last_q FROM device_queues WHERE device_id = $1`, device).Scan(&head)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrSessionInvalid
		}
		if err != nil {
			return err
		}
		if cursor > head {
			return errAckAhead
		}
		_, err = tx.Exec(ctx, `SELECT pg_notify($1, $2)`, chanStream, device.String()+":"+strconv.FormatInt(gen, 10))
		return err
	})
	if err != nil {
		return err
	}
	st := &stream{device: device, session: sess.ID, gen: gen, kick: make(chan struct{}, 1), events: make(chan streamEvent, streamBuffer),
		hints: make(chan streamEvent, hintBuffer)}
	// Registered before the first read, so no notification after that read
	// is missed.
	s.Hub.add(st)
	defer s.Hub.remove(st)

	rc := http.NewResponseController(w)
	// The server's read and write timeouts are for ordinary requests.
	_ = rc.SetReadDeadline(time.Time{})
	_ = rc.SetWriteDeadline(time.Time{})
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	out := &sseWriter{w: w, rc: rc, timeout: cfg.WriteTimeout, last: time.Now()}

	closeWith := func(name string, data any) error {
		raw, _ := json.Marshal(data)
		out.event(name, "", raw)
		_ = out.flush()
		return errStreamEnd
	}
	var sent *streamMeta // the last meta written
	var retired, retiredLast int64
	// sync re-reads the generation, the session and the queue, and writes
	// what is new.
	sync := func() error {
		now := s.now()
		state, err := s.streamState(ctx, sess, now)
		if err != nil {
			return err
		}
		if !state.live || !state.queue {
			return closeWith("revoked", struct{}{})
		}
		if state.gen > gen {
			return closeWith("replaced", map[string]int64{"generation": state.gen})
		}
		if st.overflow.Load() {
			return closeWith("resync", map[string]int64{"head": state.head})
		}
		if sent != nil && state.head <= cursor && state.expired == sent.ExpiredThrough &&
			state.retired == retired && state.retiredLast == retiredLast {
			return nil
		}
		// The fingerprint read before the page: if the list changes between
		// the two reads, the next re-read sees it differ and reads again.
		retired, retiredLast = state.retired, state.retiredLast
		page, ok, err := s.ReadQueue(ctx, device, cursor, int64(cfg.MaxPending)+1, 0)
		if err != nil {
			return err
		}
		if !ok {
			return closeWith("revoked", struct{}{})
		}
		meta := streamMeta{ExpiredThrough: page.ExpiredThrough, Generation: gen, Head: page.Head, RetiredPrekeys: page.RetiredPrekeys}
		if sent == nil || metaChanged(sent, &meta) {
			raw, _ := json.Marshal(meta)
			out.event("meta", "", raw)
		}
		sent = &meta
		if len(page.Rows) > cfg.MaxPending {
			if err := out.flush(); err != nil {
				return err
			}
			return closeWith("resync", map[string]int64{"head": page.Head})
		}
		for _, row := range page.Rows {
			var q struct {
				Q int64 `json:"q"`
			}
			if err := json.Unmarshal(row, &q); err != nil {
				return err
			}
			out.event("row", strconv.FormatInt(q.Q, 10), row)
			cursor = q.Q
		}
		return out.flush()
	}

	// From here the headers are out: on any error the stream just ends,
	// and the client reconnects with its backoff (wire §6 client rule 6).
	if err := sync(); err != nil {
		return nil
	}
	rollover := time.NewTimer(cfg.Rollover)
	defer rollover.Stop()
	recheck := time.NewTicker(cfg.Recheck)
	defer recheck.Stop()
	beat := time.NewTimer(cfg.Heartbeat)
	defer beat.Stop()
	for {
		// The heartbeat comes 25 s after the last bytes written.
		if !beat.Stop() {
			select {
			case <-beat.C:
			default:
			}
		}
		beat.Reset(time.Until(out.last.Add(cfg.Heartbeat)))
		select {
		case <-ctx.Done():
			return nil
		case <-s.Shutdown.Done():
			// A deploy: the client reconnects at once, to the new process.
			_ = closeWith("rollover", struct{}{})
			return nil
		case <-rollover.C:
			_ = closeWith("rollover", struct{}{})
			return nil
		case <-beat.C:
			out.comment("hb")
			if err := out.flush(); err != nil {
				return nil
			}
		case <-recheck.C:
			if err := sync(); err != nil {
				return nil
			}
		case <-st.kick:
			if err := sync(); err != nil {
				return nil
			}
		case ev := <-st.hints:
			out.event(ev.name, "", ev.data)
			if err := out.flush(); err != nil {
				return nil
			}
		case ev := <-st.events:
			out.event(ev.name, "", ev.data)
			// Whatever else is waiting goes out in the same write.
			for more := true; more; {
				select {
				case ev := <-st.events:
					out.event(ev.name, "", ev.data)
				default:
					more = false
				}
			}
			if err := out.flush(); err != nil {
				return nil
			}
		}
	}
}

// metaChanged reports whether a meta event would tell the client anything
// the last one did not, other than a new head (rows carry that).
func metaChanged(a, b *streamMeta) bool {
	if a.ExpiredThrough != b.ExpiredThrough || len(a.RetiredPrekeys) != len(b.RetiredPrekeys) {
		return true
	}
	for i := range a.RetiredPrekeys {
		if !bytes.Equal(a.RetiredPrekeys[i].PrekeyID, b.RetiredPrekeys[i].PrekeyID) || a.RetiredPrekeys[i].Watermark != b.RetiredPrekeys[i].Watermark {
			return true
		}
	}
	return false
}
