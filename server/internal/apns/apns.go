// Package apns sends push notifications through Apple's APNs provider API
// over HTTP/2 with token-based (ES256 JWT) authentication.
//
// Nothing here logs. Errors never carry the device token, the provider
// token, the key or the payload.
package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Environment picks the APNs host.
type Environment string

const (
	Sandbox    Environment = "sandbox"    // https://api.sandbox.push.apple.com
	Production Environment = "production" // https://api.push.apple.com
)

var defaultBase = map[Environment]string{
	Sandbox:    "https://api.sandbox.push.apple.com",
	Production: "https://api.push.apple.com",
}

// Limits from Apple's documentation.
const (
	MaxPayload    = 4096 // bytes, for every push type except VoIP (5120)
	MaxCollapseID = 64   // bytes
	maxTokenHex   = 200  // device tokens are 64 hex today; leave room
	maxErrorBody  = 4 << 10
	maxDrain      = 64 << 10
)

// Provider token timing. Apple rejects tokens older than 60 minutes and
// answers TooManyProviderTokenUpdates when a provider mints more often than
// every 20 minutes.
const (
	tokenRefresh = 50 * time.Minute
	tokenMinAge  = 20 * time.Minute
)

// Notification is one push. Payload is the finished JSON body (at most 4096 bytes).
type Notification struct {
	Token      string    // the device token, lowercase hex
	Topic      string    // apns-topic (the bundle id)
	PushType   string    // apns-push-type; "" means "alert"
	CollapseID string    // apns-collapse-id; "" omits the header (at most 64 bytes)
	Priority   int       // apns-priority: 10 or 5; 0 means 10
	Expiration time.Time // apns-expiration as Unix seconds; the zero time sends "0"
	ID         string    // apns-id (a UUID); "" lets APNs choose
	Payload    []byte
}

// Result is APNs's answer to one push that got an HTTP answer.
type Result struct {
	Status    int       // HTTP status
	Reason    string    // the "reason" member of an error body, "" on 200
	ApnsID    string    // the apns-id response header
	Timestamp time.Time // for 410: when APNs says the token stopped being valid (the body's "timestamp", Unix ms); else zero
}

// OK reports a delivered push (200).
func (r Result) OK() bool { return r.Status == http.StatusOK }

// TokenGone reports that the device token must be forgotten: any 410
// (Unregistered, ExpiredToken), or 400 BadDeviceToken / DeviceTokenNotForTopic.
func (r Result) TokenGone() bool {
	switch r.Status {
	case http.StatusGone:
		return true
	case http.StatusBadRequest:
		return r.Reason == "BadDeviceToken" || r.Reason == "DeviceTokenNotForTopic"
	}
	return false
}

// AuthFailed reports a 403 about the provider token.
func (r Result) AuthFailed() bool {
	if r.Status != http.StatusForbidden {
		return false
	}
	switch r.Reason {
	case "InvalidProviderToken", "ExpiredProviderToken", "MissingProviderToken":
		return true
	}
	return false
}

// Retryable reports a push worth sending again later: 429 or any 5xx.
func (r Result) Retryable() bool {
	return r.Status == http.StatusTooManyRequests || (r.Status >= 500 && r.Status <= 599)
}

// Sender sends one push. err is non-nil only when no HTTP answer was obtained (network, timeout, ctx);
// such a push may or may not have been delivered.
type Sender interface {
	Send(ctx context.Context, env Environment, n Notification) (Result, error)
}

// ErrInvalid wraps every validation error: the push was refused before
// any network call.
var ErrInvalid = errors.New("apns: invalid notification")

func invalid(what string) error { return fmt.Errorf("%w: %s", ErrInvalid, what) }

// Validate checks a push the way Send does before any network call.
func Validate(env Environment, n Notification) error {
	if _, ok := defaultBase[env]; !ok {
		return invalid("unknown environment")
	}
	if !isLowerHex(n.Token, maxTokenHex) {
		return invalid("device token is not 1 to 200 lowercase hex characters")
	}
	if n.Topic == "" {
		return invalid("empty topic")
	}
	if len(n.Payload) == 0 {
		return invalid("empty payload")
	}
	if len(n.Payload) > MaxPayload {
		return invalid("payload over 4096 bytes")
	}
	if len(n.CollapseID) > MaxCollapseID {
		return invalid("collapse id over 64 bytes")
	}
	if n.Priority != 0 && n.Priority != 5 && n.Priority != 10 {
		return invalid("priority is not 0, 5 or 10")
	}
	if !n.Expiration.IsZero() && n.Expiration.Unix() < 0 {
		return invalid("expiration before 1970")
	}
	if n.ID != "" && !isUUID(n.ID) {
		return invalid("apns-id is not a UUID")
	}
	for _, v := range [...]string{n.Topic, n.PushType, n.CollapseID} {
		if !headerSafe(v) {
			return invalid("header value holds a control character")
		}
	}
	return nil
}

