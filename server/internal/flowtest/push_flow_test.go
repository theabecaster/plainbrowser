package flowtest_test

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/protocol"
)

// pushed is one push as a test reads it.
type pushed struct {
	apnstest.Sent
	aps map[string]any
	p   map[string]any
}

func (p pushed) sound() bool { return p.aps["sound"] == "default" }

// registerPush registers a device token; the token's bytes are the fill.
func (e *env) registerPush(token string, fill byte, filtering bool) (hexToken string, secret []byte) {
	e.t.Helper()
	raw := make([]byte, 32)
	secret = make([]byte, 32)
	for i := range raw {
		raw[i], secret[i] = fill, fill+1
	}
	hexToken = e.secret(hex.EncodeToString(raw))
	e.want(e.call("PUT", "/v1/devices/me/push", token, map[string]any{"token": hexToken, "environment": "production",
		"push_secret": b(secret), "filtering": filtering}), 204, "")
	return hexToken, secret
}

// pushes runs the worker until nothing is due and returns the pushes sent
// since the last call.
func (e *env) pushes() []pushed {
	e.t.Helper()
	for {
		n, err := e.app.Devs.PushOnce(context.Background())
		if err != nil {
			e.t.Fatal(err)
		}
		if n == 0 {
			break
		}
	}
	all := e.push.Sent()
	var out []pushed
	for _, s := range all[e.pushN:] {
		var body struct {
			APS map[string]any `json:"aps"`
			P   map[string]any `json:"p"`
		}
		if err := json.Unmarshal(s.N.Payload, &body); err != nil {
			e.t.Fatal(err)
		}
		if len(s.N.Payload) > 4096 {
			e.t.Fatalf("a payload of %d bytes", len(s.N.Payload))
		}
		out = append(out, pushed{Sent: s, aps: body.APS, p: body.P})
	}
	e.pushN = len(all)
	return out
}

// one returns the single push sent since the last look.
func (e *env) onePush() pushed {
	e.t.Helper()
	got := e.pushes()
	if len(got) != 1 {
		e.t.Fatalf("%d pushes, want 1", len(got))
	}
	return got[0]
}

func (e *env) noPush() {
	e.t.Helper()
	if got := e.pushes(); len(got) != 0 {
		e.t.Fatalf("%d pushes, want none: %s", len(got), got[0].N.Payload)
	}
}

