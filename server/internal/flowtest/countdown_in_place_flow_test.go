package flowtest_test

import (
	"testing"
	"time"
)

// The owner, 2026-12-15: "if you send a new message with a countdown and you
// had already sent one that's still running it simply replaces it and it's
// not a new activity at that point just update the one we had running with
// the new values". A sender's replace hands the replaced countdown's channel
// to the new one: the recipients' cards get one update that names the new
// countdown ("k"), never an end and a push-to-start. The old countdown's end
// never reaches the moved card; the new one's zero and end do.
func TestCountdownReplaceUpdatesTheCardInPlace(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivityBuild(btok, 0x20, "production", true, true)

	_, k1, _ := c.start(ana, atok, 300)
	e.cdRun()
	if len(e.laPushes()) != 1 || len(e.chanOps("create")) != 1 {
		t.Fatalf("first start: %d push-to-starts, %d channels", len(e.laPushes()), len(e.chanOps("create")))
	}
	ch := e.chanOps("create")[0].Channel
	var w1 int64
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT published_w FROM countdowns WHERE key = $1`, k1).Scan(&w1); err != nil {
		t.Fatal(err)
	}

	e.clock.Advance(20 * time.Second)
	at2 := e.clock.Now()
	r2, k2, _ := c.start(ana, atok, 1800)
	if answer(r2) != "accepted" {
		t.Fatalf("replace: %v", r2.Body)
	}
	end2 := at2.Add(1800 * time.Second)
	e.cdRun()
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts after the replace, want the first only", n)
	}
	if n := len(e.chanOps("create")); n != 1 {
		t.Fatalf("%d channels after the replace, want the first only", n)
	}
	bc := e.chanOps("broadcast")
	if len(bc) != 1 || bc[0].Channel != ch {
		t.Fatalf("broadcasts after the replace: %+v", bc)
	}
	aps := apsOf(t, bc[0].B.Payload)
	cs := aps["content-state"].(map[string]any)
	if aps["event"] != "update" || cs["k"] != k2 || cs["e"] != float64(end2.Unix()) || cs["z"] != float64(0) {
		t.Fatalf("the moved card's update: %s", bc[0].B.Payload)
	}
	if w, _ := cs["w"].(float64); int64(w) <= w1 {
		t.Fatalf("update stamp %v not above the old card's %d", cs["w"], w1)
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k2) != 1 ||
		e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k1) != 0 {
		t.Fatal("the channel did not move to the new countdown")
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND outcome = 'handed'`, k1) != 1 {
		t.Fatal("the replaced countdown's end job was not dropped")
	}
	// The per-device start cap counts push-to-starts only: the move is not one.
	if e.count(`SELECT count(*) FROM countdown_device_starts`) != 1 {
		t.Fatal("the move was counted as a start")
	}

	// The old countdown's zero and settle pass: nothing of it reaches the moved card. The one
	// redraw of the new countdown (30 s after the move, countdown-card-closed) does, naming it.
	e.clock.Set(at2.Add(-20*time.Second + 300*time.Second + 16*time.Minute))
	e.cdRun()
	bc = e.chanOps("broadcast")
	if len(bc) != 2 || bc[1].B.Priority != 10 || bc[1].Channel != ch {
		t.Fatalf("%d broadcasts by the old countdown's end time, want the move and its redraw", len(bc))
	}
	if cs := apsOf(t, bc[1].B.Payload)["content-state"].(map[string]any); cs["k"] != k2 || cs["e"] != float64(end2.Unix()) || cs["z"] != float64(0) {
		t.Fatalf("redraw after the move: %s", bc[1].B.Payload)
	}
	// The new one's zero, then its end, both naming it.
	e.clock.Set(end2)
	e.cdRun()
	bc = e.chanOps("broadcast")
	if len(bc) != 3 {
		t.Fatalf("zero: %d broadcasts", len(bc))
	}
	if cs := apsOf(t, bc[2].B.Payload)["content-state"].(map[string]any); cs["z"] != float64(1) || cs["k"] != k2 {
		t.Fatalf("zero: %s", bc[2].B.Payload)
	}
	e.clock.Set(end2.Add(15 * time.Minute))
	e.cdRun()
	bc = e.chanOps("broadcast")
	if len(bc) != 4 || apsOf(t, bc[3].B.Payload)["event"] != "end" || bc[3].Channel != ch {
		t.Fatalf("end: %d broadcasts", len(bc))
	}
	if cs := apsOf(t, bc[3].B.Payload)["content-state"].(map[string]any); cs["k"] != k2 {
		t.Fatalf("end: %s", bc[3].B.Payload)
	}
}