func isLowerHex(s string, max int) bool {
	if len(s) < 1 || len(s) > max {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func isUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
				return false
			}
		}
	}
	return true
}

// headerSafe refuses CR, LF and every other control character.
func headerSafe(s string) bool {
	for i := 0; i < len(s); i++ {
		if c := s[i]; c < 0x20 || c == 0x7f {
			return false
		}
	}
	return true
}

// Config builds a Client.
type Config struct {
	TeamID string            // iss
	KeyID  string            // kid
	Key    *ecdsa.PrivateKey // the P-256 key of the .p8
	Now    func() time.Time  // nil: time.Now
	// BaseURL overrides the host per environment, for tests only (e.g. {Sandbox: srv.URL}).
	BaseURL map[Environment]string
	HTTP    *http.Client // nil: an HTTP/2-only client with a 10 s per-request timeout
}

// Client is the real APNs provider client. Safe for concurrent use.
type Client struct {
	teamID string
	keyID  string
	key    *ecdsa.PrivateKey
	now    func() time.Time
	base   map[Environment]string
	http   *http.Client

	mu       sync.Mutex // guards the cached provider token; held while minting
	jwt      string
	mintedAt time.Time
	dropped  bool // APNs refused jwt; mint a new one once tokenMinAge allows
}

var _ Sender = (*Client)(nil)

// New validates cfg and returns a Client.
func New(cfg Config) (*Client, error) {
	if cfg.Key == nil || cfg.Key.Curve != elliptic.P256() || cfg.Key.D == nil {
		return nil, errors.New("apns: key is not a P-256 private key")
	}
	if !isAppleID(cfg.TeamID) {
		return nil, errors.New("apns: team id is not 10 uppercase alphanumerics")
	}
	if !isAppleID(cfg.KeyID) {
		return nil, errors.New("apns: key id is not 10 uppercase alphanumerics")
	}
	c := &Client{
		teamID: cfg.TeamID, keyID: cfg.KeyID, key: cfg.Key,
		now: cfg.Now, http: cfg.HTTP, base: map[Environment]string{},
	}
	if c.now == nil {
		c.now = time.Now
	}
	for env, u := range defaultBase {
		c.base[env] = u
	}
	for env, u := range cfg.BaseURL {
		if _, ok := defaultBase[env]; !ok {
			return nil, errors.New("apns: base URL for an unknown environment")
		}
		c.base[env] = strings.TrimRight(u, "/")
	}
	if c.http == nil {
		c.http = defaultHTTPClient()
	}
	return c, nil
}

func isAppleID(s string) bool {
	if len(s) != 10 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; !(c >= '0' && c <= '9' || c >= 'A' && c <= 'Z') {
			return false
		}
	}
	return true
}

// defaultHTTPClient speaks HTTP/2 only (APNs has no HTTP/1), keeps
// connections open as Apple asks, and pings idle ones so a dead
// connection is noticed before a push is lost on it.
func defaultHTTPClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetHTTP2(true)
	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	tr := &http.Transport{
		Proxy:               http.ProxyFromEnvironment,
		DialContext:         dialer.DialContext,
		TLSClientConfig:     &tls.Config{MinVersion: tls.VersionTLS12},
		TLSHandshakeTimeout: 10 * time.Second,
		ForceAttemptHTTP2:   true,
		Protocols:           protocols,
		MaxIdleConns:        16,
		IdleConnTimeout:     30 * time.Minute,
		HTTP2: &http.HTTP2Config{
			SendPingTimeout: time.Minute,
			PingTimeout:     15 * time.Second,
		},
	}
	return &http.Client{
		Transport: tr,
		Timeout:   10 * time.Second,
		// APNs never redirects; never resend a push or its token elsewhere.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

var b64 = base64.RawURLEncoding

// providerToken returns the cached JWT or mints a new one. The lock is held
// while minting so concurrent sends mint once.
func (c *Client) providerToken() (string, error) {
	now := c.now()
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.jwt != "" {
		age := now.Sub(c.mintedAt)
		switch {
		case age < -time.Minute:
			// The clock moved back: the age is unknown, so mint.
		case !c.dropped && age < tokenRefresh:
			return c.jwt, nil
		case c.dropped && age < tokenMinAge:
			// Refused, but too young to replace without TooManyProviderTokenUpdates.
			return c.jwt, nil
		}
	}
	jwt, err := c.mint(now)
	if err != nil {
		return "", err
	}
	c.jwt, c.mintedAt, c.dropped = jwt, now, false
	return jwt, nil
}

func (c *Client) mint(now time.Time) (string, error) {
	header, _ := json.Marshal(struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}{"ES256", c.keyID})
	claims, _ := json.Marshal(struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
	}{c.teamID, now.Unix()})
	input := b64.EncodeToString(header) + "." + b64.EncodeToString(claims)
	digest := sha256.Sum256([]byte(input))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, digest[:])
	if err != nil {
		return "", errors.New("apns: signing the provider token failed")
	}
	// A JWS ES256 signature is raw r‖s, each 32 bytes big-endian.
	var sig [64]byte
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return input + "." + b64.EncodeToString(sig[:]), nil
}

