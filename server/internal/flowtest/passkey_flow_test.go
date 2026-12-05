package flowtest_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"sync"
	"testing"
	"time"
)

// Vectors V5 and V6 (auth §13).
const (
	v5Challenge  = "RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8"
	v5ClientData = `{"type":"webauthn.create","challenge":"RnuYYejxMbMHuwCZd8LKr5UuDTKMbN-xHHvBn4ZKjJ8","origin":"https://plainbrowser.com"}`
	v5CredID     = "2fdf0b8047300de823af0e495081f7a3e7dd8df9"
	v5COSE       = "a5010203262001215820ac26ef80ded099e8b7c0678f3bbf1cfde87cd3d68ea35e0862ffac8e5626a1ac22582089f3cd5b4d11b0aaa03fcc4d0c5a95e31f3327bd503620d5604e48b97fde1e94"
	v5AttPrefix  = "a363666d74646e6f6e656761747453746d74a06861757468446174615898"
	v1RPHash     = "539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d"
	v6Challenge  = "c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8"
	v6ClientData = `{"type":"webauthn.get","challenge":"c-2AM6LKRrcDlpsC5VvJcIckI-XLsleOfNCOWuzadU8","origin":"https://plainbrowser.com"}`
	v6AuthData   = "539ddf240126a0400bd862a85b7003b7203d34a56b8d7887a8c2564d6982011d1d00000000"
	v6Sig        = "3044022055a486e8480c38811d51e2e94bffec66c68f12d726b362ef3638e8b16daa22c702201b7c90c98e48d6345fc2ea31a6cd6d2b066839a1f3475a14315a3ee6a38c391d"
)

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	out, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// plant stores a challenge with known bytes, as begin would have.
func (e *env) plant(id []byte, challenge, kind, purpose string, userID []byte) {
	raw, _ := enc.DecodeString(challenge)
	h := sha256.Sum256(raw)
	e.exec(`INSERT INTO auth_challenges (id, hash, kind, purpose, user_id, address_key, created_at, expires_at)
		VALUES ($1, $2, $3, $4, $5, '\x00', $6, $7)`, id, h[:], kind, purpose, userID, e.clock.Now(), e.clock.Now().Add(5*time.Minute))
}

// P3: V5 registers; V6 signs in with it, through the endpoints.
func TestV5RegistersV6SignsInEndToEnd(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	userID := []byte("0123456789abcdef")
	e.plant([]byte("challenge-id-001"), v5Challenge, "passkey_create", "sign_up", userID)
	att := append(unhex(t, v5AttPrefix), unhex(t, v1RPHash+"5d"+"00000000"+strings.Repeat("00", 16)+"0014"+v5CredID+v5COSE)...)
	r := e.want(e.call("POST", "/v1/auth/passkey/register/finish", "", map[string]any{
		"challenge_id": b([]byte("challenge-id-001")), "credential_id": b(unhex(t, v5CredID)),
		"client_data_json": b([]byte(v5ClientData)), "attestation_object": b(att)}), 201, "")
	if r.Body["created"] != true {
		t.Fatalf("%v", r.Body)
	}
	if e.count(`SELECT count(*) FROM passkeys WHERE credential_id = $1 AND cose_key = $2 AND sign_count = 0 AND be AND bs AND fmt = 'none'`,
		unhex(t, v5CredID), unhex(t, v5COSE)) != 1 {
		t.Fatal("V5 not stored as received")
	}
	e.plant([]byte("challenge-id-002"), v6Challenge, "passkey_get", "sign_in", nil)
	r = e.want(e.call("POST", "/v1/auth/passkey/sign-in/finish", "", map[string]any{
		"challenge_id": b([]byte("challenge-id-002")), "credential_id": b(unhex(t, v5CredID)),
		"client_data_json": b([]byte(v6ClientData)), "authenticator_data": b(unhex(t, v6AuthData)),
		"signature": b(unhex(t, v6Sig)), "user_handle": b(userID)}), 200, "")
	if r.Body["created"] != false || len(r.str("session_token")) != 43 {
		t.Fatalf("%v", r.Body)
	}
	// V10: the passkey tombstone tag of V5's credential id.
	if got := hex.EncodeToString(tagFor(tombstoneKey, "passkey", unhex(t, v5CredID))); got != "759441cfc4b67322d1c6c8170a6918889683c4e85cea9196d2fe4a9668e44dfb" {
		t.Fatalf("V10 passkey tag %s", got)
	}
	if got := hex.EncodeToString(tagFor(tombstoneKey, "apple", []byte("001234.0a1b2c3d4e5f.0123"))); got != "34784f67172eb228dd976e34efcb3421f0460ebb9d129a86451e786204800d61" {
		t.Fatalf("V10 apple tag %s", got)
	}
}

