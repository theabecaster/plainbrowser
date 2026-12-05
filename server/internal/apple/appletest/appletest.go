// Package appletest stands in for Apple in tests: an RSA signer that mints
// identity tokens and serves its key set, and a fake token endpoint. Nothing
// here talks to the network.
package appletest

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"math/big"
	"sync"
	"sync/atomic"

	"plainbrowser.com/server/internal/apple"
)

var b64 = base64.RawURLEncoding

// Signer is a test Apple: one RSA key under one kid.
type Signer struct {
	Key *rsa.PrivateKey
	Kid string

	// Fetches counts FetchKeys calls. FetchErr, when set, fails them.
	Fetches  atomic.Int64
	mu       sync.Mutex
	fetchErr error
	body     []byte
	hook     func()
}

var (
	keyOnce sync.Once
	testKey *rsa.PrivateKey
)

// NewSigner returns a signer with a 2048-bit key (generated once per
// process; key generation is slow under the race detector).
func NewSigner(kid string) *Signer {
	keyOnce.Do(func() {
		k, err := rsa.GenerateKey(rand.Reader, 2048)
		if err != nil {
			panic(err)
		}
		testKey = k
	})
	return &Signer{Key: testKey, Kid: kid}
}

// JWKS is the signer's key set document.
func (s *Signer) JWKS() []byte {
	return JWKS(JWK{Kid: s.Kid, Key: &s.Key.PublicKey, Alg: "RS256", Use: "sig"})
}

// JWK is one key of a test key set.
type JWK struct {
	Kid string
	Key *rsa.PublicKey
	Alg string
	Use string
	Kty string
}

// JWKS builds a key set document.
func JWKS(keys ...JWK) []byte {
	type jwk struct {
		Kty string `json:"kty"`
		Kid string `json:"kid"`
		Use string `json:"use,omitempty"`
		Alg string `json:"alg,omitempty"`
		N   string `json:"n"`
		E   string `json:"e"`
	}
	var out struct {
		Keys []jwk `json:"keys"`
	}
	for _, k := range keys {
		kty := k.Kty
		if kty == "" {
			kty = "RSA"
		}
		out.Keys = append(out.Keys, jwk{Kty: kty, Kid: k.Kid, Use: k.Use, Alg: k.Alg,
			N: b64.EncodeToString(k.Key.N.Bytes()),
			E: b64.EncodeToString(big.NewInt(int64(k.Key.E)).Bytes())})
	}
	b, _ := json.Marshal(out)
	return b
}

// SetKeys replaces the document FetchKeys serves (default: JWKS()).
func (s *Signer) SetKeys(body []byte) {
	s.mu.Lock()
	s.body = body
	s.mu.Unlock()
}

// SetFetchErr makes FetchKeys fail with err (nil: succeed again).
func (s *Signer) SetFetchErr(err error) {
	s.mu.Lock()
	s.fetchErr = err
	s.mu.Unlock()
}

// SetFetchHook runs fn inside every FetchKeys call (to hold a fetch open).
func (s *Signer) SetFetchHook(fn func()) {
	s.mu.Lock()
	s.hook = fn
	s.mu.Unlock()
}

// FetchKeys implements apple.KeyFetcher.
func (s *Signer) FetchKeys(ctx context.Context) ([]byte, error) {
	s.Fetches.Add(1)
	s.mu.Lock()
	err, body, hook := s.fetchErr, s.body, s.hook
	s.mu.Unlock()
	if hook != nil {
		hook()
	}
	if err != nil {
		return nil, err
	}
	if body == nil {
		body = s.JWKS()
	}
	return body, nil
}

// Token signs claims as an RS256 JWS with the signer's kid.
func (s *Signer) Token(claims map[string]any) string {
	return s.TokenWithHeader(map[string]any{"alg": "RS256", "kid": s.Kid}, claims)
}

// TokenWithHeader signs claims under an arbitrary header (always with
// RS256 bytes, whatever the header says).
func (s *Signer) TokenWithHeader(header, claims map[string]any) string {
	h, _ := json.Marshal(header)
	c, _ := json.Marshal(claims)
	return s.SignRaw(h, c)
}

// SignRaw signs raw header and payload bytes.
func (s *Signer) SignRaw(header, payload []byte) string {
	input := b64.EncodeToString(header) + "." + b64.EncodeToString(payload)
	digest := sha256.Sum256([]byte(input))
	sig, err := rsa.SignPKCS1v15(rand.Reader, s.Key, crypto.SHA256, digest[:])
	if err != nil {
		panic(err)
	}
	return input + "." + b64.EncodeToString(sig)
}

// API is a fake of Apple's token endpoint.
type API struct {
	mu sync.Mutex
	// Signer mints the exchange's id_token.
	Signer *Signer
	// Codes maps an authorization code to the claims of the id_token the
	// exchange returns. A code works once.
	codes map[string]map[string]any
	// ExchangeErr and RevokeErr, when set, fail the calls.
	ExchangeErr error
	RevokeErr   error
	// OnExchange and OnRevoke run inside the calls (to observe overlap).
	OnExchange func(clientID, code string)
	OnRevoke   func(clientID, token string)

	Exchanges []string // codes exchanged
	Revoked   []string // refresh tokens revoked
	n         int
}

// NewAPI returns a fake endpoint that mints id tokens with signer.
func NewAPI(signer *Signer) *API {
	return &API{Signer: signer, codes: map[string]map[string]any{}}
}

// AddCode registers an authorization code and the id_token claims its
// exchange returns.
func (a *API) AddCode(code string, claims map[string]any) {
	a.mu.Lock()
	a.codes[code] = claims
	a.mu.Unlock()
}

// ExchangeCode implements apple.API.
func (a *API) ExchangeCode(ctx context.Context, clientID, code string) (*apple.Exchange, error) {
	a.mu.Lock()
	hook, failure := a.OnExchange, a.ExchangeErr
	a.mu.Unlock()
	if hook != nil {
		hook(clientID, code)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.Exchanges = append(a.Exchanges, code)
	if failure != nil {
		return nil, failure
	}
	claims, ok := a.codes[code]
	if !ok {
		return nil, errors.New("appletest: invalid_grant")
	}
	delete(a.codes, code)
	a.n++
	return &apple.Exchange{
		RefreshToken: "refresh-" + code,
		IDToken:      a.Signer.Token(claims),
	}, nil
}

// Revoke implements apple.API.
func (a *API) Revoke(ctx context.Context, clientID, refreshToken string) error {
	a.mu.Lock()
	hook, failure := a.OnRevoke, a.RevokeErr
	a.mu.Unlock()
	if hook != nil {
		hook(clientID, refreshToken)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if failure != nil {
		return failure
	}
	a.Revoked = append(a.Revoked, refreshToken)
	return nil
}

// RevokedTokens returns a copy of the revoked refresh tokens.
func (a *API) RevokedTokens() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.Revoked...)
}

// ExchangedCodes returns a copy of the exchanged codes.
func (a *API) ExchangedCodes() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.Exchanges...)
}

// SetExchangeErr and SetRevokeErr switch failures on and off.
func (a *API) SetExchangeErr(err error) {
	a.mu.Lock()
	a.ExchangeErr = err
	a.mu.Unlock()
}

// SetRevokeErr makes Revoke fail with err.
func (a *API) SetRevokeErr(err error) {
	a.mu.Lock()
	a.RevokeErr = err
	a.mu.Unlock()
}