// Wire §13 and the notifications spec §5: the payload and headers of an
// alert and of a passive update, the sound gate at its boundary, a read
// past the reserved seq, and a clock that went back.
func TestPushMessagesRow(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	tok, secret := e.registerPush(btok, 0xb0, false)
	e.registerPush(atok, 0xa0, false)
	ref := devices.PushRef(secret, c.id)

	seq := c.say(ana, atok, protocol.NotifyNormal)
	p := e.onePush() // never to the sender's own device
	if p.Env != apns.Production || p.N.Token != tok || p.N.Topic != prodAud || p.N.PushType != "alert" || p.N.Priority != 10 ||
		p.N.CollapseID != "m."+ref || !p.N.Expiration.Equal(e.clock.Now().Add(7*24*time.Hour)) {
		t.Fatalf("headers %+v", p.N)
	}
	want := map[string]any{"alert": map[string]any{"loc-key": "NEW_MESSAGE"}, "badge": float64(1), "category": "msg",
		"interruption-level": "active", "mutable-content": float64(1), "relevance-score": 0.8, "sound": "default",
		"target-content-id": ref, "thread-id": ref}
	if a, b := mustJSON(p.aps), mustJSON(want); a != b {
		t.Fatalf("aps\n%s\n%s", a, b)
	}
	// p: the envelope in the push (prekey id, enc, ct), since it is small.
	row := e.lastRow(btok)
	pk, _ := enc.DecodeString(row["prekey_id"].(string))
	en, _ := enc.DecodeString(row["enc"].(string))
	ct, _ := enc.DecodeString(row["ct"].(string))
	wantP := map[string]any{"k": "m", "r": ref, "s": float64(seq), "rs": float64(0), "n": float64(1), "w": float64(0),
		"e": b(append(append(pk, en...), ct...))}
	if a, b := mustJSON(p.p), mustJSON(wantP); a != b {
		t.Fatalf("p\n%s\n%s", a, b)
	}
	// The job is done once; nothing more is sent for it.
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE outcome = 'sent' AND done_at IS NOT NULL`); n != 1 {
		t.Fatalf("%d sent jobs", n)
	}

	// Inside the gate (1:59): a passive update, silent, priority 5, no
	// expiry; the row's count grows.
	e.clock.Advance(119 * time.Second)
	c.say(ana, atok, protocol.NotifyNormal)
	p = e.onePush()
	if p.sound() || p.aps["interruption-level"] != "passive" || p.N.Priority != 5 || !p.N.Expiration.IsZero() ||
		p.N.CollapseID != "m."+ref || p.p["n"] != float64(2) || p.aps["badge"] != float64(2) {
		t.Fatalf("inside the gate: %s %+v", p.N.Payload, p.N)
	}
	// At 2:00 from the reservation: a sound again.
	e.clock.Advance(time.Second)
	c.say(ana, atok, protocol.NotifyNormal)
	if p = e.onePush(); !p.sound() || p.N.Priority != 10 {
		t.Fatalf("at the gate: %s", p.N.Payload)
	}
	// Inside the new gate, but the account read past the last reserved
	// seq: a sound.
	last := c.say(ana, atok, protocol.NotifyNormal)
	if p = e.onePush(); p.sound() {
		t.Fatal("a sound inside the gate")
	}
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/read", btok, map[string]any{"seq": last}), 200, "")
	c.say(ana, atok, protocol.NotifyNormal)
	if p = e.onePush(); !p.sound() || p.p["rs"] != float64(last) || p.p["n"] != float64(1) {
		t.Fatalf("after a read: %s", p.N.Payload)
	}
	// A clock that went back never makes a second sound.
	e.clock.Advance(-time.Minute)
	c.say(ana, atok, protocol.NotifyNormal)
	if p = e.onePush(); p.sound() {
		t.Fatal("a sound after the clock went back")
	}
	e.clock.Advance(3 * time.Minute)

	// A large envelope goes by its queue number instead (the fetch hint).
	big := func(d *draft) {
		for i := range d.Envelopes {
			d.Envelopes[i].CT = make([]byte, 4112)
		}
	}
	e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal, big), 200, "")
	p = e.onePush()
	if p.p["e"] != nil || p.p["f"] != e.lastRow(btok)["q"] {
		t.Fatalf("fetch hint: %v", p.p)
	}
	// The device has acknowledged the row before its push went: no push.
	c.say(ana, atok, protocol.NotifyNormal)
	head := e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, bd.id)
	e.want(e.call("POST", "/v1/queue/ack", btok, map[string]any{"through": head}), 200, "")
	e.noPush()
	// A request's message never pushes (its one kind r push is TestRequestPush's); a control
	// or self bundle never pushes.
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.registerPush(ctok, 0xc0, true)
	rc := e.dmChat(ana, ad, cat)
	if p := e.onePush(); p.p["k"] != "r" {
		t.Fatalf("the request: %s", p.N.Payload)
	}
	rc.say(ana, atok, protocol.NotifyPing)
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone), 200, "")
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE done_at IS NULL`); n != 0 {
		t.Fatalf("%d jobs pending", n)
	}
}

func mustJSON(v any) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}

