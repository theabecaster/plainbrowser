package flowtest_test

// Countdowns tier B (docs/research/chat-timer-plan.md §5.3, §14 rows marked
// (C), §14.7, §14.8 R7, R13, R15): the server's part, end to end through
// the real HTTP routes, the real devices layer, the fake APNs with its
// channel side, and the jobs run by hand. Test names follow the plan's GO.*
// rows: GO.tokenLifecycle is TestCountdownTokenLifecycle, and so on.

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apns/apnstest"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/protocol"
)

// activityTag is the opaque per-device activity_tag used by registerActivity
// for a given fill byte (22 unpadded base64url chars of 16 bytes).
func activityTag(fill byte) string {
	raw := make([]byte, 16)
	for i := range raw {
		raw[i] = fill + 0x80
	}
	return b(raw)
}

// registerActivity registers a push token (fill) and, unless activity is
// false, an activity token (fill+0x40) and its per-device activity_tag in env.
// It returns the activity token.
func (e *env) registerActivity(token string, fill byte, env string, activity any) string {
	e.t.Helper()
	return e.registerActivityBuild(token, fill, env, activity, false)
}

// registerActivityBuild is registerActivity for a build that does (inPlace,
// b77 on) or does not (older builds) send activity_in_place: its Live
// Activity follows the content state's "k".
func (e *env) registerActivityBuild(token string, fill byte, env string, activity any, inPlace bool) string {
	e.t.Helper()
	raw := make([]byte, 32)
	secret := make([]byte, 32)
	act := make([]byte, 32)
	for i := range raw {
		raw[i], secret[i], act[i] = fill, fill+1, fill+0x40
	}
	body := map[string]any{"token": e.secret(hex.EncodeToString(raw)), "environment": env, "push_secret": b(secret), "filtering": false}
	hexAct := e.secret(hex.EncodeToString(act))
	switch v := activity.(type) {
	case nil:
		body["activity_token"] = nil
	case bool:
		if v {
			body["activity_token"] = hexAct
			body["activity_tag"] = e.secret(activityTag(fill))
		}
	case string:
		body["activity_token"] = v
		body["activity_tag"] = e.secret(activityTag(fill))
	}
	if inPlace {
		body["activity_in_place"] = true
	}
	e.want(e.call("PUT", "/v1/devices/me/push", token, body), 204, "")
	return hexAct
}

// cdSend posts a bundle with extra top-level members built from its draft.
func (c *chat) cdSend(from *person, token string, class, notify uint8, extra func(d *draft) map[string]any, edit ...func(*draft)) resp {
	c.e.t.Helper()
	var to []target
	for _, p := range c.people {
		to = append(to, c.e.targets(token, p.account)...)
	}
	d := c.e.newDraft(from.account, c.id, c.version, c.hash, class, notify, to)
	for _, f := range edit {
		f(d)
	}
	w := d.wire()
	if extra != nil {
		for k, v := range extra(d) {
			w[k] = v
		}
	}
	return c.e.call("POST", "/v1/bundles", token, w)
}

// start sends a countdown message and returns its answer, key and seq.
func (c *chat) start(from *person, token string, duration int) (resp, string, int64) {
	c.e.t.Helper()
	var key string
	r := c.e.want(c.cdSend(from, token, protocol.ClassMessage, protocol.NotifyNormal, func(d *draft) map[string]any {
		key = c.e.secret(countdowns.Key(c.id, from.account, d.ClientID))
		return map[string]any{"countdown": map[string]any{"key": key, "duration_s": duration}}
	}), 200, "")
	return r, key, int64(r.Body["seq"].(float64))
}

// change sends a "+5 min" or "Cancelled" message carrying countdown_change.
func (c *chat) change(from *person, token string, member map[string]any) resp {
	c.e.t.Helper()
	return c.e.want(c.cdSend(from, token, protocol.ClassMessage, protocol.NotifyNormal, func(*draft) map[string]any {
		return map[string]any{"countdown_change": member}
	}), 200, "")
}

func answer(r resp) any { return r.Body["countdown"] }

// cdRun runs the countdown worker until nothing is due.
func (e *env) cdRun() {
	e.t.Helper()
	for i := 0; i < 50; i++ {
		n, err := e.app.Devs.CountdownOnce(context.Background())
		if err != nil {
			e.t.Fatal(err)
		}
		if n == 0 {
			return
		}
	}
	e.t.Fatal("the countdown worker never settled")
}

// laPushes are the push-to-starts sent so far; e.push.Reset clears them.
func (e *env) laPushes() []apnstest.Sent {
	var out []apnstest.Sent
	for _, s := range e.push.Sent() {
		if s.N.PushType == "liveactivity" {
			out = append(out, s)
		}
	}
	return out
}

// ops returns the channel requests of one kind since the last reset.
func (e *env) chanOps(kind string) []apnstest.ChannelOp {
	var out []apnstest.ChannelOp
	for _, o := range e.push.Ops() {
		if o.Kind == kind {
			out = append(out, o)
		}
	}
	return out
}

func apsOf(t *testing.T, payload []byte) map[string]any {
	t.Helper()
	var v struct {
		APS map[string]any `json:"aps"`
	}
	if err := json.Unmarshal(payload, &v); err != nil {
		t.Fatal(err)
	}
	return v.APS
}

// pushFor is the one alert push to a device token among pushes.
func pushFor(t *testing.T, got []pushed, token string) pushed {
	t.Helper()
	var out []pushed
	for _, p := range got {
		if p.N.Token == token && p.N.PushType == "alert" {
			out = append(out, p)
		}
	}
	if len(out) != 1 {
		t.Fatalf("%d alert pushes to the token", len(out))
	}
	return out[0]
}

