package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/clock"
)

const (
	testTeam  = "TEAM123456"
	testKeyID = "KEY1234567"
	testToken = "0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9"
)

var t0 = time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)

type seen struct {
	proto  int
	method string
	path   string
	header http.Header
	body   []byte
}

// harness is an HTTP/2 TLS test server standing in for APNs.
type harness struct {
	srv    *httptest.Server
	clk    *clock.Fake
	key    *ecdsa.PrivateKey
	client *Client

	mu      sync.Mutex
	reqs    []seen
	respond func(w http.ResponseWriter, r *http.Request)
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	h := &harness{clk: clock.NewFake(t0)}
	h.srv = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		h.mu.Lock()
		h.reqs = append(h.reqs, seen{r.ProtoMajor, r.Method, r.URL.Path, r.Header.Clone(), body})
		respond := h.respond
		h.mu.Unlock()
		if respond != nil {
			respond(w, r)
			return
		}
		w.Header().Set("apns-id", "11111111-2222-4333-8444-555555555555")
		w.WriteHeader(http.StatusOK)
	}))
	h.srv.EnableHTTP2 = true
	h.srv.StartTLS()
	t.Cleanup(h.srv.Close)
	var err error
	h.key, err = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	h.client, err = New(Config{
		TeamID: testTeam, KeyID: testKeyID, Key: h.key, Now: h.clk.Now,
		BaseURL: map[Environment]string{Sandbox: h.srv.URL, Production: h.srv.URL + "/"},
		HTTP:    h.srv.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func (h *harness) setRespond(fn func(w http.ResponseWriter, r *http.Request)) {
	h.mu.Lock()
	h.respond = fn
	h.mu.Unlock()
}

func (h *harness) requests() []seen {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]seen(nil), h.reqs...)
}

func (h *harness) lastAuth(t *testing.T) string {
	t.Helper()
	r := h.requests()
	if len(r) == 0 {
		t.Fatal("no request arrived")
	}
	return r[len(r)-1].header.Get("Authorization")
}

func (h *harness) send(t *testing.T, n Notification) Result {
	t.Helper()
	res, err := h.client.Send(context.Background(), Sandbox, n)
	if err != nil {
		t.Fatalf("Send: %v", err)
	}
	return res
}

func basic() Notification {
	return Notification{Token: testToken, Topic: "com.example.app", Payload: []byte(`{"aps":{"alert":"hi"}}`)}
}