// Notifications spec §11: a retry is silent and passive, whether APNs's
// answer was lost or the worker died after APNs accepted; two workers
// never send one job twice; a gone token is forgotten.
func TestPushRetriesAndWorkers(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerPush(btok, 0xb0, false)

	// A lost answer: the first attempt carried the sound; the retry must not.
	e.push.SetRespond(func(i int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		if i == 1 {
			return apns.Result{}, errors.New("no answer")
		}
		return apns.Result{Status: 200}, nil
	})
	c.say(ana, atok, protocol.NotifyNormal)
	first := e.onePush()
	if !first.sound() {
		t.Fatal("the first attempt had no sound")
	}
	e.noPush() // not due yet
	e.clock.Advance(5 * time.Second)
	retry := e.onePush()
	if retry.sound() || retry.aps["interruption-level"] != "passive" || retry.N.Priority != 5 {
		t.Fatalf("the retry: %s", retry.N.Payload)
	}
	// A worker that died after APNs accepted: the job stays claimed, and
	// after its lease another worker sends it, silently.
	e.clock.Advance(3 * time.Minute)
	e.push.SetRespond(nil)
	c.say(ana, atok, protocol.NotifyNormal)
	e.exec(`UPDATE push_jobs SET attempts = 1, claimed_at = $1 WHERE done_at IS NULL`, e.clock.Now())
	e.exec(`INSERT INTO push_rows (device_id, conversation_id, row, seq, at) VALUES ($1, $2, 'm', 99, $3)
		ON CONFLICT (device_id, conversation_id, row) DO UPDATE SET at = $3`, bd.id, c.id, e.clock.Now())
	e.noPush()
	e.clock.Advance(59 * time.Second)
	e.noPush()
	e.clock.Advance(time.Second + time.Millisecond)
	if p := e.onePush(); p.sound() {
		t.Fatal("a job claimed twice sounded")
	}

	// Two workers at once: each job is sent exactly once.
	e.clock.Advance(time.Hour)
	for i := 0; i < 20; i++ {
		c.say(ana, atok, protocol.NotifyNormal)
	}
	var wg sync.WaitGroup
	for w := 0; w < 2; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				n, err := e.app.Devs.PushOnce(context.Background())
				if err != nil || n == 0 {
					return
				}
			}
		}()
	}
	wg.Wait()
	got := e.pushes()
	seqs := map[any]int{}
	sounds := 0
	for _, p := range got {
		seqs[p.p["s"]]++
		if p.sound() {
			sounds++
		}
	}
	// 20 messages in a burst: one sound (P1).
	if len(got) != 20 || len(seqs) != 20 || sounds != 1 {
		t.Fatalf("%d pushes for %d seqs, %d sounds", len(got), len(seqs), sounds)
	}

	// APNs keeps failing: retried with a growing wait, then given up.
	e.clock.Advance(time.Hour)
	e.push.SetRespond(func(int, apns.Environment, apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 503, Reason: "Shutdown"}, nil
	})
	c.say(ana, atok, protocol.NotifyNormal)
	attempts := 0
	for i := 0; i < 10; i++ {
		attempts += len(e.pushes())
		e.clock.Advance(10 * time.Minute)
	}
	if attempts != 5 || e.count(`SELECT count(*) FROM push_jobs WHERE outcome = 'failed:apns'`) != 1 {
		t.Fatalf("%d attempts", attempts)
	}
	// The provider token refused: readyz says apns until a push succeeds.
	e.push.SetRespond(func(int, apns.Environment, apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 403, Reason: "InvalidProviderToken"}, nil
	})
	c.say(ana, atok, protocol.NotifyNormal)
	e.onePush()
	if codes := e.app.Devs.PushCheck()(context.Background()); len(codes) != 1 || codes[0] != "apns" {
		t.Fatalf("%v", codes)
	}
	e.push.SetRespond(nil)
	e.clock.Advance(5 * time.Second)
	e.onePush()
	e.exec(`DELETE FROM push_jobs`)
	if codes := e.app.Devs.PushCheck()(context.Background()); len(codes) != 0 {
		t.Fatalf("%v", codes)
	}
	// A token APNs calls gone is forgotten; no later job is made for it.
	e.push.SetRespond(func(int, apns.Environment, apns.Notification) (apns.Result, error) {
		return apns.Result{Status: 410, Reason: "Unregistered"}, nil
	})
	e.clock.Advance(time.Hour)
	c.say(ana, atok, protocol.NotifyNormal)
	e.onePush()
	if n := e.count(`SELECT count(*) FROM devices WHERE device_id = $1 AND push_token IS NULL AND push_secret IS NULL`, bd.id); n != 1 {
		t.Fatal("a gone token was kept")
	}
	e.push.SetRespond(nil)
	c.say(ana, atok, protocol.NotifyNormal)
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE done_at IS NULL`); n != 0 {
		t.Fatal("a job for a device without a token")
	}
	// Sign Out with a push in flight: the job goes with the device.
	e.registerPush(btok, 0xb1, false)
	c.say(ana, atok, protocol.NotifyNormal)
	e.want(e.call("POST", "/v1/auth/sign-out", btok, nil), 204, "")
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1`, bd.id); n != 0 {
		t.Fatal("a signed-out device kept its jobs")
	}
}

