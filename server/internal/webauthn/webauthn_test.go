package webauthn

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"math/big"
	"strings"
	"testing"
)

func unhex(t testing.TB, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func b64(t testing.TB, s string) []byte {
	t.Helper()
	b, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// Vectors of auth §13.
const (
	v1RPHash     = "539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d"
	v2RPHash     = "aa934ec7a36c7b60e687310898c5e46064929cf4495f7219bf61e18d618b94d2"
	v5D          = "46f9374614dce2f0ea9351bf0d6b7aefd5d94d469d69af189856a4b53d26c164"
	v5Challenge  = "RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8"
	v5ClientData = `{"type":"webauthn.create","challenge":"RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8","origin":"https://plainbrowser.com"}`
	v5CredID     = "2fdf0b8047300de823af0e495081f7a3e7dd8df9"
	v5COSE       = "a5010203262001215820ac26ef80ded099e8b7c0678f3bbf1cfde87cd3d68ea35e0862ffac8e5626a1ac22582089f3cd5b4d11b0aaa03fcc4d0c5a95e31f3327bd503620d5604e48b97fde1e94"
	v5AttPrefix  = "a363666d74646e6f6e656761747453746d74a06861757468446174615898"
	v6Challenge  = "c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8"
	v6ClientData = `{"type":"webauthn.get","challenge":"c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8","origin":"https://plainbrowser.com"}`
	v6AuthData   = "539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d1d00000000"
	v6Sig        = "3044022055a486e8480c38811d51e2e94bffec66c68f12d726b362ef3638e8b16daa22c702201b7c90c98e48d6345fc2ea31a6cd6d2b066839a1f3475a14315a3ee6a38c391d"
	v6Raw        = "55a486e8480c38811d51e2e94bffec66c68f12d726b362ef3638e8b16daa22c71b7c90c98e48d6345fc2ea31a6cd6d2b066839a1f3475a14315a3ee6a38c391d"
	v7DER        = "3044022100ff01010101010101010101010101010101010101010101010101010101010101021f7f020202020202020202020202020202020202020202020202020202020202"
	v7Raw        = "ff01010101010101010101010101010101010101010101010101010101010101007f020202020202020202020202020202020202020202020202020202020202"
)

var prod = Params{RPID: "plainbrowser.com", Origin: "https://plainbrowser.com"}
var dev = Params{RPID: "dev.plainbrowser.com", Origin: "https://dev.plainbrowser.com"}

func v5AuthData(t testing.TB) []byte {
	return unhex(t, v1RPHash+"5d"+"00000000"+strings.Repeat("00", 16)+"0014"+v5CredID+v5COSE)
}

func v5Attestation(t testing.TB) []byte { return append(unhex(t, v5AttPrefix), v5AuthData(t)...) }

func hashOf(t testing.TB, challenge string) [32]byte { return sha256.Sum256(b64(t, challenge)) }

func code(err error) Code {
	var c Code
	if errors.As(err, &c) {
		return c
	}
	return ""
}

func TestV1V2RPHashes(t *testing.T) {
	for id, want := range map[string]string{"plainbrowser.com": v1RPHash, "dev.plainbrowser.com": v2RPHash} {
		if got := sha256.Sum256([]byte(id)); hex.EncodeToString(got[:]) != want {
			t.Errorf("%s: %x", id, got)
		}
	}
}

// P3: V5 registers; V6 signs in with it.
func TestV5RegistersV6SignsIn(t *testing.T) {
	if len(v5AuthData(t)) != 152 {
		t.Fatalf("authData is %d bytes", len(v5AuthData(t)))
	}
	if err := CheckRegistrationSizes(unhex(t, v5CredID), []byte(v5ClientData), v5Attestation(t)); err != nil {
		t.Fatal(err)
	}
	reg, err := VerifyRegistration(prod, hashOf(t, v5Challenge), unhex(t, v5CredID), []byte(v5ClientData), v5Attestation(t))
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(reg.COSEKey) != v5COSE || hex.EncodeToString(reg.CredentialID) != v5CredID ||
		reg.SignCount != 0 || !reg.BE || !reg.BS || reg.Fmt != "none" {
		t.Fatalf("%+v", reg)
	}
	// The stored key is the private key d's public half.
	pub, err := ParseCOSEKey(reg.COSEKey)
	if err != nil {
		t.Fatal(err)
	}
	x, y := elliptic.P256().ScalarBaseMult(unhex(t, v5D)) //nolint:staticcheck // test only
	if pub.X.Cmp(x) != 0 || pub.Y.Cmp(y) != 0 {
		t.Fatal("COSE key is not d's public key")
	}
	if err := CheckClientData([]byte(v6ClientData), "webauthn.get", hashOf(t, v6Challenge), prod.Origin); err != nil {
		t.Fatal(err)
	}
	a, err := VerifyAssertion(prod, reg.COSEKey, reg.BE, []byte(v6ClientData), unhex(t, v6AuthData), unhex(t, v6Sig))
	if err != nil {
		t.Fatal(err)
	}
	if a.SignCount != 0 || !a.BS {
		t.Fatalf("%+v", a)
	}
}

// C1: V7 and the strict parser.
func TestDER(t *testing.T) {
	raw, err := DERToRaw(unhex(t, v7DER))
	if err != nil || hex.EncodeToString(raw) != v7Raw {
		t.Fatalf("V7: %x %v", raw, err)
	}
	raw, err = DERToRaw(unhex(t, v6Sig))
	if err != nil || hex.EncodeToString(raw) != v6Raw {
		t.Fatalf("V6: %x %v", raw, err)
	}
	one := "0201" + "01"
	n := "0221" + "00" + "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"
	nMinus1 := "0221" + "00" + "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550"
	seq := func(parts ...string) string {
		body := strings.Join(parts, "")
		return "30" + hex.EncodeToString([]byte{byte(len(body) / 2)}) + body
	}
	good := []string{seq(one, "020102"), seq(nMinus1, nMinus1), seq(one, "0202"+"0080")}
	for _, s := range good {
		// Pad short ones past the 8-byte floor where needed.
		if _, _, err := ParseDERSignature(unhex(t, s)); err != nil && len(s)/2 >= 8 {
			t.Errorf("refused %s", s)
		}
	}
	big32 := "0220" + strings.Repeat("11", 32)
	bad := map[string]string{
		"non-minimal":       seq("0221"+"00"+strings.Repeat("11", 32), big32),
		"non-minimal short": seq("0202"+"0001", big32),
		"negative":          seq("0220"+"80"+strings.Repeat("11", 31), big32),
		"zero":              seq("0201"+"00", big32),
		"n":                 seq(n, big32),
		"s is n":            seq(big32, n),
		"long-form length":  "3081" + "44" + big32 + big32,
		"trailing bytes":    seq(big32, big32) + "00",
		"trailing in seq":   seq(big32, big32, "00"),
		"one integer":       seq(big32),
		"three integers":    seq(big32, "020101", "020101"),
		"wrong tag":         seq("0320"+strings.Repeat("11", 32), big32),
		"34-byte integer":   seq("0222"+"0000"+strings.Repeat("11", 32), big32),
		"short length":      "3043" + big32 + big32,
		"empty integer":     seq("0200", big32),
		"not a sequence":    "31" + "44" + big32 + big32,
	}
	for name, s := range bad {
		if _, _, err := ParseDERSignature(unhex(t, s)); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if _, err := DERToRaw(unhex(t, s)); err == nil {
			t.Errorf("%s: converted", name)
		}
	}
}

// High-S signatures are valid (WebAuthn does not normalise S).
func TestHighSAccepted(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	msg := sha256.Sum256([]byte("m"))
	for i := 0; i < 8; i++ {
		sig, _ := ecdsa.SignASN1(rand.Reader, key, msg[:])
		r, s, err := ParseDERSignature(sig)
		if err != nil {
			t.Fatal(err)
		}
		// Flip s to n - s: the other valid signature.
		flipped := new(big.Int).Sub(p256N, new(big.Int).SetBytes(s)).Bytes()
		enc := func(v []byte) []byte {
			if v[0]&0x80 != 0 {
				v = append([]byte{0}, v...)
			}
			return append([]byte{2, byte(len(v))}, v...)
		}
		body := append(enc(r), enc(flipped)...)
		der := append([]byte{0x30, byte(len(body))}, body...)
		if _, _, err := ParseDERSignature(der); err != nil {
			t.Fatalf("flipped S refused: %v", err)
		}
		if !ecdsa.VerifyASN1(&key.PublicKey, msg[:], der) {
			t.Fatal("flipped S does not verify")
		}
	}
}

// C2: COSE keys.
func TestCOSE(t *testing.T) {
	if _, err := ParseCOSEKey(unhex(t, v5COSE)); err != nil {
		t.Fatal(err)
	}
	x := v5COSE[20:84]
	y := v5COSE[90:]
	key := func(entries ...string) []byte {
		return unhex(t, "a"+string("0123456789abcdef"[len(entries)])+strings.Join(entries, ""))
	}
	kty, alg, crv := "0102", "0326", "2001"
	xe, ye := "215820"+x, "225820"+y
	if _, err := ParseCOSEKey(key(kty, alg, crv, xe, ye)); err != nil {
		t.Fatalf("rebuilt key refused: %v", err)
	}
	// An extra integer label is ignored; order does not matter.
	if _, err := ParseCOSEKey(key(ye, xe, crv, alg, kty, "0401")); err != nil {
		t.Fatalf("extra label: %v", err)
	}
	bad := map[string][]byte{
		"missing kty":     key(alg, crv, xe, ye),
		"missing alg":     key(kty, crv, xe, ye),
		"missing crv":     key(kty, alg, xe, ye),
		"missing x":       key(kty, alg, crv, ye),
		"missing y":       key(kty, alg, crv, xe),
		"kty OKP":         key("0101", alg, crv, xe, ye),
		"alg RS256":       key(kty, "03390100", crv, xe, ye),
		"alg ES384":       key(kty, "033822", crv, xe, ye),
		"crv P-384":       key(kty, alg, "2002", xe, ye),
		"31-byte x":       key(kty, alg, crv, "21581f"+x[2:], ye),
		"33-byte y":       key(kty, alg, crv, xe, "225821"+y+"00"),
		"x is text":       key(kty, alg, crv, "217820"+x, ye),
		"off the curve":   key(kty, alg, crv, xe, "225820"+y[:62]+"95"),
		"infinity":        key(kty, alg, crv, "215820"+strings.Repeat("00", 32), "225820"+strings.Repeat("00", 32)),
		"duplicate label": key(kty, kty, alg, crv, xe, ye),
		"text label":      key(kty, alg, crv, xe, ye, "616101"),
		"array value":     key(kty, alg, crv, xe, ye, "048101"),
		"trailing byte":   append(unhex(t, v5COSE), 0),
		"not a map":       unhex(t, "8102"),
		"empty":           {},
	}
	malformed := map[string]bool{"duplicate label": true, "text label": true, "array value": true, "x is text": true,
		"trailing byte": true, "not a map": true, "empty": true}
	for name, b := range bad {
		want := Key
		if malformed[name] {
			want = Malformed // structure: auth §5.7's "every refusal is passkey_malformed"
		}
		if _, err := ParseCOSEKey(b); code(err) != want {
			t.Errorf("%s: got %v, want %s", name, err, want)
		}
	}
}

func TestCBORSubset(t *testing.T) {
	good := map[string]string{
		"uint":               "00",
		"uint64":             "1bffffffffffffffff",
		"non-minimal uint":   "1800",
		"negint":             "20",
		"bytes":              "4401020304",
		"text":               "63616263",
		"false/true/null":    "83f4f5f6",
		"map depth 4":        "a101a101a101a10100",
		"16 entries":         "b0" + strings.Repeat("", 0) + mapEntries(16),
		"array in map":       "a1018101",
		"non-minimal length": "590001ff",
	}
	for name, s := range good {
		if _, err := DecodeCBORExact(unhex(t, s)); err != nil {
			t.Errorf("%s: refused", name)
		}
	}
	bad := map[string]string{
		"empty":               "",
		"indefinite bytes":    "5f4101ff",
		"indefinite text":     "7f6161ff",
		"indefinite array":    "9f01ff",
		"indefinite map":      "bf0101ff",
		"tag":                 "c11a514b67b0",
		"float16":             "f93c00",
		"float32":             "fa3f800000",
		"float64":             "fb3ff0000000000000",
		"undefined":           "f7",
		"simple 0":            "e0",
		"two-byte simple":     "f820",
		"break":               "ff",
		"reserved 28":         "1c",
		"reserved 29":         "1d",
		"reserved 30":         "1e",
		"bytes past the end":  "58ff00",
		"huge bytes":          "5bffffffffffffffff",
		"huge array":          "9bffffffffffffffff",
		"huge map":            "bbffffffffffffffff",
		"array past the end":  "8401",
		"invalid UTF-8":       "61ff",
		"depth 5":             "a101a101a101a101a10100",
		"array depth 5":       "8181818181",
		"17 entries":          "b1" + mapEntries(17),
		"duplicate int key":   "a201000100",
		"duplicate text key":  "a2616100616101",
		"dup non-minimal key": "a20100180100",
		"bytes key":           "a1410100",
		"map key":             "a1a000",
		"bool key":            "a1f400",
		"truncated head":      "19ff",
		"trailing byte":       "0000",
		"truncated map":       "a101",
	}
	for name, s := range bad {
		if _, err := DecodeCBORExact(unhex(t, s)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// DecodeCBOR reports how many bytes it read.
	if _, n, err := DecodeCBOR(unhex(t, "a10102ffff")); err != nil || n != 3 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	v, _ := DecodeCBORExact(unhex(t, "3863"))
	if n, ok := v.Int(); !ok || n != -100 {
		t.Fatalf("negint: %d", n)
	}
}

func mapEntries(n int) string {
	var sb strings.Builder
	for i := 0; i < n; i++ {
		sb.WriteString(hex.EncodeToString([]byte{byte(i), 0}))
	}
	return sb.String()
}

// P4: each registration check broken alone.
func TestRegistrationChecks(t *testing.T) {
	cred := unhex(t, v5CredID)
	h := hashOf(t, v5Challenge)
	att := func(authData []byte) []byte {
		prefix := unhex(t, v5AttPrefix)
		prefix = prefix[:len(prefix)-1]
		return append(append(prefix, byte(len(authData))), authData...)
	}
	mutate := func(off int, b byte) []byte {
		ad := v5AuthData(t)
		ad[off] = b
		return att(ad)
	}
	cd := func(s string) []byte { return []byte(s) }
	otherChallenge := strings.Replace(v5ClientData, "RnuY", "RnuZ", 1)
	cases := []struct {
		name       string
		p          Params
		cred       []byte
		clientData []byte
		att        []byte
		want       Code
	}{
		{"not JSON", prod, cred, cd(`nope`), v5Attestation(t), Challenge},
		{"array", prod, cred, cd(`[]`), v5Attestation(t), Challenge},
		{"type get", prod, cred, cd(strings.Replace(v5ClientData, "webauthn.create", "webauthn.get", 1)), v5Attestation(t), Challenge},
		{"other challenge", prod, cred, cd(otherChallenge), v5Attestation(t), Challenge},
		{"padded challenge", prod, cred, cd(strings.Replace(v5ClientData, `jJ8"`, `jJ8="`, 1)), v5Attestation(t), Challenge},
		{"duplicate member", prod, cred, cd(strings.Replace(v5ClientData, `{`, `{"type":"webauthn.get",`, 1)), v5Attestation(t), Challenge},
		{"trailing data", prod, cred, cd(v5ClientData + `{}`), v5Attestation(t), Challenge},
		{"dev origin on prod (P9)", Params{RPID: prod.RPID, Origin: dev.Origin}, cred, cd(v5ClientData), v5Attestation(t), Origin},
		{"dev RP on prod (P9)", Params{RPID: dev.RPID, Origin: prod.Origin}, cred, cd(v5ClientData), v5Attestation(t), RP},
		{"fmt missing", prod, cred, cd(v5ClientData), unhex(t, "a26761747453746d74a068617574684461746141ff"), Malformed},
		{"attStmt is text", prod, cred, cd(v5ClientData), append(unhex(t, "a363666d74646e6f6e656761747453746d74606861757468446174615898"), v5AuthData(t)...), Malformed},
		{"integer key", prod, cred, cd(v5ClientData), append(unhex(t, "a463666d74646e6f6e656761747453746d74a001006861757468446174615898"), v5AuthData(t)...), Malformed},
		{"trailing byte", prod, cred, cd(v5ClientData), append(v5Attestation(t), 0), Malformed},
		{"truncated", prod, cred, cd(v5ClientData), v5Attestation(t)[:100], Malformed},
		{"RP hash", prod, cred, cd(v5ClientData), mutate(0, 0), RP},
		{"UP clear", prod, cred, cd(v5ClientData), mutate(32, 0x5c), Flags},
		{"UV clear", prod, cred, cd(v5ClientData), mutate(32, 0x59), Flags},
		{"BS without BE", prod, cred, cd(v5ClientData), mutate(32, 0x55), Flags},
		{"AT clear", prod, cred, cd(v5ClientData), att(v5AuthData(t)[:37]), Malformed}, // flags say AT, nothing follows
		{"AT clear, flag clear", prod, cred, cd(v5ClientData), att(append(append([]byte{}, v5AuthData(t)[:32]...), 0x1d, 0, 0, 0, 0)), Flags},
		{"other credential id", prod, append([]byte{1}, cred[1:]...), cd(v5ClientData), v5Attestation(t), Malformed},
		{"credential length 0", prod, cred, cd(v5ClientData), mutate(54, 0), Malformed},
		{"key alg", prod, cred, cd(v5ClientData), mutate(55+20+4, 0x25), Key},
		{"ED set, no extensions", prod, cred, cd(v5ClientData), mutate(32, 0xdd), Malformed},
		{"bytes after the key", prod, cred, cd(v5ClientData), att(append(v5AuthData(t), 0)), Malformed},
		{"key is a scalar", prod, cred, cd(v5ClientData), att(append(v5AuthData(t)[:55+20], 0x01)), Malformed},
		{"key is an array", prod, cred, cd(v5ClientData), att(append(v5AuthData(t)[:55+20], 0x81, 0x01)), Malformed},
		{"key has a text label", prod, cred, cd(v5ClientData), att(append(v5AuthData(t)[:55+20], 0xa1, 0x61, 0x61, 0x01)), Malformed},
		{"key lacks labels", prod, cred, cd(v5ClientData), att(append(v5AuthData(t)[:55+20], 0xa1, 0x01, 0x02)), Key},
	}
	for _, c := range cases {
		_, err := VerifyRegistration(c.p, h, c.cred, c.clientData, c.att)
		if code(err) != c.want {
			t.Errorf("%s: got %v, want %s", c.name, err, c.want)
		}
	}
	// Extensions present and well-formed pass; a non-map extension fails.
	ad := v5AuthData(t)
	ad[32] = 0xdd
	if _, err := VerifyRegistration(prod, h, cred, cd(v5ClientData), att(append(ad, 0xa0))); err != nil {
		t.Errorf("extensions map: %v", err)
	}
	if _, err := VerifyRegistration(prod, h, cred, cd(v5ClientData), att(append(ad, 0x00))); code(err) != Malformed {
		t.Errorf("extensions not a map: %v", err)
	}
	// Sizes.
	if CheckRegistrationSizes(cred, make([]byte, 2049), nil) == nil || CheckRegistrationSizes(cred, nil, make([]byte, 4097)) == nil ||
		CheckRegistrationSizes(nil, nil, nil) == nil || CheckRegistrationSizes(make([]byte, 1024), nil, nil) == nil {
		t.Error("size limits")
	}
}

// P7: a non-none attestation with a junk attStmt registers.
func TestJunkAttestationRegisters(t *testing.T) {
	// {"fmt":"packed","attStmt":{"alg":-7,"sig":h'00',"x5c":[h'01']},"authData":…}
	prefix := "a363666d74667061636b65646761747453746d74a363616c672663736967410063783563814101" + "6861757468446174615898"
	reg, err := VerifyRegistration(prod, hashOf(t, v5Challenge), unhex(t, v5CredID), []byte(v5ClientData),
		append(unhex(t, prefix), v5AuthData(t)...))
	if err != nil || reg.Fmt != "packed" {
		t.Fatalf("%v %+v", err, reg)
	}
}

// P8: origin rules.
func TestOriginRules(t *testing.T) {
	h := hashOf(t, v6Challenge)
	with := func(extra string) []byte {
		return []byte(strings.Replace(v6ClientData, `}`, extra+`}`, 1))
	}
	origin := func(o string) []byte {
		return []byte(strings.Replace(v6ClientData, "https://plainbrowser.com", o, 1))
	}
	if err := CheckClientData(with(`,"crossOrigin":false`), "webauthn.get", h, prod.Origin); err != nil {
		t.Errorf("crossOrigin false: %v", err)
	}
	if err := CheckClientData(with(`,"other":{"a":[1.5]}`), "webauthn.get", h, prod.Origin); err != nil {
		t.Errorf("unknown member: %v", err)
	}
	bad := map[string][]byte{
		"crossOrigin true":   with(`,"crossOrigin":true`),
		"crossOrigin string": with(`,"crossOrigin":"false"`),
		"crossOrigin null":   with(`,"crossOrigin":null`),
		"topOrigin":          with(`,"topOrigin":"https://plainbrowser.com"`),
		"trailing slash":     origin("https://plainbrowser.com/"),
		"http":               origin("http://plainbrowser.com"),
		"android":            origin("android:apk-key-hash:abc"),
		"port":               origin("https://plainbrowser.com:443"),
		"uppercase":          origin("https://PlainBrowser.com"),
		"subdomain":          origin("https://dev.plainbrowser.com"),
		"origin missing":     []byte(strings.Replace(v6ClientData, `,"origin":"https://plainbrowser.com"`, ``, 1)),
		"origin number":      []byte(strings.Replace(v6ClientData, `"https://plainbrowser.com"`, `1`, 1)),
	}
	for name, cd := range bad {
		if err := CheckClientData(cd, "webauthn.get", h, prod.Origin); code(err) != Origin {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// P5 (byte part), P13: each assertion check broken alone.
func TestAssertionChecks(t *testing.T) {
	cose := unhex(t, v5COSE)
	cd := []byte(v6ClientData)
	ad := unhex(t, v6AuthData)
	sig := unhex(t, v6Sig)
	mut := func(off int, b byte) []byte {
		c := append([]byte(nil), ad...)
		c[off] = b
		return c
	}
	other, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	otherCOSE := append(unhex(t, "a5010203262001215820"), other.X.FillBytes(make([]byte, 32))...)
	otherCOSE = append(append(otherCOSE, 0x22, 0x58, 0x20), other.Y.FillBytes(make([]byte, 32))...)
	cases := []struct {
		name     string
		p        Params
		key      []byte
		storedBE bool
		cd, ad   []byte
		sig      []byte
		want     Code
	}{
		{"RP hash", prod, cose, true, cd, mut(0, 1), sig, RP},
		{"dev RP on prod (P9)", dev, cose, true, cd, ad, sig, RP},
		{"UP clear", prod, cose, true, cd, mut(32, 0x1c), sig, Flags},
		{"UV clear", prod, cose, true, cd, mut(32, 0x19), sig, Flags},
		{"AT set", prod, cose, true, cd, mut(32, 0x5d), sig, Malformed},
		{"BS without BE (P13)", prod, cose, false, cd, mut(32, 0x15), sig, Flags},
		{"BE flipped", prod, cose, false, cd, ad, sig, Flags},
		{"BE cleared, stored set", prod, cose, true, cd, mut(32, 0x05), sig, Flags},
		{"counter changed", prod, cose, true, cd, mut(36, 1), sig, Signature},
		{"client data changed", prod, cose, true, append(append([]byte(nil), cd...), ' '), ad, sig, Signature},
		{"other key", prod, otherCOSE, true, cd, ad, sig, Signature},
		{"sig byte", prod, cose, true, cd, ad, append(append([]byte(nil), sig[:len(sig)-1]...), sig[len(sig)-1]^1), Signature},
		{"sig trailing byte", prod, cose, true, cd, ad, append(append([]byte(nil), sig...), 0), Signature},
		{"short authData", prod, cose, true, cd, ad[:36], sig, Malformed},
		{"trailing authData", prod, cose, true, cd, append(append([]byte(nil), ad...), 0), sig, Malformed},
		{"stored key corrupt", prod, cose[:40], true, cd, ad, sig, Key},
	}
	for _, c := range cases {
		_, err := VerifyAssertion(c.p, c.key, c.storedBE, c.cd, c.ad, c.sig)
		if code(err) != c.want {
			t.Errorf("%s: got %v, want %s", c.name, err, c.want)
		}
	}
	// A signed fixture with BS set and BE clear (P13): the flags, not the
	// signature, refuse it.
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	kc := append(unhex(t, "a5010203262001215820"), key.X.FillBytes(make([]byte, 32))...)
	kc = append(append(kc, 0x22, 0x58, 0x20), key.Y.FillBytes(make([]byte, 32))...)
	sign := func(ad []byte) []byte {
		c := sha256.Sum256(cd)
		d := sha256.Sum256(append(append([]byte(nil), ad...), c[:]...))
		s, _ := ecdsa.SignASN1(rand.Reader, key, d[:])
		return s
	}
	bad := mut(32, 0x15)
	if _, err := VerifyAssertion(prod, kc, false, cd, bad, sign(bad)); code(err) != Flags {
		t.Errorf("P13: %v", err)
	}
	okAD := mut(32, 0x05) // UP, UV, not backup eligible
	if a, err := VerifyAssertion(prod, kc, false, cd, okAD, sign(okAD)); err != nil || a.BS {
		t.Errorf("device-bound key: %v", err)
	}
	// Sizes.
	if CheckAssertionSizes([]byte{1}, cd, ad, sig) != nil {
		t.Error("vector sizes refused")
	}
	if CheckAssertionSizes([]byte{1}, cd, ad[:36], sig) == nil || CheckAssertionSizes([]byte{1}, cd, make([]byte, 1025), sig) == nil ||
		CheckAssertionSizes([]byte{1}, cd, ad, sig[:7]) == nil || CheckAssertionSizes([]byte{1}, cd, ad, make([]byte, 73)) == nil ||
		CheckAssertionSizes(nil, cd, ad, sig) == nil {
		t.Error("size limits")
	}
}

// C3: no panic, bounded allocation, and every failure is passkey_malformed
// (or a later named check) for arbitrary attestation objects.
func FuzzAttestationObject(f *testing.F) {
	f.Add(append(unhex(f, v5AttPrefix), v5AuthData(f)...))
	f.Add(unhex(f, "a363666d74667061636b65646761747453746d74a363616c672663736967410063783563814101"))
	f.Add(unhex(f, "bbffffffffffffffff"))
	f.Add(unhex(f, "9bffffffffffffffff"))
	h := hashOf(f, v5Challenge)
	cred := unhex(f, v5CredID)
	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > MaxAttestationObject {
			return
		}
		reg, err := VerifyRegistration(prod, h, cred, []byte(v5ClientData), data)
		if err != nil {
			switch code(err) {
			case Malformed, RP, Flags, Key:
			default:
				t.Fatalf("unexpected error %v", err)
			}
			return
		}
		if !bytes.Equal(reg.CredentialID, cred) {
			t.Fatal("accepted another credential id")
		}
	})
}

func FuzzCBOR(f *testing.F) {
	for _, s := range []string{"a10102", "83f4f5f6", "5bffffffffffffffff", "a101a101a101a10100", "7f6161ff"} {
		f.Add(unhex(f, s))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		v, n, err := DecodeCBOR(data)
		if err != nil {
			return
		}
		if n < 1 || n > len(data) {
			t.Fatalf("read %d of %d", n, len(data))
		}
		// Decoding the consumed prefix alone gives the same length.
		if _, n2, err := DecodeCBOR(data[:n]); err != nil || n2 != n {
			t.Fatalf("prefix decode: %d %v", n2, err)
		}
		_ = hasArray(v)
	})
}

func FuzzDER(f *testing.F) {
	f.Add(unhex(f, v6Sig))
	f.Add(unhex(f, v7DER))
	f.Fuzz(func(t *testing.T, data []byte) {
		r, s, err := ParseDERSignature(data)
		raw, err2 := DERToRaw(data)
		if (err == nil) != (err2 == nil) {
			t.Fatal("parse and convert disagree")
		}
		if err != nil {
			return
		}
		if len(raw) != 64 || len(r) == 0 || len(s) == 0 || len(r) > 32 || len(s) > 32 {
			t.Fatalf("lengths %d %d %d", len(raw), len(r), len(s))
		}
		// A strict signature re-encodes to the same bytes: one encoding only.
		enc := func(v []byte) []byte {
			if v[0]&0x80 != 0 {
				v = append([]byte{0}, v...)
			}
			return append([]byte{2, byte(len(v))}, v...)
		}
		body := append(enc(r), enc(s)...)
		if !bytes.Equal(append([]byte{0x30, byte(len(body))}, body...), data) {
			t.Fatalf("accepted a second encoding: %x", data)
		}
	})
}

func FuzzAuthData(f *testing.F) {
	f.Add(unhex(f, v6AuthData))
	f.Add(v5AuthData(f))
	f.Fuzz(func(t *testing.T, data []byte) {
		ad, err := ParseAuthData(data)
		if err != nil {
			return
		}
		if ad.Flags&FlagAT != 0 && (len(ad.CredentialID) < 1 || len(ad.COSEKey) < 1) {
			t.Fatal("AT without credential data")
		}
		if ad.Flags&FlagAT == 0 && ad.Flags&FlagED == 0 && len(data) != 37 {
			t.Fatal("trailing bytes accepted")
		}
	})
}

func FuzzClientData(f *testing.F) {
	f.Add([]byte(v5ClientData))
	f.Add([]byte(v6ClientData))
	h := hashOf(f, v6Challenge)
	f.Fuzz(func(t *testing.T, data []byte) {
		err := CheckClientData(data, "webauthn.get", h, prod.Origin)
		if err == nil && !bytes.Contains(data, []byte(v6Challenge)) {
			t.Fatal("accepted without the challenge")
		}
	})
}
