package flowtest_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Use Another Device, the server's relay (docs/research/key-recovery-design.md
// §4.4, §4.5): the server keeps bytes it cannot open for 10 minutes, for the
// one session that registered them, answered once by a signed-in device of
// the same account.

func rnd(n int) []byte {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b
}

func b64u(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// enrollWith adds a device from an unbound token, as a joined phone does.
func (p *person) enrollWith(token string, joins bool) (*device, resp) {
	p.e.t.Helper()
	d := newDevice()
	d.token = token
	l := p.next([]*device{d})
	r := p.e.idem("POST", "/v1/devices", token, ids.NewV7(p.e.clock.Now()), map[string]any{
		"device_id": d.id, "list": p.sign(l), "prekeys": p.prekeys(d, l.Version, p.e.clock.Now(), 5), "joins": joins})
	if r.Status == 200 {
		p.accept(l)
	}
	return d, r
}

type joinCode struct {
	id, commit []byte
}

func (e *env) startJoin(token string, want int, code string) (joinCode, resp) {
	e.t.Helper()
	j := joinCode{id: rnd(16), commit: rnd(32)}
	r := e.want(e.call("POST", "/v1/account/joins", token, map[string]any{"join_id": b64u(j.id), "kind": 1, "commit": b64u(j.commit)}), want, code)
	return j, r
}

func (e *env) answerJoin(token string, j joinCode, want int, code string) resp {
	e.t.Helper()
	return e.want(e.call("PUT", "/v1/account/joins/"+b64u(j.id), token, map[string]any{"enc": b64u(rnd(32)), "blob": b64u(rnd(88))}), want, code)
}

func (e *env) joinBlob(token string) resp {
	e.t.Helper()
	return e.call("GET", "/v1/account/joins/mine/blob", token, nil)
}

func (e *env) canJoin(token string) string {
	e.t.Helper()
	return e.want(e.call("GET", "/v1/account/joins/status", token, nil), 200, "").str("can_join")
}

func TestJoinRelayHappyPathAndReplay(t *testing.T) {
	e := newDeviceEnv(t)
	ana, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")

	// A device that never said it can scan: "update"; once it says so: "ready".
	if got := e.canJoin(tok); got != "update" {
		t.Fatalf("can_join %q, want update", got)
	}
	e.want(e.call("PUT", "/v1/devices/me/joins", d1.token, nil), 204, "")
	if got := e.canJoin(tok); got != "ready" {
		t.Fatalf("can_join %q, want ready", got)
	}

	s1 := e.open(d1.token, 0, false)
	s1.want("meta")
	j, r := e.startJoin(tok, 201, "")
	if r.Body["expires_in_s"] != float64(600) {
		t.Fatalf("expires_in_s %v", r.Body["expires_in_s"])
	}
	if ev := s1.want("join"); ev.json(t)["join_id"] != b64u(j.id) || ev.json(t)["expires_in_s"] != float64(600) {
		t.Fatalf("join event %v", ev.json(t))
	}
	// The old device sees it live and checks it.
	live := e.want(e.call("GET", "/v1/account/joins/live", d1.token, nil), 200, "")
	if n := len(live.Body["joins"].([]any)); n != 1 {
		t.Fatalf("%d live joins", n)
	}
	g := e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), d1.token, nil), 200, "")
	if g.str("commit") != b64u(j.commit) || g.Body["kind"] != float64(1) || g.Body["at_cap"] != false {
		t.Fatalf("join %v", g.Body)
	}
	// Nothing to read before the answer.
	e.want(e.joinBlob(tok), 204, "")
	e.answerJoin(d1.token, j, 204, "")
	if ev := s1.want("join_ended"); ev.json(t)["reason"] != "sent" {
		t.Fatalf("ended %v", ev.json(t))
	}
	// Answered once: a second answer is refused, and the join is no longer live.
	e.answerJoin(d1.token, j, 409, "join_used")
	if n := len(e.want(e.call("GET", "/v1/account/joins/live", d1.token, nil), 200, "").Body["joins"].([]any)); n != 0 {
		t.Fatalf("%d live joins after the answer", n)
	}
	// The new device reads it, and again (a lost answer).
	first := e.want(e.joinBlob(tok), 200, "")
	again := e.want(e.joinBlob(tok), 200, "")
	if first.str("blob") == "" || first.str("blob") != again.str("blob") || first.str("join_id") != b64u(j.id) {
		t.Fatalf("blob %v / %v", first.Body, again.Body)
	}
	// It enrolls: its joins end, and the old device hears they were used.
	_, r = ana.enrollWith(tok, true)
	e.want(r, 200, "")
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 0 {
		t.Fatalf("%d joins left after the enrollment", n)
	}
}

