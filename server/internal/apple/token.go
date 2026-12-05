// Package apple verifies Sign in with Apple tokens (auth §4): the identity
// token checks, Apple's key set and its cache, server notices, the client
// secret, and the code exchange and revocation calls behind an interface.
package apple

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"math"
	"strings"
	"time"
	"unicode/utf8"
)

// Code is an auth §10 error code.
type Code string

func (c Code) Error() string { return string(c) }

// The refusals of auth §4.
const (
	ErrToken       Code = "apple_token"
	ErrNonce       Code = "apple_nonce"
	ErrExpired     Code = "apple_expired"
	ErrAudience    Code = "apple_audience"
	ErrUnavailable Code = "apple_unavailable"
)

// Issuer is the only accepted `iss`.
const Issuer = "https://appleid.apple.com"

// MaxIdentityToken and MaxNotice are the size limits (auth §4.3, §4.6).
const (
	MaxIdentityToken = 4096
	MaxNotice        = 8 << 10
)

// Token is a JWS whose signature verified against Apple's key set (checks
// 1 to 4 of auth §4.3).
type Token struct {
	claims map[string]json.RawMessage
}

// KeySource finds a verification key by `kid`.
type KeySource interface {
	Key(ctx context.Context, kid string) (*rsa.PublicKey, error)
}

var b64 = base64.RawURLEncoding.Strict()

// ParseAndVerify runs checks 1 to 4: size, three base64url parts, JSON
// object header and payload, `alg` exactly RS256, a known `kid`, and the
// RSASSA-PKCS1-v1_5 SHA-256 signature.
func ParseAndVerify(ctx context.Context, keys KeySource, token string, maxLen int) (*Token, error) {
	if len(token) > maxLen {
		return nil, ErrToken
	}
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return nil, ErrToken
	}
	headerJSON, err1 := b64.DecodeString(parts[0])
	payloadJSON, err2 := b64.DecodeString(parts[1])
	sig, err3 := b64.DecodeString(parts[2])
	if err1 != nil || err2 != nil || err3 != nil {
		return nil, ErrToken
	}
	header, ok1 := object(headerJSON)
	claims, ok2 := object(payloadJSON)
	if !ok1 || !ok2 {
		return nil, ErrToken
	}
	var alg, kid string
	if json.Unmarshal(header["alg"], &alg) != nil || alg != "RS256" {
		return nil, ErrToken
	}
	if json.Unmarshal(header["kid"], &kid) != nil || kid == "" || len(kid) > 128 {
		return nil, ErrToken
	}
	key, err := keys.Key(ctx, kid)
	if err != nil {
		return nil, err
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], sig) != nil {
		return nil, ErrToken
	}
	return &Token{claims: claims}, nil
}

