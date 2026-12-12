package flowtest_test

import (
	"context"
	"errors"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Owner always gets one more (owner, 2026-12-10; docs/messages-auth.md
// §7.8): after 3 Start Freshes in 24 hours, one more is allowed to a phone
// whose Messages the first Start Fresh of the run ended. Whoever made that
// first one, and every session that came later, cannot qualify.

// signInLater signs the address in again 20 minutes on, inside the
// address's 5 codes an hour.
func (e *env) signInLater(email string) string {
	e.t.Helper()
	e.clock.Advance(20 * time.Minute)
	return e.emailSignIn(email, 200)
}

// endedWithProof reads why token's session ended and whether the phone is
// told to keep it, with the account it belongs to.
func (e *env) endedWithProof(token string, account ids.ID) bool {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/queue", token, nil), 401, "session_invalid")
	if r.str("reason") != "device_replaced" {
		e.t.Fatalf("reason %q, want device_replaced", r.str("reason"))
	}
	proof, _ := r.Body["proof"].(bool)
	if proof && r.str("account") != account.String() {
		e.t.Fatalf("proof for account %q, want %s", r.str("account"), account)
	}
	// The proof says when its session ended: the phone orders its proofs by it.
	if ended, _ := r.Body["ended_ms"].(float64); proof && ended <= 0 {
		e.t.Fatalf("proof without ended_ms: %v", r.Body)
	}
	return proof
}

func TestTheOwnerGetsOneMoreStartFresh(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	// Someone with the inbox starts fresh three times.
	var taken []string
	for i := 0; i < 3; i++ {
		tok := e.signInLater("ana@example.com")
		_, r := ana.replaceKey(tok)
		e.want(r, 200, "")
		taken = append(taken, tok)
	}
	// The owner's phone, set up before the first of them, is told to keep its token.
	if !e.endedWithProof(owner.token, ana.account) {
		t.Fatal("the owner's phone was not told to keep its token")
	}
	// The intruder, with every token he ever held, gets the plain refusal.
	tok := e.signInLater("ana@example.com")
	_, none := ana.replaceKey(tok)
	e.want(none, 429, "rate_limited")
	_, wrong := ana.replaceKey(tok, taken...)
	e.want(wrong, 429, "rate_limited")
	if !reflect.DeepEqual(none.Body, wrong.Body) {
		t.Fatalf("a wrong proof is answered differently: %v, %v", wrong.Body, none.Body)
	}
	// The owner signs in again and starts fresh with the old phone's token.
	_, r := ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
	if n := e.count(`SELECT count(*) FROM retired_account_keys WHERE account_id = $1 AND extra`, ana.account); n != 1 {
		t.Fatalf("%d replacements marked as the one more, want 1", n)
	}
	// After it, nobody gets another today, the owner's token included.
	_, again := ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(again, 429, "rate_limited")
}

func TestTheOneMoreIsOnceInAnyDay(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	for i := 0; i < 3; i++ {
		_, r := ana.replaceKey(e.signInLater("ana@example.com"))
		e.want(r, 200, "")
	}
	_, r := ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
	// The first ages out: three in the window, one of them the one more.
	e.clock.Advance(22*time.Hour + 50*time.Minute)
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 429, "rate_limited")
	// It frees when the second of the run ages out, minutes later, not a day.
	wait, _ := r.Body["retry_after_s"].(float64)
	if wait < 1 || wait > 30*60 {
		t.Fatalf("retry_after_s %v, want under 30 minutes", wait)
	}
	e.clock.Advance(time.Duration(wait) * time.Second)
	_, r = ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
}

func TestTheIntruderWhoStartedTheRunCannotWin(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	// He signs in on two phones, then starts fresh on one: the other's sign-in ends
	// with the first Start Fresh, but it never had Messages set up.
	first := e.signInLater("ana@example.com")
	e.clock.Advance(31 * time.Second) // the resend wait; first's re-authentication still holds
	second := e.emailSignIn("ana@example.com", 200)
	_, r := ana.replaceKey(first)
	e.want(r, 200, "")
	if e.endedWithProof(second, ana.account) {
		t.Fatal("a sign-in without Messages was told to keep its token")
	}
	held := []string{first, second}
	for i := 0; i < 2; i++ {
		tok := e.signInLater("ana@example.com")
		_, r := ana.replaceKey(tok)
		e.want(r, 200, "")
		held = append(held, tok)
	}
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), held...)
	e.want(r, 429, "rate_limited")
	// The owner still can.
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
}