func TestJoinRefusesOtherAccountsAndBoundSessions(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	_, b1 := e.emailPerson("ben@example.com", "ben")
	tok := e.freshSignIn("ana@example.com")
	j, _ := e.startJoin(tok, 201, "")

	// A bound session cannot register a join.
	e.startJoin(d1.token, 403, "forbidden")
	// Another account sees nothing and can answer nothing.
	e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), b1.token, nil), 404, "not_found")
	e.answerJoin(b1.token, j, 404, "not_found")
	if n := len(e.want(e.call("GET", "/v1/account/joins/live", b1.token, nil), 200, "").Body["joins"].([]any)); n != 0 {
		t.Fatalf("another account sees %d joins", n)
	}
	// Another session of the same account reads no blob.
	e.answerJoin(d1.token, j, 204, "")
	other := e.freshSignIn("ana@example.com")
	e.want(e.joinBlob(other), 204, "")
	e.want(e.joinBlob(tok), 200, "")
	// Malformed ids and kinds.
	e.want(e.call("POST", "/v1/account/joins", tok, map[string]any{"join_id": b64u(rnd(8)), "kind": 1, "commit": b64u(rnd(32))}), 400, "malformed")
	e.want(e.call("POST", "/v1/account/joins", tok, map[string]any{"join_id": b64u(rnd(16)), "kind": 3, "commit": b64u(rnd(32))}), 400, "malformed")
	e.want(e.call("PUT", "/v1/account/joins/"+b64u(j.id), d1.token, map[string]any{"enc": b64u(rnd(31)), "blob": b64u(rnd(88))}), 400, "malformed")
}

func TestJoinTwoScannersOnlyOneAnswers(t *testing.T) {
	e := newDeviceEnv(t)
	ana, d1 := e.emailPerson("ana@example.com", "ana")
	d2, r := ana.enrollWith(e.freshSignIn("ana@example.com"), true)
	e.want(r, 200, "")
	tok := e.freshSignIn("ana@example.com")
	j, _ := e.startJoin(tok, 201, "")
	e.answerJoin(d1.token, j, 204, "")
	e.answerJoin(d2.token, j, 409, "join_used")
	// The blob is the first answer's.
	if n := e.count(`SELECT count(*) FROM device_joins WHERE blob IS NOT NULL`); n != 1 {
		t.Fatalf("%d answered joins", n)
	}
}

func TestJoinExpiresAfterTenMinutes(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	j, _ := e.startJoin(tok, 201, "")
	e.clock.Advance(9 * time.Minute)
	e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), d1.token, nil), 200, "")
	e.clock.Advance(time.Minute)
	e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), d1.token, nil), 404, "not_found")
	e.answerJoin(d1.token, j, 404, "not_found")
	// An answer just before expiry is unreadable after it.
	j2, _ := e.startJoin(tok, 201, "")
	e.clock.Advance(9*time.Minute + 59*time.Second)
	e.answerJoin(d1.token, j2, 204, "")
	e.want(e.joinBlob(tok), 200, "")
	e.clock.Advance(2 * time.Second)
	e.want(e.joinBlob(tok), 204, "")
	e.run("expire_joins")
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 0 {
		t.Fatalf("%d expired joins kept", n)
	}
}