// Fan-out (§5.3), the passive message push and the push-to-start's headers
// and payload. In a group: ben gets the activity; cat muted, dan blocked
// the sender, eve has no activity token, fred's membership is a request
// (GO.unknownMembers… P15), and the sender's own device gets nothing.
func TestCountdownFanOut(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	eve, _, etok := e.signUp("eve")
	eve.first(etok)
	fred, _, ftok := e.signUp("fred")
	fred.first(ftok)
	e.friends(ana, ben, cat, dan, eve)
	g, r := e.group(ad, ana, ben, cat, dan, eve, fred)
	e.want(r, 200, "")
	e.registerActivity(atok, 0x10, "production", true)
	benAct := e.registerActivity(btok, 0x20, "production", true)
	e.registerActivity(ctok, 0x30, "production", true)
	e.registerActivity(dtok, 0x50, "production", true)
	e.registerActivity(etok, 0x60, "production", false)
	e.registerActivity(ftok, 0x70, "production", true)
	e.want(e.call("PUT", "/v1/conversations/"+g.id.String()+"/mute", ctok,
		map[string]any{"until": e.clock.Now().Add(time.Hour).UnixMilli()}), 204, "")
	e.want(e.call("PUT", "/v1/blocks/"+ana.account.String(), dtok, nil), 204, "")
	e.pushes()

	r, key, _ := g.start(ana, atok, 1200)
	if answer(r) != "accepted" {
		t.Fatalf("answer %v", r.Body)
	}
	end := e.clock.Now().Add(1200 * time.Second)
	if n := e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, key); n != 1 {
		t.Fatalf("%d targets, want ben's device only", n)
	}
	// The message's push: passive for ben (the activity is the one alert), as
	// loud as ever for eve.
	got := e.pushes()
	benMsg := pushFor(t, got, strings.Repeat("20", 32))
	if benMsg.sound() || benMsg.aps["interruption-level"] != "passive" {
		t.Fatalf("ben's message push is not passive: %s", benMsg.N.Payload)
	}
	if eveMsg := pushFor(t, got, strings.Repeat("60", 32)); !eveMsg.sound() {
		t.Fatalf("eve's message push lost its sound: %s", eveMsg.N.Payload)
	}

	e.cdRun()
	creates := e.chanOps("create")
	if len(creates) != 1 || creates[0].Env != apns.Production || creates[0].Bundle != prodAud || creates[0].Policy != 1 {
		t.Fatalf("channels %+v", creates)
	}
	ch := e.secret(creates[0].Channel)
	la := e.laPushes()
	if len(la) != 1 {
		t.Fatalf("%d push-to-starts", len(la))
	}
	n := la[0].N
	if la[0].Env != apns.Production || n.Token != benAct || n.Topic != prodAud+".push-type.liveactivity" || n.PushType != "liveactivity" ||
		n.Priority != 10 || !n.Expiration.Equal(end) || n.CollapseID != "" {
		t.Fatalf("headers %+v", n)
	}
	want := string(countdowns.StartPayload(key, activityTag(0x20), end, false, e.clock.Now().Unix(), ch))
	if string(n.Payload) != want {
		t.Fatalf("payload\n%s\n%s", n.Payload, want)
	}
	aps := apsOf(t, n.Payload)
	if _, ok := aps["sound"]; ok {
		t.Fatal("a sound key in the start")
	}
	if e.count(`SELECT pushes FROM countdowns WHERE key = $1`, key) != 2 {
		t.Fatal("cost counter: one channel call and one push")
	}
	// Nothing more is due until zero.
	e.cdRun()
	if len(e.laPushes()) != 1 || len(e.chanOps("broadcast")) != 0 {
		t.Fatal("extra pushes")
	}
	out := e.mustOps("status")
	if !strings.Contains(out, "countdowns: 1 running") || !strings.Contains(out, "1 start pushes") {
		t.Fatalf("status:\n%s", out)
	}
}

