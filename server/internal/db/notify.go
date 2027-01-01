package db

import (
	"context"
	"errors"
	"log/slog"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// A commit that holds a NOTIFY takes one lock for the whole database and keeps
// it until the disk has the commit, so such commits go one after the other. The
// Notifier sends notifications apart from the transactions that cause them.

const (
	// notifyWaiting bounds what waits for the connection, in bytes; each
	// notification counts at least noteSize. What is over it is dropped, as a
	// lost notification is: every receiver also looks by itself.
	notifyWaiting = 16 << 20
	noteSize      = 128
	// notifyRound is how many notifications one statement sends.
	notifyRound = 1000
	// notifyAge is how long one may wait. By then every stream has looked.
	notifyAge = 30 * time.Second
	// onceAge is the same for an event that is sent once (NotifyOnce).
	onceAge = 2 * time.Second
	// commitGrace is how long a commit that notifies goes on once its caller is
	// gone: past a slow disk sync, and short, for it holds a connection.
	commitGrace = 2 * time.Second
	// notifyMax is the longest payload Postgres takes, in bytes.
	notifyMax = 7999
)

type note struct {
	channel, payload string
	once             bool
}

func (n note) size() int { return len(n.channel) + len(n.payload) + noteSize }

type waitingNote struct {
	note
	since time.Time
}

func (w *waitingNote) old() bool {
	if w.once {
		return time.Since(w.since) >= onceAge
	}
	return time.Since(w.since) >= notifyAge
}

// Notifier hands the notifications of committed transactions to this process
// at once, and sends them to the others on one connection of its own.
type Notifier struct {
	// Connect opens that connection.
	Connect func(ctx context.Context) (*pgx.Conn, error)
	// Local takes each notification in this process. It must not block.
	Local func(channel, payload string)
	Log   *slog.Logger

	timeout time.Duration // of one round
	kick    chan struct{}
	// committing counts the commits whose notifications are still to come.
	committing atomic.Int32

	mu      sync.Mutex
	pid     uint32 // of the connection; 0 while it may be another process's
	losses  int    // counts ListenerLost
	waiting map[note]*waitingNote
	order   []*waitingNote
	lost    bool // there is no connection
	bytes   int
	dropped int
}

// notifiers finds the notifier of a pool. A pool without one (a tool, a test)
// notifies inside the transaction.
var notifiers sync.Map // *pgxpool.Pool: *Notifier

// NewNotifier returns the pool's notifier; Run sends. It is the pool's until
// Run ends.
func NewNotifier(pool *pgxpool.Pool, connect func(ctx context.Context) (*pgx.Conn, error), local func(channel, payload string), log *slog.Logger) *Notifier {
	n := &Notifier{Connect: connect, Local: local, Log: log, timeout: 10 * time.Second, waiting: map[note]*waitingNote{}, kick: make(chan struct{}, 1)}
	notifiers.Store(pool, n)
	return n
}

func notifierOf(from any) *Notifier {
	if pool, ok := from.(*pgxpool.Pool); ok {
		if n, ok := notifiers.Load(pool); ok {
			return n.(*Notifier)
		}
	}
	return nil
}

// Notify sends one notification for each payload on channel: once q has
// committed when q is a transaction of Tx, else now.
func Notify(ctx context.Context, q Querier, channel string, payloads ...string) error {
	return notify(ctx, q, channel, payloads, false)
}

// NotifyOnce is Notify for events that are worth nothing later, such as typing:
// what does not reach another process at once is not sent again.
func NotifyOnce(ctx context.Context, q Querier, channel string, payloads ...string) error {
	return notify(ctx, q, channel, payloads, true)
}

func notify(ctx context.Context, q Querier, channel string, payloads []string, once bool) error {
	if len(payloads) == 0 {
		return nil
	}
	notes := make([]note, len(payloads))
	for i, p := range payloads {
		if len(p) > notifyMax {
			return errors.New("db: notification too long")
		}
		notes[i] = note{channel, p, once}
	}
	if tx, ok := q.(*noteTx); ok {
		tx.notes = append(tx.notes, notes...)
		return nil
	}
	if n := notifierOf(q); n != nil {
		n.add(notes)
		return nil
	}
	_, err := q.Exec(ctx, `SELECT pg_notify($1, p) FROM unnest($2::text[]) AS p`, channel, payloads)
	return err
}

// noteTx keeps a transaction's notifications until it has committed. Those of a
// savepoint count only once it is released.
type noteTx struct {
	pgx.Tx
	parent *noteTx
	notes  []note
}

func (t *noteTx) Begin(ctx context.Context) (pgx.Tx, error) {
	sp, err := t.Tx.Begin(ctx)
	if err != nil {
		return nil, err
	}
	return &noteTx{Tx: sp, parent: t}, nil
}

func (t *noteTx) Commit(ctx context.Context) error {
	err := t.Tx.Commit(ctx)
	if err == nil && t.parent != nil {
		t.parent.notes = append(t.parent.notes, t.notes...)
		t.notes = nil
	}
	return err
}

// commit commits t and sends its notifications. A caller that goes away
// meanwhile does not end it at once, or nobody would know how it ended.
func (n *Notifier) commit(ctx context.Context, t *noteTx) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	n.committing.Add(1)
	defer n.committing.Add(-1)
	cctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	defer cancel()
	stop := context.AfterFunc(ctx, func() { time.AfterFunc(commitGrace, cancel) })
	defer stop()
	err := t.Commit(cctx)
	var refused *pgconn.PgError
	switch {
	case err == nil:
		n.add(t.notes)
	case !errors.As(err, &refused) && !errors.Is(err, pgx.ErrTxCommitRollback):
		// The answer is lost, and it may have committed. Who looks in vain loses
		// nothing; an event that says something itself is not sent.
		n.add(slices.DeleteFunc(t.notes, func(v note) bool { return v.once }))
	}
	return err
}

