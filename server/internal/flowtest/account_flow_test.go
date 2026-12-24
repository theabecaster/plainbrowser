package flowtest_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/wordlist"
)

// V3, V8.
func TestVectorsV3V8(t *testing.T) {
	raw := make([]byte, 32)
	for i := range raw {
		raw[i] = byte(i)
	}
	if got := enc.EncodeToString(raw); got != "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8" {
		t.Fatalf("V3 header value %s", got)
	}
	if h := sha256.Sum256(raw); hex.EncodeToString(h[:]) != "630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd" {
		t.Fatalf("V3 hash %x", h)
	}
	n, ok := auth.NormalizeInvite("abcd efgh-ilo0")
	if !ok || n != "ABCDEFGH1100" || hex.EncodeToString(auth.InviteHash(n)) != "cddfd6bae912e1bc2a70c68c4e1c86bd26a1cd95d269da564a03074e983d43ef" {
		t.Fatalf("V8: %q %v %x", n, ok, auth.InviteHash(n))
	}
	for _, bad := range []string{"ABCD-EFGH-JKMU", "ABCD-EFGH-JKM", "ABCD-EFGH-JKMNP", "", "ABCD-EFGH-JKM!", "ABCDEFGHJKMé"} {
		if _, ok := auth.NormalizeInvite(bad); ok {
			t.Errorf("accepted %q", bad)
		}
	}
}

func FuzzNormalizeInvite(f *testing.F) {
	f.Add("abcd efgh-ilo0")
	f.Add("ABCD-EFGH-JKMU")
	f.Fuzz(func(t *testing.T, s string) {
		n, ok := auth.NormalizeInvite(s)
		if !ok {
			return
		}
		if len(n) != 12 || strings.ContainsAny(n, "ILOUilou -") {
			t.Fatalf("%q -> %q", s, n)
		}
		if again, ok := auth.NormalizeInvite(n); !ok || again != n {
			t.Fatalf("not stable: %q", n)
		}
	})
}

// V3 through the server: the stored hash is SHA-256 of the 32 token bytes.
func TestSessionTokenStoredHashed(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	raw, _ := enc.DecodeString(tok)
	h := sha256.Sum256(raw)
	if len(raw) != 32 || e.count(`SELECT count(*) FROM sessions WHERE token_hash = $1`, h[:]) != 1 {
		t.Fatal("the session is not stored by SHA-256 of its token")
	}
	if e.count(`SELECT count(*) FROM sessions WHERE token_hash = $1`, raw) != 0 {
		t.Fatal("the raw token is stored")
	}
	// Missing, malformed and unknown tokens: session_invalid.
	for _, bad := range []string{"", "short", strings.Repeat("A", 43), tok + "A", tok[:42] + "="} {
		e.want(e.call("GET", "/v1/account", bad, nil), 401, "session_invalid")
	}
}

// S1, S2: lifetimes.
func TestSessionLifetimes(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	// Unbound: 24 hours from creation, not sliding.
	e.clock.Advance(23*time.Hour + 59*time.Minute)
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	e.clock.Advance(time.Minute)
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")

	// Bound: 90 days sliding. The slide write happens once per 24 hours.
	tok, _ = e.appleSignIn(subA)
	e.bind(tok)
	expiry := func() time.Time {
		var at time.Time
		raw, _ := enc.DecodeString(tok)
		h := sha256.Sum256(raw)
		_ = e.app.Pool.QueryRow(context.Background(), `SELECT expires_at FROM sessions WHERE token_hash = $1`, h[:]).Scan(&at)
		return at
	}
	bound := e.clock.Now()
	if !expiry().Equal(bound.Add(90 * 24 * time.Hour)) {
		t.Fatalf("bound expiry %v", expiry())
	}
	e.clock.Advance(23 * time.Hour)
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	if !expiry().Equal(bound.Add(90 * 24 * time.Hour)) {
		t.Fatal("slid before 24 hours")
	}
	e.clock.Advance(2 * time.Hour)
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	slid := e.clock.Now()
	if !expiry().Equal(slid.Add(90 * 24 * time.Hour)) {
		t.Fatal("did not slide after 24 hours")
	}
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	if !expiry().Equal(slid.Add(90 * 24 * time.Hour)) {
		t.Fatal("slid twice inside 24 hours")
	}
	// 89 days idle passes; 90 days and 1 second fails.
	e.clock.Advance(89 * 24 * time.Hour)
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	e.clock.Advance(90*24*time.Hour + time.Second)
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")
}