// GO.zeroJobFollowsChanges, GO.zeroUpdateSent: +5 moves zero and the end;
// zero sends "z": 1; a change after zero is skipped; the end goes 15 min
// after zero with an immediate dismissal; three extensions at most; then
// GO.sweepDeletesExpired at the start + 8 h.
func TestCountdownZeroFollowsChanges(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	e.cdRun()
	ch := e.chanOps("create")[0].Channel
	end := start.Add(300 * time.Second)

	e.clock.Advance(100 * time.Second)
	if r := c.change(ana, atok, map[string]any{"key": key, "add_s": 300}); answer(r) != "accepted" {
		t.Fatalf("+5: %v", r.Body)
	}
	end = end.Add(300 * time.Second)
	e.cdRun()
	bc := e.chanOps("broadcast")
	if len(bc) != 1 || bc[0].Channel != ch || bc[0].B.Priority != 10 || !bc[0].B.Expiration.Equal(start.Add(8*time.Hour)) ||
		string(bc[0].B.Payload) != string(countdowns.UpdatePayload(end, false, e.clock.Now().Unix(), "")) {
		t.Fatalf("update %+v %s", bc, bc[0].B.Payload)
	}
	// The old zero passes quietly.
	e.clock.Set(start.Add(300 * time.Second))
	e.cdRun()
	if len(e.chanOps("broadcast")) != 1 {
		t.Fatal("a push at the old zero")
	}
	e.clock.Set(end)
	e.cdRun()
	bc = e.chanOps("broadcast")
	if len(bc) != 2 || string(bc[1].B.Payload) != string(countdowns.UpdatePayload(end, true, end.Unix(), "")) {
		t.Fatalf("zero: %d %s", len(bc), bc[len(bc)-1].B.Payload)
	}
	if aps := apsOf(t, bc[1].B.Payload); aps["content-state"].(map[string]any)["z"] != float64(1) {
		t.Fatal("no z")
	}
	// After zero a change is refused: the bundle still goes, the answer says so.
	if r := c.change(ana, atok, map[string]any{"key": key, "add_s": 300}); answer(r) != "skipped" {
		t.Fatalf("late +5: %v", r.Body)
	}
	e.clock.Set(end.Add(countdowns.Settle))
	e.cdRun()
	bc = e.chanOps("broadcast")
	if len(bc) != 3 || string(bc[2].B.Payload) != string(countdowns.EndPayload(e.clock.Now(), end, true, e.clock.Now().Unix(), "")) {
		t.Fatalf("end: %d %s", len(bc), bc[len(bc)-1].B.Payload)
	}
	if aps := apsOf(t, bc[2].B.Payload); aps["event"] != "end" || aps["dismissal-date"] != float64(e.clock.Now().Unix()) {
		t.Fatalf("end aps %v", aps)
	}

	// Three extensions at most.
	_, k2, _ := c.start(ana, atok, 600)
	for i := 0; i < 3; i++ {
		if r := c.change(ana, atok, map[string]any{"key": k2, "add_s": 300}); answer(r) != "accepted" {
			t.Fatalf("extension %d: %v", i+1, r.Body)
		}
	}
	if r := c.change(ana, atok, map[string]any{"key": k2, "add_s": 300}); answer(r) != "skipped" {
		t.Fatalf("fourth extension: %v", r.Body)
	}

	// The sweep: past the start + 8 h every row and channel goes, at APNs too.
	e.cdRun()
	e.clock.Set(start.Add(8*time.Hour + 2*time.Hour))
	e.run("countdown_sweep")
	if dels := e.chanOps("delete"); len(dels) != 2 {
		t.Fatalf("%d channel deletes, want 2", len(dels))
	}
	for _, tbl := range []string{"countdowns", "countdown_channels", "countdown_targets"} {
		if n := e.count(`SELECT count(*) FROM ` + tbl); n != 0 {
			t.Fatalf("%s: %d rows after the sweep", tbl, n)
		}
	}
}

// GO.unsendEndsChannel, cancel, replacement, and changes only by the
// countdown's sender (ownership) and in seq order.
func TestCountdownCancelUnsendReplace(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(atok, 0x10, "production", true)
	e.registerActivity(btok, 0x20, "production", true)

	_, key, _ := c.start(ana, atok, 600)
	e.cdRun()
	// Ben names ana's countdown: not his to change.
	if r := c.change(ben, btok, map[string]any{"key": key, "cancel": true}); answer(r) != "skipped" {
		t.Fatalf("ben cancelled: %v", r.Body)
	}
	if r := c.change(ana, atok, map[string]any{"key": key, "cancel": true}); answer(r) != "accepted" {
		t.Fatalf("cancel: %v", r.Body)
	}
	e.cdRun()
	bc := e.chanOps("broadcast")
	if len(bc) != 1 || apsOf(t, bc[0].B.Payload)["event"] != "end" {
		t.Fatalf("cancel end: %+v", bc)
	}
	// Order is seq: a +5 after the cancel is skipped; a second cancel sends nothing.
	if r := c.change(ana, atok, map[string]any{"key": key, "add_s": 300}); answer(r) != "skipped" {
		t.Fatal("+5 after cancel")
	}
	if r := c.change(ana, atok, map[string]any{"key": key, "cancel": true}); answer(r) != "skipped" {
		t.Fatal("second cancel")
	}
	e.cdRun()
	if len(e.chanOps("broadcast")) != 1 {
		t.Fatal("a second end")
	}

	// One running countdown per chat, and a sender replaces their own (owner, 2026-12-15): a
	// newer countdown by ana while hers runs is accepted and ends hers as replaced (its card's
	// end goes now).
	_, k1, _ := c.start(ana, atok, 600)
	e.cdRun()
	r2, k2, s2 := c.start(ana, atok, 900)
	if answer(r2) != "accepted" || e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'running'`, k2) != 1 {
		t.Fatalf("a second start by the same sender: %v", r2.Body)
	}
	if e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'replaced'`, k1) != 1 {
		t.Fatal("the running countdown was not replaced")
	}
	e.cdRun()
	if bc := e.chanOps("broadcast"); len(bc) != 2 || apsOf(t, bc[1].B.Payload)["event"] != "end" {
		t.Fatalf("replaced k1 end: %+v", bc)
	}
	// Ben cannot start one while ana's runs.
	if r, kx, _ := c.start(ben, btok, 600); answer(r) != "skipped" || e.count(`SELECT count(*) FROM countdowns WHERE key = $1`, kx) != 0 {
		t.Fatalf("another member's start while one runs: %v", r.Body)
	}

	// Unsend: only on the unsend of that very message, from any state.
	wrong := uint64(s2 - 1)
	r := e.want(c.cdSend(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(*draft) map[string]any {
		return map[string]any{"countdown_change": map[string]any{"key": k2, "unsend": true}}
	}, func(d *draft) { d.retract = &wrong }), 200, "")
	if answer(r) != "skipped" {
		t.Fatalf("unsend of another message: %v", r.Body)
	}
	right := uint64(s2)
	r = e.want(c.cdSend(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(*draft) map[string]any {
		return map[string]any{"countdown_change": map[string]any{"key": k2, "unsend": true}}
	}, func(d *draft) { d.retract = &right }), 200, "")
	if answer(r) != "accepted" || e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'unsent'`, k2) != 1 {
		t.Fatalf("unsend: %v", r.Body)
	}
	e.cdRun()
	if bc := e.chanOps("broadcast"); len(bc) != 3 || apsOf(t, bc[2].B.Payload)["event"] != "end" {
		t.Fatalf("unsend end: %d", len(bc))
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND outcome = 'dropped'`, k2) != 1 {
		t.Fatal("the zero job was not dropped")
	}
	// A second unsend of an unsent countdown is skipped.
	r = e.want(c.cdSend(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(*draft) map[string]any {
		return map[string]any{"countdown_change": map[string]any{"key": k2, "unsend": true}}
	}, func(d *draft) { d.retract = &right }), 200, "")
	if answer(r) != "skipped" {
		t.Fatalf("an unsend of an unsent countdown: %v", r.Body)
	}
}

