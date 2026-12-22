package claims

import (
	"plainbrowser.com/server/internal/ids"

	"testing"
	"time"
)

var m0 = time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

func claim(id byte, state string, created time.Time) Claim {
	c := Claim{ID: ids.ID{id}, Account: ids.ID{100 + id}, Value: string(rune('a' + id)), State: state, CreatedAt: created}
	switch state {
	case Pending:
		c.ExpiresAt = created.Add(PendingLife)
	case Waiting:
		c.ExpiresAt = created.Add(WaitingLife)
	case Active, Paused:
		c.ActiveAt = created
		c.ConfirmedUntil = created.Add(Lease)
		c.EffectsUntil = created.Add(Effects)
	}
	return c
}

// verdicts maps a claim's id byte to its verdict; others Unknown.
func verdicts(m map[byte]Verdict) func(*Claim) Verdict {
	return func(c *Claim) Verdict { return m[c.ID[0]] }
}

// activateFirst settles candidates as a store with no refusals would.
func activateFirst(o *Outcome, now time.Time) {
	if len(o.Candidates) > 0 {
		o.Activate(o.Candidates[0], now)
		for _, i := range o.Candidates[1:] {
			o.Wait(i)
		}
	}
}

// S5: pending, There, no holder: active with both clocks.
func TestPlanActivates(t *testing.T) {
	cs := []Claim{claim(1, Pending, m0)}
	now := m0.Add(time.Hour)
	o := Plan(now, cs, verdicts(map[byte]Verdict{1: There}))
	activateFirst(o, now)
	c := o.Claims[0]
	if c.State != Active || !c.ConfirmedUntil.Equal(now.Add(Lease)) || !c.EffectsUntil.Equal(now.Add(Effects)) || !c.ExpiresAt.IsZero() || !c.ActiveAt.Equal(now) {
		t.Fatalf("%+v", c)
	}
}

// S6: a found claim while a holder is active waits 30 days from its start.
func TestPlanWaits(t *testing.T) {
	cs := []Claim{claim(1, Active, m0), claim(2, Pending, m0.Add(time.Hour))}
	now := m0.Add(2 * time.Hour)
	o := Plan(now, cs, verdicts(map[byte]Verdict{1: There, 2: There}))
	if len(o.Candidates) != 0 || o.Claims[1].State != Waiting || !o.Claims[1].ExpiresAt.Equal(cs[1].CreatedAt.Add(WaitingLife)) {
		t.Fatalf("%+v %v", o.Claims[1], o.Candidates)
	}
}

// S7, S8: gone pauses; back resumes with renewed clocks.
func TestPlanPauseResume(t *testing.T) {
	cs := []Claim{claim(1, Active, m0)}
	o := Plan(m0.Add(time.Hour), cs, verdicts(map[byte]Verdict{1: Gone}))
	if o.Claims[0].State != Paused || o.Events[0].Action != Paused {
		t.Fatalf("%+v", o.Claims[0])
	}
	now := m0.Add(30 * time.Hour)
	o = Plan(now, o.Claims, verdicts(map[byte]Verdict{1: There}))
	if c := o.Claims[0]; c.State != Active || !c.EffectsUntil.Equal(now.Add(Effects)) || o.Events[0].Action != "resumed" {
		t.Fatalf("%+v", c)
	}
}

// S9: no confirmation for 72 hours: powers stop by the clock, settings go
// on, nothing stored changes.
func TestPowersByClock(t *testing.T) {
	c := claim(1, Active, m0)
	if !c.Powers(m0.Add(Lease-time.Second)) || c.Powers(m0.Add(Lease)) {
		t.Fatal("lease")
	}
	if !c.SettingsApply(m0.Add(Effects-time.Second)) || c.SettingsApply(m0.Add(Effects)) {
		t.Fatal("effects")
	}
	o := Plan(m0.Add(Lease+time.Hour), []Claim{c}, verdicts(nil))
	if o.Changed[0] {
		t.Fatal("unknown changed the claim")
	}
}

// S10: settings ran out with the job stopped; a later check that finds the
// record ends the claim instead of renewing it, at equality too.
func TestPlanClockBeforeProof(t *testing.T) {
	for _, at := range []time.Duration{Effects, Effects + 24*time.Hour} {
		for _, st := range []string{Active, Paused} {
			c := claim(1, st, m0)
			o := Plan(m0.Add(at), []Claim{c}, verdicts(map[byte]Verdict{1: There}))
			activateFirst(o, m0.Add(at))
			if got := o.Claims[0]; got.State != Ended || got.EndReason != Lapsed {
				t.Fatalf("%s at %v: %+v", st, at, got)
			}
		}
	}
}