// S2: binding twice; the 11th session.
func TestSessionBindingAndLimit(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	device := e.bind(tok)
	ctx := context.Background()
	var session ids.ID
	_ = e.app.Pool.QueryRow(ctx, `SELECT id FROM sessions WHERE device_id = $1`, device).Scan(&session)
	tx, _ := e.app.Pool.Begin(ctx)
	err := auth.BindSession(ctx, tx, session, ids.NewV4(), e.clock.Now())
	_ = tx.Rollback(ctx)
	if err == nil || !strings.Contains(err.Error(), "session_bound") {
		t.Fatalf("binding twice: %v", err)
	}
	// One device has at most one session.
	tokB, _ := e.appleSignIn(subA)
	_ = tokB
	var other ids.ID
	_ = e.app.Pool.QueryRow(ctx, `SELECT id FROM sessions WHERE device_id IS NULL LIMIT 1`).Scan(&other)
	tx, _ = e.app.Pool.Begin(ctx)
	err = auth.BindSession(ctx, tx, other, device, e.clock.Now())
	_ = tx.Rollback(ctx)
	if err == nil || !strings.Contains(err.Error(), "session_bound") {
		t.Fatalf("a second session for one device: %v", err)
	}
	// Ten sessions; the 11th deletes the least recently used unbound one.
	var unbound []string
	unbound = append(unbound, tokB)
	for i := 0; i < 8; i++ {
		e.clock.Advance(time.Second)
		tk, _ := e.appleSignIn(subA)
		unbound = append(unbound, tk)
	}
	if e.count(`SELECT count(*) FROM sessions`) != 10 {
		t.Fatalf("sessions: %d", e.count(`SELECT count(*) FROM sessions`))
	}
	e.clock.Advance(time.Second)
	e.appleSignIn(subA)
	if e.count(`SELECT count(*) FROM sessions`) != 10 {
		t.Fatal("more than 10 sessions")
	}
	e.want(e.call("GET", "/v1/account", unbound[0], nil), 401, "session_invalid")
	e.want(e.call("GET", "/v1/account", unbound[1], nil), 200, "")
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	// All ten bound: session_limit.
	e.exec(`UPDATE sessions SET device_id = gen_random_uuid() WHERE device_id IS NULL`)
	e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 409, "session_limit")
}

// Sign-out, and S4 for it: a bound session's end is its device's end.
func TestSignOut(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	device := e.bind(tok)
	e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")
	if got := e.hooks.devicesSignedOut(); len(got) != 1 || got[0] != device {
		t.Fatalf("device not signed out: %v", got)
	}
	// Already gone, or no token at all: still 204.
	e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	e.want(e.call("POST", "/v1/auth/sign-out", "", map[string]any{}), 204, "")
	// An unbound session's sign-out ends no device.
	tok, _ = e.appleSignIn(subA)
	e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	if len(e.hooks.devicesSignedOut()) != 1 {
		t.Fatal("an unbound sign-out ended a device")
	}
	// The hourly job ends expired bound sessions and their devices (S4).
	tok, _ = e.appleSignIn(subA)
	device = e.bind(tok)
	e.clock.Advance(91 * 24 * time.Hour)
	e.run("expire_auth")
	if got := e.hooks.devicesSignedOut(); len(got) != 2 || got[1] != device || e.count(`SELECT count(*) FROM sessions`) != 0 {
		t.Fatalf("expiry: %v", got)
	}
}