// GO.bundleNeverRejectedForCountdown (R13), GO.unknownMembersIgnored (S20)
// and the ownership check: every bad countdown member is skipped, and the
// message is delivered.
func TestCountdownBundleNeverRejected(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	c := e.dmChat(ana, ad, ben)
	other, _ := e.group(ad, ana, cat)
	e.registerActivity(btok, 0x20, "production", true)
	before := e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'envelope'`)
	sent := 0
	cases := map[string]func(d *draft) map[string]any{
		"another sender's key": func(d *draft) map[string]any {
			return map[string]any{"countdown": map[string]any{"key": countdowns.Key(c.id, ben.account, d.ClientID), "duration_s": 600}}
		},
		"another conversation's key": func(d *draft) map[string]any {
			return map[string]any{"countdown": map[string]any{"key": countdowns.Key(other.id, ana.account, d.ClientID), "duration_s": 600}}
		},
		"too short": func(d *draft) map[string]any {
			return map[string]any{"countdown": map[string]any{"key": countdowns.Key(c.id, ana.account, d.ClientID), "duration_s": 59}}
		},
		"a fraction": func(d *draft) map[string]any {
			return map[string]any{"countdown": map[string]any{"key": countdowns.Key(c.id, ana.account, d.ClientID), "duration_s": 600.5}}
		},
		"negative": func(d *draft) map[string]any {
			return map[string]any{"countdown": map[string]any{"key": countdowns.Key(c.id, ana.account, d.ClientID), "duration_s": -600}}
		},
		"not an object": func(*draft) map[string]any { return map[string]any{"countdown": "600"} },
		"both members": func(d *draft) map[string]any {
			k := countdowns.Key(c.id, ana.account, d.ClientID)
			return map[string]any{"countdown": map[string]any{"key": k, "duration_s": 600},
				"countdown_change": map[string]any{"key": k, "cancel": true}}
		},
		"a change of nothing": func(*draft) map[string]any {
			return map[string]any{"countdown_change": map[string]any{"key": "AAAAAAAAAAAAAAAAAAAAAA", "cancel": true}}
		},
	}
	for name, extra := range cases {
		r := c.cdSend(ana, atok, protocol.ClassMessage, protocol.NotifyNormal, extra)
		if r.Status != 200 || answer(r) != "skipped" {
			t.Errorf("%s: %d %v", name, r.Status, r.Body)
		}
		sent++
	}
	// A countdown on a reaction (quiet) is skipped too.
	r := c.cdSend(ana, atok, protocol.ClassMessage, protocol.NotifyQuiet, func(d *draft) map[string]any {
		return map[string]any{"countdown": map[string]any{"key": countdowns.Key(c.id, ana.account, d.ClientID), "duration_s": 600}}
	})
	if r.Status != 200 || answer(r) != "skipped" {
		t.Fatalf("reaction: %v", r.Body)
	}
	sent++
	// Unknown members and a null countdown are not countdowns at all.
	for _, extra := range []map[string]any{{"countdown_v2": map[string]any{"x": 1}}, {"countdown": nil}, {"Countdown": map[string]any{"key": "x"}}} {
		r := c.cdSend(ana, atok, protocol.ClassMessage, protocol.NotifyNormal, func(*draft) map[string]any { return extra })
		if r.Status != 200 {
			t.Fatalf("%v: %d", extra, r.Status)
		}
		if _, has := r.Body["countdown"]; has {
			t.Fatalf("%v: answered %v", extra, r.Body)
		}
		sent++
	}
	// Every bundle reached both devices (ben's envelope and ana's self copy).
	if got := e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'envelope'`) - before; got != 2*sent {
		t.Fatalf("%d envelope rows for %d bundles", got, sent)
	}
	if e.count(`SELECT count(*) FROM countdowns`)+e.count(`SELECT count(*) FROM countdown_targets`) != 0 {
		t.Fatal("a skipped countdown left a row")
	}
	if e.count(`SELECT coalesce(sum(skipped), 0) FROM countdown_usage`) != sent-3 {
		t.Fatal("skipped counter")
	}
	_ = ctok
}