func TestRequestShape(t *testing.T) {
	h := newHarness(t)
	exp := time.Unix(1800000000, 0)
	cases := []struct {
		name string
		env  Environment
		n    Notification
		want map[string]string // "" means the header must be absent
	}{
		{
			name: "alert with collapse id and expiration",
			env:  Sandbox,
			n: Notification{Token: testToken, Topic: "com.example.app", CollapseID: "chat-42",
				Expiration: exp, ID: "123e4567-e89b-42d3-a456-426614174000",
				Payload: []byte(`{"aps":{"alert":{"title":"A","body":"B"}}}`)},
			want: map[string]string{
				"Apns-Topic": "com.example.app", "Apns-Push-Type": "alert", "Apns-Priority": "10",
				"Apns-Expiration": "1800000000", "Apns-Collapse-Id": "chat-42",
				"Apns-Id": "123e4567-e89b-42d3-a456-426614174000", "Content-Type": "application/json",
			},
		},
		{
			name: "background priority 5",
			env:  Production,
			n: Notification{Token: "ab", Topic: "com.example.app", PushType: "background", Priority: 5,
				Expiration: exp, Payload: []byte(`{"aps":{"content-available":1}}`)},
			want: map[string]string{
				"Apns-Topic": "com.example.app", "Apns-Push-Type": "background", "Apns-Priority": "5",
				"Apns-Expiration": "1800000000", "Apns-Collapse-Id": "", "Apns-Id": "",
				"Content-Type": "application/json",
			},
		},
		{
			name: "zero expiration sends 0",
			env:  Sandbox,
			n:    basic(),
			want: map[string]string{
				"Apns-Topic": "com.example.app", "Apns-Push-Type": "alert", "Apns-Priority": "10",
				"Apns-Expiration": "0", "Apns-Collapse-Id": "", "Apns-Id": "",
				"Content-Type": "application/json",
			},
		},
	}
	for i, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res, err := h.client.Send(context.Background(), tc.env, tc.n)
			if err != nil {
				t.Fatal(err)
			}
			if !res.OK() || res.ApnsID != "11111111-2222-4333-8444-555555555555" || res.Reason != "" {
				t.Fatalf("result %+v", res)
			}
			reqs := h.requests()
			if len(reqs) != i+1 {
				t.Fatalf("%d requests, want %d", len(reqs), i+1)
			}
			r := reqs[i]
			if r.proto != 2 {
				t.Fatalf("proto HTTP/%d, want HTTP/2", r.proto)
			}
			if r.method != http.MethodPost || r.path != "/3/device/"+tc.n.Token {
				t.Fatalf("%s %s", r.method, r.path)
			}
			if !bytes.Equal(r.body, tc.n.Payload) {
				t.Fatalf("body %q", r.body)
			}
			for k, v := range tc.want {
				if _, present := r.header[k]; v == "" && present {
					t.Errorf("header %s present, want absent", k)
				} else if got := r.header.Get(k); got != v {
					t.Errorf("header %s = %q, want %q", k, got, v)
				}
			}
			auth := r.header.Get("Authorization")
			jwt, ok := strings.CutPrefix(auth, "bearer ")
			if !ok {
				t.Fatalf("authorization %q lacks the bearer prefix", auth)
			}
			verifyJWT(t, jwt, &h.key.PublicKey, t0.Unix())
		})
	}
}

func verifyJWT(t *testing.T, jwt string, pub *ecdsa.PublicKey, iat int64) {
	t.Helper()
	parts := strings.Split(jwt, ".")
	if len(parts) != 3 {
		t.Fatalf("jwt has %d segments", len(parts))
	}
	hb, err1 := b64.DecodeString(parts[0])
	cb, err2 := b64.DecodeString(parts[1])
	sig, err3 := b64.DecodeString(parts[2])
	if err1 != nil || err2 != nil || err3 != nil {
		t.Fatal("jwt segment is not unpadded base64url")
	}
	if string(hb) != `{"alg":"ES256","kid":"`+testKeyID+`"}` {
		t.Fatalf("header %s", hb)
	}
	var claims map[string]any
	if err := json.Unmarshal(cb, &claims); err != nil {
		t.Fatal(err)
	}
	if len(claims) != 2 || claims["iss"] != testTeam || claims["iat"] != float64(iat) {
		t.Fatalf("claims %s", cb)
	}
	if len(sig) != 64 {
		t.Fatalf("signature is %d bytes, want 64", len(sig))
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	r, s := new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])
	if !ecdsa.Verify(pub, digest[:], r, s) {
		t.Fatal("signature does not verify")
	}
}

func TestTokenReuseAndRefresh(t *testing.T) {
	h := newHarness(t)
	h.send(t, basic())
	first := h.lastAuth(t)
	h.clk.Advance(49*time.Minute + 59*time.Second)
	h.send(t, basic())
	if h.lastAuth(t) != first {
		t.Fatal("token not reused under 50 minutes")
	}
	h.clk.Advance(time.Second)
	h.send(t, basic())
	second := h.lastAuth(t)
	if second == first {
		t.Fatal("token not refreshed at 50 minutes")
	}
	verifyJWT(t, strings.TrimPrefix(second, "bearer "), &h.key.PublicKey, t0.Add(50*time.Minute).Unix())
}

func forbidden(reason string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		io.WriteString(w, `{"reason":"`+reason+`"}`)
	}
}

