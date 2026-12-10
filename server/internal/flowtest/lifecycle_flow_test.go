package flowtest_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// The device lifecycle of the Messages review (B3, M10, M12, M14): a new
// phone that sets Messages up again right after its sign-in, the reason a
// phone's session ended, sign-in without account creation, and signed-out
// list entries.

// emailPerson signs an address up, takes a handle and publishes the first
// identity: the live path, no dev route.
func (e *env) emailPerson(email, handle string) (*person, *device) {
	e.t.Helper()
	tok := e.emailSignIn(email, 201)
	e.setHandle(tok, handle)
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	p := &person{e: e, account: e.accountID(tok), accountKey: key}
	return p, p.first(tok)
}

// replaceKey publishes a replaced identity (protocol §6) from token.
// ended: the Start Fresh's proof for one more (reset_extra_flow_test.go).
func (p *person) replaceKey(token string, ended ...string) (*device, resp) {
	p.e.t.Helper()
	_, newKey, _ := ed25519.GenerateKey(rand.Reader)
	d := newDevice()
	d.token = token
	l := &protocol.DeviceList{Account: p.account, AccountKey: pub32(newKey), Version: p.list.Version + 1,
		PrevHash: protocol.ListHash(p.list.Encode(), p.listSig), IssuedAt: uint64(p.e.clock.Now().UnixMilli()),
		Devices: []protocol.Device{{ID: d.id, Key: pub32(d.key), AddedIn: p.list.Version + 1}}}
	np := &person{e: p.e, account: p.account, accountKey: newKey}
	body := map[string]any{
		"device_id": d.id, "account_key": b(newKey.Public().(ed25519.PublicKey)), "list": np.sign(l),
		"prekeys": np.prekeys(d, l.Version, p.e.clock.Now(), 5)}
	if len(ended) > 0 {
		body["ended"] = ended
	}
	r := p.e.idem("POST", "/v1/account/identity/replace", token, ids.NewV7(p.e.clock.Now()), body)
	if r.Status == 200 {
		p.accountKey = newKey
		p.accept(l)
	}
	return d, r
}

