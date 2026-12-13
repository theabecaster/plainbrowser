package flowtest_test

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/ids"
)

// D1, D6: Delete Account.
func TestDeleteAccount(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	e.setHandle(tok, "ana")
	acct := e.accountID(tok)
	pk := newPasskey()
	e.appleReauth(subA, tok)
	begin := e.want(e.passkeyRegisterBegin("link", tok, ""), 200, "")
	e.want(e.passkeyRegisterFinish(pk, begin, tok), 204, "")
	tok2, _ := e.passkeySignIn(pk)
	device := e.bind(tok2)
	_ = device
	// An invite it minted, an account it invited, a pending challenge.
	_, _, err := mint(e, &acct)
	if err != nil {
		t.Fatal(err)
	}
	e.exec(`INSERT INTO accounts (id, created_at, state, webauthn_user_id, invited_by) VALUES (gen_random_uuid(), now(), 'pending_handle', '\x01', $1)`, acct)
	e.passkeyBegin("reauth", tok)

	// Guarded: no grant, no deletion.
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 403, "reauth_required")
	// D6: a failing bucket rolls back with the grant unspent.
	e.appleReauth(subA, tok)
	e.bucket.Fail = func(op, key string) error { return errors.New("down") }
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 503, "unavailable")
	e.bucket.Fail = nil
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acct) != 1 {
		t.Fatal("deleted without its list entry")
	}
	// The object is written after the grant and before any delete.
	e.bucket.FailAfter = func(op, key string) error {
		if op == "put" && (e.count(`SELECT count(*) FROM passkeys WHERE account_id = $1`, acct) != 1 ||
			e.count(`SELECT count(*) FROM apple_identities WHERE account_id = $1`, acct) != 1) {
			t.Error("D6: rows were deleted before the object was written")
		}
		return nil
	}
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	e.bucket.FailAfter = nil

	// D1: every auth row is gone.
	for name, q := range map[string]string{
		"account":    `SELECT count(*) FROM accounts WHERE id = $1`,
		"identities": `SELECT count(*) FROM apple_identities WHERE account_id = $1`,
		"passkeys":   `SELECT count(*) FROM passkeys WHERE account_id = $1`,
		"sessions":   `SELECT count(*) FROM sessions WHERE account_id = $1`,
		"invites":    `SELECT count(*) FROM invites WHERE inviter = $1`,
		"invited_by": `SELECT count(*) FROM accounts WHERE invited_by = $1`,
	} {
		if n := e.count(q, acct); n != 0 {
			t.Errorf("%s: %d rows left", name, n)
		}
	}
	if e.count(`SELECT count(*) FROM auth_challenges WHERE session_id IS NOT NULL`) != 0 {
		t.Error("challenges of its sessions left")
	}
	if e.count(`SELECT count(*) FROM apple_revocations WHERE sub = $1 AND state = 'due'`, subA) != 1 {
		t.Error("revocation not queued")
	}
	if !e.bucket.Has("deleted/"+acct.String()+".json") || e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND token_hash IS NOT NULL AND notified_at IS NULL`, acct) != 1 {
		t.Error("deletion list entry missing")
	}
	if e.count(`SELECT count(*) FROM handles WHERE handle = 'ana' AND account_id IS NULL AND NOT active AND held_until = $1`, e.clock.Now().Add(30*24*time.Hour)) != 1 {
		t.Error("handle not held 30 days, unlinked")
	}
	if e.count(`SELECT n FROM account_counter`) != 0 {
		t.Error("the account counter did not drop")
	}
	e.hooks.mu.Lock()
	if len(e.hooks.deleted) != 1 || e.hooks.deleted[0] != acct {
		t.Errorf("DeleteAccountData not run: %v", e.hooks.deleted)
	}
	e.hooks.mu.Unlock()

	// D6: a repeat with the same dead token confirms; another dead token
	// (of the same deleted account, or a random one) is session_invalid.
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	e.want(e.call("POST", "/v1/account/delete", tok2, map[string]any{}), 401, "session_invalid")
	e.want(e.call("POST", "/v1/account/delete", b(make([]byte, 32)), map[string]any{}), 401, "session_invalid")
	e.want(e.call("GET", "/v1/account", tok, nil), 401, "session_invalid")

	// The same Apple subject is a new sign-up (after the revocation).
	e.run("apple_revocations")
	_, r := e.appleSignIn(subA)
	if r.Status != 201 || r.Body["account"].(map[string]any)["member_number"] == float64(1) {
		t.Fatalf("re-sign-up: %d %v", r.Status, r.Body)
	}
	// The deleted account's handle is freed at 30 days (H2).
	e.clock.Advance(30*24*time.Hour + time.Second)
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM handles WHERE handle = 'ana'`) != 0 {
		t.Error("handle not freed after 30 days")
	}
}