func TestJoinSwapKeepsTheJustReplacedCode(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	a, _ := e.startJoin(tok, 201, "")
	e.clock.Advance(9*time.Minute + 30*time.Second)
	bJoin, _ := e.startJoin(tok, 201, "")
	// The code scanned just before the swap still lands.
	e.answerJoin(d1.token, a, 204, "")
	got := e.want(e.joinBlob(tok), 200, "")
	if got.str("join_id") != b64u(a.id) {
		t.Fatalf("read %v, want the replaced code's answer", got.str("join_id"))
	}
	// New codes drop the oldest unanswered one (at most two unanswered per session); the
	// answered one stays for its reader, however many renewals come after it (one whose
	// answer was lost included).
	count := func(id []byte) int {
		return e.count(`SELECT count(*) FROM device_joins WHERE join_id = $1`, id)
	}
	e.clock.Advance(time.Second)
	e.startJoin(tok, 201, "")
	if count(bJoin.id) != 1 {
		t.Fatal("a third code dropped the newer unanswered one")
	}
	e.clock.Advance(time.Second)
	e.startJoin(tok, 201, "")
	if count(bJoin.id) != 0 {
		t.Fatal("the oldest unanswered code survived")
	}
	if count(a.id) != 1 {
		t.Fatal("renewals took an answered code before it was read or expired")
	}
	if n := e.count(`SELECT count(*) FROM device_joins WHERE session_id = (SELECT session_id FROM device_joins WHERE join_id = $1) AND blob IS NULL`, a.id); n != 2 {
		t.Fatalf("%d unanswered joins for the session, want 2", n)
	}
	if got := e.want(e.joinBlob(tok), 200, ""); got.str("join_id") != b64u(a.id) {
		t.Fatalf("read %v, want the answered code's", got.str("join_id"))
	}
}

func TestJoinCancelEndsItAndTellsTheOthers(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	s1 := e.open(d1.token, 0, false)
	s1.want("meta")
	j, _ := e.startJoin(tok, 201, "")
	s1.want("join")
	e.want(e.call("DELETE", "/v1/account/joins/"+b64u(j.id)+"?reason=bogus", tok, nil), 400, "malformed")
	e.want(e.call("DELETE", "/v1/account/joins/"+b64u(j.id)+"?reason=cancelled", tok, nil), 204, "")
	if ev := s1.want("join_ended"); ev.json(t)["reason"] != "cancelled" {
		t.Fatalf("ended %v", ev.json(t))
	}
	e.answerJoin(d1.token, j, 404, "not_found")
}

// Signing out of the phone that shows a code ends the code: the other
// devices hear "cancelled" at once, and nobody can answer it.
func TestSignOutEndsTheSessionsCodes(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	s1 := e.open(d1.token, 0, false)
	s1.want("meta")
	j, _ := e.startJoin(tok, 201, "")
	s1.want("join")
	e.want(e.call("POST", "/v1/auth/sign-out", tok, nil), 204, "")
	if ev := s1.want("join_ended"); ev.json(t)["reason"] != "cancelled" {
		t.Fatalf("ended %v", ev.json(t))
	}
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 0 {
		t.Fatalf("%d joins outlived the sign-out", n)
	}
	e.answerJoin(d1.token, j, 404, "not_found")
}

func TestJoinsEndWithAStartFreshAndTheAccount(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	e.startJoin(tok, 201, "")
	_, r := ana.replaceKey(e.freshSignIn("ana@example.com"))
	e.want(r, 200, "")
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 0 {
		t.Fatalf("%d joins outlived the old key", n)
	}
}

func TestJoinStatusNoneAndReviewRefused(t *testing.T) {
	e := newDeviceEnv(t)
	rev, _ := e.emailPerson("review@example.com", "reviewer")
	e.exec(`UPDATE email_identities SET review = true WHERE account_id = $1`, rev.account)
	e.exec(`UPDATE devices SET supports_joins = true`)
	tok := e.freshSignIn("review@example.com")
	if got := e.canJoin(tok); got != "none" {
		t.Fatalf("review can_join %q", got)
	}
	e.startJoin(tok, 403, "join_unavailable")

	// Every device signed out: nothing can scan.
	ben, bd := e.emailPerson("ben@example.com", "ben")
	_ = ben
	e.want(e.call("POST", "/v1/auth/sign-out", bd.token, map[string]any{}), 204, "")
	if got := e.canJoin(e.freshSignIn("ben@example.com")); got != "none" {
		t.Fatalf("signed-out can_join %q", got)
	}
}

