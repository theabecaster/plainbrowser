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
	// ManageURL and BroadcastURL override the channel management and broadcast hosts
	// the same way (tests, or a host Apple moves).
	ManageURL    map[Environment]string
	BroadcastURL map[Environment]string
	HTTP         *http.Client // nil: an HTTP/2-only client with a 10 s per-request timeout
}

// Client is the real APNs provider client. Safe for concurrent use.
type Client struct {
	teamID string
	keyID  string
	key    *ecdsa.PrivateKey
	now    func() time.Time
	base   map[Environment]string
	http   *http.Client
	// manage and broadcast are the channel hosts [CHAN], [BCAST].
	manage    map[Environment]string
	broadcast map[Environment]string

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
		manage: map[Environment]string{}, broadcast: map[Environment]string{},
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
	for env, u := range defaultManage {
		c.manage[env] = u
	}
	for env, u := range c.base {
		// [BCAST]'s connection section: the same hosts as device pushes.
		c.broadcast[env] = u
	}
	for _, o := range []struct {
		dst map[Environment]string
		src map[Environment]string
	}{{c.manage, cfg.ManageURL}, {c.broadcast, cfg.BroadcastURL}} {
		for env, u := range o.src {
			if _, ok := defaultBase[env]; !ok {
				return nil, errors.New("apns: base URL for an unknown environment")
			}
			o.dst[env] = strings.TrimRight(u, "/")
		}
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

// Broadcast push notifications (Live Activities on a channel, iOS 18). Each
// line below was read on developer.apple.com on 2026-12-09:
//
//   - [CHAN] /documentation/usernotifications/sending-channel-management-requests-to-apns:
//     channels are managed on "api-manage-broadcast.sandbox.push.apple.com:2195"
//     (development) and "api-manage-broadcast.push.apple.com:2196" (production) over
//     HTTP/2 with the same provider token; create is POST /1/apps/<bundleId>/channels
//     with {"message-storage-policy": 0|1, "push-type": "LiveActivity"}, answered 201
//     with the channel in the apns-channel-id header and an empty body; delete is
//     DELETE /1/apps/<bundleId>/channels with apns-channel-id, answered 204. "Up to
//     10,000 channels for your app in the development and production environment,
//     respectively." "Channels can't be shared across environments." "Don't make
//     assumptions on the channel ID size." "APNs may still deliver stored messages
//     after you delete the channel." Most Recent Message Stored keeps a message "for
//     a maximum duration of 8 hours".
//   - [BCAST] /documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns:
//     POST /4/broadcasts/apps/<bundle ID> with apns-channel-id, apns-expiration
//     (required; nonzero stores until then), apns-priority (10, 5 or 1) and
//     apns-push-type liveactivity; payload at most 5 KB (5,120 bytes); 200 on success.
//     UNVERIFIED, the host: the page's connection section names
//     "api.sandbox.push.apple.com:443" and "api.push.apple.com:443", but its own
//     sample request shows "host = api-broadcast.sandbox.push.apple.com". This client
//     follows the connection section; the device check (plan §15 C12) settles it, and
//     Config.BroadcastURL changes it without code.
//   - Error reasons ([ERRS] /documentation/usernotifications/handling-error-responses-from-apns):
//     400 MissingChannelId, BadChannelId, ChannelNotRegistered, CannotCreateChannelConfig
//     (the channel limit), BadExpirationDate.

// MaxBroadcastPayload is a broadcast's payload limit [BCAST].
const MaxBroadcastPayload = 5120

// maxChannelID bounds a channel id APNs hands back. Apple says not to assume its size
// [CHAN]; 512 bytes leaves room while keeping a hostile answer out of the database.
const maxChannelID = 512

var defaultManage = map[Environment]string{
	Sandbox:    "https://api-manage-broadcast.sandbox.push.apple.com:2195",
	Production: "https://api-manage-broadcast.push.apple.com:2196",
}

// Broadcast is one push on a channel.
type Broadcast struct {
	Channel    string    // apns-channel-id
	Priority   int       // apns-priority: 10, 5 or 1; 0 means 10
	Expiration time.Time // apns-expiration, required by APNs; must not be zero here
	Payload    []byte
}

// Broadcaster manages channels and sends on them.
type Broadcaster interface {
	// CreateChannel makes a Live Activity channel with the storage policy and returns
	// its id. A Result that is not 201 comes back with an empty id and a nil error.
	CreateChannel(ctx context.Context, env Environment, bundle string, storagePolicy int) (string, Result, error)
	// DeleteChannel deletes a channel (204 on success).
	DeleteChannel(ctx context.Context, env Environment, bundle, channel string) (Result, error)
	// Broadcast sends one push on a channel (200 on success).
	Broadcast(ctx context.Context, env Environment, bundle string, b Broadcast) (Result, error)
	// ListChannels reads every channel of the app in env (200 on success).
	ListChannels(ctx context.Context, env Environment, bundle string) ([]string, Result, error)
}

var _ Broadcaster = (*Client)(nil)

// ValidateChannel checks a channel id: base64 text, 1 to 512 bytes.
func ValidateChannel(s string) error {
	if len(s) < 1 || len(s) > maxChannelID {
		return invalid("channel id is not 1 to 512 bytes")
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '+' || c == '/' || c == '=' || c == '-' || c == '_') {
			return invalid("channel id is not base64")
		}
	}
	return nil
}

// ValidateBroadcast checks a broadcast the way Broadcast does before any network call.
func ValidateBroadcast(env Environment, bundle string, b Broadcast) error {
	if _, ok := defaultBase[env]; !ok {
		return invalid("unknown environment")
	}
	if bundle == "" || !headerSafe(bundle) || strings.ContainsAny(bundle, "/?#% ") {
		return invalid("bad bundle id")
	}
	if err := ValidateChannel(b.Channel); err != nil {
		return err
	}
	if len(b.Payload) == 0 || len(b.Payload) > MaxBroadcastPayload {
		return invalid("broadcast payload empty or over 5120 bytes")
	}
	if b.Priority != 0 && b.Priority != 1 && b.Priority != 5 && b.Priority != 10 {
		return invalid("priority is not 0, 1, 5 or 10")
	}
	if b.Expiration.IsZero() || b.Expiration.Unix() <= 0 {
		// Plain's channels store the most recent message (policy 1); a zero expiration
		// would store nothing [BCAST], so it is refused here.
		return invalid("a broadcast needs an expiration")
	}
	return nil
}

func (c *Client) manageURL(env Environment, bundle string) string {
	return c.manage[env] + "/1/apps/" + bundle + "/channels"
}

// do sends one request with the provider token and reads the answer like Send.
func (c *Client) do(ctx context.Context, method, url string, body []byte, header map[string]string) (Result, http.Header, error) {
	jwt, err := c.providerToken()
	if err != nil {
		return Result{}, nil, err
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rd)
	if err != nil {
		return Result{}, nil, errors.New("apns: building the request failed")
	}
	req.Header.Set("authorization", "bearer "+jwt)
	for k, v := range header {
		req.Header.Set(k, v)
	}
	if body != nil {
		req.Header.Set("content-type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return Result{}, nil, scrub(err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxDrain))
		resp.Body.Close()
	}()
	res := Result{Status: resp.StatusCode, ApnsID: resp.Header.Get("apns-request-id")}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return res, resp.Header, nil
	}
	b, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrorBody))
	res.Reason, _ = parseErrorBody(b)
	if res.Status == http.StatusForbidden && (res.Reason == "ExpiredProviderToken" || res.Reason == "InvalidProviderToken") {
		c.dropToken(jwt)
	}
	return res, resp.Header, nil
}

