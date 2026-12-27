// Package api is a small client for Plain's Messages wire contract v1
// (docs/messages-api.md) and the dev sign-in (auth/dev.go).
package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// Client talks to one server as one session.
type Client struct {
	Base  string // e.g. https://api.dev.plainbrowser.com
	Token string
	HTTP  *http.Client
	// Requests counts the requests sent, for the heartbeat.
	Requests atomic.Int64
}

// Error is a non-2xx answer (messages-api §3 "Errors").
type Error struct {
	Status int
	Code   string
	Body   []byte
	// RetryAfter is the answer's Retry-After (a 503 from the event
	// stream), or 0.
	RetryAfter time.Duration
}

func (e *Error) Error() string { return fmt.Sprintf("%d %s", e.Status, e.Code) }

// Transient reports whether a retry later may succeed: no answer, 5xx,
// 429, or 409 idempotency_in_progress.
func Transient(err error) bool {
	var e *Error
	if errors.As(err, &e) {
		return e.Status >= 500 || e.Status == 429 || e.Code == "idempotency_in_progress"
	}
	// No answer: a network failure, a timeout, or a body cut short.
	var ue *url.Error
	var te transportError
	return errors.As(err, &ue) || errors.As(err, &te)
}

// transportError is an answer whose body could not be read.
type transportError struct{ error }

func (e transportError) Unwrap() error { return e.error }

// Code is the error code of err, or "".
func Code(err error) string {
	var e *Error
	if errors.As(err, &e) {
		return e.Code
	}
	return ""
}

func (c *Client) do(ctx context.Context, method, path string, in, out any, idem bool) error {
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, c.Base+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Plain-Client", "ios/1/1")
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	if idem {
		req.Header.Set("Idempotency-Key", proto.NewV7(time.Now()).String())
	}
	hc := c.HTTP
	if hc == nil {
		hc = http.DefaultClient
	}
	c.Requests.Add(1)
	res, err := hc.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 8<<20))
	if err != nil {
		return transportError{err}
	}
	if res.StatusCode/100 != 2 {
		return answerError(res, raw)
	}
	if out != nil && len(raw) > 0 {
		return json.Unmarshal(raw, out)
	}
	return nil
}

// answerError is the Error of a non-2xx answer whose body is raw.
func answerError(res *http.Response, raw []byte) *Error {
	var e struct {
		Error string `json:"error"`
	}
	json.Unmarshal(raw, &e)
	out := &Error{Status: res.StatusCode, Code: e.Error, Body: raw}
	if n, err := strconv.Atoi(res.Header.Get("Retry-After")); err == nil && n > 0 {
		out.RetryAfter = time.Duration(n) * time.Second
	}
	return out
}

// Account is auth's account object.
type Account struct {
	ID     proto.ID `json:"id"`
	Handle *string  `json:"handle"`
	State  string   `json:"state"`
}

// SignedIn is auth §9.1.
type SignedIn struct {
	SessionToken string  `json:"session_token"`
	Created      bool    `json:"created"`
	Account      Account `json:"account"`
}

// DevSignIn is POST /v1/auth/dev.
func (c *Client) DevSignIn(ctx context.Context, secret, name string) (*SignedIn, error) {
	var out SignedIn
	err := c.do(ctx, "POST", "/v1/auth/dev", map[string]string{"secret": secret, "name": name}, &out, false)
	return &out, err
}

// Me is GET /v1/account.
func (c *Client) Me(ctx context.Context) (*Account, error) {
	var out struct {
		Account Account `json:"account"`
	}
	err := c.do(ctx, "GET", "/v1/account", nil, &out, false)
	return &out.Account, err
}

// DeviceEntry is one device of GET …/devices.
type DeviceEntry struct {
	DeviceID proto.ID `json:"device_id"`
	Dormant  bool     `json:"dormant"`
	// SignedOut: the device's session ended for good. It stays in the list
	// until the account's next enrollment.
	SignedOut bool                 `json:"signed_out"`
	Prekeys   []proto.SignedPrekey `json:"prekeys"`
}

// Devices is GET /v1/accounts/{id}/devices.
type Devices struct {
	AccountID proto.ID          `json:"account_id"`
	Handle    string            `json:"handle"`
	Deleted   bool              `json:"deleted"`
	List      *proto.SignedList `json:"list"`
	Devices   []DeviceEntry     `json:"devices"`
}

