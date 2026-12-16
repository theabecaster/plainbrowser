package flowtest_test

import (
	"testing"
	"time"

	"plainbrowser.com/server/internal/countdowns"
)

// TestFlight b84 (owner, 2026-12-15 23:30): a countdown replaced by a new one
// from the same sender 76 s after the first one's zero left two cards on the
// phone, the first (Now) until its end job 15 minutes after zero, and the new
// one. Only a countdown that still ran was replaced, so nothing moved or ended
// the first's card. The new countdown now takes the card of the sender's own
// countdown past zero or cancelled whose end push has not gone, by the same
// rules as a replace; the old countdown's state (and the chat) stays.

// broadcastsOn are the channel broadcasts with the given APNs event so far.
func (e *env) broadcastsOn(event string) []map[string]any {
	e.t.Helper()
	var out []map[string]any
	for _, o := range e.chanOps("broadcast") {
		if aps := apsOf(e.t, o.B.Payload); aps["event"] == event {
			out = append(out, aps)
		}
	}
	return out
}

// pastZero starts a 300 s countdown from ana, runs its start, then its zero,
// and leaves the clock 76 s after zero (the owner's case). It returns the key.
func pastZero(t *testing.T, e *env, c *chat, ana *person, atok string) string {
	t.Helper()
	_, k1, _ := c.start(ana, atok, 300)
	e.cdRun()
	e.clock.Advance(300 * time.Second)
	e.cdRun()
	zeros := 0
	for _, aps := range e.broadcastsOn("update") {
		if cs := aps["content-state"].(map[string]any); cs["z"] == float64(1) {
			zeros++
		}
	}
	if zeros != 1 {
		t.Fatalf("%d zero pushes, want 1", zeros)
	}
	e.clock.Advance(76 * time.Second)
	return k1
}

// The card past zero changes in place to the new countdown: one update naming
// it, its time, no Now; no push-to-start, no end of the old one, then or at
// its old end time.
func TestCountdownAfterZeroUpdatesTheCardInPlace(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivityBuild(btok, 0x20, "production", true, true)

	k1 := pastZero(t, e, c, ana, atok)
	ch := e.chanOps("create")[0].Channel
	at2 := e.clock.Now()
	r2, k2, _ := c.start(ana, atok, 1800)
	if answer(r2) != "accepted" {
		t.Fatalf("new countdown after zero: %v", r2.Body)
	}
	end2 := at2.Add(1800 * time.Second)
	updatesBefore := len(e.broadcastsOn("update"))
	e.cdRun()
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts, want the first only", n)
	}
	ups := e.broadcastsOn("update")
	if len(ups) != updatesBefore+1 {
		t.Fatalf("%d updates after the new start, want 1", len(ups)-updatesBefore)
	}
	cs := ups[len(ups)-1]["content-state"].(map[string]any)
	if cs["k"] != k2 || cs["e"] != float64(end2.Unix()) || cs["z"] != float64(0) {
		t.Fatalf("the moved card: %v", cs)
	}
	if len(e.broadcastsOn("end")) != 0 {
		t.Fatal("the card past zero was ended")
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k2) != 1 ||
		e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND channel_id = $2`, k2, ch) != 1 {
		t.Fatal("the channel did not move to the new countdown")
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND outcome = 'handed'`, k1) != 1 {
		t.Fatal("the old countdown's end job was not handed")
	}
	// The old countdown stays as its zero left it: ended, not replaced.
	if e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'ended'`, k1) != 1 {
		t.Fatal("the old countdown's state changed")
	}
	if e.count(`SELECT count(*) FROM countdown_device_starts`) != 1 {
		t.Fatal("the move was counted as a start")
	}
	// The old one's end time (zero + 15 min) passes: nothing ends the card.
	e.clock.Set(at2.Add(-76*time.Second + countdowns.Settle + time.Minute))
	e.cdRun()
	if len(e.broadcastsOn("end")) != 0 {
		t.Fatal("the old countdown's end reached the moved card")
	}
}

// Where the card cannot move (a phone before b77 holds it), the card past zero
// ends at once (not at zero + 15 min) and the new countdown starts its own.
func TestCountdownAfterZeroFallsBackEndsTheOldCardAtOnce(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true) // an older build

	k1 := pastZero(t, e, c, ana, atok)
	_, k2, _ := c.start(ana, atok, 1800)
	e.cdRun()
	ends := e.broadcastsOn("end")
	if len(ends) != 1 {
		t.Fatalf("%d end pushes, want the old card's at once", len(ends))
	}
	if _, ok := ends[0]["content-state"].(map[string]any)["k"]; ok {
		t.Fatalf("a fallback end names a countdown: %v", ends[0])
	}
	if n := len(e.laPushes()); n != 2 {
		t.Fatalf("%d push-to-starts, want 1 + 1 for the new countdown", n)
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k1) != 1 ||
		e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k2) != 1 {
		t.Fatal("each countdown keeps its own channel")
	}
	if e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'ended'`, k1) != 1 {
		t.Fatal("the old countdown's state changed")
	}
}