// A replace loop never starts cards: ten replaces in a row move the one card
// ten times (2026-12-14: a bug started 93 activities in 20 s).
func TestCountdownReplaceLoopStartsNoCards(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivityBuild(btok, 0x20, "production", true, true)

	var last string
	for i := 0; i < 10; i++ {
		e.clock.Advance(2 * time.Second)
		r, k, _ := c.start(ana, atok, 600)
		if answer(r) != "accepted" {
			t.Fatalf("start %d: %v", i, r.Body)
		}
		last = k
		e.cdRun()
	}
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts for ten replaces, want 1", n)
	}
	if n := len(e.chanOps("create")); n != 1 {
		t.Fatalf("%d channels for ten replaces, want 1", n)
	}
	if n := len(e.chanOps("broadcast")); n != 9 {
		t.Fatalf("%d broadcasts, want 9 in-place updates", n)
	}
	for _, o := range e.chanOps("broadcast") {
		if apsOf(t, o.B.Payload)["event"] != "update" {
			t.Fatalf("a replace ended the card: %s", o.B.Payload)
		}
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, last) != 1 {
		t.Fatal("the channel is not the last countdown's")
	}
}

// Old builds (b68 to b76) ignore "k": a moved card would show the replaced
// message with the new time, and their app would end it as replaced. So the
// channel moves only when every phone holding the card registered
// activity_in_place; one older phone keeps today's end + start for all.
func TestCountdownReplaceFallsBackWhenAPhoneIsOlder(t *testing.T) {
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
	e.registerActivityBuild(btok, 0x20, "production", true, true)
	e.registerActivity(ctok, 0x30, "production", true) // an older build
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")

	_, k1, _ := g.start(ana, atok, 600)
	e.cdRun()
	if len(e.laPushes()) != 2 {
		t.Fatalf("first start: %d push-to-starts", len(e.laPushes()))
	}
	e.clock.Advance(10 * time.Second)
	_, k2, _ := g.start(ana, atok, 600)
	e.cdRun()
	bc := e.chanOps("broadcast")
	if len(bc) != 1 || apsOf(t, bc[0].B.Payload)["event"] != "end" {
		t.Fatalf("the old card's end: %+v", bc)
	}
	if _, ok := apsOf(t, bc[0].B.Payload)["content-state"].(map[string]any)["k"]; ok {
		t.Fatalf("a fallback end names a countdown: %s", bc[0].B.Payload)
	}
	if n := len(e.laPushes()); n != 4 {
		t.Fatalf("%d push-to-starts, want 2 + 2 for the new countdown", n)
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k1) != 1 ||
		e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k2) != 1 {
		t.Fatal("each countdown keeps its own channel")
	}

	// Once cat's phone updates (its next PUT), the next replace moves the card.
	e.registerActivityBuild(ctok, 0x30, "production", true, true)
	e.clock.Advance(10 * time.Second)
	_, k3, _ := g.start(ana, atok, 600)
	e.cdRun()
	if n := len(e.laPushes()); n != 4 {
		t.Fatalf("%d push-to-starts after an in-place replace", n)
	}
	bc = e.chanOps("broadcast")
	if len(bc) != 2 || apsOf(t, bc[1].B.Payload)["event"] != "update" ||
		apsOf(t, bc[1].B.Payload)["content-state"].(map[string]any)["k"] != k3 {
		t.Fatalf("in-place update: %d", len(bc))
	}
}

// Replaces that come faster than the worker (B and C before it runs again)
// still move the one card: the floor goes up at each hand-off, so the last
// countdown's update is above every stamp the card took.
func TestCountdownReplaceChainBeforeTheWorkerRuns(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivityBuild(btok, 0x20, "production", true, true)

	_, k1, _ := c.start(ana, atok, 600)
	e.cdRun()
	var w1 int64
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT published_w FROM countdowns WHERE key = $1`, k1).Scan(&w1); err != nil {
		t.Fatal(err)
	}
	_, _, _ = c.start(ana, atok, 700)
	_, _, _ = c.start(ana, atok, 800)
	_, k4, _ := c.start(ana, atok, 900)
	e.cdRun()
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts", n)
	}
	bc := e.chanOps("broadcast")
	if len(bc) != 1 {
		t.Fatalf("%d broadcasts, want the last countdown's one update", len(bc))
	}
	cs := apsOf(t, bc[0].B.Payload)["content-state"].(map[string]any)
	if cs["k"] != k4 {
		t.Fatalf("update names %v, want the last countdown", cs["k"])
	}
	if w, _ := cs["w"].(float64); int64(w) <= w1+3 {
		t.Fatalf("stamp %v not above the floor %d + 3 hand-offs", cs["w"], w1)
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k4) != 1 {
		t.Fatal("the channel is not the last countdown's")
	}
}
