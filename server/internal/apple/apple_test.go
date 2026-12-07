package apple_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/apple/appletest"
	"plainbrowser.com/server/internal/clock"
)

const (
	devAud  = "dev.abrahamgonzalez.plainbrowser.dev"
	prodAud = "dev.abrahamgonzalez.plainbrowser"
	// Vector V4.
	v4Nonce = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
	v4Hex   = "cf0931e168b49e987503caf18af6fe253b6b3d82a81008c3e8e1ee67c7c8dc55"
)

var t0 = time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)

func claims(over map[string]any) map[string]any {
	c := map[string]any{
		"iss": apple.Issuer, "aud": prodAud, "exp": t0.Unix() + 600, "iat": t0.Unix(),
		"sub": "001234.0a1b2c3d4e5f.0123", "nonce": v4Hex, "nonce_supported": true,
	}
	for k, v := range over {
		if v == nil {
			delete(c, k)
		} else {
			c[k] = v
		}
	}
	return c
}

func setup() (*appletest.Signer, *apple.KeyCache, *clock.Fake) {
	s := appletest.NewSigner("kid1")
	fc := clock.NewFake(t0)
	return s, apple.NewKeyCache(s, fc.Now), fc
}

func verify(keys apple.KeySource, token string) error {
	_, err := apple.VerifyIdentityToken(context.Background(), keys, token, []string{prodAud}, v4Nonce, t0)
	return err
}

func TestV4NonceHex(t *testing.T) {
	if got := apple.NonceHex(v4Nonce); got != v4Hex {
		t.Fatalf("%s", got)
	}
}

