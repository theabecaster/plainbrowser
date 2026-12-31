package httpx

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ProtocolVersion is the one protocol version this server speaks (wire §3).
const ProtocolVersion = 1

// DefaultBodyLimit is the request size limit of every endpoint the wire
// spec does not list (wire §3): 64 KiB.
const DefaultBodyLimit = 64 << 10

type ctxKey int

const stateKey ctxKey = 1

// reqState is one request's log record, filled as the request runs.
type reqState struct {
	id   string
	code string // wire error code, "" on success
	// expected: the answer is a 5xx by design (Error.Expected).
	expected bool
	quiet    bool
	cause    error // the Go error behind a 500, logged without request data
	addr     netip.Addr
}

func stateOf(r *http.Request) *reqState {
	st, _ := r.Context().Value(stateKey).(*reqState)
	return st
}

// RequestID returns the request's random id.
func RequestID(r *http.Request) string {
	if st := stateOf(r); st != nil {
		return st.id
	}
	return ""
}

// ClientAddr returns the caller's address: X-Real-IP when the edge is
// trusted (auth §11), else the connection's peer. Never a client-set header.
func ClientAddr(r *http.Request) netip.Addr {
	if st := stateOf(r); st != nil {
		return st.addr
	}
	return netip.Addr{}
}

// SetErrorCode records a wire error code for the request log when a handler
// writes its own error body.
func SetErrorCode(r *http.Request, code string) {
	if st := stateOf(r); st != nil {
		st.code = code
	}
}

// Quiet leaves the request out of the log when it succeeds: for a route whose
// single requests would tell when and how fast someone sends.
func Quiet(r *http.Request) {
	if st := stateOf(r); st != nil {
		st.quiet = true
	}
}

func newRequestID() string {
	var b [12]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// statusWriter records the status and passes Flush through for streams.
type statusWriter struct {
	http.ResponseWriter
	status int
}

func (s *statusWriter) WriteHeader(code int) {
	if s.status == 0 {
		s.status = code
	}
	s.ResponseWriter.WriteHeader(code)
}

func (s *statusWriter) Write(b []byte) (int, error) {
	if s.status == 0 {
		s.status = http.StatusOK
	}
	return s.ResponseWriter.Write(b)
}

// Unwrap lets http.ResponseController reach Flush and deadlines.
func (s *statusWriter) Unwrap() http.ResponseWriter { return s.ResponseWriter }

// Stats counts API answers for the readiness check "errors" (operations
// 9.2): over 5 % of at least 100 requests in the last 10 minutes were 5xx.
type Stats struct {
	mu sync.Mutex
	// One bucket per clock minute. Eleven of them cover at least the last
	// ten minutes whatever the second, so no error leaves the window early.
	buckets [11]statBucket
}

type statBucket struct {
	minute int64
	total  int
	failed int
}

// Record counts one answer. The middleware leaves out an expected 5xx
// (Error.Expected): as a request it would hide real failures among many.
func (s *Stats) Record(now time.Time, status int) {
	m := now.Unix() / 60
	s.mu.Lock()
	b := &s.buckets[m%int64(len(s.buckets))]
	if b.minute != m {
		*b = statBucket{minute: m}
	}
	b.total++
	if status >= 500 {
		b.failed++
	}
	s.mu.Unlock()
}

// Last10Min returns the request and 5xx counts of the last 10 minutes (the
// current clock minute and the ten before it).
func (s *Stats) Last10Min(now time.Time) (total, failed int) {
	m := now.Unix() / 60
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, b := range s.buckets {
		if m-b.minute < int64(len(s.buckets)) && b.minute <= m {
			total += b.total
			failed += b.failed
		}
	}
	return total, failed
}

// Middleware is the outermost wrapper of the API: request id, panic
// recovery and one structured log line per request (operations 9.4): time,
// route template, status, duration, request id, error code. It logs no
// path, query, header, body, token, id or address.
type Middleware struct {
	Log        *slog.Logger
	Now        func() time.Time
	Stats      *Stats
	TrustProxy bool
	// TrustCloudflare reads CF-Connecting-IP, but only when the peer the
	// edge saw is in Cloudflare's published ranges (the plainbrowser.com
	// Worker in front of the web host). A request from anywhere else keeps
	// its own address, whatever header it sends.
	TrustCloudflare bool
}

// Wrap returns next wrapped.
func (m *Middleware) Wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := m.Now()
		st := &reqState{id: newRequestID(), addr: m.addr(r)}
		r = r.WithContext(context.WithValue(r.Context(), stateKey, st))
		sw := &statusWriter{ResponseWriter: w}
		sw.Header().Set("Plain-Request-Id", st.id)
		defer func() {
			p := recover()
			recovered := p
			if p != nil && p != http.ErrAbortHandler {
				st.code = "internal"
				st.expected = false
				if sw.status == 0 {
					WriteError(sw, r, ErrInternal)
					p = nil
				} else {
					// Headers are out: the answer cannot become a 500. Count
					// it as one and abort the connection or stream below, so
					// the client never takes a cut-off body for a whole one.
					sw.status = http.StatusInternalServerError
				}
				// The panic value may hold request data: log its type only.
				m.Log.LogAttrs(r.Context(), slog.LevelError, "panic",
					slog.String("request_id", st.id), slog.String("route", route(r)),
					slog.String("kind", typeName(recovered)))
			}
			status := sw.status
			if status == 0 {
				status = http.StatusOK
			}
			end := m.Now()
			if m.Stats != nil && !st.expected {
				m.Stats.Record(end, status)
			}
			if st.quiet && status < 300 && p == nil {
				return
			}
			level := slog.LevelInfo
			if status >= 500 && !st.expected {
				level = slog.LevelError
			}
			attrs := []slog.Attr{
				slog.String("request_id", st.id),
				slog.String("method", r.Method),
				slog.String("route", route(r)),
				slog.Int("status", status),
				slog.Int64("duration_ms", end.Sub(start).Milliseconds()),
			}
			if st.code != "" {
				attrs = append(attrs, slog.String("error", st.code))
			}
			if st.cause != nil {
				attrs = append(attrs, slog.String("cause", typeName(st.cause)))
			}
			m.Log.LogAttrs(r.Context(), level, "request", attrs...)
			if p != nil {
				panic(http.ErrAbortHandler)
			}
		}()
		next.ServeHTTP(sw, r)
	})
}