// The precedence table: pings, reactions, mutes, blocks; the Mentions row
// beside the Messages row; the badge over conversations and devices.
func TestPushPrecedence(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	dm := e.dmChat(ana, ad, ben)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	g2, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	t1, s1 := e.registerPush(btok, 0xb0, false)
	t2, _ := e.registerPush(b2.token, 0xb2, false)
	byToken := func(list []pushed) map[string]pushed {
		out := map[string]pushed{}
		for _, p := range list {
			out[p.N.Token] = p
		}
		return out
	}

	// Badge with three conversations and two devices: each device gets the
	// account's count.
	dm.say(ana, atok, protocol.NotifyNormal)
	g.say(ana, atok, protocol.NotifyNormal)
	g2.say(ana, atok, protocol.NotifyNormal)
	got := e.pushes()
	if len(got) != 6 {
		t.Fatalf("%d pushes, want 6", len(got))
	}
	// No visible identifier is shared between two devices: each has its
	// own ref for the same conversation. (Pushes of one batch go out
	// concurrently, in no order.)
	var last []pushed
	for _, p := range got {
		if p.p["s"] == float64(1+1) && (p.p["r"] == devices.PushRef(s1, g2.id) || p.N.Token == t2) && p.aps["badge"] == float64(3) {
			last = append(last, p)
		}
	}
	refs := map[any]bool{}
	for _, p := range got {
		refs[p.p["r"]] = true
	}
	if len(refs) != 6 || len(last) == 0 {
		t.Fatalf("%d refs for 3 conversations on 2 devices; %d with the full badge", len(refs), len(last))
	}

	// A ping while a Messages row exists: the Mentions row, with its own
	// sound gate (30 s), relevance 1, never replacing the Messages row.
	e.clock.Advance(time.Second)
	g.say(cat, ctok, protocol.NotifyPing)
	got = e.pushes()
	p := byToken(got)[t1]
	ref := devices.PushRef(s1, g.id)
	if len(got) != 2 || p.N.CollapseID != "p."+ref || !p.sound() || p.aps["relevance-score"] != float64(1) || p.p["k"] != "p" ||
		p.p["n"] != float64(1) || p.p["w"] != float64(0) || p.N.Priority != 10 {
		t.Fatalf("mention: %s %+v", p.N.Payload, p.N)
	}
	// A second ping inside 30 s: the row updates without a sound, still
	// priority 10; at 30 s it sounds again. Other senders are counted.
	e.clock.Advance(29 * time.Second)
	g.say(ana, atok, protocol.NotifyPing)
	p = byToken(e.pushes())[t1]
	if p.sound() || p.N.Priority != 10 || p.p["n"] != float64(2) || p.p["w"] != float64(1) || !p.N.Expiration.IsZero() {
		t.Fatalf("second mention: %s %+v", p.N.Payload, p.N)
	}
	e.clock.Advance(time.Second)
	g.say(ana, atok, protocol.NotifyPing)
	if p = byToken(e.pushes())[t1]; !p.sound() {
		t.Fatal("no sound at the ping gate")
	}
	// And the reverse: a message while the Mentions row exists uses the
	// Messages row.
	g.say(cat, ctok, protocol.NotifyNormal)
	if p = byToken(e.pushes())[t1]; p.N.CollapseID != "m."+ref || p.p["k"] != "m" {
		t.Fatalf("%+v", p.N)
	}

	// A reaction (quiet) while anything is unread pushes nothing; with
	// nothing unread it uses the Messages row, passive and silent, and
	// does not count.
	g.say(cat, ctok, protocol.NotifyQuiet)
	e.noPush()
	head := e.count(`SELECT last_seq FROM conversations WHERE id = $1`, g.id)
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/read", btok, map[string]any{"seq": head}), 200, "")
	e.pushes() // no clear pushes: neither device registered filtering
	e.clock.Advance(time.Hour)
	g.say(cat, ctok, protocol.NotifyQuiet)
	got = e.pushes()
	p = byToken(got)[t1]
	if len(got) != 2 || p.sound() || p.aps["interruption-level"] != "passive" || p.N.CollapseID != "m."+ref || p.p["n"] != float64(0) ||
		p.aps["badge"] != float64(2) {
		t.Fatalf("reaction: %d %s", len(got), p.N.Payload)
	}

	// Mutes. DM muted: nothing, not even a ping. Group muted: only pings.
	until := e.clock.Now().Add(10 * time.Minute).UnixMilli()
	e.want(e.call("PUT", "/v1/conversations/"+dm.id.String()+"/mute", btok, map[string]any{"until": until}), 204, "")
	e.want(e.call("PUT", "/v1/conversations/"+g.id.String()+"/mute", btok, map[string]any{"until": until}), 204, "")
	dm.say(ana, atok, protocol.NotifyPing)
	g.say(cat, ctok, protocol.NotifyNormal)
	e.noPush()
	g.say(cat, ctok, protocol.NotifyPing)
	if got = e.pushes(); len(got) != 2 || got[0].p["k"] != "p" {
		t.Fatalf("a ping in a muted group: %d", len(got))
	}
	// A mute set after the job was made drops it at the claim.
	e.want(e.call("DELETE", "/v1/conversations/"+g.id.String()+"/mute", btok, nil), 204, "")
	g.say(cat, ctok, protocol.NotifyNormal)
	e.want(e.call("PUT", "/v1/conversations/"+g.id.String()+"/mute", btok, map[string]any{"until": nil}), 204, "")
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE outcome = 'muted'`); n != 2 {
		t.Fatalf("%d jobs dropped as muted", n)
	}
	e.want(e.call("DELETE", "/v1/conversations/"+g.id.String()+"/mute", btok, nil), 204, "")
	// The DM's mute expires mid-burst: the next message is unmuted.
	e.clock.Advance(11 * time.Minute)
	dm.say(ana, atok, protocol.NotifyNormal)
	if got = e.pushes(); len(got) != 2 {
		t.Fatalf("after the mute ended: %d", len(got))
	}

	// Blocks: no push from a blocked sender, and a job made before the
	// block is dropped by it.
	g.say(ana, atok, protocol.NotifyNormal)
	e.want(e.call("PUT", "/v1/blocks/"+ana.account.String(), btok, nil), 204, "")
	e.noPush()
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE sender = $1 AND done_at IS NULL`, ana.account); n != 0 {
		t.Fatal("a block left jobs behind")
	}
	g.say(ana, atok, protocol.NotifyPing)
	e.noPush()
	// A ban: no job for a banned account's device, and a claimed job is
	// dropped when the account is banned at claim time.
	g.say(cat, ctok, protocol.NotifyNormal)
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 1 WHERE id = $1`, ben.account, e.clock.Now())
	e.noPush()
	g.say(cat, ctok, protocol.NotifyNormal)
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE done_at IS NULL`); n != 0 {
		t.Fatal("a job for a banned account")
	}
	if n := e.count(`SELECT count(*) FROM push_jobs WHERE outcome = 'banned'`); n != 2 {
		t.Fatalf("%d jobs dropped as banned", n)
	}
}