// H1, H2: handles.
func TestHandles(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	a, _ := e.appleSignIn(subA)
	bTok, _ := e.appleSignIn(subB)
	e.bind(a) // bound sessions outlive the 7- and 30-day waits below
	e.bind(bTok)
	check := func(tok, h string) (string, string) {
		r := e.want(e.call("POST", "/v1/account/handle/check", tok, map[string]any{"handle": h}), 200, "")
		return r.str("status"), r.str("reason")
	}
	for h, reason := range map[string]string{"ab": "length", "ana-b": "characters", ".ana": "dots", "12345": "digits",
		"abe.dev": "reserved", "plainjane": "reserved", "admin": "reserved"} {
		if st, got := check(a, h); st != "unavailable" || got != reason {
			t.Errorf("%s: %s %s", h, st, got)
		}
	}
	if st, _ := check(a, "Ana"); st != "available" {
		t.Fatal("ana not available")
	}
	e.want(e.call("POST", "/v1/account/handle/check", a, map[string]any{"handle": strings.Repeat("a", 65)}), 400, "bad_request")
	e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "ab"}), 409, "handle_invalid")
	e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "admin"}), 409, "handle_reserved")

	// Setting the first handle activates the account.
	r := e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "Ana"}), 200, "")
	if r.str("account", "handle") != "ana" || r.str("account", "state") != "active" {
		t.Fatalf("%v", r.Body)
	}
	// Repeating it is safe; another account sees it taken.
	e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "ana"}), 200, "")
	if st, reason := check(bTok, "ana"); st != "unavailable" || reason != "taken" {
		t.Fatalf("%s %s", st, reason)
	}
	e.want(e.call("PUT", "/v1/account/handle", bTok, map[string]any{"handle": "ana"}), 409, "handle_taken")
	e.setHandle(bTok, "ben")

	// The first set is not a change: a change is allowed at once, then one
	// per 7 days.
	e.clock.Advance(time.Hour)
	e.setHandle(a, "ana2")
	e.clock.Advance(7*24*time.Hour - time.Second)
	r = e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "ana3"}), 409, "handle_change_too_soon")
	if r.Body["retry_after_s"] == nil {
		t.Fatal("no retry_after_s")
	}
	// The old handle is held for the same account for 30 days.
	e.want(e.call("PUT", "/v1/account/handle", bTok, map[string]any{"handle": "ana"}), 409, "handle_taken")
	e.clock.Advance(time.Second)
	e.setHandle(a, "ana") // taking it back
	if st, reason := check(bTok, "ana2"); st != "unavailable" || reason != "taken" {
		t.Fatalf("held handle: %s %s", st, reason)
	}
	// After 30 days the held handle is free.
	e.clock.Advance(30*24*time.Hour + time.Second)
	if st, _ := check(bTok, "ana2"); st != "available" {
		t.Fatal("held handle not freed after 30 days")
	}
	e.setHandle(bTok, "ana2")
}

// H2: two accounts racing for one handle.
func TestHandleRace(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	const n = 6
	toks := make([]string, n)
	for i := range toks {
		toks[i], _ = e.appleSignIn(subA + string(rune('a'+i)))
	}
	var wg sync.WaitGroup
	out := make([]resp, n)
	for i := range toks {
		wg.Add(1)
		go func() {
			defer wg.Done()
			out[i] = e.call("PUT", "/v1/account/handle", toks[i], map[string]any{"handle": "prize"})
		}()
	}
	wg.Wait()
	won := 0
	for _, r := range out {
		switch {
		case r.Status == 200:
			won++
		case r.code() != "handle_taken":
			t.Fatalf("%d %q", r.Status, r.code())
		}
	}
	if won != 1 || e.count(`SELECT count(*) FROM handles WHERE handle = 'prize' AND active`) != 1 {
		t.Fatalf("%d winners", won)
	}
}

