package assist

import (
	"context"
	"errors"
	"time"
)

// attemptFunc makes one HTTP call to a provider under ctx. It returns a
// *StatusError for an HTTP error status, so callWithRetry can tell a 429 or
// 5xx from anything else.
type attemptFunc func(ctx context.Context) (Reply, error)

// callWithRetry runs one call under the single deadline of §4.5: CallDeadline
// in all (and never past the caller's own deadline, which carries the
// question's expiry), with one retry on a 429 or 5xx only when at least
// RetryMinimumLeft remains. Usage of a refused attempt is kept.
// Deadlines are wall-clock: they use time.Now, not an injected clock.
func callWithRetry(ctx context.Context, attempt attemptFunc) (Reply, error) {
	ctx, cancel := context.WithTimeout(ctx, CallDeadline)
	defer cancel()
	reply, err := attempt(ctx)
	var status *StatusError
	if err == nil || !errors.As(err, &status) || !status.retryable() {
		return reply, err
	}
	deadline, _ := ctx.Deadline()
	if time.Until(deadline) < RetryMinimumLeft {
		return reply, err
	}
	return attempt(ctx)
}
