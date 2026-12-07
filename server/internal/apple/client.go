package apple

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"plainbrowser.com/server/internal/webauthn"
)

// Exchange is the result of a code exchange.
type Exchange struct {
	RefreshToken string
	IDToken      string
}

// API is Apple's token endpoint (auth §4.5). Tests use a fake; nothing in
// tests calls Apple.
type API interface {
	// ExchangeCode trades an authorization code for a refresh token.
	ExchangeCode(ctx context.Context, clientID, code string) (*Exchange, error)
	// Revoke revokes a refresh token. HTTP 200 and 400 invalid_grant
	// (already revoked) both return nil.
	Revoke(ctx context.Context, clientID, refreshToken string) error
}

// HTTPClient is the real client for Apple's endpoints, written against
// Apple's documented API. BaseURL is https://appleid.apple.com.
type HTTPClient struct {
	BaseURL string
	HTTP    *http.Client
	TeamID  string
	KeyID   string
	Key     *ecdsa.PrivateKey
	Now     func() time.Time

	mu      sync.Mutex
	secrets map[string]cachedSecret
}

type cachedSecret struct {
	jwt      string
	mintedAt time.Time
}

// ParseP8 reads the Sign in with Apple key: a PEM PKCS#8 P-256 key.
func ParseP8(pemBytes []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("apple: key is not PEM")
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("apple: key is not PKCS#8")
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok || ec.Curve != elliptic.P256() {
		return nil, errors.New("apple: key is not P-256")
	}
	return ec, nil
}

// ClientSecret returns the ES256 client secret for clientID, minted per
// client id and cached 50 minutes (auth §4.5).
func (c *HTTPClient) ClientSecret(clientID string) (string, error) {
	now := c.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	if s, ok := c.secrets[clientID]; ok && now.Sub(s.mintedAt) < 50*time.Minute {
		return s.jwt, nil
	}
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": c.KeyID})
	claims, _ := json.Marshal(map[string]any{
		"iss": c.TeamID, "iat": now.Unix(), "exp": now.Unix() + 3600,
		"aud": Issuer, "sub": clientID,
	})
	input := b64.EncodeToString(header) + "." + b64.EncodeToString(claims)
	digest := sha256.Sum256([]byte(input))
	der, err := ecdsa.SignASN1(rand.Reader, c.Key, digest[:])
	if err != nil {
		return "", err
	}
	// ecdsa.SignASN1 returns DER; a JWS needs raw r‖s (auth §5.8).
	raw, err := webauthn.DERToRaw(der)
	if err != nil {
		return "", err
	}
	jwt := input + "." + b64.EncodeToString(raw)
	if c.secrets == nil {
		c.secrets = map[string]cachedSecret{}
	}
	c.secrets[clientID] = cachedSecret{jwt: jwt, mintedAt: now}
	return jwt, nil
}

func (c *HTTPClient) post(ctx context.Context, path string, form url.Values, timeout time.Duration) (int, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+path, strings.NewReader(form.Encode()))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		// A transport error can quote the URL, never the form; keep the class.
		return 0, nil, errors.New("apple: request failed")
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return 0, nil, errors.New("apple: reading the answer failed")
	}
	return resp.StatusCode, body, nil
}

// ExchangeCode implements API: POST /auth/token, 10 s timeout.
func (c *HTTPClient) ExchangeCode(ctx context.Context, clientID, code string) (*Exchange, error) {
	secret, err := c.ClientSecret(clientID)
	if err != nil {
		return nil, err
	}
	status, body, err := c.post(ctx, "/auth/token", url.Values{
		"client_id": {clientID}, "client_secret": {secret}, "code": {code},
		"grant_type": {"authorization_code"},
	}, 10*time.Second)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("apple: token endpoint answered %d", status)
	}
	var out struct {
		RefreshToken string `json:"refresh_token"`
		IDToken      string `json:"id_token"`
	}
	if json.Unmarshal(body, &out) != nil || out.RefreshToken == "" || out.IDToken == "" {
		return nil, errors.New("apple: token answer lacks a refresh token or id token")
	}
	return &Exchange{RefreshToken: out.RefreshToken, IDToken: out.IDToken}, nil
}

// Revoke implements API: POST /auth/revoke.
func (c *HTTPClient) Revoke(ctx context.Context, clientID, refreshToken string) error {
	secret, err := c.ClientSecret(clientID)
	if err != nil {
		return err
	}
	status, body, err := c.post(ctx, "/auth/revoke", url.Values{
		"client_id": {clientID}, "client_secret": {secret}, "token": {refreshToken},
		"token_type_hint": {"refresh_token"},
	}, 10*time.Second)
	if err != nil {
		return err
	}
	if status == http.StatusOK {
		return nil
	}
	if status == http.StatusBadRequest {
		var e struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(body, &e) == nil && e.Error == "invalid_grant" {
			return nil // already revoked
		}
	}
	return fmt.Errorf("apple: revoke endpoint answered %d", status)
}

// FetchKeys implements KeyFetcher: GET /auth/keys, 5 s timeout, body capped
// at 64 KB.
func (c *HTTPClient) FetchKeys(ctx context.Context) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, keysFetchTimout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.BaseURL+"/auth/keys", nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, errors.New("apple: key request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("apple: key endpoint answered %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, KeysMaxBody+1))
	if err != nil {
		return nil, errors.New("apple: reading the keys failed")
	}
	if len(body) > KeysMaxBody {
		return nil, errors.New("apple: key set over 64 KB")
	}
	return body, nil
}