// S2 and §7.2: what unbound and pending_handle sessions may call. B1: what
// a banned account may call.
func TestSessionStatesAndBan(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	for _, need := range []auth.Need{auth.NeedBound, auth.NeedEnroll} {
		if _, err := e.app.Auth.Authenticate(context.Background(), e.request(tok), need); err == nil || !strings.Contains(err.Error(), "handle_required") {
			t.Fatalf("pending_handle: %v", err)
		}
	}
	e.setHandle(tok, "ana")
	if _, err := e.app.Auth.Authenticate(context.Background(), e.request(tok), auth.NeedBound); err == nil || !strings.Contains(err.Error(), "device_required") {
		t.Fatalf("unbound: %v", err)
	}
	if _, err := e.app.Auth.Authenticate(context.Background(), e.request(tok), auth.NeedEnroll); err != nil {
		t.Fatalf("enrollment with an unbound session: %v", err)
	}
	e.bind(tok)
	if s, err := e.app.Auth.Authenticate(context.Background(), e.request(tok), auth.NeedBound); err != nil || !s.Bound() {
		t.Fatalf("bound: %v", err)
	}

	// B1: a ban restricts every session; it deletes none.
	acct := e.accountID(tok)
	e.exec(`UPDATE accounts SET banned_at = now(), ban_rule = 3, auth_version = auth_version + 1 WHERE id = $1`, acct)
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")
	r := e.want(e.call("GET", "/v1/account/status", tok, nil), 200, "")
	if _, ok := r.Body["since"].(float64); r.str("state") != "banned" || r.Body["rule"] != float64(3) || !ok {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/auth/methods", tok, nil), 403, "account_banned")
	e.want(e.call("PUT", "/v1/account/handle", tok, map[string]any{"handle": "other"}), 403, "account_banned")
	e.want(e.call("POST", "/v1/account/handle/check", tok, map[string]any{"handle": "other"}), 403, "account_banned")
	if _, err := e.app.Auth.Authenticate(context.Background(), e.request(tok), auth.NeedBound); err == nil || !strings.Contains(err.Error(), "account_banned") {
		t.Fatalf("banned on a wire endpoint: %v", err)
	}
	// Sign-in to a banned account succeeds, restricted the same way.
	tok2, r2 := e.appleSignIn(subA)
	e.want(r2, 200, "")
	e.want(e.call("GET", "/v1/auth/methods", tok2, nil), 403, "account_banned")
	// A banned account cannot link a method…
	e.want(e.call("POST", "/v1/auth/apple/nonce", tok2, map[string]any{"purpose": "link"}), 403, "account_banned")
	// …but can re-authenticate, delete itself and sign out.
	e.appleReauth(subA, tok2)
	e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", tok2, map[string]any{}), 200, "")
	// D5: a banned account's handle stays held for good.
	if e.count(`SELECT count(*) FROM handles WHERE handle = 'ana' AND account_id IS NULL AND held_until IS NULL AND NOT active`) != 1 {
		t.Fatal("a banned account's handle is not held for good")
	}
	e.clock.Advance(40 * 24 * time.Hour)
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM handles WHERE handle = 'ana'`) != 1 {
		t.Fatal("a banned account's handle was freed")
	}
}

// R1 to R5: re-authentication, linking and removing methods.
func TestReauthLinkRemove(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	acct := e.accountID(tok)
	pk := newPasskey()

	// R1: without a grant; with a stale one (5 min 1 s); with a fresh one;
	// one grant allows one action. The sign-in's own grant (auth §5.5) is
	// stale after 5 minutes too.
	e.clock.Advance(5*time.Minute + time.Second)
	e.want(e.passkeyRegisterBegin("link", tok, ""), 403, "reauth_required")
	e.appleReauth(subA, tok)
	e.clock.Advance(5*time.Minute + time.Second)
	e.want(e.passkeyRegisterBegin("link", tok, ""), 403, "reauth_required")
	e.appleReauth(subA, tok)
	begin := e.want(e.passkeyRegisterBegin("link", tok, ""), 200, "")
	if begin.str("user_id") == "" || len(begin.Body["exclude_credentials"].([]any)) != 0 {
		t.Fatalf("%v", begin.Body)
	}
	e.want(e.passkeyRegisterBegin("link", tok, ""), 403, "reauth_required")
	e.want(e.passkeyRegisterFinish(pk, begin, tok), 204, "")
	// Reauth with another account's Apple subject is refused.
	e.want(e.call("POST", "/v1/auth/apple", tok, e.appleBody("reauth", subB, tok, nil)), 401, "apple_token")
	e.want(e.passkeyRegisterBegin("link", tok, ""), 403, "reauth_required")

	// The linked passkey signs in to the same account, with the account's
	// user id.
	ptok, r := e.passkeySignIn(pk)
	e.want(r, 200, "")
	if e.accountID(ptok) != acct {
		t.Fatal("the linked passkey reached another account")
	}
	// R2: linking an Apple subject another account owns; a second Apple.
	otherTok, _ := e.appleSignIn(subB)
	e.passkeyReauth(pk, ptok)
	e.want(e.call("POST", "/v1/auth/apple", ptok, e.appleBody("link", subB, ptok, nil)), 409, "identity_in_use")
	e.passkeyReauth(pk, ptok)
	e.want(e.call("POST", "/v1/auth/apple", ptok, e.appleBody("link", "001234.unused99.0009", ptok, nil)), 409, "apple_already_linked")
	// A link nonce needs the grant.
	e.want(e.call("POST", "/v1/auth/apple/nonce", ptok, map[string]any{"purpose": "link"}), 403, "reauth_required")
	_ = otherTok

	// Removal: guarded; the removed/ object is written before the row
	// goes; a failing bucket rolls back with the grant unspent (R5).
	e.want(e.call("DELETE", "/v1/auth/methods/apple", ptok, nil), 403, "reauth_required")
	e.passkeyReauth(pk, ptok)
	e.bucket.Fail = func(op, key string) error { return errors.New("down") }
	e.want(e.call("DELETE", "/v1/auth/methods/apple", ptok, nil), 503, "unavailable")
	e.bucket.Fail = nil
	if e.count(`SELECT count(*) FROM apple_identities WHERE account_id = $1`, acct) != 1 {
		t.Fatal("the method was removed without its list entry")
	}
	// The grant is unspent: the retry works with no new re-authentication.
	// The object is written while the row still exists.
	e.bucket.FailAfter = func(op, key string) error {
		if op == "put" && e.count(`SELECT count(*) FROM apple_identities WHERE account_id = $1`, acct) != 1 {
			t.Error("R5: the row was gone before the object was written")
		}
		return nil
	}
	e.want(e.call("DELETE", "/v1/auth/methods/apple", ptok, nil), 204, "")
	e.bucket.FailAfter = nil
	if !e.bucket.Has("removed/" + acct.String() + "/" + hex.EncodeToString(appleTag(subA)) + ".json") {
		t.Fatalf("no removed/ object: %v", e.bucket.CallLog())
	}
	// R3: the removed method's sessions are revoked, the remover's kept;
	// the refresh token is queued for revocation.
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")
	e.want(e.call("GET", "/v1/account", ptok, nil), 200, "")
	if e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1 AND state = 'due'`, subA) != 1 {
		t.Fatal("the removed Apple identity's token was not queued")
	}
	// The last method cannot be removed.
	e.passkeyReauth(pk, ptok)
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk.id), ptok, nil), 409, "last_method")
	// last_method rolled back, so the grant is unspent; an unknown passkey
	// is 404.
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b([]byte("nope")), ptok, nil), 404, "not_found")

	// R4: a re-authentication earned before a method removal by another
	// session cannot be spent (auth_version changed).
	pk2 := newPasskey()
	e.passkeyReauth(pk, ptok)
	begin = e.want(e.passkeyRegisterBegin("link", ptok, ""), 200, "")
	e.want(e.passkeyRegisterFinish(pk2, begin, ptok), 204, "")
	tok2, r := e.passkeySignIn(pk2)
	e.want(r, 200, "")
	e.passkeyReauth(pk, ptok)  // session ptok earns a grant
	e.passkeyReauth(pk2, tok2) // session tok2 earns one too
	e.resetLimits()
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk.id), tok2, nil), 204, "") // tok2 removes pk
	e.want(e.call("GET", "/v1/account", ptok, nil), 401, "session_invalid")             // pk's session went with it
	// A link begun before a removal cannot finish after it (R2).
	tok3, r := e.passkeySignIn(pk2)
	e.want(r, 200, "")
	e.passkeyReauth(pk2, tok3)
	begin = e.want(e.passkeyRegisterBegin("link", tok3, ""), 200, "")
	pk3 := newPasskey()
	e.passkeyReauth(pk2, tok2)
	begin2 := e.want(e.passkeyRegisterBegin("link", tok2, ""), 200, "")
	e.want(e.passkeyRegisterFinish(pk3, begin2, tok2), 204, "")
	e.passkeyReauth(pk2, tok2)
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk3.id), tok2, nil), 204, "")
	e.want(e.passkeyRegisterFinish(newPasskey(), begin, tok3), 403, "reauth_required")
}