// Anchored to the run, not the 24 hours: once the first Start Fresh ages
// out, the owner's own one becomes the oldest in the window, and the
// intruder's phone it ended must not qualify.
func TestTheRunsFirstStartFreshStaysTheAnchor(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	// 1: the intruder; his phone is set up.
	intruder := e.signInLater("ana@example.com")
	_, r := ana.replaceKey(intruder)
	e.want(r, 200, "")
	// 2: the owner takes it back, which ends the intruder's phone.
	e.clock.Advance(time.Hour)
	_, r = ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	if e.endedWithProof(intruder, ana.account) {
		t.Fatal("a phone a later Start Fresh ended was told to keep its token")
	}
	// 3: the intruder again.
	e.clock.Advance(time.Hour)
	_, r = ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	// The first ages out; a fourth is free, inside the run (less than a day after the third),
	// and the second and third stay in the window for both tries below.
	e.clock.Advance(21*time.Hour + 30*time.Minute)
	_, r = ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	// Three in the window, the oldest the owner's.
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), intruder)
	e.want(r, 429, "rate_limited")
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
}

// A quiet day (exactly ResetRunGap, 24 hours) starts a new run: the new
// run's first Start Fresh becomes the anchor, so the earlier run's proof is
// refused while the new run's proof is accepted.
func TestAQuietDayStartsANewRun(t *testing.T) {
	e := newDeviceEnv(t)
	ana, firstOwner := e.emailPerson("ana@example.com", "ana")
	// Run 1: ends firstOwner and binds secondOwner.
	secondOwner := e.signInLater("ana@example.com")
	_, r := ana.replaceKey(secondOwner)
	e.want(r, 200, "")
	if !e.endedWithProof(firstOwner.token, ana.account) {
		t.Fatal("first run's owner was not told to keep its token")
	}
	// Exactly 24 hours later (ResetRunGap): Run 2 begins and ends secondOwner.
	e.clock.Advance(auth.ResetRunGap)
	_, r = ana.replaceKey(e.emailSignIn("ana@example.com", 200))
	e.want(r, 200, "")
	if !e.endedWithProof(secondOwner, ana.account) {
		t.Fatal("second run's owner was not told to keep its token")
	}
	// Fill the second 24-hour window (3 replacements in Run 2).
	for i := 0; i < 2; i++ {
		_, r = ana.replaceKey(e.signInLater("ana@example.com"))
		e.want(r, 200, "")
	}
	// At the limit: Run 1's proof is refused; Run 2's proof is accepted.
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), firstOwner.token)
	e.want(r, 429, "rate_limited")
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), secondOwner)
	e.want(r, 200, "")
}

func TestAnotherAccountsTokenProvesNothing(t *testing.T) {
	e := newDeviceEnv(t)
	bob, bobs := e.emailPerson("bob@example.com", "bob")
	ana, owner := e.emailPerson("ana@example.com", "ana")
	// Both accounts start fresh at the same instant: bob's ended session has the very time of
	// the first of ana's run.
	bobTok := e.signInLater("bob@example.com")
	anaTok := e.emailSignIn("ana@example.com", 200)
	_, r := bob.replaceKey(bobTok)
	e.want(r, 200, "")
	_, r = ana.replaceKey(anaTok)
	e.want(r, 200, "")
	if !e.endedWithProof(bobs.token, bob.account) {
		t.Fatal("bob's phone was not told to keep its token")
	}
	for i := 0; i < 2; i++ {
		_, r := ana.replaceKey(e.signInLater("ana@example.com"))
		e.want(r, 200, "")
	}
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), bobs.token)
	e.want(r, 429, "rate_limited")
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
}

func TestAProofUnderTheLimitIsIgnored(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	_, r := ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	// Under the limit, a list (a real proof, and one that is no token) changes nothing.
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token, "not a token")
	e.want(r, 200, "")
	if n := e.count(`SELECT count(*) FROM retired_account_keys WHERE account_id = $1 AND extra`, ana.account); n != 0 {
		t.Fatalf("%d replacements under the limit marked as the one more", n)
	}
	// So it is still there when the limit is reached.
	_, r = ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 200, "")
}

