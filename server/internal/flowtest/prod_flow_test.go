package flowtest_test

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Operations 5.1 (review minor): the account_deleted rows leave the delete
// transaction for finish_deletes, which sets notified_at; a row left
// unnotified for an hour shows as "deletes".
func TestDeletionNotice(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.dmChat(ana, ad, ben)
	before := len(rowsOf(e.queue(btok, 0)))
	e.passkeyReauth(pk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if rows := rowsOf(e.queue(btok, 0)); len(rows) != before {
		t.Fatalf("the delete transaction wrote to ben's queue: %v", rows)
	}
	if e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND notified_at IS NULL`, ana.account) != 1 {
		t.Fatal("no unnotified deletion_list row")
	}
	ctx := context.Background()
	e.clock.Advance(61 * time.Minute)
	e.app.Health.Evaluate(ctx)
	if !slices.Contains(e.app.Health.Codes(), "deletes") {
		t.Fatalf("an hour unnotified: %v", e.app.Health.Codes())
	}
	e.run("finish_deletes")
	rows := rowsOf(e.queue(btok, 0))
	if len(rows) != before+1 || rows[len(rows)-1]["kind"] != "account_deleted" || rows[len(rows)-1]["account_id"] != ana.account.String() {
		t.Fatalf("after finish_deletes: %v", rows)
	}
	if e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND notified_at IS NOT NULL`, ana.account) != 1 {
		t.Fatal("notified_at not set")
	}
	e.run("finish_deletes")
	if n := len(rowsOf(e.queue(btok, 0))); n != before+1 {
		t.Fatalf("a second run notified again: %d rows", n)
	}
	e.app.Health.Evaluate(ctx)
	if slices.Contains(e.app.Health.Codes(), "deletes") {
		t.Fatal("deletes stayed after the fan-out")
	}
}