// R3: two sessions removing the two remaining methods at once.
func TestRemoveLastTwoMethodsRace(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	for round := 0; round < 3; round++ {
		sub := subA + string(rune('a'+round))
		tok, _ := e.appleSignIn(sub)
		pk := newPasskey()
		e.appleReauth(sub, tok)
		begin := e.want(e.passkeyRegisterBegin("link", tok, ""), 200, "")
		e.want(e.passkeyRegisterFinish(pk, begin, tok), 204, "")
		ptok, r := e.passkeySignIn(pk)
		e.want(r, 200, "")
		e.appleReauth(sub, tok)
		e.passkeyReauth(pk, ptok)
		var wg sync.WaitGroup
		var r1, r2 resp
		wg.Add(2)
		go func() { defer wg.Done(); r1 = e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk.id), tok, nil) }()
		go func() { defer wg.Done(); r2 = e.call("DELETE", "/v1/auth/methods/apple", ptok, nil) }()
		wg.Wait()
		ok := 0
		for _, r := range []resp{r1, r2} {
			switch {
			case r.Status == 204:
				ok++
			case r.code() != "last_method" && r.code() != "session_invalid" && r.code() != "reauth_required":
				t.Fatalf("%d %q", r.Status, r.code())
			}
		}
		acct := e.count(`SELECT (SELECT count(*) FROM apple_identities a JOIN accounts c ON c.id = a.account_id WHERE a.sub = $1) +
			(SELECT count(*) FROM passkeys WHERE credential_id = $2)`, sub, pk.id)
		if ok != 1 || acct != 1 {
			t.Fatalf("round %d: %d removals succeeded, %d methods left", round, ok, acct)
		}
	}
}

