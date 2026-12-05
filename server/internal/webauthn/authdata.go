package webauthn

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
)

// Code is an auth §10 error code. Every refusal of this package is one.
type Code string

func (c Code) Error() string { return string(c) }

// The refusals of auth §5.
const (
	Malformed Code = "passkey_malformed"
	Challenge Code = "passkey_challenge"
	Origin    Code = "passkey_origin"
	RP        Code = "passkey_rp"
	Flags     Code = "passkey_flags"
	Key       Code = "passkey_key"
	Signature Code = "passkey_signature"
)

// Flag bits of authenticator data (auth §5.8).
const (
	FlagUP = 0x01
	FlagUV = 0x04
	FlagBE = 0x08
	FlagBS = 0x10
	FlagAT = 0x40
	FlagED = 0x80
)

// AuthData is parsed authenticator data.
type AuthData struct {
	RPIDHash     [32]byte
	Flags        byte
	SignCount    uint32
	CredentialID []byte // only with AT
	COSEKey      []byte // only with AT: the key's exact bytes
}

// BE and BS report the backup flags.
func (a AuthData) BE() bool { return a.Flags&FlagBE != 0 }
func (a AuthData) BS() bool { return a.Flags&FlagBS != 0 }

// ParseAuthData parses authenticator data (auth §5.8). After the last
// present part no byte may remain.
func ParseAuthData(b []byte) (AuthData, error) {
	var a AuthData
	if len(b) < 37 {
		return a, Malformed
	}
	copy(a.RPIDHash[:], b[:32])
	a.Flags = b[32]
	a.SignCount = binary.BigEndian.Uint32(b[33:37])
	rest := b[37:]
	if a.Flags&FlagAT != 0 {
		if len(rest) < 18 {
			return a, Malformed
		}
		l := int(binary.BigEndian.Uint16(rest[16:18]))
		rest = rest[18:]
		if l < 1 || l > 1023 || len(rest) < l {
			return a, Malformed
		}
		a.CredentialID = rest[:l]
		rest = rest[l:]
		// The credential public key is one CBOR map with integer labels and
		// no arrays (auth §5.7, §5.9); any other structure is malformed.
		key, n, err := DecodeCBOR(rest)
		if err != nil || !coseShape(key) {
			return a, Malformed
		}
		a.COSEKey = rest[:n]
		rest = rest[n:]
	}
	if a.Flags&FlagED != 0 {
		ext, n, err := DecodeCBOR(rest)
		if err != nil || ext.Kind != KindMap {
			return a, Malformed
		}
		rest = rest[n:]
	}
	if len(rest) != 0 {
		return a, Malformed
	}
	return a, nil
}

// coseShape reports the structure a COSE key must have: a map whose labels
// are integers and whose values hold no array.
func coseShape(v Value) bool {
	if v.Kind != KindMap {
		return false
	}
	for _, e := range v.Map {
		if e.Key.Kind == KindText || hasArray(e.Value) {
			return false
		}
	}
	return true
}

// ParseCOSEKey checks a credential public key (auth §5.9): an ES256 key on
// P-256 whose point is on the curve. A key that is not a CBOR map of
// integer labels is Malformed; a well-formed map with the wrong or missing
// parameters, or a point off the curve, is Key.
func ParseCOSEKey(b []byte) (*ecdsa.PublicKey, error) {
	v, err := DecodeCBORExact(b)
	if err != nil || !coseShape(v) {
		return nil, Malformed
	}
	want := func(label, value int64) bool {
		got, ok := v.label(label)
		if !ok {
			return false
		}
		n, ok := got.Int()
		return ok && n == value
	}
	if !want(1, 2) || !want(3, -7) || !want(-1, 1) {
		return nil, Key
	}
	x, okx := v.label(-2)
	y, oky := v.label(-3)
	if !okx || !oky || x.Kind != KindBytes || y.Kind != KindBytes || len(x.Bytes) != 32 || len(y.Bytes) != 32 {
		return nil, Key
	}
	point := make([]byte, 0, 65)
	point = append(point, 0x04)
	point = append(point, x.Bytes...)
	point = append(point, y.Bytes...)
	pub, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), point)
	if err != nil {
		return nil, Key
	}
	return pub, nil
}

// Params are the environment's passkey identifiers (auth §3).
type Params struct {
	RPID   string
	Origin string
}

// Registration is what a verified registration stores.
type Registration struct {
	CredentialID []byte
	COSEKey      []byte
	SignCount    uint32
	BE, BS       bool
	Fmt          string
}

// Size limits of auth §5.3 and §5.4, check 1.
const (
	MaxClientData        = 2048
	MaxAttestationObject = 4096
	MaxCredentialID      = 1023
	MinAuthData          = 37
	MaxAuthData          = 1024
	MinSignature         = 8
	MaxSignature         = 72
)