func (c *Client) Devices(ctx context.Context, account proto.ID) (*Devices, error) {
	var out Devices
	err := c.do(ctx, "GET", "/v1/accounts/"+account.String()+"/devices", nil, &out, false)
	return &out, err
}

// History is GET …/devices/history?after=v.
func (c *Client) History(ctx context.Context, account proto.ID, after uint64) ([]proto.SignedList, error) {
	var out struct {
		Lists []proto.SignedList `json:"lists"`
	}
	err := c.do(ctx, "GET", "/v1/accounts/"+account.String()+"/devices/history?after="+strconv.FormatUint(after, 10), nil, &out, false)
	return out.Lists, err
}

// Identity is POST /v1/account/identity (first device of an account).
func (c *Client) Identity(ctx context.Context, device proto.ID, accountKey []byte, list proto.SignedList, prekeys []proto.SignedPrekey) error {
	return c.do(ctx, "POST", "/v1/account/identity", map[string]any{"device_id": device, "account_key": proto.B64(accountKey),
		"list": list, "prekeys": prekeys}, nil, true)
}

// Enroll is POST /v1/devices (a new or returning device).
func (c *Client) Enroll(ctx context.Context, device proto.ID, list proto.SignedList, prekeys []proto.SignedPrekey) error {
	return c.do(ctx, "POST", "/v1/devices", map[string]any{"device_id": device, "list": list, "prekeys": prekeys}, nil, true)
}

// UploadPrekeys is POST /v1/devices/me/prekeys.
func (c *Client) UploadPrekeys(ctx context.Context, prekeys []proto.SignedPrekey) error {
	return c.do(ctx, "POST", "/v1/devices/me/prekeys", map[string]any{"prekeys": prekeys}, nil, false)
}

// LookupHandle is GET /v1/handles/{handle}.
func (c *Client) LookupHandle(ctx context.Context, handle string) (proto.ID, error) {
	var out struct {
		AccountID proto.ID `json:"account_id"`
	}
	err := c.do(ctx, "GET", "/v1/handles/"+url.PathEscape(handle), nil, &out, false)
	return out.AccountID, err
}

// Row is one queue row (messages-api §6); members by kind.
type Row struct {
	Kind           string            `json:"kind"`
	Q              int64             `json:"q"`
	Seq            int64             `json:"seq"`
	At             int64             `json:"at"`
	ConversationID proto.ID          `json:"conversation_id"`
	SenderAccount  proto.ID          `json:"sender_account"`
	SenderDevice   proto.ID          `json:"sender_device"`
	ClientID       proto.ID          `json:"client_id"`
	Class          string            `json:"class"`
	Notify         string            `json:"notify"`
	RetractSeq     *int64            `json:"retract_seq"`
	PrekeyID       proto.B64         `json:"prekey_id"`
	Enc            proto.B64         `json:"enc"`
	CT             proto.B64         `json:"ct"`
	Commit         proto.B64         `json:"commit"`
	Sig            proto.B64         `json:"sig"`
	AccountID      proto.ID          `json:"account_id"`
	List           *proto.SignedList `json:"list"`
	State          string            `json:"state"`
}

// Page is GET /v1/queue.
type Page struct {
	Rows           []Row `json:"rows"`
	Head           int64 `json:"head"`
	ExpiredThrough int64 `json:"expired_through"`
	RetiredPrekeys []struct {
		PrekeyID  proto.B64 `json:"prekey_id"`
		Watermark int64     `json:"watermark"`
	} `json:"retired_prekeys"`
}

func (c *Client) Queue(ctx context.Context, after int64) (*Page, error) {
	var out Page
	err := c.do(ctx, "GET", "/v1/queue?limit=200&after="+strconv.FormatInt(after, 10), nil, &out, false)
	return &out, err
}

func (c *Client) Ack(ctx context.Context, through int64) error {
	return c.do(ctx, "POST", "/v1/queue/ack", map[string]int64{"through": through}, nil, false)
}

// Event is one server-sent event of GET /v1/events (messages-api §6
// "Event stream"). A comment, the server's heartbeat, has no Name.
type Event struct {
	Name string
	ID   string
	Data []byte
}

// Stream is an open GET /v1/events. Close it when done.
type Stream struct {
	body io.ReadCloser
	sc   *bufio.Scanner
}

// EventsRequest is GET /v1/events with the cursor after: rows after it,
// then live ones. It reads the session now, so OpenEvents may run on
// another goroutine while the session changes.
func (c *Client) EventsRequest(ctx context.Context, after int64) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", c.Base+"/v1/events", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Plain-Client", "ios/1/1")
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("Last-Event-ID", strconv.FormatInt(after, 10))
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	return req, nil
}

