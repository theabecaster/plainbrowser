package flowtest_test

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// openRequest opens a request push's sealed `h` as the device would: AES-256-GCM under
// HMAC-SHA256(push_secret, label("plain.pushreq.v1")), the nonce first, the label as data.
func openRequest(t *testing.T, secret []byte, sealed string) map[string]any {
	t.Helper()
	const label = "plain.pushreq.v1"
	m := hmac.New(sha256.New, secret)
	m.Write([]byte{byte(len(label))})
	m.Write([]byte(label))
	block, _ := aes.NewCipher(m.Sum(nil))
	gcm, _ := cipher.NewGCM(block)
	raw, err := enc.DecodeString(sealed)
	if err != nil || len(raw) < gcm.NonceSize() {
		t.Fatalf("sealed %q", sealed)
	}
	plain, err := gcm.Open(nil, raw[:gcm.NonceSize()], raw[gcm.NonceSize():], []byte(label))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	var out map[string]any
	if err := json.Unmarshal(plain, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

// Friend-request notifications (decisions.md, 2026-12-07; they alert since 2026-12-28): one push
// per request, with a message's level and sound, its payload names nobody in the clear, the request's message never pushes, and the pair never
// pushes again: not on a second message, a new generation or a group add.
func TestRequestPush(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	t1, s1 := e.registerPush(btok, 0xb0, false)
	t2, s2 := e.registerPush(b2.token, 0xb2, false)
	e.registerPush(atok, 0xa0, false)

	// Ana starts a DM with Ben: a request. Each of Ben's devices gets one push, none to Ana.
	c := e.dmChat(ana, ad, ben)
	got := e.pushes()
	if len(got) != 2 {
		t.Fatalf("%d pushes, want 2", len(got))
	}
	for _, p := range got {
		secret := map[string][]byte{t1: s1, t2: s2}[p.N.Token]
		if secret == nil {
			t.Fatalf("a push to %s", p.N.Token)
		}
		ref := devices.PushRef(secret, c.id)
		if p.N.Priority != 10 || p.N.CollapseID != "r."+ref || !p.N.Expiration.Equal(e.clock.Now().Add(7*24*time.Hour)) || p.N.PushType != "alert" {
			t.Fatalf("headers %+v", p.N)
		}
		// Active, with a message's sound. Its own category and one thread for every request.
		want := map[string]any{"alert": map[string]any{"body": "New friend request"}, "badge": float64(0), "category": "req",
			"interruption-level": "active", "mutable-content": float64(1), "sound": "default", "thread-id": "requests"}
		if a, b := mustJSON(p.aps), mustJSON(want); a != b {
			t.Fatalf("aps\n%s\n%s", a, b)
		}
		h, _ := p.p["h"].(string)
		if len(p.p) != 5 || p.p["k"] != "r" || p.p["r"] != ref || p.p["s"] != float64(0) || p.p["rs"] != float64(0) || h == "" {
			t.Fatalf("p %v", p.p)
		}
		// Who asks, for this device only.
		inside := openRequest(t, secret, h)
		if inside["a"] != ana.account.String() || inside["c"] != c.id.String() || inside["h"] != "ana" || len(inside) != 3 {
			t.Fatalf("sealed %v", inside)
		}
	}
	// The request's message never pushes, nor does anything else from the pair.
	c.say(ana, atok, protocol.NotifyNormal)
	e.noPush()
	e.want(e.call("DELETE", "/v1/conversations/"+c.id.String()+"/request", btok, map[string]any{"generation": 1}), 204, "")
	c.say(ana, atok, protocol.NotifyNormal) // generation 2, from a pair that pushed
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatal(s)
	}
	e.noPush()
	_, r = e.group(ad, ana, ben)
	e.want(r, 200, "")
	e.noPush()

	// A group add by someone not accepted pushes once, from the adder.
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	g, r := e.group(cd, cat, ben, ana)
	e.want(r, 200, "")
	got = e.pushes()
	if len(got) != 3 { // Ben's two devices, and Ana's one (Ana has not accepted Cat either)
		t.Fatalf("%d pushes, want 3", len(got))
	}
	for _, p := range got {
		if p.N.Token == t1 {
			if inside := openRequest(t, s1, p.p["h"].(string)); inside["a"] != cat.account.String() || inside["c"] != g.id.String() || inside["h"] != "cat" {
				t.Fatalf("sealed %v", inside)
			}
		}
	}
	// Accept: no retract push (no device registers filtering); a friend's add is no request.
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/accept", btok, nil), 204, "")
	e.noPush()
	e.friends(ben, cat)
	_, r = e.group(cd, cat, ben)
	e.want(r, 200, "")
	e.noPush()
}

// A DM request can also start with a message, in a DM that is there already (its member deleted the
// chat, or no longer counts the sender as accepted): it alerts as a new DM's does.
func TestRequestPushNewGenerationAlerts(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben) // no token yet: nothing is sent
	e.want(e.call("DELETE", "/v1/conversations/"+c.id.String()+"/request", btok, map[string]any{"generation": 1}), 204, "")
	e.exec(`DELETE FROM request_pushes`) // as for a DM made before request pushes
	e.registerPush(btok, 0xb0, false)
	c.say(ana, atok, protocol.NotifyNormal)
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatal(s)
	}
	p := e.onePush()
	if p.p["k"] != "r" || !p.sound() || p.aps["interruption-level"] != "active" {
		t.Fatalf("a new generation: %s", p.N.Payload)
	}
}