// Dev sign-in (auth/dev.go): dev environment and secret only.
func TestDevAuth(t *testing.T) {
	e := newEnv(t)
	secret := e.secret(strings.Repeat("s", 40))
	body := map[string]any{"secret": secret, "name": "ana_1"}
	// prod, even with the secret in the config value: no route.
	e.want(e.call("POST", "/v1/auth/dev", "", body), 404, "not_found")
	// dev without a secret: no route.
	e.restart(func(c *config.Config) { c.Env = "dev" })
	e.want(e.call("POST", "/v1/auth/dev", "", body), 404, "not_found")
	e.restart(func(c *config.Config) { c.Env = "dev"; c.DevAuthSecret = secret })
	// A wrong secret answers like a server without the route.
	e.want(e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": strings.Repeat("x", 40), "name": "ana_1"}), 404, "not_found")
	e.want(e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "Ana!"}), 400, "bad_request")
	// The gate is on: the secret stands in for the invite.
	e.gateOn()
	r := e.call("POST", "/v1/auth/dev", "", body)
	if r.Status != 201 || r.Body["created"] != true || r.str("account", "state") != "pending_handle" {
		t.Fatalf("create: %d %v", r.Status, r.Body)
	}
	token := e.secret(r.str("session_token"))
	e.setHandle(token, "anatester")
	first := e.accountID(token)
	// The same name signs in to the same account.
	r = e.call("POST", "/v1/auth/dev", "", body)
	if r.Status != 200 || r.Body["created"] != false {
		t.Fatalf("sign in: %d %v", r.Status, r.Body)
	}
	if got := e.accountID(e.secret(r.str("session_token"))); got != first {
		t.Fatalf("second sign-in reached %v, want %v", got, first)
	}
	// A sign-in to an existing account counts as re-authenticated, once; the
	// session that made the account does not once its sign-in grant is stale.
	again := e.secret(r.str("session_token"))
	e.clock.Advance(5*time.Minute + time.Second)
	e.want(e.call("POST", "/v1/auth/apple/nonce", token, map[string]any{"purpose": "link"}), 403, "reauth_required")
	if r := e.call("POST", "/v1/account/delete", again, map[string]any{}); r.Status == 403 {
		t.Fatalf("delete after a dev sign-in: %d %v", r.Status, r.Body)
	}
	// A dev-only account deletes from any of its sessions, the one that made
	// it included, long after the sign-in: the secret was the proof.
	r = e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "cai_1"})
	made := e.secret(r.str("session_token"))
	e.setHandle(made, "caitester")
	if r := e.call("POST", "/v1/account/delete", made, map[string]any{}); r.Status != 200 {
		t.Fatalf("delete from the creating session: %d %v", r.Status, r.Body)
	}
	// Another name is another account.
	r = e.call("POST", "/v1/auth/dev", "", map[string]any{"secret": secret, "name": "ben_1"})
	if r.Status != 201 || e.accountID(e.secret(r.str("session_token"))) == first {
		t.Fatalf("second account: %d %v", r.Status, r.Body)
	}
}