func TestTokenDroppedOn403(t *testing.T) {
	for _, reason := range []string{"ExpiredProviderToken", "InvalidProviderToken"} {
		t.Run(reason+" older than 20 min", func(t *testing.T) {
			h := newHarness(t)
			h.send(t, basic())
			first := h.lastAuth(t)
			h.clk.Advance(25 * time.Minute)
			h.setRespond(forbidden(reason))
			if res := h.send(t, basic()); !res.AuthFailed() || res.Reason != reason {
				t.Fatalf("result %+v", res)
			}
			if h.lastAuth(t) != first {
				t.Fatal("the refused send did not carry the cached token")
			}
			h.setRespond(nil)
			h.send(t, basic())
			if h.lastAuth(t) == first {
				t.Fatal("next send reused the refused token")
			}
		})
		t.Run(reason+" younger than 20 min", func(t *testing.T) {
			h := newHarness(t)
			h.send(t, basic())
			first := h.lastAuth(t)
			h.clk.Advance(5 * time.Minute)
			h.setRespond(forbidden(reason))
			h.send(t, basic())
			h.setRespond(nil)
			h.send(t, basic())
			if h.lastAuth(t) != first {
				t.Fatal("minted a new token within 20 minutes of the last")
			}
			h.clk.Advance(15 * time.Minute) // 20 min since the mint
			h.send(t, basic())
			if h.lastAuth(t) == first {
				t.Fatal("dropped token kept past 20 minutes")
			}
		})
	}
	t.Run("MissingProviderToken keeps the token", func(t *testing.T) {
		h := newHarness(t)
		h.send(t, basic())
		first := h.lastAuth(t)
		h.clk.Advance(25 * time.Minute)
		h.setRespond(forbidden("MissingProviderToken"))
		h.send(t, basic())
		h.setRespond(nil)
		h.send(t, basic())
		if h.lastAuth(t) != first {
			t.Fatal("token dropped on MissingProviderToken")
		}
	})
}

func TestConcurrentSendsMintOnce(t *testing.T) {
	h := newHarness(t)
	var wg sync.WaitGroup
	errs := make(chan error, 100)
	for range 100 {
		wg.Go(func() {
			if _, err := h.client.Send(context.Background(), Sandbox, basic()); err != nil {
				errs <- err
			}
		})
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	reqs := h.requests()
	if len(reqs) != 100 {
		t.Fatalf("%d requests", len(reqs))
	}
	tokens := map[string]bool{}
	for _, r := range reqs {
		tokens[r.header.Get("Authorization")] = true
	}
	if len(tokens) != 1 {
		t.Fatalf("%d distinct tokens, want 1", len(tokens))
	}
}

func TestResultClassification(t *testing.T) {
	type flags struct{ ok, gone, auth, retry bool }
	cases := []struct {
		name   string
		status int
		body   string
		reason string
		ts     time.Time
		want   flags
	}{
		{"200", 200, "", "", time.Time{}, flags{ok: true}},
		{"400 BadDeviceToken", 400, `{"reason":"BadDeviceToken"}`, "BadDeviceToken", time.Time{}, flags{gone: true}},
		{"400 DeviceTokenNotForTopic", 400, `{"reason":"DeviceTokenNotForTopic"}`, "DeviceTokenNotForTopic", time.Time{}, flags{gone: true}},
		{"400 BadTopic", 400, `{"reason":"BadTopic"}`, "BadTopic", time.Time{}, flags{}},
		{"403 InvalidProviderToken", 403, `{"reason":"InvalidProviderToken"}`, "InvalidProviderToken", time.Time{}, flags{auth: true}},
		{"403 ExpiredProviderToken", 403, `{"reason":"ExpiredProviderToken"}`, "ExpiredProviderToken", time.Time{}, flags{auth: true}},
		{"410 Unregistered", 410, `{"reason":"Unregistered","timestamp":1764849600123}`, "Unregistered", time.UnixMilli(1764849600123).UTC(), flags{gone: true}},
		{"410 ExpiredToken", 410, `{"reason":"ExpiredToken"}`, "ExpiredToken", time.Time{}, flags{gone: true}},
		{"413 PayloadTooLarge", 413, `{"reason":"PayloadTooLarge"}`, "PayloadTooLarge", time.Time{}, flags{}},
		{"429 TooManyRequests", 429, `{"reason":"TooManyRequests"}`, "TooManyRequests", time.Time{}, flags{retry: true}},
		{"500", 500, `{"reason":"InternalServerError"}`, "InternalServerError", time.Time{}, flags{retry: true}},
		{"503 Shutdown", 503, `{"reason":"Shutdown"}`, "Shutdown", time.Time{}, flags{retry: true}},
		{"502 garbage body", 502, `<html>bad gateway</html>`, "", time.Time{}, flags{retry: true}},
		{"400 garbage body", 400, `{"reason":`, "", time.Time{}, flags{}},
		{"400 timestamp ignored off 410", 400, `{"reason":"BadTopic","timestamp":1764849600123}`, "BadTopic", time.Time{}, flags{}},
	}
	h := newHarness(t)
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h.setRespond(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("apns-id", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.body)
			})
			res := h.send(t, basic())
			got := flags{res.OK(), res.TokenGone(), res.AuthFailed(), res.Retryable()}
			if got != tc.want || res.Status != tc.status || res.Reason != tc.reason ||
				!res.Timestamp.Equal(tc.ts) || res.ApnsID != "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" {
				t.Fatalf("result %+v flags %+v, want reason %q ts %v flags %+v", res, got, tc.reason, tc.ts, tc.want)
			}
		})
	}
}