func mint(e *env, inviter *ids.ID) ([]byte, string, error) {
	id, code, err := auth.MintInvite(context.Background(), e.app.Pool, inviter, e.clock.Now())
	if err == nil && code != "" {
		e.secret(code)
	}
	return id, code, err
}

// D2: delete racing sign-ins and session use: no session survives.
func TestDeleteRacesSignIn(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	for round := 0; round < 3; round++ {
		pk, tok, r := e.passkeySignUp("")
		e.want(r, 201, "")
		acct := e.accountID(tok)
		e.passkeyReauth(pk, tok)
		var wg sync.WaitGroup
		var stop atomic.Bool
		for i := 0; i < 4; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				// A few sign-ins each: under the account's session cap, so
				// none of them evicts the session that deletes.
				for n := 0; !stop.Load(); n++ {
					if n < 2 {
						q := *pk
						e.passkeyFinish(&q, e.passkeyBegin("sign_in", ""), "", nil)
					}
					e.call("GET", "/v1/account", tok, nil)
				}
			}()
		}
		time.Sleep(20 * time.Millisecond)
		e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
		stop.Store(true)
		wg.Wait()
		if n := e.count(`SELECT count(*) FROM sessions WHERE account_id = $1`, acct); n != 0 {
			t.Fatalf("round %d: %d sessions survived the deletion", round, n)
		}
		if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acct)+e.count(`SELECT count(*) FROM passkeys WHERE account_id = $1`, acct) != 0 {
			t.Fatal("rows survived")
		}
	}
}

