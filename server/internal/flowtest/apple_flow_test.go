package flowtest_test

import (
	"context"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apple"
)

const subA, subB, subC = "001234.aaaa1111bbbb.0001", "001234.cccc2222dddd.0002", "001234.eeee3333ffff.0003"

// A1: a valid token signs in; SignedIn has the spec's shape.
func TestAppleSignUpGateOff(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, r := e.appleSignIn(subA)
	if r.Status != 201 || r.Body["created"] != true || len(tok) != 43 {
		t.Fatalf("%d %v", r.Status, r.Body)
	}
	acct := r.Body["account"].(map[string]any)
	if acct["state"] != "pending_handle" || acct["handle"] != nil || acct["member_number"] != float64(1) ||
		acct["created_at"] != float64(t0.UnixMilli()) || len(acct["id"].(string)) != 36 {
		t.Fatalf("account %v", acct)
	}
	if r.Body["session_expires_at"] != float64(t0.Add(24*time.Hour).UnixMilli()) {
		t.Fatalf("unbound session expiry %v", r.Body["session_expires_at"])
	}
	if r.Header.Get("Cache-Control") != "no-store" {
		t.Fatal("no Cache-Control: no-store")
	}
	// The refresh token from the exchange is stored; no held row is left.
	if e.count(`SELECT count(*) FROM apple_identities WHERE sub = $1 AND refresh_token LIKE 'refresh-%'`, subA) != 1 ||
		e.count(`SELECT count(*) FROM apple_revocations`) != 0 {
		t.Fatal("refresh token not adopted")
	}
	// A second sign-in reaches the same account: 200, created false.
	tok2, r2 := e.appleSignIn(subA)
	if r2.Status != 200 || r2.Body["created"] != false || e.accountID(tok2) != e.accountID(tok) {
		t.Fatalf("%d %v", r2.Status, r2.Body)
	}
	// M20: an account without a handle holds no place under the cap.
	if e.count(`SELECT count(*) FROM accounts`) != 1 || e.count(`SELECT n FROM account_counter`) != 0 {
		t.Fatal("account count")
	}
	e.setHandle(tok, "ana")
	if e.count(`SELECT n FROM account_counter`) != 1 {
		t.Fatal("the first handle did not count the account")
	}
	e.setHandle(tok, "ana2")
	if e.count(`SELECT n FROM account_counter`) != 1 {
		t.Fatal("a handle change counted the account again")
	}
}

// A1: each check of §4.3 broken alone fails with its code, end to end.
func TestAppleTokenRefusals(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	now := t0.Unix()
	cases := []struct {
		name string
		over map[string]any
		code string
	}{
		{"issuer", map[string]any{"iss": "https://evil.example"}, "apple_token"},
		{"audience of the dev app (A3)", map[string]any{"aud": "dev.abrahamgonzalez.plainbrowser.dev"}, "apple_audience"},
		{"services id (A4)", map[string]any{"aud": "com.plainbrowser.signin"}, "apple_audience"},
		{"expired", map[string]any{"exp": now - 61}, "apple_expired"},
		{"iat 601 s old", map[string]any{"iat": now - 601}, "apple_expired"},
		{"iat 61 s ahead", map[string]any{"iat": now + 61}, "apple_expired"},
		{"nonce_supported false", map[string]any{"nonce_supported": false}, "apple_token"},
		{"nonce of another request", map[string]any{"nonce": strings.Repeat("ab", 32)}, "apple_nonce"},
		{"sub empty", map[string]any{"sub": ""}, "apple_token"},
	}
	for _, c := range cases {
		r := e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", c.over))
		if r.Status != 401 || r.code() != c.code {
			t.Errorf("%s: %d %q", c.name, r.Status, r.code())
		}
	}
	if e.count(`SELECT count(*) FROM accounts`) != 0 {
		t.Fatal("a refused token created an account")
	}
	// Malformed bodies are bad_request.
	for _, body := range []any{map[string]any{"purpose": "sign_in"}, map[string]any{"purpose": "nope", "nonce": "x", "identity_token": "y"},
		map[string]any{"purpose": 5, "identity_token": "x"}} {
		e.want(e.call("POST", "/v1/auth/apple", "", body), 400, "bad_request")
	}
	// Apple's keys unreachable: 503 apple_unavailable with Retry-After 30.
	e.clock.Advance(25 * time.Hour)
	e.signer.SetFetchErr(errors.New("down"))
	e.clock.Advance(72 * time.Hour)
	r := e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil))
	if r.Status != 503 || r.code() != "apple_unavailable" || r.Header.Get("Retry-After") != "30" {
		t.Fatalf("%d %q %q", r.Status, r.code(), r.Header.Get("Retry-After"))
	}
}