// OpenEvents opens the event stream req asks for. hc must have no overall
// timeout (a stream lasts up to 14 minutes); cancel req's context to end
// it. A refused connect is an *Error (401 session_invalid, 400 ack_ahead,
// 503 unavailable with RetryAfter).
func (c *Client) OpenEvents(hc *http.Client, req *http.Request) (*Stream, error) {
	c.Requests.Add(1)
	res, err := hc.Do(req)
	if err != nil {
		return nil, err
	}
	if res.StatusCode != http.StatusOK {
		raw, _ := io.ReadAll(io.LimitReader(res.Body, 64<<10))
		res.Body.Close()
		return nil, answerError(res, raw)
	}
	sc := bufio.NewScanner(res.Body)
	// A row is at most a queue row; the same cap as a queue page.
	sc.Buffer(make([]byte, 0, 64<<10), 8<<20)
	return &Stream{body: res.Body, sc: sc}, nil
}

// Next reads the next event or comment. At the end of the stream it
// returns io.EOF, or the read error.
func (s *Stream) Next() (Event, error) {
	var ev Event
	var data [][]byte
	started := false
	for s.sc.Scan() {
		line := s.sc.Bytes()
		if len(line) == 0 {
			if !started {
				continue
			}
			ev.Data = bytes.Join(data, []byte("\n"))
			return ev, nil
		}
		started = true
		if line[0] == ':' {
			continue // a comment: the heartbeat
		}
		field, value, _ := bytes.Cut(line, []byte(":"))
		value = bytes.TrimPrefix(value, []byte(" "))
		switch string(field) {
		case "event":
			ev.Name = string(value)
		case "id":
			ev.ID = string(value)
		case "data":
			data = append(data, bytes.Clone(value))
		}
	}
	if err := s.sc.Err(); err != nil {
		return Event{}, err
	}
	return Event{}, io.EOF
}

// Close ends the stream.
func (s *Stream) Close() error { return s.body.Close() }

// CommitEntry is one commit of GET …/commits and of 409 membership_stale.
type CommitEntry struct {
	Seq    int64     `json:"seq"`
	Commit proto.B64 `json:"commit"`
	Sig    proto.B64 `json:"sig"`
}

// Commits is GET /v1/conversations/{id}/commits?after=v&through=w (w 0: head).
func (c *Client) Commits(ctx context.Context, conv proto.ID, after, through uint64) ([]CommitEntry, error) {
	var out struct {
		Commits []CommitEntry `json:"commits"`
	}
	q := "/v1/conversations/" + conv.String() + "/commits?after=" + strconv.FormatUint(after, 10)
	if through > 0 {
		q += "&through=" + strconv.FormatUint(through, 10)
	}
	err := c.do(ctx, "GET", q, nil, &out, false)
	return out.Commits, err
}

// WireEnvelope is one envelope of a bundle.
type WireEnvelope struct {
	DeviceID proto.ID  `json:"device_id"`
	PrekeyID proto.B64 `json:"prekey_id"`
	Class    string    `json:"class"`
	Notify   string    `json:"notify"`
	Enc      proto.B64 `json:"enc"`
	CT       proto.B64 `json:"ct"`
}

// Bundle is the bundle object (messages-api §5).
type Bundle struct {
	ClientID          proto.ID       `json:"client_id"`
	ConversationID    proto.ID       `json:"conversation_id"`
	MembershipVersion uint64         `json:"membership_version"`
	MembershipHash    proto.B64      `json:"membership_hash"`
	Excluded          []proto.ID     `json:"excluded"`
	RetractSeq        *int64         `json:"retract_seq"`
	Hash              proto.B64      `json:"hash"`
	Envelopes         []WireEnvelope `json:"envelopes"`
	// Countdown and CountdownChange are the bundle's countdown members
	// (messages-api §5 "Countdowns (tier B)"): beside the envelopes and
	// outside the hash. Only the phone smoke's sender sets them (smoke.go).
	Countdown       map[string]any `json:"countdown,omitempty"`
	CountdownChange map[string]any `json:"countdown_change,omitempty"`
}

// SendResult is the 200 answer of POST /v1/bundles.
type SendResult struct {
	Seq       int64 `json:"seq"`
	Duplicate bool  `json:"duplicate"`
	// AcceptedAt is the server's accept time (ms).
	AcceptedAt int64 `json:"accepted_at"`
	// Countdown is "accepted" or "skipped" when the bundle carried a
	// countdown member, else "".
	Countdown string `json:"countdown"`
}