// The quotas (§5.3): 2 running per sender, no hourly or daily cap per sender
// (owner, 2026-12-15), 6 starts an hour per recipient device, and the
// breaker at 8,000 channels.
func TestCountdownQuotas(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	catD := cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	danD := dan.first(dtok)
	e.friends(ana, ben, cat, dan)
	e.registerActivity(btok, 0x20, "production", true)
	e.registerActivity(ctok, 0x30, "production", true)
	e.registerActivity(dtok, 0x50, "production", true)
	ab := e.dmChat(ana, ad, ben)
	ac := e.dmChat(ana, ad, cat)
	ad2 := e.dmChat(ana, ad, dan)
	bindAll := func() {
		for _, tok := range []string{atok, btok, ctok, dtok} {
			e.bindAlive(tok)
		}
	}

	// One running countdown per chat (owner, 2026-12-14): each start below cancels the one
	// before it in that chat first, so the quotas are what decides.
	cancel := func(c *chat, p *person, tok, key string) {
		t.Helper()
		if r := c.change(p, tok, map[string]any{"key": key, "cancel": true}); answer(r) != "accepted" {
			t.Fatalf("cancel: %v", r.Body)
		}
	}

	// No hourly cap per chat (owner, 2026-12-15): a fifth start in the hour starts its card.
	var last string
	for i := 0; i < 5; i++ {
		if last != "" {
			cancel(ab, ana, atok, last)
		}
		r, k, _ := ab.start(ana, atok, 3600)
		if answer(r) != "accepted" || e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k) == 0 {
			t.Fatalf("start %d: %v", i+1, r.Body)
		}
		last = k
	}
	// Two running cards per sender: ab's and ac's run; ad2's starts no card (its countdown is
	// still real for the phones: a card-less row).
	if r, _, _ := ac.start(ana, atok, 3600); answer(r) != "accepted" {
		t.Fatal("second running")
	}
	if r, k, _ := ad2.start(ana, atok, 3600); answer(r) != "skipped" || e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k) != 0 {
		t.Fatal("a third running card")
	}
	// No daily cap (owner, 2026-12-15): 5 (ab) + 1 (ac) so far; ab and ac
	// again each hour, then one more in the day still starts its cards.
	for h := 1; h <= 2; h++ {
		e.clock.Advance(61 * time.Minute)
		bindAll()
		prev := ""
		for i := 0; i < 3; i++ {
			if prev != "" {
				cancel(ab, ana, atok, prev)
			}
			r, k, _ := ab.start(ana, atok, 600)
			if answer(r) != "accepted" {
				t.Fatalf("hour %d start %d: %v", h, i, r.Body)
			}
			prev = k
		}
		if r, _, _ := ac.start(ana, atok, 600); answer(r) != "accepted" && h == 1 {
			t.Fatalf("hour %d ac: %v", h, r.Body)
		}
	}
	e.clock.Advance(61 * time.Minute)
	bindAll()
	if r, k, _ := ab.start(ana, atok, 600); answer(r) != "accepted" || e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k) == 0 {
		t.Fatalf("a start past twelve in the day did not start its cards: %v", r.Body)
	}

	// A recipient device: six starts an hour, from anyone; the seventh
	// countdown is taken but ben's device is not a target.
	e.clock.Advance(25 * time.Hour)
	bindAll()
	cb := e.dmChat(cat, catD, ben)
	db := e.dmChat(dan, danD, ben)
	_ = bd
	running := map[*chat]string{}
	for i, s := range []struct {
		c   *chat
		p   *person
		tok string
	}{{ab, ana, atok}, {ab, ana, atok}, {cb, cat, ctok}, {cb, cat, ctok}, {db, dan, dtok}, {db, dan, dtok}} {
		if k, ok := running[s.c]; ok {
			cancel(s.c, s.p, s.tok, k)
		}
		_, k, _ := s.c.start(s.p, s.tok, 600)
		if e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k) != 1 {
			t.Fatalf("start %d had no target", i+1)
		}
		running[s.c] = k
	}
	cancel(db, dan, dtok, running[db])
	r, k, _ := db.start(dan, dtok, 600)
	if answer(r) != "accepted" || e.count(`SELECT count(*) FROM countdown_targets WHERE key = $1`, k) != 0 {
		t.Fatalf("seventh: %v", r.Body)
	}

	// The breaker: at 8,000 live channels a start with targets starts no card (a card-less
	// row, so the phones and the server agree it runs).
	e.clock.Advance(2 * time.Hour)
	bindAll()
	e.exec(`INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
		SELECT NULL, 'production', 'Y2g' || g, $1, $2 FROM generate_series(1, 8000) g`, e.clock.Now(), e.clock.Now().Add(time.Hour))
	r, kb, _ := cb.start(cat, ctok, 600)
	if answer(r) != "skipped" {
		t.Fatal("the breaker let a start through")
	}
	e.exec(`DELETE FROM countdown_channels WHERE key IS NULL`)
	cancel(cb, cat, ctok, kb)
	if r, _, _ := cb.start(cat, ctok, 600); answer(r) != "accepted" {
		t.Fatal("after the breaker")
	}
}