// D3: an account with zero methods deletes without re-authentication.
func TestDeleteWithoutMethods(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	acct := e.accountID(tok)
	e.exec(`DELETE FROM apple_identities WHERE account_id = $1`, acct)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM accounts`) != 0 {
		t.Fatal("not deleted")
	}
}

// D4: a pending_handle account is deleted after 30 days.
func TestPendingHandleExpiry(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	acct := e.accountID(tok)
	active, _ := e.appleSignIn(subB)
	e.setHandle(active, "ben")
	e.clock.Advance(30*24*time.Hour - time.Minute)
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM accounts`) != 2 {
		t.Fatal("deleted before 30 days")
	}
	e.clock.Advance(time.Minute)
	e.run("expire_auth")
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acct) != 0 || e.count(`SELECT count(*) FROM accounts`) != 1 {
		t.Fatal("pending_handle account not deleted at 30 days, or the active one was")
	}
	if !e.bucket.Has("deleted/"+acct.String()+".json") || e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND token_hash IS NULL`, acct) != 1 {
		t.Fatal("no deletion list entry")
	}
}

// Operations 5.1's reconcile, and D6's "also when the reconcile finished".
func TestReconcile(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)
	acct := e.accountID(tok)
	e.appleReauth(subA, tok)
	// The object lands; the commit does not (the answer is lost).
	e.bucket.FailAfter = func(op, key string) error { return errors.New("answer lost") }
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 503, "unavailable")
	e.bucket.FailAfter = nil
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acct) != 1 || !e.bucket.Has("deleted/"+acct.String()+".json") {
		t.Fatal("setup: the object should exist and the account too")
	}
	e.run("finish_deletes")
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acct) != 0 {
		t.Fatal("the reconcile did not finish the authorized deletion")
	}
	// The repeat with the same dead token confirms.
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")

	// removed/: an object whose method the account still has (the removal
	// rolled back after its write) is deleted; one whose method is gone
	// stays.
	tokB, _ := e.appleSignIn(subB)
	acctB := e.accountID(tokB)
	pk := newPasskey()
	e.appleReauth(subB, tokB)
	begin := e.want(e.passkeyRegisterBegin("link", tokB, ""), 200, "")
	e.want(e.passkeyRegisterFinish(pk, begin, tokB), 204, "")
	e.appleReauth(subB, tokB)
	e.bucket.FailAfter = func(op, key string) error { return errors.New("answer lost") }
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk.id), tokB, nil), 503, "unavailable")
	e.bucket.FailAfter = nil
	if n := len(list(e, "removed/")); n != 1 {
		t.Fatalf("setup: %d removed/ objects", n)
	}
	e.run("finish_deletes")
	if n := len(list(e, "removed/")); n != 0 {
		t.Fatal("a stale removed/ object was kept")
	}
	e.want(e.call("DELETE", "/v1/auth/methods/passkeys/"+b(pk.id), tokB, nil), 204, "")
	e.run("finish_deletes")
	if n := len(list(e, "removed/")); n != 1 || e.count(`SELECT count(*) FROM accounts WHERE id = $1`, acctB) != 1 {
		t.Fatal("a true removed/ object was deleted")
	}
}

func list(e *env, prefix string) []string {
	objs, _ := e.bucket.List(context.Background(), prefix)
	var out []string
	for _, o := range objs {
		out = append(out, o.Key)
	}
	return out
}

// I3: redemption at commit.
func TestInviteRedemptionAtCommit(t *testing.T) {
	e := newEnv(t)
	e.gateOn()
	inviterTok, r := e.appleSignUp(subA, e.invite())
	e.want(r, 201, "")
	inviter := e.accountID(inviterTok)
	fresh := func() string {
		_, code, err := mint(e, &inviter)
		if err != nil {
			t.Fatal(err)
		}
		return code
	}
	// Between begin and finish: the invite expires, is revoked, its
	// inviter is put on hold.
	for name, breakIt := range map[string]func(){
		"expired": func() { e.exec(`UPDATE invites SET expires_at = $1 WHERE used_at IS NULL`, e.clock.Now()) },
		"revoked": func() { e.exec(`UPDATE invites SET revoked_at = now() WHERE used_at IS NULL`) },
		"hold":    func() { e.exec(`UPDATE accounts SET invite_hold = true WHERE id = $1`, inviter) },
	} {
		begin := e.want(e.passkeyRegisterBegin("sign_up", "", fresh()), 200, "")
		breakIt()
		before := e.count(`SELECT coalesce(sum(n), 0) FROM rate_limits WHERE bucket LIKE 'invite_fail%'`)
		_ = before
		e.want(e.passkeyRegisterFinish(newPasskey(), begin, ""), 403, "invite_invalid")
		e.exec(`UPDATE accounts SET invite_hold = false WHERE id = $1`, inviter)
		if e.count(`SELECT count(*) FROM accounts`) != 1 || e.count(`SELECT count(*) FROM passkeys`) != 0 {
			t.Fatalf("%s: something was created", name)
		}
	}
	// The away switch: invite_required, at begin and at commit.
	begin := e.want(e.passkeyRegisterBegin("sign_up", "", fresh()), 200, "")
	e.exec(`UPDATE settings SET away_until = $1`, e.clock.Now().Add(time.Hour))
	e.want(e.passkeyRegisterFinish(newPasskey(), begin, ""), 403, "invite_required")
	e.want(e.passkeyRegisterBegin("sign_up", "", fresh()), 403, "invite_required")
	e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subB, "", nil)), 403, "invite_required")
	e.exec(`UPDATE settings SET away_until = NULL`)

	// An inviter's account records the linkage.
	_, tok, r := e.passkeySignUp(fresh())
	e.want(r, 201, "")
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND invited_by = $2`, e.accountID(tok), inviter) != 1 {
		t.Fatal("invited_by not recorded")
	}

	// Two first handles at max_accounts − 1 (M20: the cap counts accounts
	// with a handle): both count, under the counter's lock, and the cap
	// then closes sign-up. Activation itself is never refused, so nobody
	// is left without a handle half-way.
	e.setHandle(inviterTok, "inviter")
	e.setHandle(tok, "invited")
	e.exec(`UPDATE settings SET max_accounts = 3`)
	_, t1, r1 := e.passkeySignUp(fresh())
	_, t2, r2 := e.passkeySignUp(fresh())
	e.want(r1, 201, "")
	e.want(r2, 201, "")
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); e.setHandle(t1, "one") }()
	go func() { defer wg.Done(); e.setHandle(t2, "two") }()
	wg.Wait()
	if e.count(`SELECT count(*) FROM accounts`) != 4 || e.count(`SELECT n FROM account_counter`) != 4 {
		t.Fatalf("the counter lost a handle: %d", e.count(`SELECT n FROM account_counter`))
	}
	// At the cap, begin already answers invite_required.
	e.want(e.passkeyRegisterBegin("sign_up", "", fresh()), 403, "invite_required")
	// The loser's reservation was released: its code is free again.
	if e.count(`SELECT count(*) FROM invites WHERE reserved_challenge IS NOT NULL`) != 0 {
		t.Fatal("a spent challenge kept its reservation")
	}
}