// A group add, not only a create: the added member who has not accepted the adder gets the push,
// from the adder; the members already there get none.
func TestRequestPushGroupAdd(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben)
	g, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	e.registerPush(btok, 0xb0, false)
	tok, secret := e.registerPush(ctok, 0xc0, false)
	body, _ := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpAdd, ActorAccount: ana.account,
		PredVersion: 1, PredHash: g.hash, Targets: []ids.ID{cat.account},
		Members: members(admin(ana.account), member(ben.account), member(cat.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, body), 200, "")
	p := e.onePush()
	if p.N.Token != tok || p.p["k"] != "r" || !p.sound() || p.aps["interruption-level"] != "active" {
		t.Fatalf("a group add: %+v %s", p.N, p.N.Payload)
	}
	if inside := openRequest(t, secret, p.p["h"].(string)); inside["a"] != ana.account.String() || inside["c"] != g.id.String() {
		t.Fatalf("sealed %v", inside)
	}
}

// As a message's (notifications spec §5): only the first attempt sounds. A retry may follow a push
// that was delivered, so it is passive and silent, in the same row. A job an older server queued
// says quiet, and stays so.
func TestRequestPushRetryIsSilent(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.registerPush(btok, 0xb0, false)
	e.push.SetRespond(func(i int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		if i == 1 {
			return apns.Result{}, errors.New("no answer")
		}
		return apns.Result{Status: 200}, nil
	})
	e.dm(ana, ad, ben)
	first := e.onePush()
	if !first.sound() || first.aps["interruption-level"] != "active" || first.N.Priority != 10 {
		t.Fatalf("the first attempt: %s", first.N.Payload)
	}
	e.clock.Advance(5 * time.Second)
	retry := e.onePush()
	if retry.sound() || retry.aps["interruption-level"] != "passive" || retry.N.Priority != 5 || retry.N.CollapseID != first.N.CollapseID {
		t.Fatalf("the retry: %+v %s", retry.N, retry.N.Payload)
	}
	cat, _, ctok := e.signUp("cat")
	e.dm(cat, cat.first(ctok), ben)
	e.exec(`UPDATE push_jobs SET quiet = true WHERE kind = 'r' AND done_at IS NULL`)
	if old := e.onePush(); old.sound() || old.aps["interruption-level"] != "passive" {
		t.Fatalf("a job queued quiet: %s", old.N.Payload)
	}
}