// GO.tokenLifecycle, GO.nullTokenClears, GO.tokenFollowsEnvironment (S16,
// S17, S2): absent keeps, null clears, a string sets; a bad value is
// malformed; the start goes to the device's environment, one channel per
// environment used; a 410 clears only the activity token and only if it is
// still the one that failed; DELETE push clears it.
func TestCountdownTokenLifecycle(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	e.friends(ana, ben, cat)
	act := func(dev any) *string {
		var s *string
		if err := e.app.Pool.QueryRow(context.Background(), `SELECT activity_token FROM devices WHERE device_id = $1`, dev).Scan(&s); err != nil {
			t.Fatal(err)
		}
		return s
	}
	benAct := e.registerActivity(btok, 0x20, "production", true)
	if s := act(bd.id); s == nil || *s != benAct {
		t.Fatal("not set")
	}
	e.registerActivity(btok, 0x20, "production", false) // absent
	if act(bd.id) == nil {
		t.Fatal("absent cleared it")
	}
	e.registerActivity(btok, 0x20, "production", nil)
	if act(bd.id) != nil {
		t.Fatal("null kept it")
	}
	for _, bad := range []any{"zz", "00", 5, true} {
		body := map[string]any{"token": strings.Repeat("20", 32), "environment": "production", "push_secret": b(make([]byte, 32)),
			"filtering": false, "activity_token": bad}
		e.want(e.call("PUT", "/v1/devices/me/push", btok, body), 400, "malformed")
	}
	benAct = e.registerActivity(btok, 0x20, "production", true)
	catAct := e.registerActivity(ctok, 0x30, "sandbox", true)

	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	_, key, _ := g.start(ana, atok, 600)
	e.cdRun()
	envs := map[apns.Environment]bool{}
	for _, o := range e.chanOps("create") {
		envs[o.Env] = true
		e.secret(o.Channel)
	}
	if len(envs) != 2 {
		t.Fatalf("channels %v, want one per environment", envs)
	}
	for _, s := range e.laPushes() {
		if (s.N.Token == benAct) != (s.Env == apns.Production) || (s.N.Token == catAct) != (s.Env == apns.Sandbox) {
			t.Fatalf("token in the wrong environment: %v", s.Env)
		}
	}
	// Both channels get the cancel's end.
	g.change(ana, atok, map[string]any{"key": key, "cancel": true})
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 2 {
		t.Fatalf("%d end pushes, want 2", n)
	}

	// A 410 on the push-to-start: only the activity token goes.
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		if n.PushType == "liveactivity" {
			return apns.Result{Status: 410, Reason: "Unregistered"}, nil
		}
		return apns.Result{Status: 200}, nil
	})
	e.clock.Advance(time.Minute)
	_, k410, _ := g.start(ana, atok, 600)
	e.cdRun()
	if act(bd.id) != nil || act(cd.id) != nil {
		t.Fatal("410 kept the activity token")
	}
	if e.count(`SELECT count(*) FROM devices WHERE device_id = $1 AND push_token IS NOT NULL`, bd.id) != 1 {
		t.Fatal("410 on the activity token took the push token")
	}
	// A 410 for a token the device replaced meanwhile keeps the new one.
	e.registerActivity(btok, 0x20, "production", true)
	e.registerActivity(ctok, 0x30, "sandbox", nil)
	newer := e.secret(strings.Repeat("ab", 32))
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		if n.PushType == "liveactivity" {
			e.exec(`UPDATE devices SET activity_token = $2 WHERE device_id = $1`, bd.id, newer)
			return apns.Result{Status: 410, Reason: "Unregistered"}, nil
		}
		return apns.Result{Status: 200}, nil
	})
	e.clock.Advance(time.Minute)
	// One running countdown per chat: the last one ends before the next starts.
	g.change(ana, atok, map[string]any{"key": k410, "cancel": true})
	g.start(ana, atok, 600)
	e.cdRun()
	if s := act(bd.id); s == nil || *s != newer {
		t.Fatal("a 410 cleared a newer token")
	}
	e.push.SetRespond(nil)
	// DELETE push takes the activity token with the push token.
	e.want(e.call("DELETE", "/v1/devices/me/push", btok, nil), 204, "")
	if act(bd.id) != nil {
		t.Fatal("DELETE push kept it")
	}
}

// GO.accountDeleteEndsChannels (P10): the sender's countdowns go at once;
// each channel gets its end and is deleted at APNs.
func TestCountdownAccountDeleteEndsChannels(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	_, _, _ = c.start(ana, atok, 3600)
	e.cdRun()
	ch := e.chanOps("create")[0].Channel
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	for _, tbl := range []string{"countdowns", "countdown_targets", "countdown_starts"} {
		if n := e.count(`SELECT count(*) FROM ` + tbl); n != 0 {
			t.Fatalf("%s: %d rows after Delete Account", tbl, n)
		}
	}
	e.cdRun()
	bc, dels := e.chanOps("broadcast"), e.chanOps("delete")
	if len(bc) != 1 || bc[0].Channel != ch || apsOf(t, bc[0].B.Payload)["event"] != "end" || len(dels) != 1 || dels[0].Channel != ch {
		t.Fatalf("purge: %d ends, %d deletes", len(bc), len(dels))
	}
	if n := e.count(`SELECT count(*) FROM countdown_channels`) + e.count(`SELECT count(*) FROM countdown_jobs WHERE done_at IS NULL`); n != 0 {
		t.Fatalf("%d channel rows or jobs left", n)
	}
}