// object decodes a JSON object into raw members; it refuses invalid UTF-8,
// duplicate member names, non-objects and trailing data.
func object(data []byte) (map[string]json.RawMessage, bool) {
	if !utf8.Valid(data) {
		return nil, false
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if d, ok := tok.(json.Delim); err != nil || !ok || d != '{' {
		return nil, false
	}
	out := map[string]json.RawMessage{}
	for dec.More() {
		tok, err := dec.Token()
		name, ok := tok.(string)
		if err != nil || !ok {
			return nil, false
		}
		if _, dup := out[name]; dup {
			return nil, false
		}
		var raw json.RawMessage
		if dec.Decode(&raw) != nil {
			return nil, false
		}
		out[name] = raw
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return nil, false
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, false
	}
	return out, true
}

func (t *Token) str(name string) (string, bool) {
	raw, ok := t.claims[name]
	if !ok {
		return "", false
	}
	var s string
	if json.Unmarshal(raw, &s) != nil {
		return "", false
	}
	// json.Unmarshal turns null into "": require a real string.
	if len(bytes.TrimSpace(raw)) == 0 || bytes.TrimSpace(raw)[0] != '"' {
		return "", false
	}
	return s, true
}

// seconds reads a NumericDate claim.
func (t *Token) seconds(name string) (time.Time, bool) {
	raw, ok := t.claims[name]
	if !ok {
		return time.Time{}, false
	}
	var f float64
	trim := bytes.TrimSpace(raw)
	if len(trim) == 0 || trim[0] == '"' || trim[0] == 'n' || json.Unmarshal(raw, &f) != nil {
		return time.Time{}, false
	}
	if math.IsNaN(f) || f < 0 || f > 1e11 {
		return time.Time{}, false
	}
	return time.UnixMilli(int64(f * 1000)).UTC(), true
}

// CheckIssuerAudience runs checks 5 and 6: `iss` exact, `aud` a string in
// audiences (an array is refused). It returns the audience.
func (t *Token) CheckIssuerAudience(audiences []string) (string, error) {
	if iss, ok := t.str("iss"); !ok || iss != Issuer {
		return "", ErrToken
	}
	aud, ok := t.str("aud")
	if !ok {
		return "", ErrAudience
	}
	for _, a := range audiences {
		if a != "" && a == aud {
			return aud, nil
		}
	}
	return "", ErrAudience
}

// CheckTimes runs checks 7 and 8: exp > now − 60 s; now − 600 s ≤ iat ≤
// now + 60 s. It returns `iat`.
func (t *Token) CheckTimes(now time.Time) (time.Time, error) {
	exp, ok := t.seconds("exp")
	if !ok || !exp.After(now.Add(-60*time.Second)) {
		return time.Time{}, ErrExpired
	}
	iat, ok := t.seconds("iat")
	if !ok || iat.After(now.Add(60*time.Second)) || iat.Before(now.Add(-600*time.Second)) {
		return time.Time{}, ErrExpired
	}
	return iat, nil
}

// NonceHex is what the app puts in request.nonce and Apple copies into the
// token: lowercase hex of SHA-256 over the UTF-8 bytes of the server nonce
// string (auth §4.1, vector V4).
func NonceHex(rawNonce string) string {
	sum := sha256.Sum256([]byte(rawNonce))
	return hex.EncodeToString(sum[:])
}

// CheckNonce runs checks 9 and 10: nonce_supported absent or true; `nonce`
// equals NonceHex(rawNonce).
func (t *Token) CheckNonce(rawNonce string) error {
	if raw, ok := t.claims["nonce_supported"]; ok {
		if string(bytes.TrimSpace(raw)) != "true" {
			return ErrToken
		}
	}
	got, ok := t.str("nonce")
	if !ok || subtle.ConstantTimeCompare([]byte(got), []byte(NonceHex(rawNonce))) != 1 {
		return ErrNonce
	}
	return nil
}

// Nonce returns the token's `nonce` claim, if any.
func (t *Token) Nonce() (string, bool) { return t.str("nonce") }

// Subject runs check 11: `sub` is a string of 1 to 255 bytes.
func (t *Token) Subject() (string, error) {
	sub, ok := t.str("sub")
	if !ok || len(sub) < 1 || len(sub) > 255 {
		return "", ErrToken
	}
	return sub, nil
}

// Identity is a verified identity token.
type Identity struct {
	Sub      string
	Audience string
	IssuedAt time.Time
	Nonce    string // the token's nonce claim (hex)
}

// VerifyIdentityToken runs every check of auth §4.3 in order; the first
// failing check names the error.
func VerifyIdentityToken(ctx context.Context, keys KeySource, token string, audiences []string, rawNonce string, now time.Time) (*Identity, error) {
	t, err := ParseAndVerify(ctx, keys, token, MaxIdentityToken)
	if err != nil {
		return nil, err
	}
	aud, err := t.CheckIssuerAudience(audiences)
	if err != nil {
		return nil, err
	}
	iat, err := t.CheckTimes(now)
	if err != nil {
		return nil, err
	}
	if err := t.CheckNonce(rawNonce); err != nil {
		return nil, err
	}
	sub, err := t.Subject()
	if err != nil {
		return nil, err
	}
	nonce, _ := t.Nonce()
	return &Identity{Sub: sub, Audience: aud, IssuedAt: iat, Nonce: nonce}, nil
}

// VerifyExchangeToken checks the `id_token` of a code exchange (auth
// §4.5): checks 1 to 8 and 11 with `aud` equal to the client id used, the
// same `sub`, and, when present, the same nonce as the first token.
func VerifyExchangeToken(ctx context.Context, keys KeySource, token, clientID, sub, nonce string, now time.Time) error {
	t, err := ParseAndVerify(ctx, keys, token, 2*MaxIdentityToken)
	if err != nil {
		return err
	}
	if _, err := t.CheckIssuerAudience([]string{clientID}); err != nil {
		return err
	}
	if _, err := t.CheckTimes(now); err != nil {
		return err
	}
	got, err := t.Subject()
	if err != nil || got != sub {
		return ErrToken
	}
	if n, ok := t.claims["nonce"]; ok {
		var s string
		if json.Unmarshal(n, &s) != nil || s != nonce {
			return ErrNonce
		}
	}
	return nil
}

// Notice is a verified server-to-server notification (auth §4.6).
type Notice struct {
	JTI       string
	Type      string
	Sub       string
	EventTime time.Time
}

// VerifyNotice checks a notification JWT: checks 1 to 6 against the native
// audiences, now − 30 days ≤ iat ≤ now + 60 s, a `jti`, and an `events`
// claim that is a JSON object or a JSON string holding one.
func VerifyNotice(ctx context.Context, keys KeySource, payload string, audiences []string, now time.Time) (*Notice, error) {
	t, err := ParseAndVerify(ctx, keys, payload, MaxNotice)
	if err != nil {
		return nil, err
	}
	if _, err := t.CheckIssuerAudience(audiences); err != nil {
		return nil, err
	}
	iat, ok := t.seconds("iat")
	if !ok || iat.After(now.Add(60*time.Second)) || iat.Before(now.Add(-30*24*time.Hour)) {
		return nil, ErrExpired
	}
	jti, ok := t.str("jti")
	if !ok || jti == "" || len(jti) > 255 {
		return nil, ErrToken
	}
	raw, ok := t.claims["events"]
	if !ok {
		return nil, ErrToken
	}
	if trim := bytes.TrimSpace(raw); len(trim) > 0 && trim[0] == '"' {
		var inner string
		if json.Unmarshal(raw, &inner) != nil {
			return nil, ErrToken
		}
		raw = json.RawMessage(inner)
	}
	events, ok := object(raw)
	if !ok {
		return nil, ErrToken
	}
	ev := &Token{claims: events}
	n := &Notice{JTI: jti}
	if n.Type, ok = ev.str("type"); !ok || n.Type == "" {
		return nil, ErrToken
	}
	if n.Sub, ok = ev.str("sub"); !ok || len(n.Sub) < 1 || len(n.Sub) > 255 {
		return nil, ErrToken
	}
	// Apple's examples show seconds and some payloads milliseconds: a value
	// below 10^11 is seconds, otherwise milliseconds.
	var f float64
	if rawTime, ok := events["event_time"]; !ok || json.Unmarshal(rawTime, &f) != nil ||
		math.IsNaN(f) || f < 0 || f > 1e15 || bytes.TrimSpace(rawTime)[0] == 'n' {
		return nil, ErrToken
	} else if f < 1e11 {
		n.EventTime = time.UnixMilli(int64(f * 1000)).UTC()
	} else {
		n.EventTime = time.UnixMilli(int64(f)).UTC()
	}
	return n, nil
}