// M19: expire_history removes a conversation once every account that was
// ever in it is gone, then a deleted account's keys 90 days after its
// deletion unless a remaining commit is signed by it.
func TestExpireHistory(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ctx := context.Background()
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, cpk, ctok := e.signUp("cat")
	cat.first(ctok)
	c := e.dmChat(ana, ad, ben) // ana signs the create
	identity := func(p *person) int {
		return e.count(`SELECT count(*) FROM account_identity WHERE account_id = $1`, p.account) +
			e.count(`SELECT count(*) FROM device_lists WHERE account_id = $1`, p.account) +
			e.count(`SELECT count(*) FROM devices WHERE account_id = $1`, p.account)
	}
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	e.passkeyReauth(cpk, ctok)
	e.want(e.call("POST", "/v1/account/delete", ctok, map[string]any{}), 200, "")

	// Before 90 days: everything stays.
	e.run("expire_history")
	if identity(ana) != 3 || identity(cat) != 3 || e.count(`SELECT count(*) FROM conversations WHERE id = $1`, c.id) != 1 {
		t.Fatal("expire_history removed history before its time")
	}
	// After 90 days: cat signed nothing and goes; ana signed the DM's
	// create, which ben still holds, so she stays; so does the DM.
	e.clock.Advance(91 * 24 * time.Hour)
	e.run("expire_history")
	if identity(cat) != 0 {
		t.Fatalf("cat's history stayed: %d", identity(cat))
	}
	if identity(ana) != 3 || e.count(`SELECT count(*) FROM commits WHERE conversation_id = $1`, c.id) != 1 {
		t.Fatal("ana's history went while a commit she signed remains")
	}
	// Ben goes too: no account that was ever in the DM exists, so the DM
	// and its commits go, and then ana's keys with them. Ben's own stay
	// for his 90 days.
	if err := e.app.Auth.DeleteWithoutSession(ctx, ben.account, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	e.run("expire_history")
	for name, q := range map[string]string{
		"conversation": `SELECT count(*) FROM conversations WHERE id = $1`,
		"commits":      `SELECT count(*) FROM commits WHERE conversation_id = $1`,
		"members":      `SELECT count(*) FROM conversation_members WHERE conversation_id = $1`,
	} {
		if n := e.count(q, c.id); n != 0 {
			t.Errorf("%s: %d rows left", name, n)
		}
	}
	if identity(ana) != 0 {
		t.Fatalf("ana's history stayed after the DM went: %d", identity(ana))
	}
	if identity(ben) != 3 {
		t.Fatalf("ben's history went before its 90 days: %d", identity(ben))
	}
}

// M20: the cap counts accounts with a handle, and "accounts_cap" shows at
// 90 % of it.
func TestAccountsCapAlert(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	ctx := context.Background()
	active := func(n int) {
		e.exec(`INSERT INTO accounts (id, created_at, state, handle, webauthn_user_id)
			SELECT gen_random_uuid(), now(), 'active', 'h' || md5(random()::text), decode(md5(random()::text), 'hex') FROM generate_series(1, $1)`, n)
	}
	e.exec(`UPDATE settings SET max_accounts = 10`)
	active(8)
	e.app.Health.Evaluate(ctx)
	if slices.Contains(e.app.Health.Codes(), "accounts_cap") {
		t.Fatal("accounts_cap at 80 %")
	}
	// Sign-ups that stop before the handle hold no place: more of them
	// than the cap leaves still get in.
	for _, sub := range []string{subA, subB, subC} {
		e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", sub, "", nil)), 201, "")
	}
	active(1)
	e.app.Health.Evaluate(ctx)
	if !slices.Contains(e.app.Health.Codes(), "accounts_cap") {
		t.Fatalf("no accounts_cap at 90 %%: %v", e.app.Health.Codes())
	}
}

// N19: the service's 500 accounts a day count only accounts that get a
// handle, so sign-ups that stop at the handle step never close sign-up;
// "accounts_day" shows at 80 %; past the limit a new account is refused
// with signups_paused, and an account already made can still finish.
func TestDailyAccountsCountHandles(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	e.limitsOn()
	ctx := context.Background()
	day := e.clock.Now().UTC().Truncate(24 * time.Hour)
	e.exec(`INSERT INTO rate_limits (bucket, key, window_start, window_end, n) VALUES ('accounts_all', 'service', $1, $2, 398)`, day, day.Add(24*time.Hour))
	var pending []string
	for i := 0; i < 15; i++ {
		pending = append(pending, e.emailSignIn(fmt.Sprintf("p%d@example.com", i), 201))
	}
	e.app.Health.Evaluate(ctx)
	if slices.Contains(e.app.Health.Codes(), "accounts_day") {
		t.Fatalf("accounts_day before any handle: %v", e.app.Health.Codes())
	}
	for i := 0; i < 2; i++ {
		e.setHandle(pending[i], fmt.Sprintf("person%d", i))
	}
	e.app.Health.Evaluate(ctx)
	if !slices.Contains(e.app.Health.Codes(), "accounts_day") {
		t.Fatalf("no accounts_day at 80 %%: %v", e.app.Health.Codes())
	}
	e.exec(`UPDATE rate_limits SET n = 490 WHERE bucket = 'accounts_all' AND key = 'service'`)
	for i := 2; i < 12; i++ {
		e.setHandle(pending[i], fmt.Sprintf("person%d", i))
	}
	r := e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 429, "signups_paused")
	if r.Body["retry_after_s"] == nil {
		t.Fatalf("no retry_after_s: %v", r.Body)
	}
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "late@example.com"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "late@example.com", "code": e.lastCode("late@example.com")}), 429, "signups_paused")
	// Accounts made before the pause still finish, and existing accounts sign in.
	e.setHandle(pending[12], "person12")
	e.clock.Advance(31 * time.Second)
	e.emailSignIn("p0@example.com", 200)
	if n := e.count(`SELECT count(*) FROM accounts`); n != 15 {
		t.Fatalf("%d accounts", n)
	}
	// The next UTC day opens again.
	e.clock.Advance(24 * time.Hour)
	e.want(e.call("POST", "/v1/auth/apple", "", e.appleBody("sign_in", subA, "", nil)), 201, "")
}