// S12, S14, S15: replacement after the notice; rivals never move the
// deadline; the holder's return clears it.
func TestPlanReplacement(t *testing.T) {
	h := claim(1, Paused, m0)
	r := claim(2, Waiting, m0.Add(time.Hour))
	now := m0.Add(2 * time.Hour)
	o := Plan(now, []Claim{h, r}, verdicts(map[byte]Verdict{1: Gone, 2: There}))
	deadline := now.Add(Notice)
	if !o.Claims[0].ReplaceAfter.Equal(deadline) || len(o.Candidates) != 0 {
		t.Fatalf("%+v", o.Claims[0])
	}
	// S14: the rival leaves and comes back; the deadline stays.
	o = Plan(now.Add(time.Hour), o.Claims, verdicts(map[byte]Verdict{1: Gone, 2: Gone}))
	o = Plan(now.Add(2*time.Hour), o.Claims, verdicts(map[byte]Verdict{1: Gone, 2: There}))
	activateFirst(o, now.Add(2*time.Hour))
	if !o.Claims[0].ReplaceAfter.Equal(deadline) || o.Claims[1].State != Waiting {
		t.Fatalf("deadline moved: %+v", o.Claims)
	}
	// S12: at the deadline, with the rival found, the holder is replaced.
	o = Plan(deadline, o.Claims, verdicts(map[byte]Verdict{1: Gone, 2: There}))
	activateFirst(o, deadline)
	if o.Claims[0].State != Ended || o.Claims[0].EndReason != Replaced || o.Claims[1].State != Active || o.Holder != 1 {
		t.Fatalf("%+v", o.Claims)
	}
	// S15: the holder back before the deadline clears it.
	o = Plan(now, []Claim{h, r}, verdicts(map[byte]Verdict{1: Gone, 2: There}))
	o = Plan(now.Add(time.Hour), o.Claims, verdicts(map[byte]Verdict{1: There, 2: There}))
	if o.Claims[0].State != Active || !o.Claims[0].ReplaceAfter.IsZero() || o.Claims[1].State != Waiting {
		t.Fatalf("%+v", o.Claims)
	}
}

// At the deadline a service that sees the holder's record again keeps the
// holder: the look must say it is gone.
func TestPlanReplacementNeedsHolderGone(t *testing.T) {
	h := claim(1, Paused, m0)
	h.ReplaceAfter = m0.Add(time.Hour)
	r := claim(2, Waiting, m0)
	o := Plan(m0.Add(2*time.Hour), []Claim{h, r}, verdicts(map[byte]Verdict{2: There}))
	if o.Replace || len(o.Candidates) != 0 || o.Claims[0].State != Paused {
		t.Fatalf("%+v", o.Claims[0])
	}
}

// S13: at the deadline the rival is unknown: no change, then the holder
// lapses at its own clock.
func TestPlanReplacementNeedsRival(t *testing.T) {
	h := claim(1, Paused, m0)
	h.ReplaceAfter = m0.Add(time.Hour)
	r := claim(2, Waiting, m0)
	o := Plan(m0.Add(2*time.Hour), []Claim{h, r}, verdicts(map[byte]Verdict{1: Gone}))
	if o.Replace || o.Claims[0].State != Paused {
		t.Fatalf("%+v", o.Claims[0])
	}
	o = Plan(m0.Add(Effects), o.Claims, verdicts(map[byte]Verdict{1: Gone}))
	if o.Claims[0].EndReason != Lapsed || !o.LookNow {
		t.Fatalf("%+v", o.Claims[0])
	}
}

// S16: no holder; waiting before pending, the oldest first.
func TestPlanRanking(t *testing.T) {
	cs := []Claim{claim(1, Pending, m0), claim(2, Waiting, m0.Add(time.Hour)), claim(3, Pending, m0.Add(-time.Hour))}
	now := m0.Add(2 * time.Hour)
	o := Plan(now, cs, verdicts(map[byte]Verdict{1: There, 2: There, 3: There}))
	if len(o.Candidates) != 3 || o.Candidates[0] != 1 || o.Candidates[1] != 2 || o.Candidates[2] != 0 {
		t.Fatalf("%v", o.Candidates)
	}
	activateFirst(o, now)
	if o.Claims[1].State != Active || o.Claims[0].State != Waiting || o.Claims[2].State != Waiting {
		t.Fatalf("%+v", o.Claims)
	}
}