func TestJoinAtCapFollowsEnrollment(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	var last *device
	for i := 0; i < 4; i++ {
		d, r := ana.enrollWith(e.freshSignIn("ana@example.com"), true)
		e.want(r, 200, "")
		last = d
	}
	tok := e.freshSignIn("ana@example.com")
	j, _ := e.startJoin(tok, 201, "")
	g := e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), last.token, nil), 200, "")
	if g.Body["at_cap"] != true {
		t.Fatalf("five live devices: at_cap %v", g.Body["at_cap"])
	}
	// A device whose prekeys ran out is dormant: enrollment would evict it.
	e.exec(`UPDATE prekeys SET not_before = $2 WHERE device_id = (SELECT device_id FROM devices WHERE account_id = $1 ORDER BY added_in LIMIT 1)`,
		ana.account, e.clock.Now().Add(365*24*time.Hour).UnixMilli())
	g = e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), last.token, nil), 200, "")
	if g.Body["at_cap"] != false {
		t.Fatalf("one dormant device: at_cap %v", g.Body["at_cap"])
	}
}

func TestJoinRateLimits(t *testing.T) {
	e := newDeviceEnv(t)
	e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	e.limitsOn()
	for i := 0; i < 20; i++ {
		e.startJoin(tok, 201, "")
	}
	e.startJoin(tok, 429, "rate_limited")
	for i := 0; i < 40; i++ {
		e.want(e.joinBlob(tok), 204, "")
	}
	e.want(e.joinBlob(tok), 429, "rate_limited")
	e.clock.Advance(time.Minute)
	e.want(e.joinBlob(tok), 204, "")
}

func TestJoinNeedsALiveSignInAndADeviceInTheList(t *testing.T) {
	e := newDeviceEnv(t)
	ana, d1 := e.emailPerson("ana@example.com", "ana")
	d2, r := ana.enrollWith(e.freshSignIn("ana@example.com"), true)
	e.want(r, 200, "")
	// A device that enrolled with "joins" makes the account ready.
	tok := e.freshSignIn("ana@example.com")
	if got := e.canJoin(tok); got != "ready" {
		t.Fatalf("can_join %q after an enrollment with joins", got)
	}
	// A bound session neither reads a blob nor cancels.
	e.want(e.joinBlob(d1.token), 403, "forbidden")
	j, _ := e.startJoin(tok, 201, "")
	e.want(e.call("DELETE", "/v1/account/joins/"+b64u(j.id)+"?reason=cancelled", d1.token, nil), 403, "forbidden")

	// A device the list removed answers nothing.
	l := ana.next(nil, d2.id)
	e.want(e.call("PUT", "/v1/account/devices", d1.token, map[string]any{"list": ana.sign(l)}), 200, "")
	ana.accept(l)
	e.want(e.call("PUT", "/v1/account/joins/"+b64u(j.id), d2.token, map[string]any{"enc": b64u(rnd(32)), "blob": b64u(rnd(88))}), 401, "session_invalid")

	// The sign-in that registered it ends: the join is no longer shown or answered.
	e.want(e.call("POST", "/v1/auth/sign-out", tok, map[string]any{}), 204, "")
	if n := len(e.want(e.call("GET", "/v1/account/joins/live", d1.token, nil), 200, "").Body["joins"].([]any)); n != 0 {
		t.Fatalf("%d live joins for an ended sign-in", n)
	}
	e.want(e.call("GET", "/v1/account/joins/"+b64u(j.id), d1.token, nil), 404, "not_found")
	e.answerJoin(d1.token, j, 404, "not_found")
}