// The "+tag" minor: a ban of an address covers its +tag and, on Gmail,
// its dotted forms.
func TestEmailBanCoversTags(t *testing.T) {
	e := newEnv(t)
	tok := e.emailSignIn("a.na@gmail.com", 201)
	e.setHandle(tok, "ana")
	acct := e.accountID(tok)
	e.mustOps("ban", acct.String(), "--rule", "3", "--reason", "account")
	for i, addr := range []string{"a.na+again@gmail.com", "ana@googlemail.com", "ANA+x@gmail.com"} {
		e.clock.Advance(31 * time.Second)
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": addr}), 204, "")
		r := e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": strings.ToLower(addr), "code": e.lastCode(strings.ToLower(addr))})
		if r.Status != 403 || r.code() != "account_banned" {
			t.Errorf("%d %s: %d %v", i, addr, r.Status, r.Body)
		}
	}
	// Another mailbox is not covered.
	e.clock.Advance(31 * time.Second)
	e.emailSignIn("bea+x@gmail.com", 201)
}

// M21: the 30-second wait counts nothing; a sign-in never replaces a
// Delete Account code; the per-address day cap; wrong codes from one
// source never lock the owner out.
func TestEmailAbuseLimits(t *testing.T) {
	e := newEnv(t)
	e.limitsOn()
	start := func(email string) resp {
		return e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": email})
	}
	// Starts inside the wait are refused and not counted.
	e.want(start("kai@example.com"), 204, "")
	for i := 0; i < 6; i++ {
		e.want(start("kai@example.com"), 429, "rate_limited")
	}
	e.clock.Advance(31 * time.Second)
	e.want(start("kai@example.com"), 204, "")
	// Nor do they use up the source's 20 starts an hour.
	for i := 0; i < 25; i++ {
		e.want(start("kai@example.com"), 429, "rate_limited")
	}
	e.clock.Advance(31 * time.Second)
	e.want(start("kai@example.com"), 204, "")

	// Purposes apart: leo's Delete Account code survives a stranger's
	// sign-in start for his address.
	tok := e.emailSignIn("leo@example.com", 201)
	e.setHandle(tok, "leo")
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", tok, map[string]any{"purpose": "reauth"}), 204, "")
	reauth := e.lastCode("leo@example.com")
	e.want(start("leo@example.com"), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", tok, map[string]any{"purpose": "reauth", "code": reauth}), 204, "")

	// Wrong codes from one source lock out that source only.
	victim := "mia@example.com"
	for round := 0; round < 3; round++ {
		e.clock.Advance(31 * time.Second)
		e.want(e.callFrom("198.51.100.7", "POST", "/v1/auth/email/start", "", map[string]any{"email": victim}), 204, "")
		code := e.lastCode(victim)
		wrong := "000000"
		if code == wrong {
			wrong = "111111"
		}
		for i := 0; i < 5; i++ {
			e.want(e.callFrom("198.51.100.7", "POST", "/v1/auth/email/finish", "", map[string]any{"email": victim, "code": wrong}), 401, "email_code_wrong")
		}
	}
	e.want(e.callFrom("198.51.100.7", "POST", "/v1/auth/email/finish", "", map[string]any{"email": victim, "code": "123456"}), 429, "rate_limited")
	e.clock.Advance(31 * time.Second)
	e.want(e.callFrom("203.0.113.9", "POST", "/v1/auth/email/start", "", map[string]any{"email": victim}), 204, "")
	e.want(e.callFrom("203.0.113.9", "POST", "/v1/auth/email/finish", "", map[string]any{"email": victim, "code": e.lastCode(victim)}), 201, "")

	// The day cap: 10 codes an address a day, 5 an hour.
	e.resetLimits()
	sent := 0
	for hour := 0; hour < 3; hour++ {
		for i := 0; i < 5; i++ {
			e.clock.Advance(31 * time.Second)
			if r := start("noa@example.com"); r.Status == 204 {
				sent++
			}
		}
		e.clock.Advance(time.Hour)
	}
	if sent != 10 {
		t.Fatalf("sent %d codes in a day, want 10", sent)
	}
}

// M21, N18: the service's daily send budget. New addresses may use it up
// to the re-check reserve; "email_budget" shows at 80 % of that part.
// Past it, a new address answers email_unavailable and nothing is sent,
// while a sign-in to an existing account ("Sign in again") and a Delete
// Account re-check still get their codes, up to the whole budget.
func TestEmailSendBudget(t *testing.T) {
	e := newEnv(t)
	e.restart(func(c *config.Config) { c.MailDailyBudget = 10 }) // 5 for new addresses, 5 kept for re-checks
	e.limitsOn()
	tok := e.emailSignIn("leo@example.com", 201)
	e.setHandle(tok, "leo")
	for i := 0; i < 3; i++ {
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": string(rune('a'+i)) + "@example.com"}), 204, "")
	}
	e.app.Health.Evaluate(context.Background())
	if !slices.Contains(e.app.Health.Codes(), "email_budget") {
		t.Fatalf("no email_budget at 80 %% of the new-address part: %v", e.app.Health.Codes())
	}
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "d@example.com"}), 204, "")
	sent := len(e.mail.Sent())
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "f@example.com"}), 503, "email_unavailable")
	if len(e.mail.Sent()) != sent || e.count(`SELECT count(*) FROM email_purpose_codes WHERE email = 'f@example.com'`) != 0 {
		t.Fatal("a send past the budget went out or left a code")
	}
	// The reserve: Sign in again and the Delete Account re-check.
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "leo@example.com"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/start", tok, map[string]any{"purpose": "reauth"}), 204, "")
	for i := 0; i < 3; i++ {
		e.clock.Advance(31 * time.Second)
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "leo@example.com"}), 204, "")
	}
	// The whole budget is used: re-checks stop too.
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", tok, map[string]any{"purpose": "reauth"}), 503, "email_unavailable")
	if n := len(e.mail.Sent()); n != 10 {
		t.Fatalf("%d emails sent, want the budget of 10", n)
	}
}