// Notifications spec §5 "Clearing and unsend" and the visible hold:
// filtered pushes go only to devices that registered filtering.
func TestPushClearUnsendAndVisible(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	b3, r := ben.enroll(benPK)
	e.want(r, 200, "")
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerPush(btok, 0xb0, false)
	t2, s2 := e.registerPush(b2.token, 0xb2, true) // the filtering entitlement
	e.registerPush(b3.token, 0xb3, false)
	ref2 := devices.PushRef(s2, c.id)
	read := func(tok string, seq int64) {
		t.Helper()
		e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/read", tok, map[string]any{"seq": seq}), 200, "")
	}

	s1 := c.say(ana, atok, protocol.NotifyNormal)
	s2seq := c.say(ana, atok, protocol.NotifyNormal)
	if got := e.pushes(); len(got) != 6 {
		t.Fatalf("%d", len(got))
	}
	// Read on one device: a clear push to the account's other devices that
	// registered filtering, and to no other.
	read(btok, s1)
	p := e.onePush()
	want := map[string]any{"k": "c", "r": ref2, "s": float64(s1), "rs": float64(s1)}
	if p.N.Token != t2 || mustJSON(p.p) != mustJSON(want) || p.aps["badge"] != float64(1) || p.aps["relevance-score"] != nil || p.sound() ||
		p.aps["interruption-level"] != "passive" || p.aps["mutable-content"] != float64(1) || p.N.Priority != 10 || !p.N.Expiration.IsZero() ||
		p.N.CollapseID != "m."+ref2 {
		t.Fatalf("clear: %s %+v", p.N.Payload, p.N)
	}
	// A read by the filtering device itself clears nothing for it; a stale
	// read sends nothing.
	read(b2.token, s2seq)
	e.noPush()
	read(btok, s1)
	e.noPush()

	// Unsend: a filtered push with the unsend envelope and the retracted
	// seq, only to the filtering device.
	e.clock.Advance(time.Hour)
	target := c.say(ana, atok, protocol.NotifyNormal)
	e.pushes()
	u := uint64(target)
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &u }), 200, "")
	p = e.onePush()
	if p.N.Token != t2 || p.p["k"] != "x" || p.p["s"] != float64(target) || p.p["rs"] != float64(s2seq) || p.p["e"] == nil ||
		p.aps["relevance-score"] != nil || p.sound() || p.N.Priority != 10 || !p.N.Expiration.IsZero() || p.aps["badge"] != float64(0) {
		t.Fatalf("unsend: %s %+v", p.N.Payload, p.N)
	}
	// Unsent before its push went: the message's own push never goes.
	e.clock.Advance(time.Hour)
	target = c.say(ana, atok, protocol.NotifyPing)
	u = uint64(target)
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &u }), 200, "")
	got := e.pushes()
	if len(got) != 1 || got[0].p["k"] != "x" {
		t.Fatalf("%d pushes after an early unsend", len(got))
	}

	// Another device shows the conversation: the alert is held up to 3 s.
	// A read that covers it cancels it; otherwise it goes after the hold.
	e.clock.Advance(time.Hour)
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/visible", b3.token, nil), 204, "")
	held := c.say(ana, atok, protocol.NotifyNormal)
	// The device that shows it is not held for itself: it gets its push;
	// the others wait.
	if got = e.pushes(); len(got) != 1 {
		t.Fatalf("%d pushes during the hold", len(got))
	}
	e.clock.Advance(2 * time.Second)
	e.noPush()
	read(b3.token, held)
	got = e.pushes() // only the clear to the filtering device
	if len(got) != 1 || got[0].p["k"] != "c" {
		t.Fatalf("after the covering read: %d", len(got))
	}
	e.clock.Advance(time.Hour)
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/visible", b3.token, nil), 204, "")
	c.say(ana, atok, protocol.NotifyNormal)
	e.pushes()
	e.clock.Advance(3 * time.Second)
	if got = e.pushes(); len(got) != 2 {
		t.Fatalf("%d pushes after the hold", len(got))
	}
	// An idle device never delays: the signal is 15 s old.
	e.clock.Advance(time.Hour)
	c.say(ana, atok, protocol.NotifyNormal)
	if got = e.pushes(); len(got) != 3 {
		t.Fatalf("%d pushes with a stale visible signal", len(got))
	}
	// Done jobs go after 24 hours.
	e.clock.Advance(25 * time.Hour)
	e.run("expire_push")
	if n := e.count(`SELECT count(*) FROM push_jobs`); n != 0 {
		t.Fatalf("%d jobs kept", n)
	}
}