// Own reports whether a notification came from this notifier's connection, so
// this process has it already.
func (n *Notifier) Own(pid uint32) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	return pid != 0 && n.pid == pid
}

// ListenerLost says that this process's listening connection ended, so the
// notifier's may have too, unnoticed: after a restart of Postgres another
// process can get its pid. Nothing is Own until the next round, which connects
// anew. Call it before listening again.
func (n *Notifier) ListenerLost() {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.pid = 0
	n.losses++
}

func (n *Notifier) lossesNow() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.losses
}

// setPid notes the connection's pid, unless the listener was lost since the
// count was losses.
func (n *Notifier) setPid(pid uint32, losses int) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.losses == losses {
		n.pid = pid
	}
}

func (n *Notifier) add(notes []note) {
	if len(notes) == 0 {
		return
	}
	for _, v := range notes {
		n.Local(v.channel, v.payload)
	}
	now := time.Now()
	n.mu.Lock()
	for _, v := range notes {
		if w := n.waiting[v]; w != nil {
			w.since = now
		} else if !(v.once && n.lost) && n.fits(v) {
			w := &waitingNote{v, now}
			n.waiting[v] = w
			n.order = append(n.order, w)
		}
	}
	n.mu.Unlock()
	select {
	case n.kick <- struct{}{}:
	default:
	}
}

// fits counts v in, or as dropped when there is no room. The caller holds mu.
func (n *Notifier) fits(v note) bool {
	if n.bytes+v.size() > notifyWaiting {
		n.dropped++
		return false
	}
	n.bytes += v.size()
	return true
}