// N18: one source sends at most 5 codes an hour and 10 a day, to any
// addresses, even all at once; a start refused by a limit or the wait
// uses nothing up.
func TestEmailSourceCap(t *testing.T) {
	e := newEnv(t)
	e.limitsOn()
	const src = "198.51.100.20"
	start := func(email string) resp {
		return e.callFrom(src, "POST", "/v1/auth/email/start", "", map[string]any{"email": email})
	}
	var wg sync.WaitGroup
	var passed atomic.Int32
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if start(fmt.Sprintf("p%d@example.com", i)).Status == 204 {
				passed.Add(1)
			}
		}()
	}
	wg.Wait()
	if passed.Load() != 5 {
		t.Fatalf("%d starts passed at once, want the hour's 5", passed.Load())
	}
	sent := 5
	for hour := 1; hour < 4; hour++ {
		e.clock.Advance(time.Hour)
		for i := 0; i < 5; i++ {
			if start(fmt.Sprintf("h%d-%d@example.com", hour, i)).Status == 204 {
				sent++
			}
		}
	}
	if sent != 10 {
		t.Fatalf("one source sent %d codes in a day, want 10", sent)
	}
	if n := len(e.mail.Sent()); n != 10 {
		t.Fatalf("%d emails went out", n)
	}
	// Another source is not held back, and the service's count holds only
	// what was sent.
	e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "z@example.com"}), 204, "")
	if n := e.count(`SELECT n FROM rate_limits WHERE bucket = 'email_send_all'`); n != 11 {
		t.Fatalf("the service's count is %d, want 11", n)
	}
	// Through a provider outage, a source's failed sends still count: it
	// cannot drain the service's budget by retrying (Codex round).
	e.resetLimits()
	e.mail.SetFail(errors.New("provider down"))
	failed := 0
	for i := 0; i < 8; i++ {
		if start(fmt.Sprintf("f%d@example.com", i)).Status == 502 {
			failed++
		}
	}
	e.mail.SetFail(nil)
	if failed != 5 {
		t.Fatalf("%d failed sends from one source in an hour, want the hour's 5", failed)
	}
}