func TestValidationRefusesBeforeNetwork(t *testing.T) {
	h := newHarness(t)
	mod := func(f func(*Notification)) Notification { n := basic(); f(&n); return n }
	cases := []struct {
		name string
		env  Environment
		n    Notification
	}{
		{"unknown environment", "staging", basic()},
		{"empty environment", "", basic()},
		{"empty token", Sandbox, mod(func(n *Notification) { n.Token = "" })},
		{"uppercase token", Sandbox, mod(func(n *Notification) { n.Token = "ABCDEF" })},
		{"token with a slash", Sandbox, mod(func(n *Notification) { n.Token = "ab/../cd" })},
		{"token with a query", Sandbox, mod(func(n *Notification) { n.Token = "ab?x=1" })},
		{"token over 200", Sandbox, mod(func(n *Notification) { n.Token = strings.Repeat("a", 201) })},
		{"empty topic", Sandbox, mod(func(n *Notification) { n.Topic = "" })},
		{"empty payload", Sandbox, mod(func(n *Notification) { n.Payload = nil })},
		{"payload over 4096", Sandbox, mod(func(n *Notification) { n.Payload = bytes.Repeat([]byte("x"), 4097) })},
		{"collapse id over 64", Sandbox, mod(func(n *Notification) { n.CollapseID = strings.Repeat("c", 65) })},
		{"priority 1", Sandbox, mod(func(n *Notification) { n.Priority = 1 })},
		{"priority 11", Sandbox, mod(func(n *Notification) { n.Priority = 11 })},
		{"topic with CRLF", Sandbox, mod(func(n *Notification) { n.Topic = "a\r\nX-Evil: 1" })},
		{"push type with LF", Sandbox, mod(func(n *Notification) { n.PushType = "alert\n" })},
		{"collapse id with CR", Sandbox, mod(func(n *Notification) { n.CollapseID = "a\rb" })},
		{"id not a UUID", Sandbox, mod(func(n *Notification) { n.ID = "not-a-uuid\r\n" })},
		{"expiration before 1970", Sandbox, mod(func(n *Notification) { n.Expiration = time.Unix(-5, 0) })},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := h.client.Send(context.Background(), tc.env, tc.n)
			if !errors.Is(err, ErrInvalid) {
				t.Fatalf("err %v, want ErrInvalid", err)
			}
			if Validate(tc.env, tc.n) == nil {
				t.Fatal("Validate accepted it")
			}
		})
	}
	if n := len(h.requests()); n != 0 {
		t.Fatalf("server saw %d requests", n)
	}
	// The edges are accepted.
	ok := mod(func(n *Notification) {
		n.Token = strings.Repeat("f", 200)
		n.Payload = bytes.Repeat([]byte("x"), 4096)
		n.CollapseID = strings.Repeat("c", 64)
		n.Priority = 5
	})
	if err := Validate(Production, ok); err != nil {
		t.Fatal(err)
	}
}