// A request the owner's phone made just before the run's first Start Fresh
// finds its session gone only under its transaction's locks: it still gets
// the reason, the proof and the account (auth §7.6, §7.8).
func TestARequestRacingTheFirstStartFreshStillGetsTheProof(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	ctx := context.Background()
	req := httptest.NewRequest("GET", "/v1/queue", nil)
	req.Header.Set("Authorization", "Bearer "+owner.token)
	sess, err := e.app.Auth.Authenticate(ctx, req, auth.NeedBound)
	if err != nil {
		t.Fatal(err)
	}
	// The Start Fresh commits while that request is on its way.
	_, r := ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	err = db.Tx(ctx, e.app.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		return auth.SessionStillLive(ctx, tx, sess, e.clock.Now())
	})
	var answer *httpx.Error
	if !errors.As(err, &answer) || answer.Code != "session_invalid" {
		t.Fatalf("recheck: %v, want session_invalid", err)
	}
	if answer.Details["reason"] != "device_replaced" || answer.Details["proof"] != true || answer.Details["account"] != ana.account.String() ||
		answer.Details["ended_ms"] != e.clock.Now().UnixMilli() {
		t.Fatalf("recheck details %v, want the reason, the proof, the account and when it ended", answer.Details)
	}
}

// A replacement retiring a key another account retired earlier still writes
// this account's row in retired_account_keys, so it counts in this account's
// run and daily limit (review round 23).
func TestAReplacementRetiringAKeyRetiredElsewhereStillCounts(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	pub := pub32(ana.accountKey)
	if e.count(`SELECT count(*) FROM account_identity WHERE account_id = $1 AND account_key = $2`, ana.account, pub[:]) != 1 {
		t.Fatal("setup: account_identity does not hold ana's key")
	}
	other := ids.NewV4()
	e.exec(`INSERT INTO retired_account_keys (account_key, account_id, retired_at) VALUES ($1, $2, $3)`,
		pub[:], other, e.clock.Now())
	before := e.count(`SELECT count(*) FROM retired_account_keys WHERE account_id = $1`, ana.account)
	_, r := ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	after := e.count(`SELECT count(*) FROM retired_account_keys WHERE account_id = $1`, ana.account)
	if after != before+1 {
		t.Fatalf("retired rows for ana = %d, want %d", after, before+1)
	}
	if !e.endedWithProof(owner.token, ana.account) {
		t.Fatal("ana's owner was not told to keep its token after the replacement")
	}
}

// A proof row older than auth.BoundLife that SweepEnded has not removed yet
// is neither reported as a proof by endedAnswer nor accepted by provesRunStart
// (review round 23).
func TestAProofPastBoundLifeIsIgnoredEvenBeforeSweep(t *testing.T) {
	e := newDeviceEnv(t)
	ana, owner := e.emailPerson("ana@example.com", "ana")
	_, r := ana.replaceKey(e.signInLater("ana@example.com"))
	e.want(r, 200, "")
	t1 := e.clock.Now()
	if !e.endedWithProof(owner.token, ana.account) {
		t.Fatal("setup: want proof before boundLife")
	}
	// Keep the same run alive every 23 hours past 90 days (94 * 23h = 2162h > 2160h)
	// without running SweepEnded, so t1 stays the run's first Start Fresh and the
	// ended_sessions row stays in the table.
	for i := 1; i <= 94; i++ {
		k := make([]byte, 32)
		k[0] = byte(i)
		k[1] = 0xEE
		e.exec(`INSERT INTO retired_account_keys (account_key, account_id, retired_at) VALUES ($1, $2, $3)`,
			k, ana.account, t1.Add(time.Duration(i)*23*time.Hour))
	}
	e.clock.Advance(94*23*time.Hour + time.Hour)
	if e.count(`SELECT count(*) FROM ended_sessions WHERE account_id = $1 AND bound AND ended_at = $2`, ana.account, t1) != 1 {
		t.Fatal("setup: unswept ended_sessions row missing")
	}
	// endedAnswer ignores the expired row even before SweepEnded runs.
	r = e.want(e.call("GET", "/v1/queue", owner.token, nil), 401, "session_invalid")
	if proof, _ := r.Body["proof"].(bool); proof {
		t.Fatalf("endedAnswer still reported proof past boundLife: %v", r.Body)
	}
	// Two more Start Freshes bring the last 24 hours to 3 (with row 94), still in the
	// same run anchored at t1; provesRunStart must refuse owner.token past boundLife.
	for i := 0; i < 2; i++ {
		_, r = ana.replaceKey(e.signInLater("ana@example.com"))
		e.want(r, 200, "")
	}
	_, r = ana.replaceKey(e.signInLater("ana@example.com"), owner.token)
	e.want(r, 429, "rate_limited")
}
