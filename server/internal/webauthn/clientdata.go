package webauthn

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"io"
	"unicode/utf8"
)

// CheckClientData runs the clientDataJSON checks (auth §5.3 checks 3 and 4,
// §5.4 checks 3 and 4): a JSON object; `type` exactly wantType; `challenge`
// base64url without padding whose bytes hash to challengeHash; `origin`
// exactly the configured origin; `crossOrigin` absent or false; `topOrigin`
// absent. Decoding, type and challenge failures are Challenge; the rest
// Origin.
func CheckClientData(clientData []byte, wantType string, challengeHash [32]byte, origin string) error {
	members, ok := topLevelMembers(clientData)
	if !ok {
		return Challenge
	}
	var typ, challenge string
	if json.Unmarshal(members["type"], &typ) != nil || typ != wantType {
		return Challenge
	}
	if json.Unmarshal(members["challenge"], &challenge) != nil {
		return Challenge
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(challenge)
	if err != nil {
		return Challenge
	}
	got := sha256.Sum256(raw)
	if subtle.ConstantTimeCompare(got[:], challengeHash[:]) != 1 {
		return Challenge
	}
	var gotOrigin string
	if json.Unmarshal(members["origin"], &gotOrigin) != nil || gotOrigin != origin {
		return Origin
	}
	if raw, ok := members["crossOrigin"]; ok {
		var cross bool
		if json.Unmarshal(raw, &cross) != nil || cross || !bytes.Equal(bytes.TrimSpace(raw), []byte("false")) {
			return Origin
		}
	}
	if _, ok := members["topOrigin"]; ok {
		return Origin
	}
	return nil
}

// topLevelMembers decodes a JSON object into its raw members and refuses
// invalid UTF-8, a duplicate member name, a non-object and trailing data.
func topLevelMembers(data []byte) (map[string]json.RawMessage, bool) {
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
		if err := dec.Decode(&raw); err != nil {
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