// A busy group: 20 or more messages in 10 minutes. Updates coalesce into
// one job per device, due 60 s after its first change, never postponed;
// the gate is 30 minutes; it ends below 5 in 10 minutes.
func TestPushBusyGroup(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	g, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	e.registerPush(btok, 0xb0, false)
	for i := 0; i < 19; i++ {
		g.say(ana, atok, protocol.NotifyNormal)
	}
	if got := e.pushes(); len(got) != 19 {
		t.Fatalf("%d", len(got))
	}
	// The 20th makes it busy: from here one job, due in 60 s.
	e.clock.Advance(time.Minute)
	g.say(ana, atok, protocol.NotifyNormal)
	e.noPush()
	if !strings.Contains(e.text(`SELECT busy::text FROM conversations WHERE id = $1`, g.id), "true") {
		t.Fatal("not busy at 20")
	}
	e.clock.Advance(30 * time.Second)
	g.say(ana, atok, protocol.NotifyNormal)
	last := g.say(ana, atok, protocol.NotifyNormal)
	e.noPush()
	e.clock.Advance(30 * time.Second) // 60 s after the first change
	p := e.onePush()
	if p.p["s"] != float64(last) || p.p["n"] != float64(22) || p.sound() {
		t.Fatalf("the coalesced update: %s", p.N.Payload)
	}
	// A ping is not coalesced.
	g.say(ana, atok, protocol.NotifyPing)
	if p = e.onePush(); p.p["k"] != "p" {
		t.Fatal("a ping waited")
	}
	// It stays busy while 5 or more arrive in 10 minutes. The busy gate is
	// 30 minutes: 13 minutes after the last sound, past the group's own
	// gate, an update is still silent.
	e.clock.Advance(4 * time.Minute)
	for i := 0; i < 5; i++ {
		g.say(ana, atok, protocol.NotifyNormal)
	}
	e.clock.Advance(time.Minute)
	e.onePush()
	e.clock.Advance(6 * time.Minute)
	for i := 0; i < 5; i++ {
		g.say(ana, atok, protocol.NotifyNormal)
	}
	e.clock.Advance(time.Minute)
	if p = e.onePush(); p.sound() {
		t.Fatal("a busy group sounded inside 30 minutes")
	}
	// Below 5 in 10 minutes: busy ends, and updates are per message again.
	e.clock.Advance(11 * time.Minute)
	g.say(ana, atok, protocol.NotifyNormal)
	if strings.Contains(e.text(`SELECT busy::text FROM conversations WHERE id = $1`, g.id), "true") {
		t.Fatal("still busy")
	}
	if got := e.pushes(); len(got) != 1 || !got[0].sound() {
		t.Fatalf("%d", len(got))
	}
}