func TestPasskeySignUpAndSignIn(t *testing.T) {
	e := newEnv(t)
	e.gateOn()
	code := e.invite()
	// The gate asks for the code before any challenge exists.
	e.want(e.passkeyRegisterBegin("sign_up", "", ""), 403, "invite_required")
	e.want(e.passkeyRegisterBegin("sign_up", "", "ABCD-EFGH-JKMU"), 403, "invite_invalid")
	begin := e.want(e.passkeyRegisterBegin("sign_up", "", code), 200, "")
	if begin.str("rp_id") != prodRP || begin.str("user_name") != "Plain" || len(begin.str("challenge")) != 43 ||
		len(begin.str("challenge_id")) != 22 || len(begin.str("user_id")) != 22 {
		t.Fatalf("%v", begin.Body)
	}
	// I1: a second challenge cannot take the reserved code.
	e.want(e.passkeyRegisterBegin("sign_up", "", code), 403, "invite_invalid")
	// …nor can the Apple path while it is reserved.
	_, r := e.appleSignUp(subA, code)
	e.want(r, 403, "invite_invalid")
	p := newPasskey()
	r = e.want(e.passkeyRegisterFinish(p, begin, ""), 201, "")
	tok := r.str("session_token")
	if e.count(`SELECT count(*) FROM invites WHERE used_at IS NOT NULL`) != 1 {
		t.Fatal("invite not consumed")
	}
	// The account's webauthn_user_id is the begin answer's user_id.
	if e.count(`SELECT count(*) FROM accounts WHERE webauthn_user_id = $1`, p.userID) != 1 {
		t.Fatal("user id not stored")
	}
	// Sign in: empty allow list, a session for the same account.
	sb := e.want(e.passkeyBegin("sign_in", ""), 200, "")
	if list, ok := sb.Body["allow_credentials"].([]any); !ok || len(list) != 0 {
		t.Fatalf("allow_credentials %v", sb.Body["allow_credentials"])
	}
	tok2, r := e.passkeySignIn(p)
	e.want(r, 200, "")
	if e.accountID(tok) != e.accountID(tok2) {
		t.Fatal("another account")
	}
	// Registering the same credential again: passkey_exists.
	e.gateOff()
	begin = e.want(e.passkeyRegisterBegin("sign_up", "", ""), 200, "")
	e.want(e.passkeyRegisterFinish(p, begin, ""), 409, "passkey_exists")
	// GET /auth/methods.
	m := e.want(e.call("GET", "/v1/auth/methods", tok, nil), 200, "")
	list := m.Body["passkeys"].([]any)
	if m.Body["apple"] != false || len(list) != 1 || list[0].(map[string]any)["id"] != b(p.id) || list[0].(map[string]any)["synced"] != true {
		t.Fatalf("%v", m.Body)
	}
}