// dropToken marks jwt refused, if it is still the cached one.
func (c *Client) dropToken(jwt string) {
	c.mu.Lock()
	if c.jwt == jwt {
		c.dropped = true
	}
	c.mu.Unlock()
}

// Send implements Sender.
func (c *Client) Send(ctx context.Context, env Environment, n Notification) (Result, error) {
	if err := Validate(env, n); err != nil {
		return Result{}, err
	}
	jwt, err := c.providerToken()
	if err != nil {
		return Result{}, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base[env]+"/3/device/"+n.Token, bytes.NewReader(n.Payload))
	if err != nil {
		return Result{}, errors.New("apns: building the request failed")
	}
	pushType := n.PushType
	if pushType == "" {
		pushType = "alert"
	}
	priority := n.Priority
	if priority == 0 {
		priority = 10
	}
	expiration := "0"
	if !n.Expiration.IsZero() {
		expiration = strconv.FormatInt(n.Expiration.Unix(), 10)
	}
	h := req.Header
	h.Set("authorization", "bearer "+jwt)
	h.Set("apns-topic", n.Topic)
	h.Set("apns-push-type", pushType)
	h.Set("apns-priority", strconv.Itoa(priority))
	h.Set("apns-expiration", expiration)
	if n.CollapseID != "" {
		h.Set("apns-collapse-id", n.CollapseID)
	}
	if n.ID != "" {
		h.Set("apns-id", n.ID)
	}
	h.Set("content-type", "application/json")

	resp, err := c.http.Do(req)
	if err != nil {
		return Result{}, scrub(err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxDrain))
		resp.Body.Close()
	}()
	res := Result{Status: resp.StatusCode, ApnsID: resp.Header.Get("apns-id")}
	if res.OK() {
		return res, nil
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrorBody))
	var ts time.Time
	res.Reason, ts = parseErrorBody(body)
	if res.Status == http.StatusGone {
		res.Timestamp = ts
	}
	if res.Status == http.StatusForbidden &&
		(res.Reason == "ExpiredProviderToken" || res.Reason == "InvalidProviderToken") {
		c.dropToken(jwt)
	}
	return res, nil
}

// scrub drops the URL (which holds the device token) from a transport error
// and keeps its class, so errors.Is still finds context errors.
func scrub(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) && ue.Err != nil {
		return fmt.Errorf("apns: %s: %w", ue.Op, ue.Err)
	}
	return errors.New("apns: request failed")
}

// parseErrorBody reads {"reason": "...", "timestamp": <ms>} leniently: a
// member of the wrong type is ignored, and a body that is not a JSON object
// yields nothing.
func parseErrorBody(body []byte) (reason string, ts time.Time) {
	var m map[string]json.RawMessage
	if json.Unmarshal(body, &m) != nil {
		return "", time.Time{}
	}
	if raw, ok := m["reason"]; ok {
		var s string
		if json.Unmarshal(raw, &s) == nil && len(s) <= 128 {
			reason = s
		}
	}
	if raw, ok := m["timestamp"]; ok {
		var ms int64
		if json.Unmarshal(raw, &ms) == nil && ms > 0 && ms < 1e15 {
			ts = time.UnixMilli(ms).UTC()
		}
	}
	return reason, ts
}