func (c *Client) SendBundle(ctx context.Context, b *Bundle) (*SendResult, error) {
	var out SendResult
	err := c.do(ctx, "POST", "/v1/bundles", b, &out, false)
	return &out, err
}

// PostCommit is POST /v1/conversations/{id}/commits.
func (c *Client) PostCommit(ctx context.Context, conv proto.ID, commit, sig []byte, bundle *Bundle) (int64, error) {
	in := map[string]any{"commit": proto.B64(commit), "sig": proto.B64(sig)}
	if bundle != nil {
		in["bundle"] = bundle
	}
	var out struct {
		Seq int64 `json:"seq"`
	}
	err := c.do(ctx, "POST", "/v1/conversations/"+conv.String()+"/commits", in, &out, false)
	return out.Seq, err
}

// Typing is POST /v1/conversations/{id}/typing.
func (c *Client) Typing(ctx context.Context, conv proto.ID, version uint64, envs []WireEnvelope) error {
	return c.do(ctx, "POST", "/v1/conversations/"+conv.String()+"/typing",
		map[string]any{"membership_version": version, "envelopes": envs}, nil, false)
}

// Accept is POST /v1/conversations/{id}/accept.
func (c *Client) Accept(ctx context.Context, conv proto.ID) error {
	return c.do(ctx, "POST", "/v1/conversations/"+conv.String()+"/accept", nil, nil, false)
}

// Read is POST /v1/conversations/{id}/read.
func (c *Client) Read(ctx context.Context, conv proto.ID, seq int64) error {
	return c.do(ctx, "POST", "/v1/conversations/"+conv.String()+"/read", map[string]int64{"seq": seq}, nil, false)
}

// SetHandle is PUT /v1/account/handle.
func (c *Client) SetHandle(ctx context.Context, handle string) error {
	return c.do(ctx, "PUT", "/v1/account/handle", map[string]string{"handle": handle}, nil, false)
}

// SignOut is POST /v1/auth/sign-out.
func (c *Client) SignOut(ctx context.Context) error {
	return c.do(ctx, "POST", "/v1/auth/sign-out", map[string]any{}, nil, false)
}

// Reserved is the 200 answer of POST /v1/attachments (messages-api §9).
type Reserved struct {
	AttachmentID proto.ID `json:"attachment_id"`
	Upload       struct {
		URL     string            `json:"url"`
		Method  string            `json:"method"`
		Headers map[string]string `json:"headers"`
	} `json:"upload"`
}

// ReserveAttachment is POST /v1/attachments. sha256 travels as standard
// base64, as the app's wire model sends it.
func (c *Client) ReserveAttachment(ctx context.Context, conv proto.ID, size int, sha256 []byte, kind string) (*Reserved, error) {
	var out Reserved
	err := c.do(ctx, "POST", "/v1/attachments", map[string]any{
		"conversation_id": conv, "size": size, "sha256": base64.StdEncoding.EncodeToString(sha256), "kind": kind,
	}, &out, true)
	return &out, err
}

// Upload PUTs the sealed object to the reserved URL with exactly the signed
// headers.
func (c *Client) Upload(ctx context.Context, r *Reserved, sealed []byte) error {
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	method := r.Upload.Method
	if method == "" {
		method = "PUT"
	}
	req, err := http.NewRequestWithContext(ctx, method, r.Upload.URL, bytes.NewReader(sealed))
	if err != nil {
		return err
	}
	for k, v := range r.Upload.Headers {
		if strings.EqualFold(k, "Content-Length") {
			continue // set from the body
		}
		req.Header.Set(k, v)
	}
	req.ContentLength = int64(len(sealed))
	hc := c.HTTP
	if hc == nil {
		hc = http.DefaultClient
	}
	res, err := hc.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	io.Copy(io.Discard, io.LimitReader(res.Body, 1<<16))
	if res.StatusCode/100 != 2 {
		return fmt.Errorf("upload: HTTP %d", res.StatusCode)
	}
	return nil
}

// FinalizeAttachment is POST /v1/attachments/{id}/finalize; it answers the
// object's deletion time (ms).
func (c *Client) FinalizeAttachment(ctx context.Context, id proto.ID) (int64, error) {
	var out struct {
		ExpiresAt int64 `json:"expires_at"`
	}
	err := c.do(ctx, "POST", "/v1/attachments/"+id.String()+"/finalize", nil, &out, false)
	return out.ExpiresAt, err
}