// L1 and I3: limits at their number and one past; failures survive a
// rollback; retry_after_s; the 500-a-day delay.
func TestRateLimits(t *testing.T) {
	e := newEnv(t)
	e.limitsOn()
	e.gateOff()
	e.clock.Set(time.Date(2026, 12, 4, 12, 0, 10, 0, time.UTC))
	addr := "198.51.100.7"

	// Begin: 30 a minute per address.
	for i := 0; i < 30; i++ {
		e.want(e.callFrom(addr, "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 200, "")
	}
	r := e.want(e.callFrom(addr, "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 429, "rate_limited")
	if r.Body["retry_after_s"] != float64(50) || r.Header.Get("Retry-After") != "50" {
		t.Fatalf("retry_after_s %v", r.Body["retry_after_s"])
	}
	// Passkey begin shares the bucket; another address does not; IPv6 is
	// cut to its /64.
	e.want(e.callFrom(addr, "POST", "/v1/auth/passkey/sign-in/begin", "", map[string]any{"purpose": "sign_in"}), 429, "rate_limited")
	e.want(e.callFrom("198.51.100.8", "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 200, "")
	for i := 0; i < 30; i++ {
		e.callFrom("2001:db8:1:2::"+itoa(int64(i+1)), "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"})
	}
	e.want(e.callFrom("2001:db8:1:2:ffff::1", "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 429, "rate_limited")
	e.want(e.callFrom("2001:db8:1:3::1", "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 200, "")
	// The next clock minute is a new window.
	e.clock.Advance(50 * time.Second)
	e.want(e.callFrom(addr, "POST", "/v1/auth/apple/nonce", "", map[string]any{"purpose": "sign_in"}), 200, "")

	// Finish: 10 a minute per address.
	e.clock.Advance(time.Minute)
	for i := 0; i < 10; i++ {
		e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 401, "apple_expired")
	}
	e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 429, "rate_limited")
	// Failures only: 30 an hour per address, then no more attempts.
	for m := 0; m < 2; m++ {
		e.clock.Advance(time.Minute)
		for i := 0; i < 10; i++ {
			e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"})
		}
	}
	e.clock.Advance(time.Minute)
	e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 429, "rate_limited")

	// Passkey finish failures: 10 an hour per credential, from any address.
	pk, tok, r := e.passkeySignUp("")
	e.want(r, 201, "")
	for i := 0; i < 10; i++ {
		e.want(e.passkeyFinish(pk, e.passkeyBegin("sign_in", ""), "", func(m map[string]any) { m["signature"] = b(make([]byte, 70)) }), 401, "passkey_signature")
	}
	e.want(e.passkeyFinish(pk, e.passkeyBegin("sign_in", ""), "", nil), 429, "rate_limited")
	e.clock.Advance(time.Hour)
	e.want(e.passkeyFinish(pk, e.passkeyBegin("sign_in", ""), "", nil), 200, "")

	// Handle check: 30 a minute per account. Handle set: 10 an hour.
	for i := 0; i < 30; i++ {
		e.want(e.call("POST", "/v1/account/handle/check", tok, map[string]any{"handle": "ana"}), 200, "")
	}
	e.want(e.call("POST", "/v1/account/handle/check", tok, map[string]any{"handle": "ana"}), 429, "rate_limited")
	for i := 0; i < 10; i++ {
		e.want(e.call("PUT", "/v1/account/handle", tok, map[string]any{"handle": "ab"}), 409, "handle_invalid")
	}
	e.want(e.call("PUT", "/v1/account/handle", tok, map[string]any{"handle": "ana"}), 429, "rate_limited")

	// Delete: 3 a day per account, counting only attempts that got past the
	// re-check (N16). Refused or cancelled re-checks never lock it.
	for i := 0; i < 5; i++ {
		e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 403, "reauth_required")
	}
	// Attempts that passed the re-check and still failed count, once each.
	e.bucket.Fail = func(op, key string) error { return errors.New("down") }
	for i := 0; i < 3; i++ {
		e.passkeyReauth(pk, tok)
		e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 503, "unavailable")
	}
	e.bucket.Fail = nil
	e.passkeyReauth(pk, tok)
	r = e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 429, "rate_limited")
	// The real wait, to the end of the UTC day, for the app to show (N16).
	now := e.clock.Now().UTC()
	wait := now.Truncate(24 * time.Hour).Add(24 * time.Hour).Sub(now)
	if want := float64((wait + time.Second - 1) / time.Second); r.Body["retry_after_s"] != want {
		t.Fatalf("delete retry_after_s %v, want %v", r.Body["retry_after_s"], want)
	}
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, e.accountID(tok)) != 1 {
		t.Fatal("a limited delete deleted")
	}
	e.clock.Advance(time.Hour)
	for i := 0; i < 10; i++ {
		e.passkeyReauth(pk, tok)
	}
	e.want(e.passkeyFinish(pk, e.passkeyBegin("reauth", tok), tok, nil), 429, "rate_limited")

	// Accounts created: 5 a day per address.
	e.clock.Advance(24 * time.Hour)
	maker := "203.0.113.9"
	for i := 0; i < 5; i++ {
		e.clock.Advance(time.Minute) // stay under the per-minute limits
		q := newPasskey()
		begin := e.callFrom(maker, "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up"})
		e.want(begin, 200, "")
		q.userID, _ = enc.DecodeString(begin.str("user_id"))
		e.want(e.callFrom(maker, "POST", "/v1/auth/passkey/register/finish", "", map[string]any{
			"challenge_id": begin.str("challenge_id"), "credential_id": b(q.id),
			"client_data_json":   b(clientData("webauthn.create", begin.str("challenge"), prodOrigin)),
			"attestation_object": b(q.attestation(prodRP))}), 201, "")
	}
	e.clock.Advance(time.Minute)
	e.want(e.callFrom(maker, "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up"}), 429, "rate_limited")

	// Invite failures: 20 an hour per address, counted although the
	// request that failed wrote nothing else; then no more attempts.
	e.exec(`UPDATE settings SET invite_gate = true`)
	e.clock.Advance(24 * time.Hour)
	guesser := "203.0.113.50"
	for i := 0; i < 20; i++ {
		if i%10 == 0 {
			e.clock.Advance(time.Minute)
		}
		e.want(e.callFrom(guesser, "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up", "invite_code": "ABCD-EFGH-JK" + string("0123456789ABCDEFGHJK"[i]) + "0"}), 403, "invite_invalid")
	}
	e.clock.Advance(time.Minute)
	e.want(e.callFrom(guesser, "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up", "invite_code": e.invite()}), 429, "rate_limited")

	// After 500 failures in the day every redeem attempt is delayed 2 s.
	var slept atomic.Int64
	e.app.Auth.Sleep = func(_ context.Context, d time.Duration) { slept.Add(int64(d)) }
	e.want(e.callFrom("203.0.113.60", "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up", "invite_code": "ABCD-EFGH-JKM0"}), 403, "invite_invalid")
	if slept.Load() != 0 {
		t.Fatal("delayed before 500 failures")
	}
	e.exec(`UPDATE rate_limits SET n = 500 WHERE bucket = 'invite_fail_day'`)
	e.want(e.callFrom("203.0.113.61", "POST", "/v1/auth/passkey/register/begin", "", map[string]any{"purpose": "sign_up", "invite_code": "ABCD-EFGH-JKM0"}), 403, "invite_invalid")
	if time.Duration(slept.Load()) != 2*time.Second {
		t.Fatalf("delay %v", time.Duration(slept.Load()))
	}
}