// P1, P2, P12: challenges.
func TestPasskeyChallenges(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	p, tok, r := e.passkeySignUp("")
	e.want(r, 201, "")

	// Reuse: spent by its first finish, pass or fail.
	begin := e.passkeyBegin("sign_in", "")
	e.want(e.passkeyFinish(p, begin, "", nil), 200, "")
	e.want(e.passkeyFinish(p, begin, "", nil), 401, "passkey_challenge")
	begin = e.passkeyBegin("sign_in", "")
	e.want(e.passkeyFinish(p, begin, "", func(m map[string]any) { m["signature"] = b(make([]byte, 70)) }), 401, "passkey_signature")
	e.want(e.passkeyFinish(p, begin, "", nil), 401, "passkey_challenge")

	e.resetLimits()
	// Expiry at exactly 5 minutes; one second before passes.
	begin = e.passkeyBegin("sign_in", "")
	e.clock.Advance(5*time.Minute - time.Second)
	e.want(e.passkeyFinish(p, begin, "", nil), 200, "")
	begin = e.passkeyBegin("sign_in", "")
	e.clock.Advance(5 * time.Minute)
	e.want(e.passkeyFinish(p, begin, "", nil), 401, "passkey_challenge")

	// Wrong kind: a registration challenge finished as a sign-in and the
	// reverse.
	reg := e.passkeyRegisterBegin("sign_up", "", "")
	e.want(e.passkeyFinish(p, reg, "", nil), 401, "passkey_challenge")
	e.want(e.passkeyRegisterFinish(newPasskey(), e.passkeyBegin("sign_in", ""), ""), 401, "passkey_challenge")

	// An unknown challenge id; a challenge that is not the stored one.
	begin = e.passkeyBegin("sign_in", "")
	e.want(e.passkeyFinish(p, begin, "", func(m map[string]any) { m["challenge_id"] = b(make([]byte, 16)) }), 401, "passkey_challenge")
	other := e.passkeyBegin("sign_in", "")
	e.want(e.passkeyFinish(p, begin, "", func(m map[string]any) {
		m["client_data_json"] = b(clientData("webauthn.get", other.str("challenge"), prodOrigin))
	}), 401, "passkey_challenge")

	e.resetLimits()
	// P12: a reauth challenge finished with another session or none; a
	// purpose in the finish body is ignored.
	tok2, _ := e.passkeySignIn(p)
	begin = e.passkeyBegin("reauth", tok)
	e.want(e.passkeyFinish(p, begin, tok2, nil), 401, "passkey_challenge")
	begin = e.passkeyBegin("reauth", tok)
	e.want(e.passkeyFinish(p, begin, "", nil), 401, "passkey_challenge")
	begin = e.passkeyBegin("reauth", tok)
	e.want(e.passkeyFinish(p, begin, tok, func(m map[string]any) { m["purpose"] = "sign_in" }), 204, "")
	begin = e.passkeyBegin("sign_in", "")
	r = e.passkeyFinish(p, begin, tok, func(m map[string]any) { m["purpose"] = "reauth" })
	if r.Status != 200 || r.str("session_token") == "" {
		t.Fatalf("a body purpose changed the outcome: %d", r.Status)
	}

	e.resetLimits()
	// P2: two concurrent finishes with one challenge: exactly one wins.
	begin = e.passkeyBegin("sign_in", "")
	cd := clientData("webauthn.get", begin.str("challenge"), prodOrigin)
	ad, sig := p.assertion(prodRP, cd)
	body := map[string]any{"challenge_id": begin.str("challenge_id"), "credential_id": b(p.id),
		"client_data_json": b(cd), "authenticator_data": b(ad), "signature": b(sig), "user_handle": b(p.userID)}
	var wg sync.WaitGroup
	out := make([]resp, 8)
	for i := range out {
		wg.Add(1)
		go func() { defer wg.Done(); out[i] = e.call("POST", "/v1/auth/passkey/sign-in/finish", "", body) }()
	}
	wg.Wait()
	ok := 0
	for _, r := range out {
		switch {
		case r.Status == 200:
			ok++
		case r.code() != "passkey_challenge":
			t.Fatalf("%d %q", r.Status, r.code())
		}
	}
	if ok != 1 {
		t.Fatalf("%d finishes consumed one challenge", ok)
	}

	e.resetLimits()
	// At most 20 unconsumed challenges per address: the 21st evicts the
	// oldest.
	var first resp
	for i := 0; i < 21; i++ {
		r := e.callFrom("192.0.2.50", "POST", "/v1/auth/passkey/sign-in/begin", "", map[string]any{"purpose": "sign_in"})
		e.want(r, 200, "")
		if i == 0 {
			first = r
		}
		e.clock.Advance(time.Millisecond) // "oldest" is by creation time
	}
	e.want(e.passkeyFinish(p, first, "", nil), 401, "passkey_challenge")
}