// App Review audit A6 (guideline 1.2): handles are public, so the Site
// Comments word list refuses them by the same whole-word rule. The check and
// the set answer as for a reserved handle, which the app shows as
// unavailable; a handle that only contains an entry inside a word is fine.
func TestHandleWordList(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	e.restart(func(c *config.Config) {
		c.BlockedWords = wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"frobnitz", "zqxv token"}}
	})
	a, _ := e.appleSignIn(subA)
	e.bind(a)
	check := func(h string) (string, string) {
		r := e.want(e.call("POST", "/v1/account/handle/check", a, map[string]any{"handle": h}), 200, "")
		return r.str("status"), r.str("reason")
	}
	for i, h := range []string{"frobnitz", "frobnitz123", "zqxv_token", "Frobnitz", "the.frobnitz", "frobnitz_fan", "frobnitzes",
		"zqxvtoken", "f.r.o.b.n.i.t.z"} {
		if st, reason := check(h); st != "unavailable" || reason != "reserved" {
			t.Errorf("check %s: %s %s", h, st, reason)
		}
		if i < 3 { // the set's limit is 10 an hour
			e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": h}), 409, "handle_reserved")
		}
	}
	for _, h := range []string{"frobnitzer", "afrobnitz", "zqxv", "token_ana"} {
		if st, _ := check(h); st != "available" {
			t.Errorf("check %s: %s", h, st)
		}
	}
	e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "frobnitzer"}), 200, "")
	// A change is checked as the first handle is.
	e.clock.Advance(8 * 24 * time.Hour)
	e.want(e.call("PUT", "/v1/account/handle", a, map[string]any{"handle": "frobnitz_2"}), 409, "handle_reserved")
}