func TestNewValidates(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	p384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	cases := []struct {
		name string
		cfg  Config
	}{
		{"no key", Config{TeamID: testTeam, KeyID: testKeyID}},
		{"P-384 key", Config{TeamID: testTeam, KeyID: testKeyID, Key: p384}},
		{"short team", Config{TeamID: "TEAM", KeyID: testKeyID, Key: key}},
		{"lowercase key id", Config{TeamID: testTeam, KeyID: "key1234567", Key: key}},
		{"unknown base env", Config{TeamID: testTeam, KeyID: testKeyID, Key: key,
			BaseURL: map[Environment]string{"dev": "https://127.0.0.1"}}},
	}
	for _, tc := range cases {
		if _, err := New(tc.cfg); err == nil {
			t.Errorf("%s: New accepted it", tc.name)
		}
	}
	c, err := New(Config{TeamID: testTeam, KeyID: testKeyID, Key: key})
	if err != nil {
		t.Fatal(err)
	}
	tr, ok := c.http.Transport.(*http.Transport)
	if !ok || tr.Protocols == nil || !tr.Protocols.HTTP2() || tr.Protocols.HTTP1() || c.http.Timeout != 10*time.Second {
		t.Fatal("default client is not HTTP/2-only with a 10 s timeout")
	}
	if c.base[Sandbox] != "https://api.sandbox.push.apple.com" || c.base[Production] != "https://api.push.apple.com" {
		t.Fatalf("default hosts %v", c.base)
	}
}

func TestTransportFailureHidesSecrets(t *testing.T) {
	h := newHarness(t)
	h.srv.Close()
	_, err := h.client.Send(context.Background(), Sandbox, basic())
	if err == nil {
		t.Fatal("no error from a closed server")
	}
	msg := err.Error()
	for _, secret := range []string{testToken, "bearer", "/3/device", "eyJ"} {
		if strings.Contains(msg, secret) {
			t.Fatalf("error %q contains %q", msg, secret)
		}
	}
}

func TestContextCancelReturnsPromptly(t *testing.T) {
	h := newHarness(t)
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	h.setRespond(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-release:
		}
	})
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	_, err := h.client.Send(ctx, Sandbox, basic())
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err %v, want DeadlineExceeded", err)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Fatalf("took %v", d)
	}
	if strings.Contains(err.Error(), testToken) {
		t.Fatal("error holds the token")
	}
}

func FuzzParseErrorBody(f *testing.F) {
	for _, s := range []string{
		`{"reason":"Unregistered","timestamp":1764849600123}`,
		`{"reason":"BadDeviceToken"}`,
		`{"reason":42,"timestamp":"x"}`,
		`{"timestamp":-1}`,
		`[]`, `null`, ``, `{"reason":`, "\xff\xfe",
		`{"reason":"a","reason":"b"}`,
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, body []byte) {
		reason, ts := parseErrorBody(body)
		if (reason != "" || !ts.IsZero()) && !json.Valid(body) {
			t.Fatalf("got reason %q ts %v from invalid JSON", reason, ts)
		}
		if len(reason) > 128 {
			t.Fatalf("reason of %d bytes", len(reason))
		}
		if !ts.IsZero() && ts.UnixMilli() <= 0 {
			t.Fatalf("non-positive timestamp %v", ts)
		}
	})
}