// S17: waiting, gone at day 29: pending until day 30, not day 36.
func TestPlanWaitingFallsBack(t *testing.T) {
	c := claim(1, Waiting, m0)
	now := m0.Add(29 * 24 * time.Hour)
	o := Plan(now, []Claim{c}, verdicts(map[byte]Verdict{1: Gone}))
	if got := o.Claims[0]; got.State != Pending || !got.ExpiresAt.Equal(m0.Add(WaitingLife)) {
		t.Fatalf("%+v", got)
	}
	o = Plan(m0.Add(WaitingLife), o.Claims, verdicts(map[byte]Verdict{1: There}))
	if o.Claims[0].EndReason != Expired {
		t.Fatalf("%+v", o.Claims[0])
	}
}

// S18: a pending claim at its 7 days ends even if this check finds it.
func TestPlanPendingExpiresFirst(t *testing.T) {
	c := claim(1, Pending, m0)
	o := Plan(m0.Add(PendingLife), []Claim{c}, verdicts(map[byte]Verdict{1: There}))
	if len(o.Candidates) != 0 || o.Claims[0].EndReason != Expired {
		t.Fatalf("%+v", o.Claims[0])
	}
}

// Refusals at activation: the cap keeps it waiting; a ban ends it.
func TestPlanRefuse(t *testing.T) {
	cs := []Claim{claim(1, Pending, m0), claim(2, Pending, m0.Add(time.Minute))}
	now := m0.Add(time.Hour)
	o := Plan(now, cs, verdicts(map[byte]Verdict{1: There, 2: There}))
	o.Refuse(o.Candidates[0], "", now)
	o.Activate(o.Candidates[1], now)
	if o.Claims[0].State != Waiting || o.Claims[1].State != Active {
		t.Fatalf("%+v", o.Claims)
	}
	o = Plan(now, cs, verdicts(map[byte]Verdict{1: There}))
	o.Refuse(o.Candidates[0], Banned, now)
	if o.Claims[0].EndReason != Banned {
		t.Fatal("not banned")
	}
}

// The schedule of §2.5.
func TestNextLook(t *testing.T) {
	none := func(time.Duration) time.Duration { return 0 }
	p := claim(1, Pending, m0)
	if got := NextLook(m0, []Claim{p}, Unknown, true, none); !got.Equal(m0.Add(FirstLook)) {
		t.Errorf("new pending: %v", got)
	}
	if got := NextLook(m0.Add(20*time.Minute), []Claim{p}, Unknown, true, none); !got.Equal(m0.Add(30 * time.Minute)) {
		t.Errorf("pending at 20 min: %v", got)
	}
	for _, c := range []struct{ age, wait time.Duration }{
		{5 * time.Minute, 10 * time.Minute}, {15 * time.Minute, 15 * time.Minute}, {time.Hour, 30 * time.Minute},
		{6 * time.Hour, 2 * time.Hour}, {72 * time.Hour, 12 * time.Hour},
	} {
		at := m0.Add(c.age)
		if got := NextLook(at, []Claim{p}, Unknown, true, none); !got.Equal(at.Add(c.wait)) {
			t.Errorf("pending at %v: next in %v, want %v", c.age, got.Sub(at), c.wait)
		}
	}
	a := claim(2, Active, m0)
	if got := NextLook(m0.Add(time.Minute), []Claim{a}, There, true, none); !got.Equal(m0.Add(time.Hour)) {
		t.Errorf("new holder: %v", got)
	}
	if got := NextLook(m0.Add(2*time.Hour), []Claim{a}, There, true, none); !got.Equal(m0.Add(13 * time.Hour)) {
		t.Errorf("second re-check: %v", got)
	}
	now := m0.Add(20 * time.Hour)
	if got := NextLook(now, []Claim{a}, Unknown, true, none); !got.Equal(now.Add(15 * time.Minute)) {
		t.Errorf("retry: %v", got)
	}
	if got := NextLook(now, []Claim{a}, Unknown, false, none); !got.Equal(now.Add(22 * time.Hour)) {
		t.Errorf("no retry left: %v", got)
	}
}

// A passed notice no longer drives the schedule (no look every minute).
func TestNextLookPassedNotice(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	c := Claim{State: Paused, ActiveAt: now.Add(-5 * 24 * time.Hour), ConfirmedUntil: now.Add(-time.Hour),
		EffectsUntil: now.Add(5 * 24 * time.Hour), ReplaceAfter: now.Add(-time.Minute)}
	if got := NextLook(now, []Claim{c}, Gone, true, func(time.Duration) time.Duration { return 0 }); !got.Equal(now.Add(6 * time.Hour)) {
		t.Fatalf("next look %s", got)
	}
}
