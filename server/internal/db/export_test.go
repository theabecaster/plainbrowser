package db

import (
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// SetLockRetries sets how many times Migrate tries a migration that timed out
// on a lock or deadlocked, and returns the restore.
func SetLockRetries(n int) (restore func()) {
	was := lockRetries
	lockRetries = n
	return func() { lockRetries = was }
}

// NotifyBounds are the notifier's limits: bytes waiting, notifications in a
// round, the longest payload.
const NotifyBounds, NotifyRound, NotifyMax = notifyWaiting, notifyRound, notifyMax

// SetTimeout sets how long one round may take.
func (n *Notifier) SetTimeout(d time.Duration) { n.timeout = d }

// Age makes everything that waits older by d.
func (n *Notifier) Age(d time.Duration) {
	n.mu.Lock()
	defer n.mu.Unlock()
	for i := range n.order {
		n.order[i].since = n.order[i].since.Add(-d)
	}
}

// Waiting is how many notifications wait, and their bytes.
func (n *Notifier) Waiting() (count, bytes int) {
	n.mu.Lock()
	defer n.mu.Unlock()
	return len(n.order), n.bytes
}

// Forget takes the pool's notifier away, for one that never ran.
func Forget(pool *pgxpool.Pool) { notifiers.Delete(pool) }

// TakeRound takes the next round without sending it, and returns its size.
func (n *Notifier) TakeRound() int { return len(n.take()) }
