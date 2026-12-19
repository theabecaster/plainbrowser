// Package packages is Package status (docs/messages-api.md §16b): the live
// status of a package someone saved in Plain, asked of one tracking
// aggregator through Plain's server because every aggregator needs a secret
// key the app can't hold.
//
// Privacy: a code is never logged and never stored. The cache row is keyed by
// HMAC-SHA256 of the code; it holds the aggregator's own tracking id, the last
// normalized answer and four times, and no account, device or address. Errors
// that leave this package never carry a code (or a URL that holds one): the
// provider maps every failure to one of the sentinel errors below.
package packages

import (
	"context"
	"errors"
	"time"
)

// Status is the normalized status enum of wire §16b.
type Status string

// The statuses of wire §16b. A client shows an unknown one as no word.
const (
	Pending        Status = "pending"
	InTransit      Status = "in_transit"
	OutForDelivery Status = "out_for_delivery"
	Delivered      Status = "delivered"
	Exception      Status = "exception"
	NotFound       Status = "not_found"
)

// Event is the newest carrier event.
type Event struct {
	Text  string  `json:"text"`
	Place *string `json:"place"`
	At    int64   `json:"at"`
}

// ETA is the estimated delivery: a carrier-local day, and a window when the
// carrier gives one.
type ETA struct {
	Date string `json:"date"`
	From *int64 `json:"from"`
	To   *int64 `json:"to"`
}

// Result is what a provider learned about one code.
type Result struct {
	// ID is the provider's own id for its tracking: the only handle the
	// server keeps to stop it later. Empty when the provider refused the
	// code (Status NotFound, nothing registered).
	ID string
	// Status is the normalized status.
	Status Status
	// Carrier is Plain's carrier id when the provider's carrier maps to
	// one, else "". CarrierName is a display name, else "".
	Carrier     string
	CarrierName string
	// TrackingURL is the carrier's own page for the code, else "".
	TrackingURL string
	Last        *Event
	ETA         *ETA
}

// Provider is one tracking aggregator. Implementations must never put a
// code, a URL with a code, or the aggregator's own error text in an error
// they return: only the sentinels below (wrapped or not).
type Provider interface {
	// Name is stored with each row, so rows of another provider (after a
	// switch) are never asked of this one.
	Name() string
	// Register starts tracking code (uppercase letters and digits) and
	// answers its current state. carrier is Plain's carrier id, a hint, or
	// "". A code the aggregator refuses as invalid or with no carrier is
	// a Result with Status NotFound and no ID, not an error.
	Register(ctx context.Context, code, carrier string) (Result, error)
	// Get answers the current state of a tracking Register started. code
	// is the asked code, passed in from the request (17TRACK looks trackings
	// up by number); it is never stored. ErrGone when the aggregator no
	// longer has it.
	Get(ctx context.Context, id, code string) (Result, error)
	// Stop ends the tracking and deletes it at the aggregator. code is the
	// code when the caller has it (forget, wire §16b) and "" when it doesn't
	// (the sweep): a provider that needs the code then returns ErrNeedsCode
	// and leaves the tracking to the aggregator's own lifecycle. A tracking
	// the aggregator no longer has is stopped already: nil.
	Stop(ctx context.Context, id, code string) error
}

// The provider errors. None carries detail.
var (
	// ErrUnavailable: the aggregator did not answer, refused the key, or
	// is over its rate limit. Retry later.
	ErrUnavailable = errors.New("packages: aggregator unavailable")
	// ErrGone: the aggregator has no tracking with this id any more.
	ErrGone = errors.New("packages: tracking gone")
	// ErrNeedsCode: the aggregator stops trackings by code, and the caller
	// has none (the sweep). The aggregator ends it by itself.
	ErrNeedsCode = errors.New("packages: stop needs the code")
)

// freshness is how long an answer with status s is served from the cache,
// and the refresh_after_s the app gets (wire §16b "Caching and refresh").
// Zero: final, never asked again.
func freshness(s Status, hasEvent bool) time.Duration {
	switch s {
	case Delivered:
		return 0
	case OutForDelivery:
		return 10 * time.Minute
	case Exception:
		return time.Hour
	case Pending:
		if !hasEvent {
			return 2 * time.Minute
		}
	}
	return 30 * time.Minute
}

// Known reports whether s is one of the statuses of wire §16b.
func Known(s Status) bool {
	switch s {
	case Pending, InTransit, OutForDelivery, Delivered, Exception, NotFound:
		return true
	}
	return false
}

// StopItem is one tracking to stop: the provider's id and the code.
type StopItem struct{ ID, Code string }

// BatchStopper is a Provider that stops many trackings in few calls
// (17TRACK: 40 numbers a call, 3 calls a second). StopAll answers one
// error per item, nil when that tracking is stopped and deleted.
type BatchStopper interface {
	StopAll(ctx context.Context, items []StopItem) []error
}
