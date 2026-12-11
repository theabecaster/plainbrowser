// Package apnstest is an in-memory apns.Sender for tests. It never touches
// the network.
package apnstest

import (
	"context"
	"fmt"
	"sync"
	"time"

	"plainbrowser.com/server/internal/apns"
)

// Sent is one push the fake accepted.
type Sent struct {
	Env apns.Environment
	N   apns.Notification
	At  time.Time
}

// Fake records pushes and answers them. Safe for concurrent use.
type Fake struct {
	now func() time.Time

	mu      sync.Mutex
	sent    []Sent
	count   int
	respond func(i int, env apns.Environment, n apns.Notification) (apns.Result, error)
}

var _ apns.Sender = (*Fake)(nil)

// New returns a Fake that stamps sends with now (nil: time.Now).
func New(now func() time.Time) *Fake {
	if now == nil {
		now = time.Now
	}
	return &Fake{now: now}
}

// SetRespond sets the function that decides each answer; nil means 200 for
// everything. It receives the 1-based ordinal of the send. Returning a
// non-nil error simulates "no HTTP answer". It runs without the fake's
// lock, so it may call Sent.
func (f *Fake) SetRespond(fn func(i int, env apns.Environment, n apns.Notification) (apns.Result, error)) {
	f.mu.Lock()
	f.respond = fn
	f.mu.Unlock()
}

// Send implements apns.Sender. It applies apns.Validate first and refuses a
// cancelled ctx, like the real client; neither is recorded.
func (f *Fake) Send(ctx context.Context, env apns.Environment, n apns.Notification) (apns.Result, error) {
	if err := apns.Validate(env, n); err != nil {
		return apns.Result{}, err
	}
	if err := ctx.Err(); err != nil {
		return apns.Result{}, fmt.Errorf("apns: Post: %w", err)
	}
	n.Payload = append([]byte(nil), n.Payload...)
	f.mu.Lock()
	f.count++
	i := f.count
	f.sent = append(f.sent, Sent{Env: env, N: n, At: f.now()})
	respond := f.respond
	f.mu.Unlock()

	if respond != nil {
		return respond(i, env, n)
	}
	id := n.ID
	if id == "" {
		id = fmt.Sprintf("00000000-0000-4000-8000-%012x", i)
	}
	return apns.Result{Status: 200, ApnsID: id}, nil
}

// Sent returns a copy of the accepted pushes, in send order.
func (f *Fake) Sent() []Sent {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]Sent, len(f.sent))
	for i, s := range f.sent {
		s.N.Payload = append([]byte(nil), s.N.Payload...)
		out[i] = s
	}
	return out
}

// Reset forgets every recorded push and restarts the ordinals at 1. It
// keeps the Respond function.
func (f *Fake) Reset() {
	f.mu.Lock()
	f.sent = nil
	f.count = 0
	f.mu.Unlock()
}