// A phone the new countdown cannot reach (its 6 starts this hour are used)
// keeps the old card to its own end: never none. Nothing ends it early.
func TestCountdownAfterZeroKeepsTheCardWhereTheNewOneCannotStart(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true) // an older build: no move

	k1 := pastZero(t, e, c, ana, atok)
	// Ben's phone used its starts this hour.
	e.exec(`INSERT INTO countdown_device_starts (device_id, at)
		SELECT t.device_id, $2 FROM countdown_targets t, generate_series(1, $3) WHERE t.key = $1`,
		k1, e.clock.Now(), countdowns.DeviceStartsPerHour)
	c.start(ana, atok, 1800)
	e.cdRun()
	if len(e.broadcastsOn("end")) != 0 {
		t.Fatal("the old card ended though the new one cannot start there")
	}
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts, want the first only", n)
	}
	var due time.Time
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT due_at FROM countdown_jobs WHERE key = $1 AND kind = 'end'`, k1).Scan(&due); err != nil {
		t.Fatal(err)
	}
	if due.Before(e.clock.Now()) {
		t.Fatalf("the old card's end moved to %v", due)
	}
}

// A cancelled countdown is never handed over, even before its end push went
// (a phone may have ended its card at the cancel already): its end goes as
// the cancel set it, and the new countdown starts its own card.
func TestCountdownCancelledThenANewOneBeforeTheEndPush(t *testing.T) {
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
	e.clock.Advance(10 * time.Second)
	if r := c.change(ana, atok, map[string]any{"key": k1, "cancel": true}); answer(r) != "accepted" {
		t.Fatalf("cancel: %v", r.Body)
	}
	_, k2, _ := c.start(ana, atok, 900)
	e.cdRun()
	if len(e.broadcastsOn("end")) != 1 {
		t.Fatal("the cancelled card's end did not go")
	}
	if n := len(e.laPushes()); n != 2 {
		t.Fatalf("%d push-to-starts, want 1 + 1 for the new countdown", n)
	}
	if e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1`, k2) != 1 {
		t.Fatal("the new countdown has no channel of its own")
	}
	if e.count(`SELECT count(*) FROM countdowns WHERE key = $1 AND state = 'cancelled'`, k1) != 1 {
		t.Fatal("the cancelled countdown's state changed")
	}
}

