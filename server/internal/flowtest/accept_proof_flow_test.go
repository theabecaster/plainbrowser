package flowtest_test

import (
	"crypto/ed25519"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// proofBody is POST …/accept's body with the device's statement
// (protocol §10A), after the edit.
func (c *chat) proofBody(d *device, requester, acceptor ids.ID, edit func(*protocol.Accept)) map[string]any {
	a := &protocol.Accept{Conversation: c.id, RequestHash: c.hash, Requester: requester, Acceptor: acceptor, Device: d.id,
		IssuedAt: uint64(c.e.clock.Now().UnixMilli())}
	if edit != nil {
		edit(a)
	}
	ap := a.Encode()
	return map[string]any{"proof": map[string]any{"ap": b(ap), "sig": b(ed25519.Sign(d.key, ap))}}
}

func proofOf(m map[string]any) (ap, sig string) {
	p, _ := m["proof"].(map[string]any)
	ap, _ = p["ap"].(string)
	sig, _ = p["sig"].(string)
	return ap, sig
}

// Wire §8 "Accept proofs": an accept with the device's statement is checked,
// stored, served with the conversation and sent with request_accepted.
func TestAcceptProof(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	bd := ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	path := "/v1/conversations/" + c.id.String()
	accepted := func() int {
		return e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'request_accepted'`, ana.account)
	}

	// Statements that are not this device's word on this request change nothing.
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	other := e.dmChat(ben, bd, cat)
	for name, body := range map[string]map[string]any{
		"another conversation":      other.proofBody(bd, ana.account, ben.account, nil),
		"another request":           c.proofBody(bd, ana.account, ben.account, func(a *protocol.Accept) { a.RequestHash[0] ^= 1 }),
		"reflected":                 c.proofBody(bd, ben.account, ana.account, nil),
		"another device":            c.proofBody(bd, ana.account, ben.account, func(a *protocol.Accept) { a.Device = b2.id }),
		"the requester named wrong": c.proofBody(bd, ids.NewV4(), ben.account, nil),
		"not a proof":               {"proof": map[string]any{"ap": b([]byte("x")), "sig": b(make([]byte, 64))}},
		"a short signature":         {"proof": map[string]any{"ap": c.proofBody(bd, ana.account, ben.account, nil)["proof"].(map[string]any)["ap"], "sig": b(make([]byte, 63))}},
	} {
		e.want(e.call("POST", path+"/accept", btok, body), 400, "malformed")
		if s := e.stateOf(btok, c.id); s != "request" || accepted() != 0 {
			t.Fatalf("%s: state %s, %d rows", name, s, accepted())
		}
	}
	wrongKey := c.proofBody(&device{id: bd.id, key: ad.key}, ana.account, ben.account, nil)
	e.want(e.call("POST", path+"/accept", btok, wrongKey), 400, "bad_signature")
	e.want(e.call("POST", path+"/accept", btok, c.proofBody(bd, ana.account, ben.account, func(a *protocol.Accept) { a.IssuedAt += 3_600_000 })), 400, "clock_ahead")
	// Ana cannot say that Ben accepted.
	e.want(e.call("POST", path+"/accept", atok, c.proofBody(bd, ana.account, ben.account, nil)), 400, "malformed")
	if s := e.stateOf(btok, c.id); s != "request" || accepted() != 0 {
		t.Fatalf("state %s, %d rows", s, accepted())
	}
	r = e.want(e.call("GET", path, atok, nil), 200, "")
	for _, m := range r.Body["members"].([]any) {
		if _, has := m.(map[string]any)["proof"]; has {
			t.Fatal("a refused proof was stored")
		}
	}

	// Ben's phone accepts with its statement.
	body := c.proofBody(bd, ana.account, ben.account, nil)
	wantAP, wantSig := proofOf(body)
	r = e.want(e.call("POST", path+"/accept", btok, body), 200, "")
	if r.Body["proof"] != true {
		t.Fatalf("%v", r.Body)
	}
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("after accept: %s", s)
	}
	last := e.lastRow(atok)
	if ap, sig := proofOf(last); last["kind"] != "request_accepted" || last["account_id"] != ben.account.String() || ap != wantAP || sig != wantSig {
		t.Fatalf("%v", last)
	}
	if last := e.lastRow(b2.token); last["kind"] != "conversation_state" || last["state"] != "accepted" {
		t.Fatalf("%v", last)
	}
	// Either member reads it with the conversation, on Ben's membership only.
	for _, tok := range []string{atok, btok} {
		r = e.want(e.call("GET", path, tok, nil), 200, "")
		for _, m := range r.Body["members"].([]any) {
			m := m.(map[string]any)
			ap, sig := proofOf(m)
			if mine := m["account_id"] == ben.account.String(); (mine && (ap != wantAP || sig != wantSig)) || (!mine && ap != "") {
				t.Fatalf("%v", m)
			}
		}
	}
	// A repeat stores the newer statement and tells nobody again.
	e.clock.Advance(time.Minute)
	e.want(e.call("POST", path+"/accept", btok, c.proofBody(bd, ana.account, ben.account, nil)), 200, "")
	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	if n := accepted(); n != 1 {
		t.Fatalf("%d request_accepted rows", n)
	}
}

// An accept made without a statement (a reply, an older build) is proved
// late: the statement is stored and the row goes again, once, with it.
func TestAcceptProofAfterReply(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ben, btok, protocol.NotifyNormal)
	path := "/v1/conversations/" + c.id.String()
	if last := e.lastRow(atok); last["kind"] != "envelope" {
		t.Fatalf("%v", last)
	}
	body := c.proofBody(bd, ana.account, ben.account, nil)
	e.want(e.call("POST", path+"/accept", btok, body), 200, "")
	last := e.lastRow(atok)
	if ap, _ := proofOf(last); last["kind"] != "request_accepted" || ap == "" {
		t.Fatalf("%v", last)
	}
	e.want(e.call("POST", path+"/accept", btok, c.proofBody(bd, ana.account, ben.account, nil)), 200, "")
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'request_accepted'`, ana.account); n != 2 {
		t.Fatalf("%d request_accepted rows, want the bare one and the proved one", n)
	}
	// The one who made the DM never accepts in it: no statement of theirs is taken.
	e.want(e.call("POST", path+"/accept", atok, c.proofBody(ad, ben.account, ana.account, nil)), 400, "malformed")
}

// A statement accepts a request its recipient had deleted: the person acted.
func TestAcceptProofAfterDelete(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	path := "/v1/conversations/" + c.id.String()
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 1}), 204, "")
	// Without one, as before: nothing.
	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	if s := e.stateOf(btok, c.id); s != "deleted" {
		t.Fatalf("%s", s)
	}
	e.want(e.call("POST", path+"/accept", btok, c.proofBody(bd, ana.account, ben.account, nil)), 200, "")
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("%s", s)
	}
	if last := e.lastRow(atok); last["kind"] != "request_accepted" {
		t.Fatalf("%v", last)
	}
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ana, atok, protocol.NotifyNormal)
}