// P4, P5, P8, P9: the endpoint refuses each broken check with its code.
func TestPasskeyRefusals(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	p, tok, r := e.passkeySignUp("")
	e.want(r, 201, "")
	other, _, r2 := e.passkeySignUp("")
	e.want(r2, 201, "")

	finish := func(mutate func(m map[string]any)) resp {
		return e.passkeyFinish(p, e.passkeyBegin("sign_in", ""), "", mutate)
	}
	cases := []struct {
		name   string
		mutate func(m map[string]any)
		code   string
	}{
		{"unknown credential", func(m map[string]any) { m["credential_id"] = b([]byte("nope")) }, "passkey_unknown"},
		{"user handle of another account", func(m map[string]any) { m["user_handle"] = b(other.userID) }, "passkey_mismatch"},
		{"user handle missing", func(m map[string]any) { delete(m, "user_handle") }, "passkey_mismatch"},
		{"signature", func(m map[string]any) { m["signature"] = b(make([]byte, 70)) }, "passkey_signature"},
		{"short authenticator data", func(m map[string]any) { m["authenticator_data"] = b(make([]byte, 36)) }, "passkey_malformed"},
		{"long signature", func(m map[string]any) { m["signature"] = b(make([]byte, 73)) }, "passkey_malformed"},
	}
	for _, c := range cases {
		if r := finish(c.mutate); r.Status != 401 || r.code() != c.code {
			t.Errorf("%s: %d %q", c.name, r.Status, r.code())
		}
	}
	// A base64url field with padding or a wrong type: bad_request.
	e.want(finish(func(m map[string]any) { m["signature"] = m["signature"].(string) + "=" }), 400, "bad_request")
	e.want(finish(func(m map[string]any) { m["credential_id"] = 7 }), 400, "bad_request")

	e.resetLimits()
	// Signed assertions with one thing wrong each.
	signed := func(rp, origin, typ string, flags byte) resp {
		begin := e.passkeyBegin("sign_in", "")
		cd := clientData(typ, begin.str("challenge"), origin)
		q := *p
		q.flags = flags
		ad, sig := q.assertion(rp, cd)
		return e.call("POST", "/v1/auth/passkey/sign-in/finish", "", map[string]any{
			"challenge_id": begin.str("challenge_id"), "credential_id": b(p.id), "client_data_json": b(cd),
			"authenticator_data": b(ad), "signature": b(sig), "user_handle": b(p.userID)})
	}
	for name, c := range map[string]struct {
		r    resp
		code string
	}{
		"dev RP hash on prod (P9)":    {signed("dev.plainbrowser.com", prodOrigin, "webauthn.get", 0x1d), "passkey_rp"},
		"dev origin on prod (P9)":     {signed(prodRP, "https://dev.plainbrowser.com", "webauthn.get", 0x1d), "passkey_origin"},
		"ops origin (P10)":            {signed(prodRP, "https://api.plainbrowser.com", "webauthn.get", 0x1d), "passkey_origin"},
		"trailing slash (P8)":         {signed(prodRP, prodOrigin+"/", "webauthn.get", 0x1d), "passkey_origin"},
		"http (P8)":                   {signed(prodRP, "http://plainbrowser.com", "webauthn.get", 0x1d), "passkey_origin"},
		"android origin (P8)":         {signed(prodRP, "android:apk-key-hash:abc", "webauthn.get", 0x1d), "passkey_origin"},
		"type create":                 {signed(prodRP, prodOrigin, "webauthn.create", 0x1d), "passkey_challenge"},
		"UV clear":                    {signed(prodRP, prodOrigin, "webauthn.get", 0x19), "passkey_flags"},
		"UP clear":                    {signed(prodRP, prodOrigin, "webauthn.get", 0x1c), "passkey_flags"},
		"BE flipped (P5)":             {signed(prodRP, prodOrigin, "webauthn.get", 0x05), "passkey_flags"},
		"BS without BE, signed (P13)": {signed(prodRP, prodOrigin, "webauthn.get", 0x15), "passkey_flags"},
	} {
		if c.r.Status != 401 || c.r.code() != c.code {
			t.Errorf("%s: %d %q", name, c.r.Status, c.r.code())
		}
	}
	e.resetLimits()
	// reauth with a credential of another account: passkey_mismatch.
	e.want(e.passkeyFinish(other, e.passkeyBegin("reauth", tok), tok, nil), 401, "passkey_mismatch")
	// reauth lists the account's credentials; user_handle may be absent.
	begin := e.want(e.passkeyBegin("reauth", tok), 200, "")
	if list := begin.Body["allow_credentials"].([]any); len(list) != 1 || list[0] != b(p.id) {
		t.Fatalf("allow_credentials %v", list)
	}
	e.want(e.passkeyFinish(p, begin, tok, func(m map[string]any) { delete(m, "user_handle") }), 204, "")

	// Registration refusals.
	reg := func(mutate func(q *passkey, m map[string]any)) resp {
		q := newPasskey()
		begin := e.want(e.passkeyRegisterBegin("sign_up", "", ""), 200, "")
		body := map[string]any{"challenge_id": begin.str("challenge_id"), "credential_id": b(q.id),
			"client_data_json":   b(clientData("webauthn.create", begin.str("challenge"), prodOrigin)),
			"attestation_object": b(q.attestation(prodRP))}
		mutate(q, body)
		return e.call("POST", "/v1/auth/passkey/register/finish", "", body)
	}
	before := e.count(`SELECT count(*) FROM accounts`)
	for name, c := range map[string]struct {
		mutate func(q *passkey, m map[string]any)
		code   string
	}{
		"dev RP":      {func(q *passkey, m map[string]any) { m["attestation_object"] = b(q.attestation("dev.plainbrowser.com")) }, "passkey_rp"},
		"another id":  {func(q *passkey, m map[string]any) { m["credential_id"] = b([]byte("other-credential")) }, "passkey_malformed"},
		"junk object": {func(q *passkey, m map[string]any) { m["attestation_object"] = b([]byte{0xa0}) }, "passkey_malformed"},
		"cross origin": {func(q *passkey, m map[string]any) {
			m["client_data_json"] = b([]byte(`{"type":"webauthn.create","challenge":"x","origin":"https://plainbrowser.com","crossOrigin":true}`))
		}, "passkey_challenge"},
		"UV clear":        {func(q *passkey, m map[string]any) { q.flags = 0x19; m["attestation_object"] = b(q.attestation(prodRP)) }, "passkey_flags"},
		"oversize object": {func(q *passkey, m map[string]any) { m["attestation_object"] = b(make([]byte, 4097)) }, "passkey_malformed"},
	} {
		if r := reg(c.mutate); r.Status != 401 || r.code() != c.code {
			t.Errorf("register %s: %d %q", name, r.Status, r.code())
		}
	}
	if e.count(`SELECT count(*) FROM accounts`) != before {
		t.Fatal("a refused registration created an account")
	}
}