// The new start comes between the old one's end time and its zero job (the
// worker had not run yet): the zero job goes with the hand-off, so no Now for
// the old countdown ever reaches the moved card.
func TestCountdownNewStartBeforeTheOldZeroJob(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivityBuild(btok, 0x20, "production", true, true)

	_, k1, _ := c.start(ana, atok, 60)
	e.cdRun()
	e.clock.Advance(61 * time.Second)
	_, k2, _ := c.start(ana, atok, 600)
	e.cdRun()
	for _, aps := range e.broadcastsOn("update") {
		if cs := aps["content-state"].(map[string]any); cs["z"] == float64(1) {
			t.Fatalf("the old countdown's zero reached the card: %v", cs)
		}
	}
	ups := e.broadcastsOn("update")
	if len(ups) == 0 || ups[len(ups)-1]["content-state"].(map[string]any)["k"] != k2 {
		t.Fatal("no update naming the new countdown")
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'zero' AND outcome = 'dropped'`, k1) != 1 {
		t.Fatal("the old zero job was not dropped")
	}
	if len(e.broadcastsOn("end")) != 0 || len(e.laPushes()) != 1 {
		t.Fatal("an end or a second start")
	}
}

// Two senders in a group: another person's countdown after ana's zero is a
// second card, as it should be; ana's card past zero keeps its own end.
func TestCountdownAfterZeroFromAnotherSenderLeavesTheCard(t *testing.T) {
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
	e.friends(ben, cat)
	e.registerActivityBuild(btok, 0x20, "production", true, true)
	e.registerActivityBuild(ctok, 0x30, "production", true, true)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")

	k1 := pastZero(t, e, g, ana, atok)
	starts := len(e.laPushes())
	if r, _, _ := g.start(ben, btok, 600); answer(r) != "accepted" {
		t.Fatalf("ben's countdown: %v", r.Body)
	}
	e.cdRun()
	if len(e.broadcastsOn("end")) != 0 {
		t.Fatal("another sender's countdown ended ana's card")
	}
	if n := len(e.laPushes()) - starts; n < 1 {
		t.Fatal("ben's countdown started no card")
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND done_at IS NULL AND due_at > $2`, k1, e.clock.Now()) != 1 {
		t.Fatal("ana's card past zero lost its own end")
	}
}

// The new countdown is cancelled before its push-to-start goes: the card past
// zero is not ended for nothing; it keeps its own end.
func TestCountdownAfterZeroNewOneCancelledBeforeItsCard(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true) // an older build: no move

	k1 := pastZero(t, e, c, ana, atok)
	_, k2, _ := c.start(ana, atok, 1800)
	if r := c.change(ana, atok, map[string]any{"key": k2, "cancel": true}); answer(r) != "accepted" {
		t.Fatalf("cancel: %v", r.Body)
	}
	e.cdRun()
	if n := len(e.laPushes()); n != 1 {
		t.Fatalf("%d push-to-starts, want the first only", n)
	}
	for _, o := range e.chanOps("broadcast") {
		if apsOf(t, o.B.Payload)["event"] == "end" && e.count(`SELECT count(*) FROM countdown_channels WHERE key = $1 AND channel_id = $2`, k1, o.Channel) == 1 {
			t.Fatal("the card past zero ended for a countdown that never showed")
		}
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'end' AND done_at IS NULL AND due_at > $2`, k1, e.clock.Now()) != 1 {
		t.Fatal("the card past zero lost its own end")
	}
}

// The move's update does not wait for the new countdown's start job (its
// retries for another phone can take minutes, past the old card's settle):
// with that start held back, the moved card still changes at once.
func TestCountdownAfterZeroMoveDoesNotWaitForTheStart(t *testing.T) {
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
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")

	pastZero(t, e, g, ana, atok)
	// Cat's phone can show cards only from now: it needs the new one's start.
	e.registerActivityBuild(ctok, 0x30, "production", true, true)
	_, k2, _ := g.start(ana, atok, 1800)
	e.exec(`UPDATE countdown_jobs SET due_at = $2 WHERE key = $1 AND kind = 'start' AND done_at IS NULL`, k2, e.clock.Now().Add(5*time.Minute))
	updatesBefore := len(e.broadcastsOn("update"))
	e.cdRun()
	ups := e.broadcastsOn("update")
	if len(ups) != updatesBefore+1 || ups[len(ups)-1]["content-state"].(map[string]any)["k"] != k2 {
		t.Fatalf("the moved card waited for the start job: %d updates", len(ups)-updatesBefore)
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'start' AND done_at IS NULL`, k2) != 1 {
		t.Fatal("the held start job ran")
	}
}