// The storage-budget minor: past the service's budget a reserve answers
// quota, and "storage" shows at 90 %.
func TestStorageBudget(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	e.restart(func(c *config.Config) { c.StorageBudgetBytes = 9_000 })
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	g, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	for i := 0; i < 2; i++ {
		r, _, _ := e.reserve(atok, newBlob(g.id, "image", 4096, byte(i)))
		e.want(r, 200, "")
	}
	r, _, _ = e.reserve(atok, newBlob(g.id, "image", 4096, 9))
	e.want(r, 429, "quota")
	e.app.Health.Evaluate(context.Background())
	if !slices.Contains(e.app.Health.Codes(), "storage") {
		t.Fatalf("no storage code: %v", e.app.Health.Codes())
	}
}

// Codex round: a group that removes a deleted account before
// finish_deletes runs still hears of the deletion.
func TestDeletionNoticeAfterRemoval(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, bpk, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	e.passkeyReauth(bpk, btok)
	e.want(e.call("POST", "/v1/account/delete", btok, map[string]any{}), 200, "")
	remove, _ := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpRemove, PredVersion: 1,
		PredHash: g.hash, ActorAccount: ana.account, Targets: []ids.ID{ben.account},
		Members: members(admin(ana.account), member(cat.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, remove), 200, "")
	e.run("finish_deletes")
	found := false
	for _, row := range rowsOf(e.queue(ctok, 0)) {
		if row["kind"] == "account_deleted" && row["account_id"] == ben.account.String() {
			found = true
		}
	}
	if !found {
		t.Fatal("cat never heard of ben's deletion")
	}
}

// plain-server accounts cap: read, set, refuse below the active count,
// refuse a non-number, and one ops_log row for the set.
func TestOpsAccountsCap(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	for i := 0; i < 2; i++ {
		e.setHandle(e.emailSignIn(fmt.Sprintf("cap%d@example.com", i), 201), fmt.Sprintf("capper%d", i))
	}
	e.exec(`UPDATE settings SET max_accounts = 200`)
	out := e.mustOps("accounts", "cap")
	if !strings.Contains(out, "max_accounts: 200") || !strings.Contains(out, "active accounts: 2") {
		t.Fatalf("read: %q", out)
	}
	if n := e.count(`SELECT count(*) FROM ops_log`); n != 0 {
		t.Fatalf("a read wrote %d log rows", n)
	}
	if out := e.mustOps("accounts", "cap", "5000"); !strings.Contains(out, "200 -> 5000") {
		t.Fatalf("set: %q", out)
	}
	if n := e.count(`SELECT max_accounts FROM settings`); n != 5000 {
		t.Fatalf("max_accounts %d", n)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE command = 'accounts cap' AND note = '200 -> 5000'`); n != 1 {
		t.Fatalf("%d log rows", n)
	}
	for _, bad := range []string{"abc", "0", "-3", "1000001", "2.5", "1"} {
		if _, err := e.ops("accounts", "cap", bad); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
	if n := e.count(`SELECT max_accounts FROM settings`); n != 5000 {
		t.Fatalf("max_accounts moved to %d", n)
	}
	if n := e.count(`SELECT count(*) FROM ops_log`); n != 1 {
		t.Fatalf("refusals wrote log rows: %d", n)
	}
	e.mustOps("accounts", "cap", "2")
}