// A1: a valid token passes; each check broken alone fails with its code.
func TestIdentityTokenChecks(t *testing.T) {
	s, keys, _ := setup()
	id, err := apple.VerifyIdentityToken(context.Background(), keys, s.Token(claims(nil)), []string{devAud, prodAud}, v4Nonce, t0)
	if err != nil {
		t.Fatal(err)
	}
	if id.Sub != "001234.0a1b2c3d4e5f.0123" || id.Audience != prodAud || !id.IssuedAt.Equal(t0) || id.Nonce != v4Hex {
		t.Fatalf("%+v", id)
	}
	cases := []struct {
		name string
		over map[string]any
		want apple.Code
	}{
		{"iss", map[string]any{"iss": "https://appleid.apple.com/"}, apple.ErrToken},
		{"iss missing", map[string]any{"iss": nil}, apple.ErrToken},
		{"aud other app (A3)", map[string]any{"aud": devAud}, apple.ErrAudience},
		{"aud array", map[string]any{"aud": []string{prodAud}}, apple.ErrAudience},
		{"aud missing", map[string]any{"aud": nil}, apple.ErrAudience},
		{"aud services id (A4)", map[string]any{"aud": "com.plainbrowser.web"}, apple.ErrAudience},
		{"exp 61 s past (A5)", map[string]any{"exp": t0.Unix() - 61}, apple.ErrExpired},
		{"exp exactly 60 s past", map[string]any{"exp": t0.Unix() - 60}, apple.ErrExpired},
		{"exp missing", map[string]any{"exp": nil}, apple.ErrExpired},
		{"exp string", map[string]any{"exp": "9999999999"}, apple.ErrExpired},
		{"iat 601 s old (A5)", map[string]any{"iat": t0.Unix() - 601}, apple.ErrExpired},
		{"iat 61 s ahead (A5)", map[string]any{"iat": t0.Unix() + 61}, apple.ErrExpired},
		{"iat missing", map[string]any{"iat": nil}, apple.ErrExpired},
		{"nonce_supported false", map[string]any{"nonce_supported": false}, apple.ErrToken},
		{"nonce other", map[string]any{"nonce": strings.Repeat("0", 64)}, apple.ErrNonce},
		{"nonce missing", map[string]any{"nonce": nil}, apple.ErrNonce},
		{"nonce raw, not hashed", map[string]any{"nonce": v4Nonce}, apple.ErrNonce},
		{"sub empty", map[string]any{"sub": ""}, apple.ErrToken},
		{"sub 256 bytes", map[string]any{"sub": strings.Repeat("s", 256)}, apple.ErrToken},
		{"sub number", map[string]any{"sub": 5}, apple.ErrToken},
		{"sub missing", map[string]any{"sub": nil}, apple.ErrToken},
	}
	for _, c := range cases {
		if err := verify(keys, s.Token(claims(c.over))); err != c.want {
			t.Errorf("%s: got %v, want %s", c.name, err, c.want)
		}
	}
	// The boundaries that pass (A5): 599 s old, 59 s past exp, 59 s ahead.
	for name, over := range map[string]map[string]any{
		"iat 599 s old":       {"iat": t0.Unix() - 599},
		"iat 600 s old":       {"iat": t0.Unix() - 600},
		"exp 59 s past":       {"exp": t0.Unix() - 59},
		"iat 59 s ahead":      {"iat": t0.Unix() + 59},
		"nonce_supported nil": {"nonce_supported": nil},
		"sub 255 bytes":       {"sub": strings.Repeat("s", 255)},
		"extra claims":        {"email": "x@example.com", "is_private_email": "true"},
	} {
		if err := verify(keys, s.Token(claims(over))); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	// Check order: a token wrong in audience and expiry names the audience.
	if err := verify(keys, s.Token(claims(map[string]any{"aud": devAud, "exp": 1}))); err != apple.ErrAudience {
		t.Errorf("order: %v", err)
	}
}

// A2: algorithm confusion and shape.
func TestTokenShapeAndAlgorithms(t *testing.T) {
	s, keys, _ := setup()
	good := s.Token(claims(nil))
	parts := strings.Split(good, ".")
	enc := base64.RawURLEncoding
	payload, _ := json.Marshal(claims(nil))

	// HS256 signed with the RSA modulus as the HMAC key.
	hsHeader, _ := json.Marshal(map[string]any{"alg": "HS256", "kid": s.Kid})
	hsInput := enc.EncodeToString(hsHeader) + "." + enc.EncodeToString(payload)
	mac := hmac.New(sha256.New, s.Key.N.Bytes())
	mac.Write([]byte(hsInput))
	hs := hsInput + "." + enc.EncodeToString(mac.Sum(nil))

	noneHeader, _ := json.Marshal(map[string]any{"alg": "none", "kid": s.Kid})
	none := enc.EncodeToString(noneHeader) + "." + enc.EncodeToString(payload) + "."

	bad := map[string]string{
		"alg none":            none,
		"alg HS256":           hs,
		"alg RS512":           s.TokenWithHeader(map[string]any{"alg": "RS512", "kid": s.Kid}, claims(nil)),
		"alg rs256 lowercase": s.TokenWithHeader(map[string]any{"alg": "rs256", "kid": s.Kid}, claims(nil)),
		"alg array":           s.TokenWithHeader(map[string]any{"alg": []string{"RS256"}, "kid": s.Kid}, claims(nil)),
		"kid missing":         s.TokenWithHeader(map[string]any{"alg": "RS256"}, claims(nil)),
		"kid unknown":         s.TokenWithHeader(map[string]any{"alg": "RS256", "kid": "other"}, claims(nil)),
		"four parts":          good + ".AAAA",
		"two parts":           parts[0] + "." + parts[1],
		"empty":               "",
		"padded part":         parts[0] + "=." + parts[1] + "." + parts[2],
		"payload not object":  s.SignRaw([]byte(`{"alg":"RS256","kid":"kid1"}`), []byte(`[1]`)),
		"header not object":   s.SignRaw([]byte(`"RS256"`), payload),
		"duplicate claim":     s.SignRaw([]byte(`{"alg":"RS256","kid":"kid1"}`), append([]byte(`{"sub":"evil",`), payload[1:]...)),
		"duplicate alg":       s.SignRaw([]byte(`{"alg":"none","alg":"RS256","kid":"kid1"}`), payload),
		"signature tampered":  parts[0] + "." + parts[1] + "." + enc.EncodeToString([]byte(strings.Repeat("x", 256))),
		"payload swapped":     parts[0] + "." + enc.EncodeToString([]byte(strings.Replace(string(payload), "001234", "999999", 1))) + "." + parts[2],
		"over 4096 bytes":     s.Token(claims(map[string]any{"pad": strings.Repeat("p", 4096)})),
		"trailing JSON":       s.SignRaw([]byte(`{"alg":"RS256","kid":"kid1"}`), append(payload, []byte(`{}`)...)),
	}
	for name, tok := range bad {
		if err := verify(keys, tok); err != apple.ErrToken {
			t.Errorf("%s: got %v", name, err)
		}
	}
	// A token signed by another key under the known kid.
	other, _ := rsa.GenerateKey(rand.Reader, 2048)
	forged := &appletest.Signer{Key: other, Kid: s.Kid}
	if err := verify(keys, forged.Token(claims(nil))); err != apple.ErrToken {
		t.Errorf("forged: %v", err)
	}
}

// A6: the key set cache.
func TestKeyCache(t *testing.T) {
	ctx := context.Background()
	s, keys, fc := setup()
	if _, err := keys.Key(ctx, "kid1"); err != nil {
		t.Fatal(err)
	}
	if n := s.Fetches.Load(); n != 1 {
		t.Fatalf("fetches %d", n)
	}
	// A cached kid never fetches.
	for i := 0; i < 5; i++ {
		_, _ = keys.Key(ctx, "kid1")
	}
	if n := s.Fetches.Load(); n != 1 {
		t.Fatalf("cached lookups fetched: %d", n)
	}
	// An unknown kid inside 60 s of the last fetch fails without a fetch.
	if _, err := keys.Key(ctx, "nope"); err != apple.ErrToken || s.Fetches.Load() != 1 {
		t.Fatalf("%v, fetches %d", err, s.Fetches.Load())
	}
	// After 60 s an unknown kid triggers one refetch; 100 parallel unknown
	// kids cause one fetch.
	fc.Advance(61 * time.Second)
	release := make(chan struct{})
	s.SetFetchHook(func() { <-release })
	var wg sync.WaitGroup
	errs := make([]error, 100)
	for i := range errs {
		wg.Add(1)
		go func() { defer wg.Done(); _, errs[i] = keys.Key(ctx, "nope") }()
	}
	time.Sleep(100 * time.Millisecond)
	close(release)
	wg.Wait()
	s.SetFetchHook(nil)
	for _, err := range errs {
		if err != apple.ErrToken {
			t.Fatalf("parallel unknown kid: %v", err)
		}
	}
	if n := s.Fetches.Load(); n != 2 {
		t.Fatalf("100 parallel unknown kids caused %d fetches", n-1)
	}
	// A rotated key appears after the refetch.
	fc.Advance(61 * time.Second)
	k2, _ := rsa.GenerateKey(rand.Reader, 2048)
	s.SetKeys(appletest.JWKS(appletest.JWK{Kid: "kid1", Key: &s.Key.PublicKey}, appletest.JWK{Kid: "kid2", Key: &k2.PublicKey}))
	if _, err := keys.Key(ctx, "kid2"); err != nil {
		t.Fatalf("rotated key: %v", err)
	}
	// Refresh after 24 h; a failing refresh keeps the cached set until 72 h
	// after the last successful fetch.
	before := s.Fetches.Load()
	s.SetFetchErr(errors.New("down"))
	fc.Advance(25 * time.Hour)
	if _, err := keys.Key(ctx, "kid1"); err != nil {
		t.Fatalf("stale set refused inside 72 h: %v", err)
	}
	if s.Fetches.Load() != before+1 {
		t.Fatal("no refresh attempt after 24 h")
	}
	fc.Advance(46 * time.Hour) // 71 h since the last success
	if _, err := keys.Key(ctx, "kid1"); err != nil {
		t.Fatalf("at 71 h: %v", err)
	}
	fc.Advance(2 * time.Hour) // 73 h
	if _, err := keys.Key(ctx, "kid1"); err != apple.ErrUnavailable {
		t.Fatalf("at 73 h: %v", err)
	}
	s.SetFetchErr(nil)
	fc.Advance(61 * time.Second)
	if _, err := keys.Key(ctx, "kid1"); err != nil {
		t.Fatalf("recovery: %v", err)
	}
}

func TestKeyCacheNoSetIsUnavailable(t *testing.T) {
	s, keys, _ := setup()
	s.SetFetchErr(errors.New("down"))
	if err := verify(keys, s.Token(claims(nil))); err != apple.ErrUnavailable {
		t.Fatalf("%v", err)
	}
}

func TestKeyCacheWaiterHonoursItsContext(t *testing.T) {
	s, keys, _ := setup()
	release := make(chan struct{})
	s.SetFetchHook(func() { <-release })
	defer close(release)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := keys.Key(ctx, "kid1"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("%v", err)
	}
}

func TestParseKeySetDropsWeakAndForeignKeys(t *testing.T) {
	good, _ := rsa.GenerateKey(rand.Reader, 2048)
	weak, _ := rsa.GenerateKey(rand.Reader, 1024)
	e3 := &rsa.PublicKey{N: good.N, E: 3}
	body := appletest.JWKS(
		appletest.JWK{Kid: "good", Key: &good.PublicKey, Alg: "RS256", Use: "sig"},
		appletest.JWK{Kid: "bare", Key: &good.PublicKey},
		appletest.JWK{Kid: "weak", Key: &weak.PublicKey},
		appletest.JWK{Kid: "e3", Key: e3},
		appletest.JWK{Kid: "enc", Key: &good.PublicKey, Use: "enc"},
		appletest.JWK{Kid: "rs512", Key: &good.PublicKey, Alg: "RS512"},
		appletest.JWK{Kid: "ec", Key: &good.PublicKey, Kty: "EC"},
		appletest.JWK{Kid: "", Key: &good.PublicKey},
	)
	keys, err := apple.ParseKeySet(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(keys) != 2 || keys["good"] == nil || keys["bare"] == nil {
		t.Fatalf("kept %d keys", len(keys))
	}
	if _, err := apple.ParseKeySet(append(body, make([]byte, apple.KeysMaxBody)...)); err == nil {
		t.Fatal("a body over 64 KB was accepted")
	}
	if _, err := apple.ParseKeySet([]byte(`not json`)); err == nil {
		t.Fatal("junk accepted")
	}
	// A 4097-bit modulus is dropped.
	huge := &rsa.PublicKey{N: new(big.Int).Lsh(big.NewInt(1), 4096), E: 65537}
	keys, _ = apple.ParseKeySet(appletest.JWKS(appletest.JWK{Kid: "huge", Key: huge}))
	if len(keys) != 0 {
		t.Fatal("4097-bit key kept")
	}
}

// A7 (the response check): a different sub, aud or nonce, or an expired
// id_token, in the exchange answer is refused.
func TestExchangeTokenChecks(t *testing.T) {
	s, keys, _ := setup()
	ctx := context.Background()
	const sub = "001234.0a1b2c3d4e5f.0123"
	check := func(over map[string]any) error {
		return apple.VerifyExchangeToken(ctx, keys, s.Token(claims(over)), prodAud, sub, v4Hex, t0)
	}
	if err := check(nil); err != nil {
		t.Fatal(err)
	}
	if err := check(map[string]any{"nonce": nil, "nonce_supported": nil}); err != nil {
		t.Fatalf("absent nonce: %v", err)
	}
	for name, over := range map[string]map[string]any{
		"sub":     {"sub": "other"},
		"aud":     {"aud": devAud},
		"nonce":   {"nonce": strings.Repeat("1", 64)},
		"expired": {"exp": t0.Unix() - 61},
		"iss":     {"iss": "https://evil.example"},
	} {
		if err := check(over); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// A10 (verification part).
func TestVerifyNotice(t *testing.T) {
	s, keys, _ := setup()
	ctx := context.Background()
	notice := func(over map[string]any, events any) string {
		c := map[string]any{"iss": apple.Issuer, "aud": prodAud, "iat": t0.Unix(), "jti": "j1", "events": events}
		for k, v := range over {
			if v == nil {
				delete(c, k)
			} else {
				c[k] = v
			}
		}
		return s.Token(c)
	}
	ev := map[string]any{"type": "consent-revoked", "sub": "001234.x", "event_time": t0.Unix() - 5}
	n, err := apple.VerifyNotice(ctx, keys, notice(nil, ev), []string{prodAud}, t0)
	if err != nil || n.Type != "consent-revoked" || n.Sub != "001234.x" || n.JTI != "j1" || !n.EventTime.Equal(t0.Add(-5*time.Second)) {
		t.Fatalf("%+v %v", n, err)
	}
	// events as a JSON string; event_time in milliseconds.
	evMs, _ := json.Marshal(map[string]any{"type": "account-delete", "sub": "001234.x", "event_time": t0.UnixMilli() - 5000})
	n, err = apple.VerifyNotice(ctx, keys, notice(nil, string(evMs)), []string{prodAud}, t0)
	if err != nil || n.Type != "account-delete" || !n.EventTime.Equal(t0.Add(-5*time.Second)) {
		t.Fatalf("string events: %+v %v", n, err)
	}
	// 29 days old passes; an expired exp is not checked for notices.
	if _, err := apple.VerifyNotice(ctx, keys, notice(map[string]any{"iat": t0.Unix() - 29*86400, "exp": 1}, ev), []string{prodAud}, t0); err != nil {
		t.Fatalf("29 days: %v", err)
	}
	bad := map[string]string{
		"iat 61 s ahead": notice(map[string]any{"iat": t0.Unix() + 61}, ev),
		"iat 31 days":    notice(map[string]any{"iat": t0.Unix() - 31*86400}, ev),
		"no jti":         notice(map[string]any{"jti": nil}, ev),
		"no events":      notice(map[string]any{"events": nil}, ev),
		"events array":   notice(nil, []any{ev}),
		"events junk":    notice(nil, "not json"),
		"no type":        notice(nil, map[string]any{"sub": "x", "event_time": 1}),
		"no sub":         notice(nil, map[string]any{"type": "consent-revoked", "event_time": 1}),
		"no event_time":  notice(nil, map[string]any{"type": "consent-revoked", "sub": "x"}),
		"other audience": notice(map[string]any{"aud": devAud}, ev),
		"other issuer":   notice(map[string]any{"iss": "x"}, ev),
		"bad signature":  notice(nil, ev)[:20] + "AAAA" + notice(nil, ev)[24:],
		"over 8 KB":      notice(map[string]any{"pad": strings.Repeat("p", 8<<10)}, ev),
	}
	for name, tok := range bad {
		if _, err := apple.VerifyNotice(ctx, keys, tok, []string{prodAud}, t0); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func p8(t *testing.T) (*ecdsa.PrivateKey, []byte) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return key, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

// A11: the client secret's header, claims and raw 64-byte signature.
func TestClientSecret(t *testing.T) {
	key, pemBytes := p8(t)
	parsed, err := apple.ParseP8(pemBytes)
	if err != nil || !parsed.Equal(key) {
		t.Fatalf("ParseP8: %v", err)
	}
	fc := clock.NewFake(t0)
	c := &apple.HTTPClient{TeamID: "TEAM123456", KeyID: "KEYID12345", Key: parsed, Now: fc.Now}
	secret, err := c.ClientSecret(prodAud)
	if err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(secret, ".")
	if len(parts) != 3 {
		t.Fatal("not a JWS")
	}
	enc := base64.RawURLEncoding
	hb, _ := enc.DecodeString(parts[0])
	cb, _ := enc.DecodeString(parts[1])
	sig, _ := enc.DecodeString(parts[2])
	var header map[string]any
	var cl map[string]any
	_ = json.Unmarshal(hb, &header)
	_ = json.Unmarshal(cb, &cl)
	if len(header) != 2 || header["alg"] != "ES256" || header["kid"] != "KEYID12345" {
		t.Fatalf("header %v", header)
	}
	if cl["iss"] != "TEAM123456" || cl["aud"] != "https://appleid.apple.com" || cl["sub"] != prodAud ||
		cl["iat"] != float64(t0.Unix()) || cl["exp"] != float64(t0.Unix()+3600) || len(cl) != 5 {
		t.Fatalf("claims %v", cl)
	}
	if len(sig) != 64 {
		t.Fatalf("signature is %d bytes, want raw r‖s", len(sig))
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.Verify(&key.PublicKey, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("signature does not verify")
	}
	// Cached 50 minutes, per client id.
	fc.Advance(49 * time.Minute)
	if again, _ := c.ClientSecret(prodAud); again != secret {
		t.Fatal("not cached")
	}
	if other, _ := c.ClientSecret(devAud); other == secret {
		t.Fatal("one secret for two client ids")
	}
	fc.Advance(2 * time.Minute)
	if again, _ := c.ClientSecret(prodAud); again == secret {
		t.Fatal("cached past 50 minutes")
	}
	if _, err := apple.ParseP8([]byte("junk")); err == nil {
		t.Fatal("junk key accepted")
	}
}

// The real client against a local stand-in for Apple's endpoints (never
// Apple itself): form fields, the client secret, the revoke answers.
func TestHTTPClientAgainstLocalServer(t *testing.T) {
	key, _ := p8(t)
	var revokeStatus = 200
	var revokeBody = ``
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		switch r.URL.Path {
		case "/auth/token":
			if r.Method != "POST" || r.Form.Get("grant_type") != "authorization_code" || r.Form.Get("client_id") != prodAud ||
				r.Form.Get("code") != "code-1" || strings.Count(r.Form.Get("client_secret"), ".") != 2 {
				w.WriteHeader(400)
				return
			}
			_, _ = w.Write([]byte(`{"access_token":"a","refresh_token":"r-1","id_token":"h.p.s","token_type":"Bearer"}`))
		case "/auth/revoke":
			if r.Form.Get("token") != "r-1" || r.Form.Get("token_type_hint") != "refresh_token" || r.Form.Get("client_id") != prodAud {
				w.WriteHeader(418)
				return
			}
			w.WriteHeader(revokeStatus)
			_, _ = w.Write([]byte(revokeBody))
		case "/auth/keys":
			_, _ = w.Write([]byte(`{"keys":[]}`))
		case "/big/auth/keys":
			_, _ = w.Write(make([]byte, apple.KeysMaxBody+10))
		}
	}))
	defer srv.Close()
	c := &apple.HTTPClient{BaseURL: srv.URL, HTTP: srv.Client(), TeamID: "T", KeyID: "K", Key: key, Now: time.Now}
	ctx := context.Background()
	ex, err := c.ExchangeCode(ctx, prodAud, "code-1")
	if err != nil || ex.RefreshToken != "r-1" || ex.IDToken != "h.p.s" {
		t.Fatalf("%+v %v", ex, err)
	}
	if _, err := c.ExchangeCode(ctx, prodAud, "wrong"); err == nil {
		t.Fatal("a refused exchange returned no error")
	}
	if err := c.Revoke(ctx, prodAud, "r-1"); err != nil {
		t.Fatal(err)
	}
	revokeStatus, revokeBody = 400, `{"error":"invalid_grant"}`
	if err := c.Revoke(ctx, prodAud, "r-1"); err != nil {
		t.Fatalf("invalid_grant must count as revoked: %v", err)
	}
	revokeStatus, revokeBody = 400, `{"error":"invalid_client"}`
	if err := c.Revoke(ctx, prodAud, "r-1"); err == nil {
		t.Fatal("invalid_client counted as revoked")
	}
	revokeStatus, revokeBody = 500, ``
	if err := c.Revoke(ctx, prodAud, "r-1"); err == nil {
		t.Fatal("a 500 counted as revoked")
	}
	if body, err := c.FetchKeys(ctx); err != nil || string(body) != `{"keys":[]}` {
		t.Fatalf("%s %v", body, err)
	}
	big := &apple.HTTPClient{BaseURL: srv.URL + "/big", HTTP: srv.Client(), Now: time.Now}
	if _, err := big.FetchKeys(ctx); err == nil {
		t.Fatal("a key set over 64 KB was accepted")
	}
}

func FuzzParseAndVerify(f *testing.F) {
	s, keys, _ := setup()
	f.Add(s.Token(claims(nil)))
	f.Add("a.b.c")
	f.Add("eyJhbGciOiJub25lIn0.e30.")
	good := s.Token(claims(nil))
	f.Fuzz(func(t *testing.T, token string) {
		tok, err := apple.ParseAndVerify(context.Background(), keys, token, apple.MaxIdentityToken)
		if err == nil && tok != nil && token != good {
			// Only a token carrying the signer's signature can verify; the
			// fuzzer cannot forge one.
			parts := strings.Split(token, ".")
			gp := strings.Split(good, ".")
			if len(parts) != 3 || parts[0] != gp[0] || parts[1] != gp[1] {
				t.Fatalf("verified a token the signer did not sign: %q", token)
			}
		}
	})
}

func FuzzVerifyNoticeEvents(f *testing.F) {
	s, keys, _ := setup()
	f.Add(`{"type":"consent-revoked","sub":"x","event_time":1}`)
	f.Add(`"{\"type\":\"account-delete\",\"sub\":\"x\",\"event_time\":1796342400000}"`)
	f.Fuzz(func(t *testing.T, events string) {
		payload := []byte(`{"iss":"https://appleid.apple.com","aud":"` + prodAud + `","iat":` + "1796385600" + `,"jti":"j","events":` + events + `}`)
		tok := s.SignRaw([]byte(`{"alg":"RS256","kid":"kid1"}`), payload)
		n, err := apple.VerifyNotice(context.Background(), keys, tok, []string{prodAud}, time.Unix(1796385600, 0))
		if err == nil && (n.Type == "" || n.Sub == "") {
			t.Fatalf("accepted an event without type or sub: %s", events)
		}
	})
}
