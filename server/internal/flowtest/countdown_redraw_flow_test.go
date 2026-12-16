package flowtest_test

import (
	"testing"
	"time"

	"plainbrowser.com/server/internal/countdowns"
)

// countdown-card-closed (2026-12-15): a card drawn before its phone wrote the
// words (the notification extension, or a woken Plain) draws them at its next
// update. The server sends one: a priority-5 update RedrawAfterStart after the
// push-to-start, the published content again with a new stamp.

func redrawEnv(t *testing.T) (*env, *chat, *person, string) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerActivity(btok, 0x20, "production", true)
	return e, c, ana, atok
}

func TestCountdownRedrawOnceAfterTheStart(t *testing.T) {
	e, c, ana, atok := redrawEnv(t)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	end := start.Add(300 * time.Second)
	e.cdRun()
	if len(e.laPushes()) != 1 || len(e.chanOps("broadcast")) != 0 {
		t.Fatalf("start: %d push-to-starts, %d broadcasts", len(e.laPushes()), len(e.chanOps("broadcast")))
	}
	ch := e.chanOps("create")[0].Channel
	var w0 int64
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT published_w FROM countdowns WHERE key = $1`, key).Scan(&w0); err != nil {
		t.Fatal(err)
	}
	e.clock.Set(start.Add(countdowns.RedrawAfterStart - time.Second))
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 0 {
		t.Fatalf("%d broadcasts before the redraw is due", n)
	}
	e.clock.Set(start.Add(countdowns.RedrawAfterStart + time.Second))
	e.cdRun()
	bc := e.chanOps("broadcast")
	if len(bc) != 1 || bc[0].Channel != ch || bc[0].B.Priority != 10 {
		t.Fatalf("redraw: %+v", bc)
	}
	aps := apsOf(t, bc[0].B.Payload)
	cs := aps["content-state"].(map[string]any)
	if aps["event"] != "update" || cs["e"] != float64(end.Unix()) || cs["z"] != float64(0) {
		t.Fatalf("redraw payload: %s", bc[0].B.Payload)
	}
	if w, _ := cs["w"].(float64); int64(w) <= w0 {
		t.Fatalf("redraw stamp %v not above the start's %d", cs["w"], w0)
	}
	if _, ok := aps["alert"]; ok {
		t.Fatalf("a redraw carries no alert: %s", bc[0].B.Payload)
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'redraw' AND outcome = 'sent'`, key) != 1 {
		t.Fatal("redraw job not done as sent")
	}
	if e.count(`SELECT coalesce(sum(channel_pushes), 0) FROM countdown_usage`) < 1 {
		t.Fatal("the redraw is not counted")
	}
	// Once only: nothing more until zero.
	e.clock.Set(start.Add(2 * time.Minute))
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 1 {
		t.Fatalf("%d broadcasts after the redraw", n)
	}
	// Zero still comes as before.
	e.clock.Set(end)
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 2 {
		t.Fatalf("zero: %d broadcasts", n)
	}
}

// A +5 sent (or waiting to go) since the start redraws the card itself.
func TestCountdownRedrawSkippedAfterAChange(t *testing.T) {
	e, c, ana, atok := redrawEnv(t)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	e.cdRun()
	e.clock.Set(start.Add(10 * time.Second))
	if r := c.change(ana, atok, map[string]any{"key": key, "add_s": 300}); answer(r) != "accepted" {
		t.Fatalf("+5: %v", r.Body)
	}
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 1 {
		t.Fatalf("+5: %d broadcasts", n)
	}
	e.clock.Set(start.Add(countdowns.RedrawAfterStart + 5*time.Second))
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 1 {
		t.Fatalf("%d broadcasts: the redraw went after a change", n)
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'redraw' AND outcome = 'superseded'`, key) != 1 {
		t.Fatal("redraw not superseded")
	}
}

// A countdown cancelled before the redraw gets none.
func TestCountdownRedrawNotAfterCancel(t *testing.T) {
	e, c, ana, atok := redrawEnv(t)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	e.cdRun()
	e.clock.Set(start.Add(5 * time.Second))
	if r := c.change(ana, atok, map[string]any{"key": key, "cancel": true}); answer(r) != "accepted" {
		t.Fatalf("cancel: %v", r.Body)
	}
	e.cdRun()
	before := len(e.chanOps("broadcast"))
	e.clock.Set(start.Add(countdowns.RedrawAfterStart + 5*time.Second))
	e.cdRun()
	for _, b := range e.chanOps("broadcast")[before:] {
		if apsOf(t, b.B.Payload)["event"] == "update" {
			t.Fatalf("an update after the cancel: %s", b.B.Payload)
		}
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'redraw' AND outcome = 'sent'`, key) != 0 {
		t.Fatal("redraw sent after a cancel")
	}
}

// A redraw a restart interrupted (claimed, never finished) is not sent again.
func TestCountdownRedrawNeverTwice(t *testing.T) {
	e, c, ana, atok := redrawEnv(t)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	e.cdRun()
	// As a server that claimed it and died before the send was recorded leaves it.
	if _, err := e.app.Pool.Exec(t.Context(), `UPDATE countdown_jobs SET attempts = 1, claimed_at = $2, claim = 7 WHERE key = $1 AND kind = 'redraw'`,
		key, start.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	e.clock.Set(start.Add(countdowns.RedrawAfterStart + 5*time.Second))
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 0 {
		t.Fatalf("%d broadcasts: a redraw went twice", n)
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'redraw' AND outcome = 'once'`, key) != 1 {
		t.Fatal("interrupted redraw not ended as once")
	}
}

// A change waiting to go, whatever its due time (a retry in backoff), makes the redraw
// unnecessary: it never publishes content the change has not sent.
func TestCountdownRedrawSkippedWhileAChangeWaits(t *testing.T) {
	e, c, ana, atok := redrawEnv(t)
	start := e.clock.Now()
	_, key, _ := c.start(ana, atok, 300)
	e.cdRun()
	if _, err := e.app.Pool.Exec(t.Context(), `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
		key, start.Add(10*time.Minute), start.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	e.clock.Set(start.Add(countdowns.RedrawAfterStart + 5*time.Second))
	e.cdRun()
	if n := len(e.chanOps("broadcast")); n != 0 {
		t.Fatalf("%d broadcasts: the redraw went while a change waits", n)
	}
	if e.count(`SELECT count(*) FROM countdown_jobs WHERE key = $1 AND kind = 'redraw' AND outcome = 'superseded'`, key) != 1 {
		t.Fatal("redraw not superseded by a waiting change")
	}
}