// CheckRegistrationSizes is registration check 1.
func CheckRegistrationSizes(credentialID, clientData, attestation []byte) error {
	if len(clientData) > MaxClientData || len(attestation) > MaxAttestationObject ||
		len(credentialID) < 1 || len(credentialID) > MaxCredentialID {
		return Malformed
	}
	return nil
}

// CheckAssertionSizes is sign-in check 1.
func CheckAssertionSizes(credentialID, clientData, authData, signature []byte) error {
	if len(clientData) > MaxClientData || len(authData) < MinAuthData || len(authData) > MaxAuthData ||
		len(signature) < MinSignature || len(signature) > MaxSignature ||
		len(credentialID) < 1 || len(credentialID) > MaxCredentialID {
		return Malformed
	}
	return nil
}

// VerifyRegistration runs registration checks 3 to 9 (auth §5.3) on a
// claimed challenge. challengeHash is SHA-256 of the stored challenge.
func VerifyRegistration(p Params, challengeHash [32]byte, credentialID, clientData, attestation []byte) (*Registration, error) {
	if err := CheckClientData(clientData, "webauthn.create", challengeHash, p.Origin); err != nil {
		return nil, err
	}
	obj, err := DecodeCBORExact(attestation)
	if err != nil || obj.Kind != KindMap {
		return nil, Malformed
	}
	for _, e := range obj.Map {
		if e.Key.Kind != KindText {
			return nil, Malformed
		}
	}
	format, ok1 := obj.text("fmt")
	stmt, ok2 := obj.text("attStmt")
	raw, ok3 := obj.text("authData")
	if !ok1 || !ok2 || !ok3 || format.Kind != KindText || stmt.Kind != KindMap || raw.Kind != KindBytes {
		return nil, Malformed
	}
	// Arrays may appear only inside attStmt, which is ignored.
	for _, e := range obj.Map {
		if e.Key.Text != "attStmt" && hasArray(e.Value) {
			return nil, Malformed
		}
	}
	if len(format.Text) > 32 {
		return nil, Malformed
	}
	ad, err := ParseAuthData(raw.Bytes)
	if err != nil {
		return nil, Malformed
	}
	want := sha256.Sum256([]byte(p.RPID))
	if subtle.ConstantTimeCompare(ad.RPIDHash[:], want[:]) != 1 {
		return nil, RP
	}
	f := ad.Flags
	if f&FlagUP == 0 || f&FlagUV == 0 || f&FlagAT == 0 || (f&FlagBS != 0 && f&FlagBE == 0) {
		return nil, Flags
	}
	if subtle.ConstantTimeCompare(ad.CredentialID, credentialID) != 1 {
		return nil, Malformed
	}
	if _, err := ParseCOSEKey(ad.COSEKey); err != nil {
		return nil, err
	}
	return &Registration{
		CredentialID: append([]byte(nil), ad.CredentialID...),
		COSEKey:      append([]byte(nil), ad.COSEKey...),
		SignCount:    ad.SignCount, BE: ad.BE(), BS: ad.BS(), Fmt: format.Text,
	}, nil
}

// Assertion is what a verified assertion yields.
type Assertion struct {
	SignCount uint32
	BS        bool
}

// VerifyAssertion runs sign-in checks 6a and 7 (auth §5.4): authenticator
// data, flags, the stored BE, and the signature over
// authenticator_data ‖ SHA-256(client_data_json) after the strict DER
// parse. The caller has already run CheckClientData.
func VerifyAssertion(p Params, coseKey []byte, storedBE bool, clientData, authData, signature []byte) (*Assertion, error) {
	ad, err := ParseAuthData(authData)
	if err != nil {
		return nil, Malformed
	}
	want := sha256.Sum256([]byte(p.RPID))
	if subtle.ConstantTimeCompare(ad.RPIDHash[:], want[:]) != 1 {
		return nil, RP
	}
	f := ad.Flags
	if f&FlagUP == 0 || f&FlagUV == 0 || f&FlagAT != 0 || (f&FlagBS != 0 && f&FlagBE == 0) || ad.BE() != storedBE {
		return nil, Flags
	}
	pub, err := ParseCOSEKey(coseKey)
	if err != nil {
		return nil, Key // the stored key was checked at registration
	}
	if _, _, err := ParseDERSignature(signature); err != nil {
		return nil, Signature
	}
	cd := sha256.Sum256(clientData)
	h := sha256.New()
	h.Write(authData)
	h.Write(cd[:])
	if !ecdsa.VerifyASN1(pub, h.Sum(nil), signature) {
		return nil, Signature
	}
	return &Assertion{SignCount: ad.SignCount, BS: ad.BS()}, nil
}