// The rules a request push is never sent past: a block either way (when the request starts and
// when the job is claimed), a report by the recipient, an answer before the push left, a banned
// sender, and the recipient's daily cap.
func TestRequestPushNever(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.registerPush(btok, 0xb0, false)
	type asker struct {
		p   *person
		d   *device
		tok string
	}
	n := 0
	next := func() asker {
		n++
		p, _, tok := e.signUp("asker" + itoa(int64(n)))
		return asker{p, p.first(tok), tok}
	}
	ask := func(a asker) ids.ID {
		t.Helper()
		id, _ := e.dm(a.p, a.d, ben)
		return id
	}

	// Ben blocked the asker, or the asker blocked Ben: nothing.
	a := next()
	e.want(e.call("PUT", "/v1/blocks/"+a.p.account.String(), btok, nil), 204, "")
	ask(a)
	e.noPush()
	a = next()
	e.want(e.call("PUT", "/v1/blocks/"+ben.account.String(), a.tok, nil), 204, "")
	ask(a)
	e.noPush()
	// A block after the job was queued, before it left: dropped.
	a = next()
	ask(a)
	e.want(e.call("PUT", "/v1/blocks/"+a.p.account.String(), btok, nil), 204, "")
	e.noPush()
	// A block the claim sees though nothing dropped the job (the worker's own recheck).
	a = next()
	ask(a)
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, a.p.account, ben.account, e.clock.Now())
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE kind = 'r' AND outcome = 'blocked'`); n != 1 {
		t.Fatalf("%d jobs dropped as blocked", n)
	}
	// Ben reported the asker before: nothing; reported after the job was queued: dropped.
	a = next()
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 1, '\x00', '\x00', $5, 1, $6)`, ben.account, ids.NewV4(), ids.NewV4(), ids.NewV4(), []ids.ID{a.p.account}, e.clock.Now())
	ask(a)
	e.noPush()
	a = next()
	ask(a)
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 1, '\x00', '\x00', $5, 1, $6)`, ben.account, ids.NewV4(), ids.NewV4(), ids.NewV4(), []ids.ID{a.p.account}, e.clock.Now())
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE kind = 'r' AND outcome = 'reported'`); n != 1 {
		t.Fatalf("%d jobs dropped as reported", n)
	}
	// Accepted (or deleted) before the push left: dropped.
	a = next()
	conv := ask(a)
	e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/accept", btok, nil), 204, "")
	e.noPush()
	// A banned sender's push does not leave.
	a = next()
	ask(a)
	e.exec(`UPDATE accounts SET banned_at = $2 WHERE id = $1`, a.p.account, e.clock.Now())
	e.noPush()

	// The daily cap: the pairs that pushed (or were dropped after) count; 10 a day.
	e.clock.Advance(25 * time.Hour)
	for i := 0; i < 10; i++ {
		ask(next())
	}
	if got := e.pushes(); len(got) != 10 {
		t.Fatalf("%d pushes, want 10", len(got))
	}
	ask(next())
	e.noPush()
	// A day later, the next new request pushes again.
	e.clock.Advance(24 * time.Hour)
	ask(next())
	e.onePush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE kind = 'r' AND outcome = 'sent'`); n != 11 {
		t.Fatalf("%d request pushes sent", n)
	}
}

// Review round (Codex): a report keeps the pair quiet after the report itself expires, and
// deleting an account that asked never frees its recipient's daily cap.
func TestRequestPushReportAndDeletion(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.registerPush(btok, 0xb0, false)

	// Ben reports Cat, a friend; later the report expires and they are no longer friends.
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	e.friends(cat, ben)
	c := e.dmChat(cat, cd, ben)
	e.pushes()
	now := e.clock.Now()
	text := []byte(`{"t":"text","text":"buy now"}`)
	h, sig := header(cat, cd, ben.account, c.id, now.Add(-time.Minute), text)
	e.want(e.call("POST", "/v1/reports", btok, reportBody(ben, bd, c.id, 2, "spam", []ids.ID{cat.account},
		[]map[string]any{item("chosen", h, text, sig)}, now)), 202, "")
	e.pushes() // nothing for Ben; the owner push has no token here
	e.exec(`DELETE FROM reports`)
	e.exec(`DELETE FROM accepted`)
	_, r := e.group(cd, cat, ben)
	e.want(r, 200, "")
	e.noPush()

	// Ten askers fill Ben's day; one deletes its account; the next asker still gets no push.
	var firstPK *passkey
	var firstTok string
	for i := 0; i < 10; i++ {
		p, pk, tok := e.signUp("asker" + itoa(int64(i)))
		d := p.first(tok)
		if i == 0 {
			firstPK, firstTok = pk, tok
		}
		e.dm(p, d, ben)
	}
	if got := e.pushes(); len(got) != 10 {
		t.Fatalf("%d pushes, want 10", len(got))
	}
	e.passkeyReauth(firstPK, firstTok)
	e.want(e.call("POST", "/v1/account/delete", firstTok, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM request_pushes WHERE recipient = $1 AND at > $2`, ben.account, e.clock.Now().Add(-24*time.Hour)); n != 10 {
		t.Fatalf("%d pushes counted in the day after a deletion", n)
	}
	if err := e.app.Devs.ExpireReports(context.Background()); err != nil {
		t.Fatal(err)
	}
	p, _, tok := e.signUp("asker10")
	e.dm(p, p.first(tok), ben)
	e.noPush()
	// A day later the deleted asker's row is swept, and the next asker pushes.
	e.clock.Advance(25 * time.Hour)
	if err := e.app.Devs.ExpireReports(context.Background()); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM request_pushes WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = sender)`); n != 0 {
		t.Fatalf("%d rows of a deleted sender left", n)
	}
	p, _, tok = e.signUp("asker11")
	e.dm(p, p.first(tok), ben)
	e.onePush()
}