// A8: nonces are single use, purpose-bound, session-bound and expire.
func TestAppleNonces(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)

	// Used twice.
	body := e.appleBody("sign_in", subA, "", nil)
	e.want(e.call("POST", "/v1/auth/apple", "", body), 200, "")
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_nonce")

	// Spent by its first use even when the rest fails.
	body = e.appleBody("sign_in", subA, "", map[string]any{"iss": "x"})
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_token")
	body["identity_token"] = e.signer.Token(e.claims(subA, body["nonce"].(string), nil))
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_nonce")

	// A sign_in nonce presented for link, and for reauth.
	for _, purpose := range []string{"link", "reauth"} {
		body = e.appleBody("sign_in", subA, "", nil)
		body["purpose"] = purpose
		e.want(e.call("POST", "/v1/auth/apple", tok, body), 401, "apple_nonce")
	}
	// A reauth nonce with another session, and with none.
	tok2, _ := e.appleSignIn(subA)
	body = e.appleBody("reauth", subA, tok, nil)
	e.want(e.call("POST", "/v1/auth/apple", tok2, body), 401, "apple_nonce")
	body = e.appleBody("reauth", subA, tok, nil)
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_nonce")

	// Expired: at exactly 5 minutes the nonce is dead.
	body = e.appleBody("sign_in", subA, "", nil)
	e.clock.Advance(5 * time.Minute)
	body["identity_token"] = e.signer.Token(e.claims(subA, body["nonce"].(string), nil))
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_nonce")

	// reauth and link nonces need a session to be issued at all.
	e.want(e.call("POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "reauth"}), 401, "session_invalid")
	e.want(e.call("POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "other"}), 400, "bad_request")
	// A junk nonce.
	body = e.appleBody("sign_in", subA, "", nil)
	body["nonce"] = "short"
	e.want(e.call("POST", "/v1/auth/apple", "", body), 401, "apple_nonce")
}

// The gate-on Apple path: ticket, invite, one Apple sheet (I1).
// Open sign-up (decisions 2026-12-05): a fresh database has the gate off,
// so Sign in with Apple creates an account with no code and no ticket, and
// the account cap still answers invite_required.
func TestAppleSignUpOpenByDefault(t *testing.T) {
	e := newEnv(t)
	if e.count(`SELECT count(*) FROM settings WHERE NOT invite_gate`) != 1 {
		t.Fatal("the invite gate is on in a fresh database")
	}
	r := e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 201, "")
	if r.Body["created"] != true || r.Body["signup_ticket"] != nil {
		t.Fatalf("%v", r.Body)
	}
	if e.count(`SELECT count(*) FROM accounts WHERE invited_by IS NULL`) != 1 || e.count(`SELECT count(*) FROM signup_tickets`) != 0 {
		t.Fatal("an open sign-up did not make one uninvited account")
	}
	e.exec(`UPDATE settings SET max_accounts = 1`)
	// M20: the cap counts accounts with a handle; the first has none yet.
	tokB := e.secret(e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subB, "", nil)), 201, "").str("session_token"))
	e.setHandle(tokB, "bea")
	r = e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subC, "", nil)), 403, "invite_required")
	if r.Body["signup_ticket"] != nil || e.count(`SELECT count(*) FROM accounts`) != 2 {
		t.Fatal("a sign-up past the cap made an account or a ticket")
	}
}

