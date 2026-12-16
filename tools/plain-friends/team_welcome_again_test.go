package main

import (
	"testing"
	"time"
)

// Every account has the Plain Team chat (owner, 2026-12-16): a welcome that
// failed for good, or went to nobody, is sent again when the server greets
// again (it re-arms only while no message of Plain Team's reached the
// person), once, across a restart; one sent, one the person answered first,
// and one the server cancelled never go again.

func welcomes(t *testing.T, fx *teamFixture, p *testPerson) int {
	t.Helper()
	bodies, _ := fx.fs.opened(t, p)
	n := 0
	for _, b := range bodies {
		if b["t"] == "text" {
			n++
		}
	}
	return n
}

func TestTeamFailedWelcomeGoesAgainOnce(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	// Refused for good: failed.
	fx.fs.mu.Lock()
	fx.fs.refuseBundles = `{"error":"not_member"}`
	fx.fs.mu.Unlock()
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome' AND state = 'failed'`); n != 1 {
		t.Fatalf("failed %d", n)
	}
	fx.fs.mu.Lock()
	fx.fs.refuseBundles = ""
	fx.fs.mu.Unlock()
	// The server greets again (a day later): armed again, then the bot restarts
	// before it sends, and the row comes a second time.
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	fx.open()
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	fx.clock.add(time.Minute)
	fx.team.runOutbox(fx.ctx, fx.f)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := welcomes(t, fx, p); n != 1 {
		t.Fatalf("welcomes %d", n)
	}
	// Sent: a team_greet again (a second replica's row, a restart) sends nothing.
	fx.open()
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	fx.clock.add(time.Minute)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := welcomes(t, fx, p); n != 1 {
		t.Fatalf("welcomes after sent %d", n)
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'welcome'`); n != 1 {
		t.Fatalf("outbox rows %d", n)
	}
}

func TestTeamWelcomeToNobodyGoesAgain(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.db.Exec(`UPDATE outbox SET state = 'skipped', note = ? WHERE kind = 'welcome'`, errNoAudience.Error())
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := welcomes(t, fx, p); n != 1 {
		t.Fatalf("welcomes %d", n)
	}
}

func TestTeamWelcomeNotAgainWhenFinal(t *testing.T) {
	fx := newTeamFixture(t)
	for _, note := range []string{"they wrote first", "greeting cancelled by the server", "expired"} {
		p := fx.fs.person()
		fx.team.onGreet(fx.ctx, fx.f, p.id)
		fx.team.db.Exec(`UPDATE outbox SET state = 'skipped', note = ? WHERE key = ?`, note, "welcome-"+p.id.String())
		fx.team.onGreet(fx.ctx, fx.f, p.id)
		fx.team.runOutbox(fx.ctx, fx.f)
		if n := welcomes(t, fx, p); n != 0 {
			t.Fatalf("%s: welcomes %d", note, n)
		}
	}
	// A failed one whose person wrote since: no welcome, the bot answers instead.
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.db.Exec(`UPDATE outbox SET state = 'failed' WHERE key = ?`, "welcome-"+p.id.String())
	if err := fx.deliver(p, `{"t":"text","text":"hello?"}`); err != nil {
		t.Fatal(err)
	}
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := fx.count(`SELECT count(*) FROM outbox WHERE key = ? AND state = 'sent'`, "welcome-"+p.id.String()); n != 0 {
		t.Fatalf("wrote first: welcome sent")
	}
}

// A welcome that landed while its answer was lost, then ended failed: a
// team_greet row queued before it landed arms it again under the same client
// id, and the server's duplicate answer means no second welcome.
func TestTeamLandedWelcomeNotSentTwice(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.fs.failNext = 1 // stored, then answered 503
	fx.team.runOutbox(fx.ctx, fx.f)
	fx.team.db.Exec(`UPDATE outbox SET state = 'failed', note = '503' WHERE kind = 'welcome'`)
	fx.open()
	if err := fx.team.onGreet(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	fx.clock.add(time.Minute)
	fx.team.runOutbox(fx.ctx, fx.f)
	fx.team.runOutbox(fx.ctx, fx.f)
	if n := welcomes(t, fx, p); n != 1 {
		t.Fatalf("welcomes %d", n)
	}
}