// GO.storedFieldsInventory (V2): exactly these fields are stored for tier B.
// A new column here is a privacy policy question first.
func TestCountdownStoredFieldsInventory(t *testing.T) {
	e := newDeviceEnv(t)
	rows, err := e.app.Pool.Query(context.Background(), `SELECT table_name || '.' || column_name FROM information_schema.columns
		WHERE table_schema = current_schema() AND (table_name LIKE 'countdown%' OR (table_name = 'devices' AND column_name LIKE 'activity%')
		  OR (table_name = 'sent_bundles' AND column_name = 'countdown'))
		ORDER BY table_name, ordinal_position`)
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			t.Fatal(err)
		}
		got = append(got, s)
	}
	want := []string{
		"countdown_channels.id", "countdown_channels.key", "countdown_channels.environment", "countdown_channels.channel_id",
		"countdown_channels.created_at", "countdown_channels.expires_at", "countdown_channels.ended_at", "countdown_channels.final_w",
		// Anonymous countdown key kept through teardown so purges run under the publish lock (plan §13.5 row 9), never an account id.
		"countdown_channels.publish_key",
		// Stored end's content (e, z) kept for retries across teardown (plan §13.5 row 9), no account data.
		"countdown_channels.final_e", "countdown_channels.final_z",
		"countdown_device_starts.device_id", "countdown_device_starts.at",
		"countdown_jobs.id", "countdown_jobs.key", "countdown_jobs.channel", "countdown_jobs.kind", "countdown_jobs.due_at",
		"countdown_jobs.expires_at", "countdown_jobs.attempts", "countdown_jobs.claimed_at", "countdown_jobs.claim",
		"countdown_jobs.done_at", "countdown_jobs.outcome",
		"countdown_starts.sender", "countdown_starts.conversation_id", "countdown_starts.at", "countdown_starts.started",
		"countdown_targets.key", "countdown_targets.device_id", "countdown_targets.created_at", "countdown_targets.sent_at", "countdown_targets.outcome",
		"countdown_usage.day", "countdown_usage.starts", "countdown_usage.start_pushes", "countdown_usage.channel_pushes",
		"countdown_usage.channel_calls", "countdown_usage.skipped",
		"countdowns.key", "countdowns.conversation_id", "countdowns.sender", "countdowns.seq", "countdowns.at", "countdowns.duration_s",
		"countdowns.extensions", "countdowns.ends_at", "countdowns.state", "countdowns.pushes", "countdowns.expires_at",
		"countdowns.published_e", "countdowns.published_z", "countdowns.published_w",
		// Holds whether the stored published tuple is the final end for retries (plan §13.5 row 9), no account data.
		"countdowns.published_end",
		// The replaced countdown whose channel this one took (owner, 2026-12-15), an anonymous key.
		"countdowns.inherits",
		// Whether this install's Live Activity follows "k" (owner, 2026-12-15), no account data.
		"devices.activity_token", "devices.activity_token_at", "devices.activity_tag", "devices.activity_in_place",
		"sent_bundles.countdown",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("stored fields\n%s", strings.Join(got, "\n"))
	}
}

// GO.noTokensInLogs (V4): a full lifecycle with failures leaves no key,
// token, channel id or account id in the log. (Every test also runs the
// harness's X1 scan over the secrets it registered.)
func TestCountdownNoTokensInLogs(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	act := e.registerActivity(btok, 0x20, "production", true)
	e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
		if i == 1 {
			return apns.Result{Status: 500, Reason: "InternalServerError"}, nil
		}
		return apns.Result{Status: map[string]int{"create": 201, "delete": 204, "broadcast": 200}[op.Kind]}, nil
	})
	_, key, _ := c.start(ana, atok, 600)
	e.cdRun()
	e.clock.Advance(10 * time.Second)
	e.cdRun()
	for _, o := range e.chanOps("create") {
		e.secret(o.Channel)
	}
	c.change(ana, atok, map[string]any{"key": key, "cancel": true})
	e.cdRun()
	logs := e.logs.String()
	for _, s := range []string{key, act, activityTag(0x20), ana.account.String(), ben.account.String()} {
		if strings.Contains(logs, s) {
			t.Fatalf("the log holds %q", s)
		}
	}
	if len(e.laPushes()) != 1 {
		t.Fatalf("%d starts after the retry", len(e.laPushes()))
	}
}