func TestAppleSignUpWithInvite(t *testing.T) {
	e := newEnv(t)
	e.gateOn()
	code := e.invite()
	body := e.appleBody("sign_in", subA, "", nil)
	r := e.want(e.call("POST", "/v1/auth/apple", "", body), 403, "invite_required")
	ticket := r.str("signup_ticket")
	if len(ticket) != 43 {
		t.Fatalf("ticket %q", ticket)
	}
	// The code was not exchanged yet.
	if len(e.apple.ExchangedCodes()) != 0 {
		t.Fatal("the code was exchanged before the invite")
	}
	spaced := strings.ToLower(code[:4] + "-" + code[4:8] + " " + code[8:])
	r = e.want(e.call("POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": ticket, "invite_code": spaced}), 201, "")
	if r.Body["created"] != true || len(e.apple.ExchangedCodes()) != 1 {
		t.Fatalf("%v", r.Body)
	}
	if e.count(`SELECT count(*) FROM invites WHERE used_at IS NOT NULL AND used_by IS NOT NULL`) != 1 {
		t.Fatal("invite not consumed")
	}
	// The ticket is single use.
	e.want(e.call("POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": ticket, "invite_code": code}), 401, "apple_expired")
	// The invite is single use: another subject cannot redeem it.
	_, r = e.appleSignUp(subB, code)
	e.want(r, 403, "invite_invalid")
	if e.count(`SELECT count(*) FROM accounts`) != 1 {
		t.Fatal("a used invite made an account")
	}
	// allow_create false: an unknown sub is no_account, with no ticket.
	body = e.appleBody("sign_in", subB, "", nil)
	body["allow_create"] = false
	r = e.want(e.call("POST", "/v1/auth/apple", "", body), 404, "no_account")
	if r.Body["signup_ticket"] != nil || e.count(`SELECT count(*) FROM signup_tickets`) != 0 {
		t.Fatal("a ticket was issued with allow_create false")
	}
	// A ticket dies with the code's life: 4 minutes.
	r = e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subB, "", nil)), 403, "invite_required")
	e.clock.Advance(4 * time.Minute)
	e.want(e.call("POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": r.str("signup_ticket"), "invite_code": e.invite()}), 401, "apple_expired")
}