// CreateChannel implements Broadcaster [CHAN].
func (c *Client) CreateChannel(ctx context.Context, env Environment, bundle string, storagePolicy int) (string, Result, error) {
	if _, ok := defaultBase[env]; !ok || bundle == "" || !headerSafe(bundle) || strings.ContainsAny(bundle, "/?#% ") ||
		(storagePolicy != 0 && storagePolicy != 1) {
		return "", Result{}, invalid("bad channel request")
	}
	body, _ := json.Marshal(struct {
		Policy   int    `json:"message-storage-policy"`
		PushType string `json:"push-type"`
	}{storagePolicy, "LiveActivity"})
	res, h, err := c.do(ctx, http.MethodPost, c.manageURL(env, bundle), body, nil)
	if err != nil || res.Status != http.StatusCreated {
		return "", res, err
	}
	id := h.Get("apns-channel-id")
	if ValidateChannel(id) != nil {
		return "", Result{Status: http.StatusBadGateway, Reason: "BadChannelIdAnswer"}, nil
	}
	return id, res, nil
}

// DeleteChannel implements Broadcaster [CHAN].
func (c *Client) DeleteChannel(ctx context.Context, env Environment, bundle, channel string) (Result, error) {
	if _, ok := defaultBase[env]; !ok || ValidateChannel(channel) != nil || bundle == "" || !headerSafe(bundle) ||
		strings.ContainsAny(bundle, "/?#% ") {
		return Result{}, invalid("bad channel request")
	}
	res, _, err := c.do(ctx, http.MethodDelete, c.manageURL(env, bundle), nil, map[string]string{"apns-channel-id": channel})
	return res, err
}