// EmailStart is POST /v1/auth/email/start (messages-api §3A). For a review
// address no email is sent: the fixed review code is set instead.
func (c *Client) EmailStart(ctx context.Context, email string) error {
	return c.do(ctx, "POST", "/v1/auth/email/start", map[string]string{"email": email}, nil, false)
}

// EmailFinish is POST /v1/auth/email/finish with allow_create false: it
// signs in to an existing account and never makes one.
func (c *Client) EmailFinish(ctx context.Context, email, code string) (*SignedIn, error) {
	var out SignedIn
	err := c.do(ctx, "POST", "/v1/auth/email/finish", map[string]any{"email": email, "code": code, "allow_create": false}, &out, false)
	return &out, err
}

// Comment is one Site Comment (messages-api §16a), the members the bot reads.
type Comment struct {
	ID     string `json:"id"`
	Author *struct {
		Handle string `json:"handle"`
	} `json:"author"`
	Body string `json:"body"`
}

// ReadComments is POST /v1/comments/read: the first page of host's thread.
func (c *Client) ReadComments(ctx context.Context, host string) (mode string, comments []Comment, err error) {
	var out struct {
		Mode     string    `json:"mode"`
		Comments []Comment `json:"comments"`
	}
	err = c.do(ctx, "POST", "/v1/comments/read", map[string]string{"host": host}, &out, false)
	return out.Mode, out.Comments, err
}

// PostComment is POST /v1/comments; parent "" posts at the top level.
func (c *Client) PostComment(ctx context.Context, host, parent, body string) (string, error) {
	in := map[string]string{"id": proto.NewV7(time.Now()).String(), "host": host, "body": body}
	if parent != "" {
		in["parent_id"] = parent
	}
	var out Comment
	err := c.do(ctx, "POST", "/v1/comments", in, &out, false)
	return out.ID, err
}

// ConversationMember is one member of GET /v1/conversations/{id}.
type ConversationMember struct {
	AccountID proto.ID `json:"account_id"`
	State     string   `json:"state"`
}

// Conversation is GET /v1/conversations/{id}: each member's state (a DM's
// other member is "request" until they accept).
func (c *Client) Conversation(ctx context.Context, id proto.ID) ([]ConversationMember, error) {
	var out struct {
		Members []ConversationMember `json:"members"`
	}
	err := c.do(ctx, "GET", "/v1/conversations/"+id.String(), nil, &out, false)
	return out.Members, err
}

// ConversationStates is GET /v1/conversations: each conversation's state
// for the caller (accepted, request or deleted).
func (c *Client) ConversationStates(ctx context.Context) (map[proto.ID]string, error) {
	var out struct {
		Conversations []struct {
			ID    proto.ID `json:"id"`
			State string   `json:"state"`
		} `json:"conversations"`
	}
	if err := c.do(ctx, "GET", "/v1/conversations", nil, &out, false); err != nil {
		return nil, err
	}
	m := map[proto.ID]string{}
	for _, cv := range out.Conversations {
		m[cv.ID] = cv.State
	}
	return m, nil
}

// DeleteAccount is POST /v1/account/delete (auth §8): for an account with
// no sign-in method, as the agents' account is, no re-authentication.
func (c *Client) DeleteAccount(ctx context.Context) error {
	return c.do(ctx, "POST", "/v1/account/delete", map[string]any{}, nil, false)
}

// AgentSignIn is POST /v1/auth/agent: the plain-dev CLI's sign-in with
// its 256-bit secret (the server keeps only its hash). A device id the
// server never saw gets an unbound session, to enroll it.
func (c *Client) AgentSignIn(ctx context.Context, account, device proto.ID, secret string) (*SignedIn, error) {
	var out SignedIn
	err := c.do(ctx, "POST", "/v1/auth/agent", map[string]any{"account_id": account, "device_id": device, "secret": secret}, &out, false)
	return &out, err
}

// TeamSignIn is POST /v1/auth/team: Plain Team's own sign-in with its
// 256-bit secret, bound to its existing device. It answers as the review
// sign-in does.
func (c *Client) TeamSignIn(ctx context.Context, account, device proto.ID, secret string) (*SignedIn, error) {
	var out SignedIn
	err := c.do(ctx, "POST", "/v1/auth/team", map[string]any{"account_id": account, "device_id": device, "secret": secret}, &out, false)
	return &out, err
}