// A7: the code exchange.
func TestAppleExchange(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	// Failure blocks creation…
	e.apple.SetExchangeErr(errors.New("apple down"))
	r := e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil))
	e.want(r, 503, "apple_unavailable")
	if e.count(`SELECT count(*) FROM accounts`) != 0 {
		t.Fatal("an account was created without a refresh token")
	}
	e.apple.SetExchangeErr(nil)
	tok, _ := e.appleSignIn(subA)
	var first string
	_ = e.app.Pool.QueryRow(context.Background(), `SELECT refresh_token FROM apple_identities WHERE sub = $1`, subA).Scan(&first)
	// …but not a plain sign-in, which keeps the stored token.
	e.apple.SetExchangeErr(errors.New("apple down"))
	e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 200, "")
	var kept string
	_ = e.app.Pool.QueryRow(context.Background(), `SELECT refresh_token FROM apple_identities WHERE sub = $1`, subA).Scan(&kept)
	if kept != first {
		t.Fatal("a failed exchange changed the stored token")
	}
	// A successful sign-in replaces the stored token with the newest.
	e.apple.SetExchangeErr(nil)
	e.appleSignIn(subA)
	var newer string
	_ = e.app.Pool.QueryRow(context.Background(), `SELECT refresh_token FROM apple_identities WHERE sub = $1`, subA).Scan(&newer)
	if newer == first || e.count(`SELECT count(*) FROM apple_revocations`) != 0 {
		t.Fatalf("token not replaced, or a held row left: %q", newer)
	}
	// …and linking: the exchange must succeed.
	p, ptok, r := e.passkeySignUp("")
	e.want(r, 201, "")
	e.passkeyReauth(p, ptok)
	e.apple.SetExchangeErr(errors.New("apple down"))
	e.want(e.call("POST", "/v1/auth/apple", ptok, e.appleBody("link", subB, ptok, nil)), 503, "apple_unavailable")
	e.apple.SetExchangeErr(nil)

	// An exchange answer with another sub, aud or nonce, or an expired
	// id_token, is refused: creation fails and the token it returned is
	// tracked for revocation.
	for name, over := range map[string]map[string]any{
		"sub": {"sub": "someone.else"}, "aud": {"aud": "dev.abrahamgonzalez.plainbrowser.dev"},
		"nonce": {"nonce": strings.Repeat("0", 64)}, "expired": {"exp": t0.Unix() - 1000},
	} {
		body := e.appleBody("sign_in", subB, "", nil)
		e.apple.AddCode(body["authorization_code"].(string), e.claims(subB, body["nonce"].(string), over))
		if r := e.call("POST", "/v1/auth/apple", "", body); r.Status != 503 || r.code() != "apple_unavailable" {
			t.Errorf("%s: %d %q", name, r.Status, r.code())
		}
	}
	if e.count(`SELECT count(*) FROM apple_identities WHERE sub = $1`, subB) != 0 {
		t.Fatal("identity created from a refused exchange")
	}
	if e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1 AND state = 'held'`, subB) != 4 {
		t.Fatal("the refused exchanges' tokens are not tracked")
	}
	_ = tok
}

// A9: two concurrent first sign-ins with one sub make one account.
func TestAppleConcurrentFirstSignIn(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	const n = 6
	bodies := make([]map[string]any, n)
	for i := range bodies {
		bodies[i] = e.appleBody("sign_in", subA, "", nil)
	}
	var wg sync.WaitGroup
	out := make([]resp, n)
	for i := range bodies {
		wg.Add(1)
		go func() { defer wg.Done(); out[i] = e.call("POST", "/v1/auth/apple", "", bodies[i]) }()
	}
	wg.Wait()
	created := 0
	accounts := map[string]bool{}
	for _, r := range out {
		if r.Status != 200 && r.Status != 201 {
			t.Fatalf("%d %v", r.Status, r.Body)
		}
		if r.Status == 201 {
			created++
		}
		accounts[r.str("account", "id")] = true
	}
	if created != 1 || len(accounts) != 1 || e.count(`SELECT count(*) FROM accounts`) != 1 ||
		e.count(`SELECT count(*) FROM sessions`) != n {
		t.Fatalf("created %d, accounts %d", created, len(accounts))
	}
	// The newest refresh token is stored and no held row remains: the
	// older ones were dropped, not revoked.
	if e.count(`SELECT count(*) FROM apple_revocations`) != 0 {
		t.Fatal("held rows left behind")
	}
}

func notice(e *env, typ, sub, jti string, eventTime int64, asString bool) map[string]any {
	events := map[string]any{"type": typ, "sub": sub, "event_time": eventTime}
	var ev any = events
	if asString {
		ev = `{"type":"` + typ + `","sub":"` + sub + `","event_time":` + itoa(eventTime) + `}`
	}
	return map[string]any{"payload": e.signer.Token(map[string]any{
		"iss": apple.Issuer, "aud": prodAud, "iat": e.clock.Now().Unix(), "jti": jti, "events": ev})}
}

func itoa(n int64) string {
	b := []byte{}
	if n == 0 {
		return "0"
	}
	for n > 0 {
		b = append([]byte{byte('0' + n%10)}, b...)
		n /= 10
	}
	return string(b)
}

// A10, A14, R5: Apple's server notices.
func TestAppleNotices(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	device := e.bind(tok)
	post := func(body map[string]any) resp { return e.call("POST", "/v1/auth/apple/notifications", "", body) }

	// Unknown sub, ignored types: 200, nothing changes.
	e.want(post(notice(e, "consent-revoked", "unknown.sub.value", "j-unknown", t0.Unix(), false)), 200, "")
	e.want(post(notice(e, "email-disabled", subA, "j-email", t0.Unix()+10, false)), 200, "")
	e.want(post(notice(e, "something-new", subA, "j-new", t0.Unix()+10, false)), 200, "")
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")

	// A bad signature and an iat 61 s ahead: 400.
	bad := notice(e, "consent-revoked", subA, "j-bad", t0.Unix()+10, false)
	p := bad["payload"].(string)
	bad["payload"] = p[:len(p)-6] + "AAAAAA"
	e.want(post(bad), 400, "bad_request")
	ahead := map[string]any{"payload": e.signer.Token(map[string]any{"iss": apple.Issuer, "aud": prodAud,
		"iat": t0.Unix() + 61, "jti": "j-ahead", "events": map[string]any{"type": "consent-revoked", "sub": subA, "event_time": t0.Unix() + 10}})}
	e.want(post(ahead), 400, "bad_request")
	e.want(post(map[string]any{"payload": 5}), 400, "bad_request")

	// An event older than authorized_at is stale: ignored (A14).
	e.want(post(notice(e, "consent-revoked", subA, "j-stale", t0.Unix()-100, false)), 200, "")
	e.want(e.call("GET", "/v1/account", tok, nil), 200, "")

	// consent-revoked (events as a string, time in milliseconds): the
	// refresh token is deleted, Apple sessions revoked, the device ended.
	e.clock.Advance(time.Minute)
	fresh := notice(e, "consent-revoked", subA, "j-1", e.clock.Now().UnixMilli(), true)
	e.want(post(fresh), 200, "")
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")
	if e.count(`SELECT count(*) FROM apple_identities WHERE sub = $1 AND refresh_token IS NULL`, subA) != 1 {
		t.Fatal("refresh token kept after consent-revoked")
	}
	if got := e.hooks.devicesSignedOut(); len(got) != 1 || got[0] != device {
		t.Fatalf("S4: device not signed out: %v", got)
	}
	// The user signs in again and reaches the same account; the replayed
	// and the delayed notices do nothing (A14).
	e.clock.Advance(time.Minute)
	tok2, r := e.appleSignIn(subA)
	if r.Status != 200 {
		t.Fatalf("%d", r.Status)
	}
	e.want(post(fresh), 200, "")
	e.want(post(notice(e, "consent-revoked", subA, "j-late", e.clock.Now().Unix()-30, false)), 200, "")
	e.want(e.call("GET", "/v1/account", tok2, nil), 200, "")

	// account-delete on an account with a passkey too: the Apple identity
	// goes (its removed/ object first), Apple sessions go, the account
	// stays.
	pk := newPasskey()
	e.appleReauth(subA, tok2)
	begin := e.want(e.passkeyRegisterBegin("link", tok2, ""), 200, "")
	e.want(e.passkeyRegisterFinish(pk, begin, tok2), 204, "")
	ptok, pr := e.passkeySignIn(pk)
	e.want(pr, 200, "")
	acct := e.accountID(ptok)
	e.clock.Advance(time.Minute)
	e.want(post(notice(e, "account-delete", subA, "j-del", e.clock.Now().Unix(), false)), 200, "")
	e.want(e.call("GET", "/v1/account", tok2, nil), 401, "session_invalid")
	e.want(e.call("GET", "/v1/account", ptok, nil), 200, "")
	e.mu.Lock()
	tagHex := hex.EncodeToString(appleTag(subA))
	e.mu.Unlock()
	if !e.bucket.Has("removed/" + acct.String() + "/" + tagHex + ".json") {
		t.Fatalf("R5: no removed/ object; calls %v", e.bucket.CallLog())
	}
	if e.count(`SELECT count(*) FROM apple_identities`) != 0 {
		t.Fatal("identity kept")
	}

	// account-deleted (the other spelling) on an Apple-only account
	// deletes the account, with its deleted/ object.
	tokB, _ := e.appleSignIn(subB)
	acctB := e.accountID(tokB)
	e.clock.Advance(time.Minute)
	// A failing bucket rolls the notice back; Apple's retry applies it.
	e.bucket.Fail = func(op, key string) error { return errors.New("bucket down") }
	del := notice(e, "account-deleted", subB, "j-del-b", e.clock.Now().Unix(), false)
	e.want(post(del), 503, "unavailable")
	e.want(e.call("GET", "/v1/account", tokB, nil), 200, "")
	e.bucket.Fail = nil
	e.want(post(del), 200, "")
	e.want(e.call("GET", "/v1/account", tokB, nil), 401, "session_invalid")
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acctB) != 0 || !e.bucket.Has("deleted/"+acctB.String()+".json") ||
		e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND token_hash IS NULL`, acctB) != 1 {
		t.Fatal("Apple-only account not deleted by account-deleted")
	}
}