// I3: 5 failed codes an hour per Apple subject.
func TestInviteFailuresPerSubject(t *testing.T) {
	e := newEnv(t)
	e.gateOn()
	e.limitsOn()
	for i := 0; i < 5; i++ {
		e.clock.Advance(time.Minute)
		_, r := e.appleSignUp(subA, "ABCD-EFGH-JKM0")
		e.want(r, 403, "invite_invalid")
	}
	e.clock.Advance(time.Minute)
	_, r := e.appleSignUp(subA, e.invite())
	e.want(r, 429, "rate_limited")
	// Another subject is not held back.
	_, r = e.appleSignUp(subB, e.invite())
	e.want(r, 201, "")
}

// Auth §11: a finish whose body cannot be decoded is a refused finish. It
// counts against the address's 30 failures an hour, on every finish
// endpoint, and after the 30th the address gets no more attempts.
func TestFinishBodyFailuresCount(t *testing.T) {
	e := newEnv(t)
	e.limitsOn()
	e.gateOff()
	e.clock.Set(time.Date(2026, 12, 4, 12, 0, 10, 0, time.UTC))
	addr := "198.51.100.9"
	paths := []string{"/v1/auth/apple", "/v1/auth/signup", "/v1/auth/passkey/sign-in/finish", "/v1/auth/passkey/register/finish"}
	bodies := []any{
		map[string]any{"signup_ticket": 7, "credential_id": 7, "identity_token": 7}, // a member of the wrong type
		map[string]any{"signup_ticket": "*", "credential_id": "*", "nonce": "*"},    // not base64url
	}
	n := 0
	for i := 0; n < 29; i++ {
		r := e.callFrom(addr, "POST", paths[i%len(paths)], "", bodies[i%len(bodies)])
		if r.Status == 400 {
			e.want(r, 400, "bad_request")
			n++
		}
	}
	// A ticket of the wrong length is the 30th.
	e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 31)), "invite_code": "x"}), 400, "bad_request")
	if got := e.count(`SELECT coalesce(sum(n), 0) FROM rate_limits WHERE bucket = 'auth_finish_fail'`); got != 30 {
		t.Fatalf("%d failures counted, want 30", got)
	}
	// No more attempts for the address, decodable or not, on any finish.
	for _, p := range paths {
		e.want(e.callFrom(addr, "POST", p, "", bodies[0]), 429, "rate_limited")
	}
	e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 429, "rate_limited")
	// Another address is untouched, and the hour ends it.
	e.want(e.callFrom("198.51.100.10", "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 401, "apple_expired")
	e.clock.Advance(time.Hour)
	e.want(e.callFrom(addr, "POST", "/v1/auth/signup", "", map[string]any{"signup_ticket": b(make([]byte, 32)), "invite_code": "x"}), 401, "apple_expired")
}