// A token names one install: the device that registers it last holds it
// alone, and each device's pushes go to the APNs host of its environment.
func TestPushTokenBelongsToOneDeviceAndEnvironment(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben)
	e.friends(ana, cat)
	withBen := e.dmChat(ana, ad, ben)
	withCat := e.dmChat(ana, ad, cat)

	// Ben's phone, signed with a development profile: a sandbox token.
	raw := make([]byte, 32)
	secret := make([]byte, 32)
	for i := range raw {
		raw[i], secret[i] = 0xb0, 0xb1
	}
	tok := e.secret(hex.EncodeToString(raw))
	reg := map[string]any{"token": tok, "environment": "sandbox", "push_secret": b(secret), "filtering": false}
	e.want(e.call("PUT", "/v1/devices/me/push", btok, reg), 204, "")
	withBen.say(ana, atok, protocol.NotifyNormal)
	if p := e.onePush(); p.Env != apns.Sandbox || p.N.Token != tok {
		t.Fatalf("env %q token %q", p.Env, p.N.Token)
	}

	// The same phone, now Cat's (Ben's sign-out never reached the server).
	e.want(e.call("PUT", "/v1/devices/me/push", ctok, reg), 204, "")
	if n := e.count(`SELECT count(*) FROM devices WHERE push_token IS NOT NULL`); n != 1 {
		t.Fatalf("%d devices hold the token", n)
	}
	withBen.say(ana, atok, protocol.NotifyNormal)
	e.noPush()
	withCat.say(ana, atok, protocol.NotifyNormal)
	if p := e.onePush(); p.Env != apns.Sandbox || p.N.Token != tok {
		t.Fatalf("env %q token %q", p.Env, p.N.Token)
	}
	// Registering again changes nothing for the holder.
	e.want(e.call("PUT", "/v1/devices/me/push", ctok, reg), 204, "")
	if n := e.count(`SELECT count(*) FROM devices WHERE push_token IS NOT NULL AND push_environment = 'sandbox'`); n != 1 {
		t.Fatalf("%d devices hold the token", n)
	}
}