// B3: a phone without the account key signs in with email and replaces the
// key at once (the sign-in is the fresh proof); later it needs a second
// sign-in. The first phone learns why its session ended.
func TestReplaceAfterSignInAndTheReason(t *testing.T) {
	e := newDeviceEnv(t)
	ana, d1 := e.emailPerson("ana@example.com", "ana")

	// The new phone signs in (after the resend wait) and replaces at once.
	e.clock.Advance(31 * time.Second)
	tok2 := e.emailSignIn("ana@example.com", 200)
	_, r := ana.replaceKey(tok2)
	e.want(r, 200, "")
	// The grant was spent: a second replacement asks for a fresh sign-in.
	_, r = ana.replaceKey(tok2)
	e.want(r, 403, "reauth_required")

	// The first phone: session_invalid, and why.
	r = e.want(e.call("GET", "/v1/queue", d1.token, nil), 401, "session_invalid")
	if r.str("reason") != "device_replaced" {
		t.Fatalf("reason %q, want device_replaced", r.str("reason"))
	}
	r = e.want(e.call("GET", "/v1/account/status", d1.token, nil), 401, "session_invalid")
	if r.str("reason") != "device_replaced" {
		t.Fatalf("status reason %q", r.str("reason"))
	}
	// A token nobody knows has no reason.
	r = e.want(e.call("GET", "/v1/queue", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", nil), 401, "session_invalid")
	if _, ok := r.Body["reason"]; ok {
		t.Fatalf("an unknown token got a reason: %v", r.Body)
	}

	// A stale sign-in replaces only after a re-authentication.
	e.clock.Advance(5*time.Minute + time.Second)
	_, r = ana.replaceKey(tok2)
	e.want(r, 403, "reauth_required")
	e.want(e.call("POST", "/v1/auth/email/start", tok2, map[string]any{"purpose": "reauth"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", tok2, map[string]any{"purpose": "reauth", "code": e.lastCode("ana@example.com")}), 204, "")
	_, r = ana.replaceKey(tok2)
	e.want(r, 200, "")

	// The reasons last as long as a session can, then the sweep drops them.
	e.clock.Advance(91 * 24 * time.Hour)
	e.run("expire_ended_sessions")
	if n := e.count(`SELECT count(*) FROM ended_sessions`); n != 0 {
		t.Fatalf("%d reasons outlived 90 days", n)
	}
}

// M12 and M14: a device the list removes learns "removed"; when the account
// is deleted, every other phone learns "account_deleted".
func TestRemovedAndDeletedReasons(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	d3, r := ana.enroll(pk)
	e.want(r, 200, "")

	// d1 removes d2 from the list.
	l := ana.next(nil, d2.id)
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	r = e.want(e.call("GET", "/v1/queue", d2.token, nil), 401, "session_invalid")
	if r.str("reason") != "device_removed" {
		t.Fatalf("reason %q, want device_removed", r.str("reason"))
	}

	// d3 deletes the account (its sign-in is fresh): d1 learns why.
	e.want(e.call("POST", "/v1/account/delete", d3.token, map[string]any{}), 200, "")
	r = e.want(e.call("GET", "/v1/queue", d1.token, nil), 401, "session_invalid")
	if r.str("reason") != "account_deleted" {
		t.Fatalf("reason %q, want account_deleted", r.str("reason"))
	}
	// The deleting phone's retry is still answered as done (auth §8).
	e.want(e.call("POST", "/v1/account/delete", d3.token, map[string]any{}), 200, "")
}

// N15: a phone another phone signed out ("Sign in again") learns of a later
// deletion through its old token, and no row keeps the deleted account's id.
func TestDeletionReachesAnEndedPhone(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	d3, r := ana.enroll(pk)
	e.want(r, 200, "")

	// d1 removes d2: d2 shows "Sign in again" and keeps its old token.
	l := ana.next(nil, d2.id)
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	r = e.want(e.call("GET", "/v1/account/status", d2.token, nil), 401, "session_invalid")
	if r.str("reason") != "device_removed" {
		t.Fatalf("reason %q, want device_removed", r.str("reason"))
	}

	// Days later, d3 deletes the account.
	e.clock.Advance(80 * 24 * time.Hour)
	e.passkeyReauth(pk, d3.token)
	e.want(e.call("POST", "/v1/account/delete", d3.token, map[string]any{}), 200, "")
	r = e.want(e.call("GET", "/v1/account/status", d2.token, nil), 401, "session_invalid")
	if r.str("reason") != "account_deleted" {
		t.Fatalf("reason %q, want account_deleted", r.str("reason"))
	}
	if n := e.count(`SELECT count(*) FROM ended_sessions WHERE account_id IS NOT NULL`); n != 0 {
		t.Fatalf("%d ended sessions still name an account after its deletion", n)
	}
	// The row lives from the deletion, not from the removal 80 days before.
	e.clock.Advance(30 * 24 * time.Hour)
	if err := e.app.Auth.SweepEnded(context.Background()); err != nil {
		t.Fatal(err)
	}
	r = e.want(e.call("GET", "/v1/account/status", d2.token, nil), 401, "session_invalid")
	if r.str("reason") != "account_deleted" {
		t.Fatalf("after the sweep: reason %q, want account_deleted", r.str("reason"))
	}

	// The previous build, during the deploy overlap, deletes an account
	// without knowing the column: the trigger turns its rows over too.
	e.exec(`INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ('7d1f0c34-0000-4000-8000-000000000001', now(), 'pending_handle', '\x02')`)
	e.exec(`INSERT INTO ended_sessions (token_hash, reason, ended_at, account_id) VALUES ('\x0102', 'device_removed', now(), '7d1f0c34-0000-4000-8000-000000000001')`)
	e.exec(`DELETE FROM accounts WHERE id = '7d1f0c34-0000-4000-8000-000000000001'`)
	if n := e.count(`SELECT count(*) FROM ended_sessions WHERE token_hash = '\x0102' AND reason = 'account_deleted' AND account_id IS NULL`); n != 1 {
		t.Fatal("an old build's deletion left the ended session as it was")
	}
}

// M10: "Sign in again" with email finds the account or nothing; it never
// makes one. The code survives the refusal.
func TestEmailSignInWithoutCreate(t *testing.T) {
	e := newEnv(t)
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "new@example.com"}), 204, "")
	code := e.lastCode("new@example.com")
	e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "new@example.com", "code": code, "allow_create": false}), 404, "no_account")
	if n := e.count(`SELECT count(*) FROM accounts`); n != 0 {
		t.Fatalf("%d accounts after a no-create sign-in", n)
	}
	e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "new@example.com", "code": code}), 201, "")
	// An existing address signs in with allow_create false.
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "new@example.com"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "new@example.com", "code": e.lastCode("new@example.com"), "allow_create": false}), 200, "")
}

// M12: a signed-out device's entry says so, apart from a dormant one.
func TestSignedOutEntryIsMarked(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	d1 := ana.first(tok)
	d2, r := ana.enroll(pk)
	e.want(r, 200, "")
	e.want(e.call("POST", "/v1/auth/sign-out", d2.token, map[string]any{}), 204, "")
	r = e.want(e.call("GET", "/v1/accounts/"+ana.account.String()+"/devices", d1.token, nil), 200, "")
	for _, raw := range r.Body["devices"].([]any) {
		m := raw.(map[string]any)
		want := m["device_id"] == d2.id.String()
		if m["signed_out"] != want {
			t.Fatalf("entry %v: signed_out %v, want %v", m["device_id"], m["signed_out"], want)
		}
	}
}
