// Package apnstest is an in-memory apns.Sender for tests. It never touches
// the network.
package apnstest

import (
	"context"
	"fmt"
	"sort"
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

	ops         []ChannelOp
	chanCount   int
	chanSeq     int
	chanRespond func(i int, op ChannelOp) (apns.Result, error)
	allOps      []ChannelOp // successful creates and deletes, kept across Reset

	// Extra are channels APNs holds that the fake never created (orphans),
	// listed by ListChannels until deleted. Set before use; guarded by mu.
	Extra map[apns.Environment][]string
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

// Reset forgets every recorded push and channel request and restarts the
// ordinals at 1. It keeps the Respond functions and the channel id counter.
func (f *Fake) Reset() {
	f.mu.Lock()
	f.sent = nil
	f.count = 0
	f.ops = nil
	f.chanCount = 0
	f.mu.Unlock()
}

// ChannelOp is one channel request the fake accepted: "create", "delete" or
// "broadcast".
type ChannelOp struct {
	Kind    string
	Env     apns.Environment
	Bundle  string
	Channel string         // the channel created, deleted or sent on
	Policy  int            // create: the storage policy
	B       apns.Broadcast // broadcast: the push
	At      time.Time
}

var _ apns.Broadcaster = (*Fake)(nil)

// SetChannelRespond sets the function that answers channel requests; nil means
// success (201 with a new channel id, 204, 200). It receives the 1-based
// ordinal among channel requests. A non-zero Status other than the success code
// is returned as is (create then returns no id).
func (f *Fake) SetChannelRespond(fn func(i int, op ChannelOp) (apns.Result, error)) {
	f.mu.Lock()
	f.chanRespond = fn
	f.mu.Unlock()
}

func (f *Fake) channelOp(ctx context.Context, op ChannelOp, ok int) (apns.Result, error) {
	if err := ctx.Err(); err != nil {
		return apns.Result{}, fmt.Errorf("apns: Post: %w", err)
	}
	op.B.Payload = append([]byte(nil), op.B.Payload...)
	f.mu.Lock()
	f.chanCount++
	i := f.chanCount
	op.At = f.now()
	f.ops = append(f.ops, op)
	respond := f.chanRespond
	f.mu.Unlock()
	res, err := apns.Result{Status: ok, ApnsID: fmt.Sprintf("00000000-0000-4000-9000-%012x", i)}, error(nil)
	if respond != nil {
		res, err = respond(i, op)
	}
	if err == nil && res.Status == ok && (op.Kind == "create" || op.Kind == "delete") {
		f.mu.Lock()
		f.allOps = append(f.allOps, op)
		f.mu.Unlock()
	}
	return res, err
}

// CreateChannel implements apns.Broadcaster. Channel ids are "Y2gt" + an
// ordinal, base64 text like Apple's.
func (f *Fake) CreateChannel(ctx context.Context, env apns.Environment, bundle string, policy int) (string, apns.Result, error) {
	f.mu.Lock()
	f.chanSeq++
	id := fmt.Sprintf("Y2gt%08d", f.chanSeq)
	f.mu.Unlock()
	res, err := f.channelOp(ctx, ChannelOp{Kind: "create", Env: env, Bundle: bundle, Channel: id, Policy: policy}, 201)
	if err != nil || res.Status != 201 {
		return "", res, err
	}
	return id, res, nil
}

// DeleteChannel implements apns.Broadcaster.
func (f *Fake) DeleteChannel(ctx context.Context, env apns.Environment, bundle, channel string) (apns.Result, error) {
	if err := apns.ValidateChannel(channel); err != nil {
		return apns.Result{}, err
	}
	return f.channelOp(ctx, ChannelOp{Kind: "delete", Env: env, Bundle: bundle, Channel: channel}, 204)
}

// Broadcast implements apns.Broadcaster. It validates like the real client.
func (f *Fake) Broadcast(ctx context.Context, env apns.Environment, bundle string, b apns.Broadcast) (apns.Result, error) {
	if err := apns.ValidateBroadcast(env, bundle, b); err != nil {
		return apns.Result{}, err
	}
	return f.channelOp(ctx, ChannelOp{Kind: "broadcast", Env: env, Bundle: bundle, Channel: b.Channel, B: b}, 200)
}

// ListChannels implements apns.Broadcaster: every channel the fake created
// and has not seen deleted, plus Extra.
func (f *Fake) ListChannels(ctx context.Context, env apns.Environment, bundle string) ([]string, apns.Result, error) {
	f.mu.Lock()
	live := map[string]bool{}
	for _, x := range f.Extra[env] {
		live[x] = true
	}
	for _, o := range f.allOps {
		if o.Env != env {
			continue
		}
		switch o.Kind {
		case "create":
			live[o.Channel] = true
		case "delete":
			delete(live, o.Channel)
		}
	}
	f.mu.Unlock()
	var out []string
	for id := range live {
		out = append(out, id)
	}
	sort.Strings(out)
	return out, apns.Result{Status: 200}, ctx.Err()
}

// Ops returns a copy of the channel requests, in order.
func (f *Fake) Ops() []ChannelOp {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]ChannelOp, len(f.ops))
	for i, o := range f.ops {
		o.B.Payload = append([]byte(nil), o.B.Payload...)
		out[i] = o
	}
	return out
}
