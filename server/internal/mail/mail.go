// Package mail sends the server's email: the sign-in code
// (docs/messages-auth.md §4A), the notice of a Start Fresh
// (docs/messages-api.md §4D), the operator's report alerts, and the ban
// notices (docs/research/mod-notices-design.md §6). A Sender is chosen at start from the
// configuration: Resend's HTTP API, the log (dev only), or a Recorder in
// tests.
package mail

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"time"
)

// Message is one plain-text email.
type Message struct {
	To      string
	Subject string
	Text    string
	// HTML is the same message as simple HTML; empty sends text only.
	HTML string
	// IdempotencyKey, when set, makes a resend of the same message within
	// 24 hours a no-op at Resend (its Idempotency-Key header).
	IdempotencyKey string
}

// Sender sends a message, or says why it could not.
type Sender interface {
	Send(ctx context.Context, m Message) error
}

// ErrUnavailable is a Sender that is off: the email routes answer 503.
var ErrUnavailable = errors.New("mail: not configured")

// Off is the Sender of a server with email sign-in off.
type Off struct{}

// Send always fails with ErrUnavailable.
func (Off) Send(context.Context, Message) error { return ErrUnavailable }

// Log writes the message to the log instead of sending it. Dev only:
// config refuses it in prod, since the log would hold sign-in codes.
type Log struct{ Log *slog.Logger }

// Send logs the message.
func (l Log) Send(_ context.Context, m Message) error {
	l.Log.Info("mail (log mode, not sent)", "to", m.To, "subject", m.Subject)
	return nil
}

// Resend sends through Resend's HTTP API (https://resend.com/docs/api-reference/emails/send-email).
type Resend struct {
	APIKey string
	From   string
	// Endpoint is the API's URL; empty is Resend's own. Tests point it at
	// a local server.
	Endpoint string
	Client   *http.Client
}

// Send posts the message. Any answer other than 2xx is an error; the body
// is not logged, since it may echo the address.
func (r Resend) Send(ctx context.Context, m Message) error {
	endpoint := r.Endpoint
	if endpoint == "" {
		endpoint = "https://api.resend.com/emails"
	}
	client := r.Client
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	payload := map[string]any{"from": r.From, "to": []string{m.To}, "subject": m.Subject, "text": m.Text}
	if m.HTML != "" {
		payload["html"] = m.HTML
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+r.APIKey)
	req.Header.Set("Content-Type", "application/json")
	if m.IdempotencyKey != "" {
		req.Header.Set("Idempotency-Key", m.IdempotencyKey)
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return fmt.Errorf("mail: resend answered %d", resp.StatusCode)
	}
	return nil
}

// Recorder keeps every message, for tests. Fail, when set, is returned
// instead of keeping the message. LoseReply keeps the message and still
// answers an error: a send whose answer was lost.
type Recorder struct {
	mu        sync.Mutex
	sent      []Message
	Fail      error
	LoseReply bool
}

// errReplyLost is LoseReply's answer.
var errReplyLost = errors.New("mail: the answer was lost")

// Send records the message.
func (r *Recorder) Send(_ context.Context, m Message) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.Fail != nil {
		return r.Fail
	}
	r.sent = append(r.sent, m)
	if r.LoseReply {
		return errReplyLost
	}
	return nil
}

// SetLoseReply sets or clears LoseReply.
func (r *Recorder) SetLoseReply(on bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.LoseReply = on
}

// SetFail sets or clears the failure.
func (r *Recorder) SetFail(err error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.Fail = err
}

// Sent returns a copy of the messages so far.
func (r *Recorder) Sent() []Message {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]Message(nil), r.sent...)
}
