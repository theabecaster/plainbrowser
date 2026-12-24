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

// MaxAttempts is the first call and at most one retry (§4.5).
const MaxAttempts = 2

// callWithRetry runs one call under the single deadline of §4.5: CallDeadline
// in all (and never past the caller's own deadline, which carries the
// question's expiry), with one retry on a 429 or 5xx only when at least
// RetryMinimumLeft remains. It adds up what every attempt reported it used,
// and counts the attempts that reported nothing (Reply.Unknown; on an error,
// see Spent). Deadlines are wall-clock: they use time.Now, not an injected
// clock.
func callWithRetry(ctx context.Context, attempt attemptFunc) (Reply, error) {
	ctx, cancel := context.WithTimeout(ctx, CallDeadline)
	defer cancel()
	var known Usage
	unknown := 0
	record := func(r Reply, err error) {
		if u, ok := reported(r, err); ok {
			known = known.add(u)
		} else {
			unknown++
		}
	}
	reply, err := attempt(ctx)
	record(reply, err)
	var status *StatusError
	if err != nil && errors.As(err, &status) && status.retryable() {
		if deadline, _ := ctx.Deadline(); time.Until(deadline) >= RetryMinimumLeft {
			reply, err = attempt(ctx)
			record(reply, err)
		}
	}
	if err != nil {
		return Reply{}, &spentError{err: err, usage: known, unknown: unknown}
	}
	reply.Usage, reply.Unknown = known, unknown
	return reply, nil
}

// reported returns the usage one attempt reported, if it reported any.
func reported(r Reply, err error) (Usage, bool) {
	if err == nil {
		return r.Usage, r.Usage.In > 0
	}
	var ref *RefusalError
	if errors.As(err, &ref) {
		return ref.Usage, ref.Usage.In > 0
	}
	var m *malformedError
	if errors.As(err, &m) {
		return m.usage, m.usage.In > 0
	}
	return Usage{}, false
}

func (u Usage) add(v Usage) Usage {
	return Usage{In: u.In + v.In, CachedIn: u.CachedIn + v.CachedIn, CacheWriteIn: u.CacheWriteIn + v.CacheWriteIn, Out: u.Out + v.Out}
}

// spentError is a failed call with what its attempts used.
type spentError struct {
	err     error
	usage   Usage
	unknown int
}

func (e *spentError) Error() string { return e.err.Error() }
func (e *spentError) Unwrap() error { return e.err }

// Spent returns what a call used: the usage its attempts reported, and how
// many attempts reported nothing. ok is false when nothing is known about the
// call at all (an Answerer that is not one of this package's providers
// failed), and the caller keeps its whole reservation.
func Spent(r Reply, err error) (usage Usage, unknown int, ok bool) {
	if err == nil {
		if r.Usage.In == 0 && r.Unknown == 0 {
			return Usage{}, 1, true
		}
		return r.Usage, r.Unknown, true
	}
	var s *spentError
	if errors.As(err, &s) {
		return s.usage, s.unknown, true
	}
	if u, ok := reported(Reply{}, err); ok {
		return u, 0, true
	}
	return Usage{}, 0, false
}