// take removes the next round from what waits.
func (n *Notifier) take() (round []*waitingNote) {
	n.mu.Lock()
	defer n.mu.Unlock()
	for len(n.order) > 0 && len(round) < notifyRound {
		v := n.order[0]
		n.order = n.order[1:]
		n.bytes -= v.size()
		delete(n.waiting, v.note)
		if v.old() {
			n.dropped++
		} else {
			round = append(round, v)
		}
	}
	if len(n.order) == 0 {
		n.order = nil
	}
	return round
}

// putBack returns a round that was not sent, for the next connection, but for
// what has come again since and what is sent once.
func (n *Notifier) putBack(round []*waitingNote) {
	n.mu.Lock()
	defer n.mu.Unlock()
	var back []*waitingNote
	for _, v := range round {
		if n.waiting[v.note] == nil && !v.once && n.fits(v.note) {
			n.waiting[v.note] = v
			back = append(back, v)
		}
	}
	n.order = append(back, n.order...)
}

func (n *Notifier) empty() bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	return len(n.order) == 0
}

// setLost notes whether there is a connection, and returns and clears the count
// of what was dropped. What is sent once does not wait for the next connection.
func (n *Notifier) setLost(lost bool) (dropped int) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.lost = lost
	if lost {
		n.order = slices.DeleteFunc(n.order, func(w *waitingNote) bool {
			if w.once {
				delete(n.waiting, w.note)
				n.bytes -= w.size()
			}
			return w.once
		})
	}
	dropped, n.dropped = n.dropped, 0
	return dropped
}

// Run sends until ctx ends, then sends what still waits. A round that fails
// goes out again on a new connection: twice does no harm.
func (n *Notifier) Run(ctx context.Context, pool *pgxpool.Pool) {
	defer notifiers.Delete(pool)
	var conn *pgx.Conn
	losses := 0 // when conn was opened
	lost := false
	drop := func() {
		n.setPid(0, losses)
		if conn != nil {
			cctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_ = conn.Close(cctx)
			cancel()
			conn = nil
		}
	}
	defer drop()
	round := func(ctx context.Context) error {
		ctx, cancel := context.WithTimeout(ctx, n.timeout)
		defer cancel()
		if now := n.lossesNow(); now != losses {
			drop()
			losses = now
		}
		if conn == nil {
			c, err := n.Connect(ctx)
			if err != nil {
				return err
			}
			conn = c
			// The lock is then not held while the disk writes. Nothing is
			// stored here that a crash could lose.
			if _, err := conn.Exec(ctx, `SET synchronous_commit = off`); err != nil {
				return err
			}
			n.setPid(conn.PgConn().PID(), losses)
		}
		notes := n.take()
		if len(notes) == 0 {
			return nil
		}
		channels, payloads := make([]string, len(notes)), make([]string, len(notes))
		for i, v := range notes {
			channels[i], payloads[i] = v.channel, v.payload
		}
		_, err := conn.Exec(ctx, `SELECT pg_notify(c, p) FROM unnest($1::text[], $2::text[]) AS t(c, p)`, channels, payloads)
		if err != nil {
			n.putBack(notes)
		}
		return err
	}
	for ctx.Err() == nil {
		var again <-chan time.Time
		kick := n.kick
		if err := round(ctx); err != nil {
			drop()
			if ctx.Err() != nil {
				break
			}
			if !lost {
				lost = true
				n.setLost(true)
				n.Log.Warn("notifier", slog.String("kind", "notify_lost"))
			}
			again, kick = time.After(500*time.Millisecond), nil
		} else {
			if lost {
				lost = false
				n.Log.Info("notifier", slog.String("kind", "notify_back"), slog.Int("dropped", n.setLost(false)))
			}
			if !n.empty() {
				continue
			}
		}
		select {
		case <-ctx.Done():
		case <-kick:
		case <-again:
		}
	}
	last, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	// A commit gives its connection back before its notifications come here, so
	// the pool can be closed by then.
	for n.committing.Load() > 0 && last.Err() == nil {
		time.Sleep(time.Millisecond)
	}
	for !n.empty() && round(last) == nil {
	}
}