func appleTag(sub string) []byte {
	return tagFor(tombstoneKey, "apple", []byte(sub))
}

// A12, A13: the revocation outbox.
func TestRevocationOutbox(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	e.appleReauth(subA, tok)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1 AND state = 'due'`, subA) != 1 {
		t.Fatal("Delete Account did not queue the refresh token")
	}
	// While the row is due, a sign-up with that sub answers apple_busy.
	e.apple.SetRevokeErr(errors.New("apple down"))
	e.run("apple_revocations")
	r := e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil))
	if r.Status != 503 || r.code() != "apple_busy" || r.Header.Get("Retry-After") != "60" || r.Body["retry_after_s"] != float64(60) {
		t.Fatalf("%d %v", r.Status, r.Body)
	}
	// The retry schedule: 1 min, 10 min, 1 h, 6 h, then every 24 h for 7
	// days, then dropped.
	due := func() time.Duration {
		var at time.Time
		if err := e.app.Pool.QueryRow(context.Background(), `SELECT due_at FROM apple_revocations WHERE sub = $1`, subA).Scan(&at); err != nil {
			t.Fatal(err)
		}
		return at.Sub(e.clock.Now())
	}
	// apple_busy moved due_at to now; run again to get on the schedule.
	e.run("apple_revocations")
	steps := []time.Duration{10 * time.Minute, time.Hour, 6 * time.Hour, 24 * time.Hour, 24 * time.Hour, 24 * time.Hour,
		24 * time.Hour, 24 * time.Hour, 24 * time.Hour, 24 * time.Hour}
	for i, want := range steps {
		if got := due(); got != want {
			t.Fatalf("step %d: next attempt in %v, want %v", i, got, want)
		}
		e.clock.Advance(want)
		e.run("apple_revocations")
	}
	if e.count(`SELECT count(*) FROM apple_revocations`) != 0 {
		t.Fatalf("not dropped after 7 days: next in %v", due())
	}
	if !strings.Contains(e.logs.String(), "apple_revoke_gave_up") {
		t.Fatal("giving up was not logged")
	}

	// invalid_grant counts as done (the fake's nil is HTTPClient's answer
	// for it); success deletes the row and frees the sub.
	e.apple.SetRevokeErr(nil)
	tok, _ = e.appleSignIn(subA)
	e.appleReauth(subA, tok)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	e.run("apple_revocations")
	if e.count(`SELECT count(*) FROM apple_revocations`) != 0 || len(e.apple.RevokedTokens()) != 1 {
		t.Fatalf("revoked %v", e.apple.RevokedTokens())
	}
	if _, r := e.appleSignIn(subA); r.Status != 201 {
		t.Fatalf("sign-up after the revocation finished: %d", r.Status)
	}

	// A held row left by a failed creation becomes due and is revoked.
	body := e.appleBody("sign_in", subB, "", nil)
	e.apple.AddCode(body["authorization_code"].(string), e.claims(subB, body["nonce"].(string), map[string]any{"sub": "other.sub"}))
	e.want(e.call("POST", "/v1/auth/apple", "", body), 503, "apple_unavailable")
	e.run("apple_revocations")
	if n := len(e.apple.RevokedTokens()); n != 1 {
		t.Fatalf("a held row was revoked before it was due: %d", n)
	}
	e.clock.Advance(10 * time.Minute)
	e.run("apple_revocations")
	if n := len(e.apple.RevokedTokens()); n != 2 || e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1`, subB) != 0 {
		t.Fatalf("held row not revoked when due: %d", n)
	}

	// A13: a due row for a sub with a live identity is dropped, not
	// revoked: revoking could end the live authorization.
	e.exec(`INSERT INTO apple_revocations (sub, client_id, token, state, due_at, created_at) VALUES ($1, $2, 'old-token', 'held', $3, $3)`,
		subA, prodAud, e.clock.Now().Add(-time.Minute))
	e.run("apple_revocations")
	if n := len(e.apple.RevokedTokens()); n != 2 || e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1`, subA) != 0 {
		t.Fatalf("a live identity's superseded token was revoked (%d)", n)
	}
}

// A13: an exchange and a revocation for one sub never overlap.
func TestAppleSubLockSerializes(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	e.exec(`INSERT INTO apple_revocations (sub, client_id, token, state, due_at, created_at) VALUES ($1, $2, 'orphan', 'held', $3, $3)`,
		subA, prodAud, t0.Add(time.Hour))
	var inFlight, overlap atomic.Int32
	enter := func() {
		if inFlight.Add(1) > 1 {
			overlap.Add(1)
		}
		time.Sleep(60 * time.Millisecond)
		inFlight.Add(-1)
	}
	e.apple.OnExchange = func(string, string) { enter() }
	e.apple.OnRevoke = func(string, string) { enter() }
	bodies := []map[string]any{e.appleBody("sign_in", subA, "", nil), e.appleBody("sign_in", subA, "", nil)}
	e.exec(`UPDATE apple_revocations SET due_at = $1`, t0.Add(-time.Second))
	var wg sync.WaitGroup
	for _, body := range bodies {
		wg.Add(1)
		go func() { defer wg.Done(); e.call("POST", "/v1/auth/apple", "", body) }()
	}
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); _ = e.app.Auth.RunRevocations(context.Background()) }()
	}
	wg.Wait()
	if overlap.Load() != 0 {
		t.Fatalf("%d overlapping Apple operations for one sub", overlap.Load())
	}
}