// Review round 1 (Codex 1, 6) and J1b item 8 (plan §13.5 rows 6-7, "The
// publisher" step 1): a zero refused by APNs is retried with "z": 1 past the
// old five-attempt / seven-minute give-up while before settle; once settle
// passes the target is the stored end (carrying "z": 1), the pending zero is
// dropped, and no zero update follows it.
func TestCountdownZeroRetried(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	fail := true
	e.push.SetChannelRespond(func(i int, op apnstest.ChannelOp) (apns.Result, error) {
		if op.Kind == "broadcast" && fail && strings.Contains(string(op.B.Payload), `"event":"update"`) {
			return apns.Result{Status: 503, Reason: "ServiceUnavailable"}, nil
		}
		return apns.Result{Status: map[string]int{"create": 201, "delete": 204, "broadcast": 200}[op.Kind]}, nil
	})

	// Part 1: zero refused past the old 5-attempt (~7 min) give-up still
	// succeeds with "z": 1 when APNs recovers before settle.
	start1 := e.clock.Now()
	r1, k1, _ := c.start(ana, atok, 300)
	if answer(r1) != "accepted" {
		t.Fatalf("start1: %v", r1.Body)
	}
	end1 := start1.Add(300 * time.Second)
	e.cdRun()
	e.clock.Set(end1)
	for _, step := range []time.Duration{0, 5 * time.Second, 20 * time.Second, 80 * time.Second, 5 * time.Minute} {
		e.clock.Advance(step)
		e.cdRun()
	}
	// Attempt 6 at end + 11m45s (past 5 attempts, still before 15 min settle).
	e.clock.Advance(5 * time.Minute)
	fail = false
	e.cdRun()
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND outcome = 'sent' AND attempts = 6`, k1) != 1 {
		t.Fatal("the zero was not retried past 5 attempts before settle")
	}
	bc1 := e.chanOps("broadcast")
	if len(bc1) != 6 {
		t.Fatalf("%d zero attempts before settle, want 6", len(bc1))
	}
	for i, o := range bc1 {
		if aps := apsOf(t, o.B.Payload); aps["event"] != "update" || aps["content-state"].(map[string]any)["z"] != float64(1) {
			t.Fatalf("attempt %d: %s", i+1, o.B.Payload)
		}
	}
	e.clock.Set(end1.Add(countdowns.Settle))
	e.cdRun()

	// Part 2: zero refused all the way through settle keeps retrying with
	// "z": 1 before settle; once settle passes the end ("z": 1) is sent, the
	// pending zero job is dropped, and no zero update follows it.
	bcBefore := len(e.chanOps("broadcast"))
	fail = true
	start2 := e.clock.Now()
	r2, k2, _ := c.start(ana, atok, 300)
	if answer(r2) != "accepted" {
		t.Fatalf("start2: %v", r2.Body)
	}
	end2 := start2.Add(300 * time.Second)
	e.cdRun()
	e.clock.Set(end2)
	for _, step := range []time.Duration{0, 5 * time.Second, 20 * time.Second, 80 * time.Second, 5 * time.Minute, 5 * time.Minute} {
		e.clock.Advance(step)
		e.cdRun()
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND done_at IS NULL AND attempts = 6`, k2) != 1 {
		t.Fatal("the zero stopped retrying before settle")
	}
	bc2 := e.chanOps("broadcast")[bcBefore:]
	if len(bc2) != 6 {
		t.Fatalf("%d zero attempts before settle, want 6", len(bc2))
	}
	for i, o := range bc2 {
		if aps := apsOf(t, o.B.Payload); aps["event"] != "update" || aps["content-state"].(map[string]any)["z"] != float64(1) {
			t.Fatalf("pre-settle attempt %d: %s", i+1, o.B.Payload)
		}
	}
	e.clock.Set(end2.Add(countdowns.Settle))
	e.cdRun()
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND outcome = 'sent'`, k2) != 1 {
		t.Fatal("the end was not sent at settle")
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND outcome = 'dropped' AND attempts = 6`, k2) != 1 {
		t.Fatal("the pending zero was not dropped when the end was stored")
	}
	bc2 = e.chanOps("broadcast")[bcBefore:]
	if len(bc2) != 7 || string(bc2[6].B.Payload) != string(countdowns.EndPayload(e.clock.Now(), end2, true, e.clock.Now().Unix(), "")) {
		t.Fatalf("settle end: %d %s", len(bc2), bc2[len(bc2)-1].B.Payload)
	}
	// APNs recovers and the zero's old retry time (end + 16m45s) passes: no
	// zero update may follow the stored end.
	fail = false
	e.clock.Advance(10 * time.Minute)
	e.cdRun()
	if got := len(e.chanOps("broadcast")[bcBefore:]); got != 7 {
		t.Fatalf("%d broadcasts after settle end, want 7 (no zero after end)", got)
	}
}

// Review round 1 (Codex 7): a ban cancels the sender's running countdowns;
// a start not sent yet never goes, and a live card gets its end.
func TestCountdownBanEnds(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	_, key, _ := c.start(ana, atok, 600)
	e.cdRun()
	tx, err := e.app.Pool.Begin(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if err := e.app.Devs.BanCountdowns(context.Background(), tx, ana.account, false); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(context.Background()); err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'cancelled'`, key) != 1 {
		t.Fatal("not cancelled")
	}
	e.cdRun()
	if bc := e.chanOps("broadcast"); len(bc) != 1 || apsOf(t, bc[0].B.Payload)["event"] != "end" {
		t.Fatalf("no end after the ban: %d", len(bc))
	}
}

// Review round 1 (Codex 4, 8, 10): the reconcile job deletes a channel APNs
// holds that the database does not; the sweep clears the bundle's marker
// and the start log's conversation; a sender's deletion does not refund a
// recipient device's hourly cap.
func TestCountdownRetention(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	start := e.clock.Now()
	c.start(ana, atok, 600)
	e.cdRun()
	known := e.chanOps("create")[0].Channel
	e.push.Extra = map[apns.Environment][]string{apns.Production: {"b3JwaGFu"}}
	e.run("countdown_reconcile")
	dels := e.chanOps("delete")
	if len(dels) != 1 || dels[0].Channel != "b3JwaGFu" {
		t.Fatalf("reconcile deleted %+v (kept %s?)", dels, known)
	}
	if e.count(`SELECT count(*) FROM sent_bundles WHERE countdown IS NOT NULL`) != 1 {
		t.Fatal("no marker")
	}
	e.clock.Set(start.Add(2 * time.Hour))
	e.bindAlive(atok)
	e.run("countdown_sweep")
	if e.count(`SELECT count(*) FROM countdown_starts WHERE conversation_id IS NOT NULL`) != 0 {
		t.Fatal("the start log kept its conversation past the hour")
	}
	e.clock.Set(start.Add(9 * time.Hour))
	e.bindAlive(atok)
	e.run("countdown_sweep")
	if e.count(`SELECT count(*) FROM sent_bundles WHERE countdown IS NOT NULL`) != 0 {
		t.Fatal("the marker outlived 8 hours")
	}
	// Six starts on ben's device, then the sender goes: the cap holds.
	e.clock.Advance(2 * time.Hour)
	e.bindAlive(atok)
	e.bindAlive(btok)
	// One running countdown per chat: each is cancelled before the next starts.
	prev := ""
	for i := 0; i < 4; i++ {
		if prev != "" {
			c.change(ana, atok, map[string]any{"key": prev, "cancel": true})
		}
		_, k, _ := c.start(ana, atok, 600)
		prev = k
	}
	if n := e.count(`SELECT count(*) FROM countdown_device_starts WHERE device_id = $1`, bd.id); n != 4 {
		t.Fatalf("%d device starts", n)
	}
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM countdown_device_starts WHERE device_id = $1`, bd.id); n != 4 {
		t.Fatal("the sender's deletion refunded the recipient's cap")
	}
}