func TestJoinsGoWithTheAccount(t *testing.T) {
	e := newDeviceEnv(t)
	_, d1 := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	e.startJoin(tok, 201, "")
	e.clock.Advance(31 * time.Second)
	e.want(e.call("POST", "/v1/auth/email/start", d1.token, map[string]any{"purpose": "reauth"}), 204, "")
	e.want(e.call("POST", "/v1/auth/email/finish", d1.token, map[string]any{"purpose": "reauth", "code": e.lastCode("ana@example.com")}), 204, "")
	e.want(e.call("POST", "/v1/account/delete", d1.token, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 0 {
		t.Fatalf("%d joins outlived the account", n)
	}
}

func TestStartFreshReplayEmailsOnce(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	// The same request twice (a lost answer, retried with its key): one replacement, one email.
	_, newKey, _ := ed25519.GenerateKey(rand.Reader)
	d := newDevice()
	l := &protocol.DeviceList{Account: ana.account, AccountKey: pub32(newKey), Version: ana.list.Version + 1,
		PrevHash: protocol.ListHash(ana.list.Encode(), ana.listSig), IssuedAt: uint64(e.clock.Now().UnixMilli()),
		Devices: []protocol.Device{{ID: d.id, Key: pub32(d.key), AddedIn: ana.list.Version + 1}}}
	np := &person{e: e, account: ana.account, accountKey: newKey}
	body := map[string]any{"device_id": d.id, "account_key": b(newKey.Public().(ed25519.PublicKey)), "list": np.sign(l),
		"prekeys": np.prekeys(d, l.Version, e.clock.Now(), 5)}
	key := ids.NewV7(e.clock.Now())
	e.want(e.idem("POST", "/v1/account/identity/replace", tok, key, body), 200, "")
	e.want(e.idem("POST", "/v1/account/identity/replace", tok, key, body), 200, "")
	if n := e.count(`SELECT count(*) FROM start_fresh_mail`); n != 1 {
		t.Fatalf("%d notices for one Start Fresh", n)
	}
	if n := e.count(`SELECT count(*) FROM retired_account_keys WHERE account_id = $1`, ana.account); n != 1 {
		t.Fatalf("the replay counted %d replacements", n)
	}
}

// Registrations at once for one sign-in, and one racing its enrollment:
// never more than two live joins, and none outlives the enrollment.
func TestJoinRegistrationsAtOnce(t *testing.T) {
	e := newDeviceEnv(t)
	ana, _ := e.emailPerson("ana@example.com", "ana")
	tok := e.freshSignIn("ana@example.com")
	var wg sync.WaitGroup
	var ok atomic.Int32
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r := e.call("POST", "/v1/account/joins", tok, map[string]any{"join_id": b64u(rnd(16)), "kind": 1, "commit": b64u(rnd(32))})
			if r.Status == http.StatusCreated {
				ok.Add(1)
			}
		}()
	}
	wg.Wait()
	// Each registration is taken (a third deletes the oldest), and two stay live.
	if n := ok.Load(); n != 6 {
		t.Fatalf("%d of 6 registrations taken", n)
	}
	if n := e.count(`SELECT count(*) FROM device_joins`); n != 2 {
		t.Fatalf("%d live joins for one sign-in, want 2", n)
	}
	var enrolled resp
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 4; i++ {
			e.call("POST", "/v1/account/joins", tok, map[string]any{"join_id": b64u(rnd(16)), "kind": 1, "commit": b64u(rnd(32))})
		}
	}()
	go func() {
		defer wg.Done()
		_, enrolled = ana.enrollWith(tok, true)
	}()
	wg.Wait()
	// The enrollment took: its session is bound, so the check below covers its joins.
	if enrolled.Status != 200 {
		t.Fatalf("enrollment: %d", enrolled.Status)
	}
	if n := e.count(`SELECT count(*) FROM device_joins WHERE session_id IN (SELECT id FROM sessions WHERE device_id IS NOT NULL)`); n != 0 {
		t.Fatalf("%d joins outlived their enrollment", n)
	}
}