// route is the matched route template, never the raw path.
func route(r *http.Request) string {
	if r.Pattern != "" {
		if i := strings.IndexByte(r.Pattern, ' '); i >= 0 {
			return r.Pattern[i+1:]
		}
		return r.Pattern
	}
	return "unmatched"
}

func typeName(v any) string {
	type classer interface{ LogClass() string }
	if c, ok := v.(classer); ok {
		return c.LogClass()
	}
	if err, ok := v.(error); ok {
		// A Postgres error's SQLSTATE holds no request data.
		var pg interface{ SQLState() string }
		if errors.As(err, &pg) {
			return "sqlstate:" + pg.SQLState()
		}
		// Name the innermost error type of the chain.
		for {
			next := errors.Unwrap(err)
			if next == nil {
				break
			}
			err = next
		}
		v = err
	}
	return strings.TrimPrefix(typeOf(v), "*")
}

func (m *Middleware) addr(r *http.Request) netip.Addr {
	peer := m.peer(r)
	if m.TrustCloudflare && FromCloudflare(peer) {
		if a, err := netip.ParseAddr(strings.TrimSpace(r.Header.Get("CF-Connecting-IP"))); err == nil {
			return a.Unmap().WithZone("")
		}
	}
	return peer
}

// peer is the address the trusted edge saw (X-Real-IP behind Railway), or
// the connection's own.
func (m *Middleware) peer(r *http.Request) netip.Addr {
	if m.TrustProxy {
		if a, err := netip.ParseAddr(strings.TrimSpace(r.Header.Get("X-Real-IP"))); err == nil {
			return a.Unmap().WithZone("")
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	a, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Addr{}
	}
	return a.Unmap().WithZone("")
}

// Client is the parsed Plain-Client header: ios/<build>/<protocol>.
type Client struct {
	Platform string
	Build    int
	Protocol int
}

// ParseClient parses a Plain-Client value.
func ParseClient(v string) (Client, bool) {
	parts := strings.Split(v, "/")
	if len(parts) != 3 || len(v) > 64 {
		return Client{}, false
	}
	if parts[0] != "ios" && parts[0] != "android" {
		return Client{}, false
	}
	build, err1 := strconv.Atoi(parts[1])
	proto, err2 := strconv.Atoi(parts[2])
	if err1 != nil || err2 != nil || build < 0 || proto < 1 ||
		strconv.Itoa(build) != parts[1] || strconv.Itoa(proto) != parts[2] {
		return Client{}, false
	}
	return Client{Platform: parts[0], Build: build, Protocol: proto}, true
}

// RequireClient refuses a request without a well-formed Plain-Client header
// (400 malformed) or with an unsupported protocol (426 upgrade_required).
func RequireClient(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, ok := ParseClient(r.Header.Get("Plain-Client"))
		if !ok {
			WriteError(w, r, ErrMalformed)
			return
		}
		if c.Protocol != ProtocolVersion {
			WriteError(w, r, ErrUpgradeRequired)
			return
		}
		next.ServeHTTP(w, r)
	})
}

// NotFound and MethodNotAllowed answer unmatched routes with the wire body.
func NotFound(w http.ResponseWriter, r *http.Request) { WriteError(w, r, ErrNotFound) }