// Accepts of one request that arrive together, each with a statement: the
// request is accepted once, one statement is kept, and the one who asked gets
// one request_accepted row.
func TestAcceptProofConcurrent(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	path := "/v1/conversations/" + c.id.String()
	const n = 8
	bodies := make([]map[string]any, n)
	for i := range bodies {
		bodies[i] = c.proofBody(bd, ana.account, ben.account, func(a *protocol.Accept) { a.IssuedAt += uint64(i) })
	}
	codes := make([]int, n)
	var wg sync.WaitGroup
	for i := range bodies {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes[i] = e.call("POST", path+"/accept", btok, bodies[i]).Status
		}()
	}
	wg.Wait()
	for i, code := range codes {
		if code != 200 {
			t.Fatalf("accept %d: %d", i, code)
		}
	}
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("state %s", s)
	}
	if rows := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'request_accepted'`, ana.account); rows != 1 {
		t.Fatalf("%d request_accepted rows", rows)
	}
	// The statement served is one of those sent, whole.
	r := e.want(e.call("GET", path, atok, nil), 200, "")
	found := false
	for _, m := range r.Body["members"].([]any) {
		ap, sig := proofOf(m.(map[string]any))
		if ap == "" {
			continue
		}
		for _, body := range bodies {
			if wantAP, wantSig := proofOf(body); ap == wantAP && sig == wantSig {
				found = true
			}
		}
	}
	if !found {
		t.Fatal("the stored statement is none of those sent")
	}
}