// ListChannels implements Broadcaster [CHAN] "Read all channel IDs for a bundle
// ID": GET /1/apps/<bundleId>/all-channels, 200 with {"channels": [...]}.
// UNVERIFIED: the page says both "the body of the response empty" and that the
// body holds "channels"; this reads the body and takes an empty one as no list.
func (c *Client) ListChannels(ctx context.Context, env Environment, bundle string) ([]string, Result, error) {
	if _, ok := defaultBase[env]; !ok || bundle == "" || !headerSafe(bundle) || strings.ContainsAny(bundle, "/?#% ") {
		return nil, Result{}, invalid("bad channel request")
	}
	jwt, err := c.providerToken()
	if err != nil {
		return nil, Result{}, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.manage[env]+"/1/apps/"+bundle+"/all-channels", nil)
	if err != nil {
		return nil, Result{}, errors.New("apns: building the request failed")
	}
	req.Header.Set("authorization", "bearer "+jwt)
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, Result{}, scrub(err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxDrain))
		resp.Body.Close()
	}()
	// 10,000 channels of at most 512 bytes each, quoted: bounded well below 8 MiB.
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	res := Result{Status: resp.StatusCode, ApnsID: resp.Header.Get("apns-request-id")}
	if res.Status != http.StatusOK {
		res.Reason, _ = parseErrorBody(body)
		if res.Status == http.StatusForbidden && (res.Reason == "ExpiredProviderToken" || res.Reason == "InvalidProviderToken") {
			c.dropToken(jwt)
		}
		return nil, res, nil
	}
	if len(bytes.TrimSpace(body)) == 0 {
		return nil, res, nil // no list: nothing is deleted on its word
	}
	var v struct {
		Channels []string `json:"channels"`
	}
	if json.Unmarshal(body, &v) != nil {
		return nil, Result{Status: http.StatusBadGateway, Reason: "BadListAnswer"}, nil
	}
	out := v.Channels[:0]
	for _, id := range v.Channels {
		if ValidateChannel(id) == nil {
			out = append(out, id)
		}
	}
	return out, res, nil
}

// Broadcast implements Broadcaster [BCAST]. No apns-topic: the path names the app.
func (c *Client) Broadcast(ctx context.Context, env Environment, bundle string, b Broadcast) (Result, error) {
	if err := ValidateBroadcast(env, bundle, b); err != nil {
		return Result{}, err
	}
	priority := b.Priority
	if priority == 0 {
		priority = 10
	}
	res, _, err := c.do(ctx, http.MethodPost, c.broadcast[env]+"/4/broadcasts/apps/"+bundle, b.Payload, map[string]string{
		"apns-channel-id": b.Channel,
		"apns-push-type":  "liveactivity",
		"apns-priority":   strconv.Itoa(priority),
		"apns-expiration": strconv.FormatInt(b.Expiration.Unix(), 10),
	})
	return res, err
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