// P6: counters.
func TestPasskeyCounters(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	p, _, r := e.passkeySignUp("")
	e.want(r, 201, "")
	try := func(counter uint32, status int, code string) {
		t.Helper()
		p.counter = counter
		_, r := e.passkeySignIn(p)
		e.want(r, status, code)
	}
	try(0, 200, "") // 0 then 0: synced passkeys
	try(0, 200, "")
	try(5, 200, "")
	try(6, 200, "")
	try(6, 401, "passkey_counter") // 6 then 6
	try(0, 401, "passkey_counter") // 6 then 0
	try(7, 200, "")
	if e.count(`SELECT sign_count FROM passkeys WHERE credential_id = $1`, p.id) != 7 {
		t.Fatal("counter not stored")
	}
}

// I2: tombstones at sign-up and at link.
func TestTombstones(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	ctx := context.Background()
	_ = ctx
	// A banned Apple subject cannot sign up.
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, gen_random_uuid(), now())`, appleTag(subA))
	e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 403, "account_banned")
	// A banned credential id cannot register.
	p := newPasskey()
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, gen_random_uuid(), now())`, tagFor(tombstoneKey, "passkey", p.id))
	begin := e.want(e.passkeyRegisterBegin("sign_up", "", ""), 200, "")
	e.want(e.passkeyRegisterFinish(p, begin, ""), 403, "account_banned")
	if e.count(`SELECT count(*) FROM accounts`) != 0 || e.count(`SELECT count(*) FROM passkeys`) != 0 {
		t.Fatal("a tombstoned identity created something")
	}
	// Nor can either be linked to a clean account.
	good, tok, r := e.passkeySignUp("")
	e.want(r, 201, "")
	e.passkeyReauth(good, tok)
	e.want(e.call("POST", "/v1/auth/apple", tok, e.appleBody("link", subA, tok, nil)), 403, "account_banned")
	e.passkeyReauth(good, tok)
	begin = e.want(e.passkeyRegisterBegin("link", tok, ""), 200, "")
	e.want(e.passkeyRegisterFinish(p, begin, tok), 403, "account_banned")
	if e.count(`SELECT count(*) FROM apple_identities`) != 0 || e.count(`SELECT count(*) FROM passkeys`) != 1 {
		t.Fatal("a tombstoned identity was linked")
	}
}

// P7: a non-none attestation with a junk attStmt registers.
func TestPasskeyJunkAttestation(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	p := newPasskey()
	begin := e.want(e.passkeyRegisterBegin("sign_up", "", ""), 200, "")
	none := p.attestation(prodRP)
	authData := none[30:]
	packed := append(unhex(t, "a363666d74667061636b65646761747453746d74a363616c672663736967410063783563814101"+"686175746844617461"+"58"), byte(len(authData)))
	packed = append(packed, authData...)
	r := e.call("POST", "/v1/auth/passkey/register/finish", "", map[string]any{
		"challenge_id": begin.str("challenge_id"), "credential_id": b(p.id),
		"client_data_json":   b(clientData("webauthn.create", begin.str("challenge"), prodOrigin)),
		"attestation_object": b(packed)})
	e.want(r, 201, "")
	if e.count(`SELECT count(*) FROM passkeys WHERE fmt = 'packed'`) != 1 {
		t.Fatal("fmt not stored")
	}
}
