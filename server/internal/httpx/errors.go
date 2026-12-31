// Package httpx holds the wire conventions every endpoint shares (wire §3,
// §14): the error body, strict JSON, request ids, request logging, body
// limits and the Plain-Client header.
package httpx

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
)

// Error is a refusal with a wire code. Its body is
// {"error": code, "message": English for logs, ...details}.
type Error struct {
	Status  int
	Code    string
	Message string
	// Details are extra top-level members of the body (for example
	// retry_after_s, membership_version). "error" and "message" are reserved.
	Details map[string]any
	// RetryAfter, when > 0, sets the Retry-After header and retry_after_s.
	RetryAfter int
	// Expected marks a 5xx that is an answer by design, not a fault: it is
	// logged like any refusal and the "errors" check does not count it at all.
	Expected bool
}

func (e *Error) Error() string { return fmt.Sprintf("%d %s: %s", e.Status, e.Code, e.Message) }

// E builds an Error.
func E(status int, code, message string) *Error {
	return &Error{Status: status, Code: code, Message: message}
}

// With returns a copy of e with one more detail member.
func (e *Error) With(key string, value any) *Error {
	c := *e
	c.Details = make(map[string]any, len(e.Details)+1)
	for k, v := range e.Details {
		c.Details[k] = v
	}
	c.Details[key] = value
	return &c
}

// Shared refusals (wire §14).
var (
	ErrMalformed       = E(http.StatusBadRequest, "malformed", "malformed request")
	ErrSessionInvalid  = E(http.StatusUnauthorized, "session_invalid", "missing, unknown or expired session")
	ErrForbidden       = E(http.StatusForbidden, "forbidden", "not allowed for this caller")
	ErrNotFound        = E(http.StatusNotFound, "not_found", "not found")
	ErrTooLarge        = E(http.StatusRequestEntityTooLarge, "too_large", "request body too large")
	ErrUpgradeRequired = E(http.StatusUpgradeRequired, "upgrade_required", "unsupported protocol version")
	ErrInternal        = E(http.StatusInternalServerError, "internal", "internal error")
	ErrUnavailable     = E(http.StatusServiceUnavailable, "unavailable", "temporarily unavailable")
)

// RateLimited is 429 rate_limited with Retry-After and retry_after_s.
func RateLimited(retryAfterS int) *Error {
	if retryAfterS < 1 {
		retryAfterS = 1
	}
	return &Error{Status: http.StatusTooManyRequests, Code: "rate_limited",
		Message: "rate limited", RetryAfter: retryAfterS}
}

// AsError maps any error to a wire Error. Unknown errors become 500
// internal; their text never reaches the client.
func AsError(err error) *Error {
	var e *Error
	if errors.As(err, &e) {
		return e
	}
	// A transaction that kept deadlocking is 503 unavailable (wire §5).
	var u interface{ Unavailable() bool }
	if errors.As(err, &u) && u.Unavailable() {
		return ErrUnavailable
	}
	return ErrInternal
}

// WriteError writes err as the wire error body and records its code for the
// request log.
func WriteError(w http.ResponseWriter, r *http.Request, err error) {
	e := AsError(err)
	body := make(map[string]any, len(e.Details)+3)
	for k, v := range e.Details {
		body[k] = v
	}
	body["error"] = e.Code
	body["message"] = e.Message
	if e.RetryAfter > 0 {
		body["retry_after_s"] = e.RetryAfter
		w.Header().Set("Retry-After", strconv.Itoa(e.RetryAfter))
	}
	if st := stateOf(r); st != nil {
		st.code = e.Code
		st.expected = e.Expected
		if e == ErrInternal {
			st.cause = err
		}
	}
	WriteJSON(w, e.Status, body)
}

// WriteJSON writes v as a JSON body with the given status.
func WriteJSON(w http.ResponseWriter, status int, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		status = http.StatusInternalServerError
		b = []byte(`{"error":"internal","message":"internal error"}`)
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Content-Length", strconv.Itoa(len(b)))
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_, _ = w.Write(b)
}

// Handler is an endpoint that returns an error instead of writing one.
type Handler func(w http.ResponseWriter, r *http.Request) error

// ServeHTTP runs the handler and writes its error, if any.
func (h Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if err := h(w, r); err != nil {
		WriteError(w, r, err)
	}
}