// Regression: bulk busy-group coalescing updates unclaimed jobs across multiple
// devices while leaving an already-claimed job untouched (inserting a replacement
// job instead); and concurrent HandleAck / setMute committing while claimPush is
// blocked on a push_rows lock are observed before claiming or reserving sound.
func TestPushBulkCoalesceAndLockWaitRevalidation(t *testing.T) {
	t.Run("BulkCoalesceWithClaimed", func(t *testing.T) {
		e := newDeviceEnv(t)
		e.gateOff()
		ana, _, atok := e.signUp("ana")
		ad := ana.first(atok)
		ben, benPK, btok := e.signUp("ben")
		b1 := ben.first(btok)
		b2, r := ben.enroll(benPK)
		e.want(r, 200, "")
		cat, _, ctok := e.signUp("cat")
		c1 := cat.first(ctok)
		e.friends(ana, ben, cat)
		g, r := e.group(ad, ana, ben, cat)
		e.want(r, 200, "")
		e.registerPush(btok, 0xb1, false)
		e.registerPush(b2.token, 0xb2, false)
		e.registerPush(ctok, 0xc1, false)

		for i := 0; i < 19; i++ {
			g.say(ana, atok, protocol.NotifyNormal)
		}
		if got := e.pushes(); len(got) != 19*3 {
			t.Fatalf("warmup pushes = %d, want %d", len(got), 19*3)
		}

		// 20th message flips the group to busy and queues 1 coalesced job per device.
		e.clock.Advance(time.Minute)
		seq20 := g.say(ana, atok, protocol.NotifyNormal)
		e.noPush()
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE done_at IS NULL`); n != 3 {
			t.Fatalf("busy pending jobs = %d, want 3", n)
		}

		// Simulate a worker claiming b1's job while b2 and c1 stay unclaimed.
		e.exec(`UPDATE push_jobs SET claimed_at = $1 WHERE device_id = $2 AND done_at IS NULL`, e.clock.Now(), b1.id)

		// 21st message: b2 and c1 coalesce in place; b1 keeps its claimed job
		// at seq20 and receives a new unclaimed replacement job at seq21.
		e.clock.Advance(10 * time.Second)
		seq21 := g.say(ana, atok, protocol.NotifyNormal)
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND seq = $2`, b2.id, seq21); n != 1 {
			t.Fatalf("b2 did not coalesce to seq21: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, b2.id); n != 1 {
			t.Fatalf("b2 job count = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND seq = $2`, c1.id, seq21); n != 1 {
			t.Fatalf("c1 did not coalesce to seq21: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL`, c1.id); n != 1 {
			t.Fatalf("c1 job count = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND claimed_at IS NOT NULL AND seq = $2`, b1.id, seq20); n != 1 {
			t.Fatalf("b1 claimed job changed: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND done_at IS NULL AND claimed_at IS NULL AND seq = $2`, b1.id, seq21); n != 1 {
			t.Fatalf("b1 missing replacement job for seq21: %d", n)
		}

		// After the lease + coalesce delay, all 4 jobs deliver cleanly.
		e.clock.Advance(61 * time.Second)
		if got := e.pushes(); len(got) != 4 {
			t.Fatalf("delivered = %d, want 4", len(got))
		}
	})

	t.Run("AckAndMuteDuringPushRowsLockWait", func(t *testing.T) {
		e := newDeviceEnv(t)
		e.gateOff()
		ana, _, atok := e.signUp("ana")
		ad := ana.first(atok)
		ben, _, btok := e.signUp("ben")
		bd := ben.first(btok)
		cat, _, ctok := e.signUp("cat")
		cd := cat.first(ctok)
		e.friends(ana, ben)
		e.friends(ana, cat)
		dmBen := e.dmChat(ana, ad, ben)
		dmCat := e.dmChat(ana, ad, cat)
		e.registerPush(btok, 0xb0, false)
		e.registerPush(ctok, 0xc0, false)

		// Seed push_rows for (ben, dmBen, 'm') and advance past dmSoundGate so
		// the next claimPush locks that row to decide sound.
		dmBen.say(ana, atok, protocol.NotifyNormal)
		if p := e.onePush(); !p.sound() {
			t.Fatal("initial push had no sound")
		}
		e.clock.Advance(3 * time.Minute)

		// Queue two due jobs that will be claimed in one PushOnce batch.
		dmBen.say(ana, atok, protocol.NotifyNormal)
		dmCat.say(ana, atok, protocol.NotifyNormal)

		ctx := context.Background()
		lockTx, err := e.app.Pool.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = lockTx.Rollback(ctx) }()

		var blockerPID int32
		if err := lockTx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&blockerPID); err != nil {
			t.Fatal(err)
		}
		var lockedSeq int64
		if err := lockTx.QueryRow(ctx, `SELECT seq FROM push_rows WHERE device_id = $1 AND conversation_id = $2 AND row = 'm' FOR UPDATE`,
			bd.id, dmBen.id).Scan(&lockedSeq); err != nil {
			t.Fatal(err)
		}

		type pushRes struct {
			n   int
			err error
		}
		done := make(chan pushRes, 1)
		go func() {
			n, err := e.app.Devs.PushOnce(ctx)
			done <- pushRes{n: n, err: err}
		}()

		// Wait deterministically until claimPush is blocked on our push_rows lock.
		deadline := time.Now().Add(5 * time.Second)
		blocked := false
		for time.Now().Before(deadline) {
			if err := e.app.Pool.QueryRow(ctx, `SELECT EXISTS (
				SELECT 1 FROM pg_stat_activity
				WHERE datname = current_database() AND $1 = ANY(pg_blocking_pids(pid))
			)`, blockerPID).Scan(&blocked); err != nil {
				t.Fatal(err)
			}
			if blocked {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		if !blocked {
			t.Fatal("claimPush never blocked on push_rows lock")
		}

		// While claimPush is blocked on push_rows:
		// 1) ben acknowledges its queued envelope (HandleAck commits).
		// 2) cat mutes dmCat (setMute commits).
		head := e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, bd.id)
		e.want(e.call("POST", "/v1/queue/ack", btok, map[string]any{"through": head}), 200, "")
		e.want(e.call("PUT", "/v1/conversations/"+dmCat.id.String()+"/mute", ctok, map[string]any{"until": nil}), 204, "")

		// Release the push_rows lock and let PushOnce finish.
		if err := lockTx.Commit(ctx); err != nil {
			t.Fatal(err)
		}
		res := <-done
		if res.err != nil || res.n != 0 {
			t.Fatalf("PushOnce after lock wait: n=%d err=%v, want n=0 err=nil", res.n, res.err)
		}
		e.noPush()

		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND conversation_id = $2 AND outcome = 'acknowledged' AND done_at IS NOT NULL`,
			bd.id, dmBen.id); n != 1 {
			t.Fatalf("acked job outcome count = %d, want 1", n)
		}
		if n := e.count(`SELECT count(*) FROM push_jobs WHERE device_id = $1 AND conversation_id = $2 AND outcome = 'muted' AND done_at IS NOT NULL`,
			cd.id, dmCat.id); n != 1 {
			t.Fatalf("muted job outcome count = %d, want 1", n)
		}
		if seq := e.count(`SELECT seq FROM push_rows WHERE device_id = $1 AND conversation_id = $2 AND row = 'm'`, bd.id, dmBen.id); int64(seq) != lockedSeq {
			t.Fatalf("acked job mutated push_rows seq: got %d, want %d", seq, lockedSeq)
		}

		// Neither dropped job consumed its sound gate: fresh messages still sound.
		e.want(e.call("DELETE", "/v1/conversations/"+dmCat.id.String()+"/mute", ctok, nil), 204, "")
		dmCat.say(ana, atok, protocol.NotifyNormal)
		if p := e.onePush(); !p.sound() {
			t.Fatal("dropped muted job burned cat's sound gate")
		}
		dmBen.say(ana, atok, protocol.NotifyNormal)
		if p := e.onePush(); !p.sound() {
			t.Fatal("dropped acknowledged job burned ben's sound gate")
		}
	})
}
