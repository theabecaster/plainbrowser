package claims

import (
	"math/rand/v2"
	"plainbrowser.com/server/internal/ids"

	"sort"
	"time"
)

// §9.2 as pure code: what one check does to the claims of one host. The
// database layer (store.go) loads the claims, calls Plan, settles the
// activation guards it alone can read, and writes the result.

// The states and end reasons of §2.6.
const (
	Pending = "pending"
	Waiting = "waiting"
	Active  = "active"
	Paused  = "paused"
	Ended   = "ended"

	Released       = "released"
	Expired        = "expired"
	Lapsed         = "lapsed"
	Replaced       = "replaced"
	Revoked        = "revoked"
	Denied         = "denied"
	AccountDeleted = "account_deleted"
	Banned         = "banned"
)

// The clocks of §9.1.
const (
	Lease         = 72 * time.Hour      // L10
	Effects       = 7 * 24 * time.Hour  // L11
	Notice        = 24 * time.Hour      // L12
	PendingLife   = 7 * 24 * time.Hour  // L5
	WaitingLife   = 30 * 24 * time.Hour // L6
	FirstLook     = 5 * time.Minute
	firstRecheck  = time.Hour
	secondRecheck = 13 * time.Hour
)

// pendingSteps is when the server looks for a new claim's record by itself:
// while the claim is younger than until, at that very age (every is 0) or
// each every. Past the last step, twice a day.
//
// The first look waits 5 minutes on purpose: a DNS service that is asked
// before the record exists remembers "no record" for as long as the zone
// says (often 5 minutes to an hour), and would hide the new record that long.
var pendingSteps = []struct{ until, every time.Duration }{
	{FirstLook, 0}, {15 * time.Minute, 0}, {30 * time.Minute, 0}, {time.Hour, 0},
	{6 * time.Hour, 30 * time.Minute}, {72 * time.Hour, 2 * time.Hour},
}

func nextPending(now, created time.Time) time.Time {
	age := now.Sub(created)
	for _, s := range pendingSteps {
		switch {
		case age >= s.until:
		case s.every == 0:
			return created.Add(s.until)
		default:
			return now.Add(s.every)
		}
	}
	return now.Add(12 * time.Hour)
}

// Claim is a claim's row as the rules read it. A zero time is SQL NULL.
type Claim struct {
	ID             ids.ID
	Account        ids.ID
	Value          string
	State          string
	EndReason      string
	CreatedAt      time.Time
	ExpiresAt      time.Time
	ActiveAt       time.Time
	ConfirmedUntil time.Time
	EffectsUntil   time.Time
	ReplaceAfter   time.Time
}

// Holds reports whether the claim is the host's holder.
func (c *Claim) Holds() bool { return c.State == Active || c.State == Paused }

// Powers is §2.5's powers clock: active and inside the lease.
func (c *Claim) Powers(now time.Time) bool {
	return c.State == Active && now.Before(c.ConfirmedUntil)
}

// SettingsApply is §2.5's settings clock.
func (c *Claim) SettingsApply(now time.Time) bool {
	return c.Holds() && now.Before(c.EffectsUntil)
}

// ClockEnd is the clock events of §9.2, checked before any proof: the
// reason the claim ends now, or "".
func ClockEnd(c *Claim, now time.Time) string {
	switch c.State {
	case Pending, Waiting:
		if !c.ExpiresAt.IsZero() && !now.Before(c.ExpiresAt) {
			return Expired
		}
	case Active, Paused:
		if !c.EffectsUntil.IsZero() && !now.Before(c.EffectsUntil) {
			return Lapsed
		}
	}
	return ""
}

// Event is one change Plan made, for the log and the pushes.
type Event struct {
	Index  int    // into Outcome.Claims
	Action string // pending, waiting, paused, resumed, ended (active comes from Activate)
}

// Outcome is Plan's answer. Claims are the input, changed in place of a
// copy; Changed marks rows to write.
type Outcome struct {
	Claims  []Claim
	Changed []bool
	Events  []Event
	// Candidates are the indices that may become active, best first
	// (§2.6 "Who takes over"); empty when nobody may. The store tries
	// each in turn against the guards.
	Candidates []int
	// Holder is the index of the holder after the proof events, or -1.
	Holder int
	// Replace: the holder ends `replaced` when a candidate activates.
	Replace bool
	// LookNow: the host must be looked at again at once (a holder ended).
	LookNow bool
}

func (o *Outcome) end(i int, reason string, now time.Time) {
	c := &o.Claims[i]
	c.State, c.EndReason = Ended, reason
	c.ExpiresAt = time.Time{}
	o.Changed[i] = true
	o.Events = append(o.Events, Event{Index: i, Action: Ended})
	if o.Holder == i {
		o.Holder = -1
		o.LookNow = true
	}
}

func renew(c *Claim, now time.Time) {
	c.ConfirmedUntil = now.Add(Lease)
	c.EffectsUntil = now.Add(Effects)
}

// Plan applies one check to the claims of one host (§9.2, in its order).
// verdict gives each claim's verdict for its own value.
func Plan(now time.Time, claims []Claim, verdict func(*Claim) Verdict) *Outcome {
	o := &Outcome{Claims: append([]Claim(nil), claims...), Changed: make([]bool, len(claims)), Holder: -1}
	for i := range o.Claims {
		if o.Claims[i].Holds() {
			o.Holder = i
		}
	}
	// 1. Clock events first, at equality too: nothing that ran out is
	// renewed by this check.
	for i := range o.Claims {
		if r := ClockEnd(&o.Claims[i], now); r != "" {
			o.end(i, r, now)
		}
	}
	vs := make([]Verdict, len(o.Claims))
	for i := range o.Claims {
		if o.Claims[i].State != Ended {
			vs[i] = verdict(&o.Claims[i])
		}
	}
	// 2. The holder's own answer.
	if h := o.Holder; h >= 0 {
		c := &o.Claims[h]
		switch {
		case vs[h] == There:
			if c.State == Paused {
				o.Events = append(o.Events, Event{Index: h, Action: "resumed"})
			}
			c.State = Active
			renew(c, now)
			c.ReplaceAfter = time.Time{}
			o.Changed[h] = true
		case vs[h] == Gone && c.State == Active:
			c.State = Paused
			o.Changed[h] = true
			o.Events = append(o.Events, Event{Index: h, Action: Paused})
		}
	}
	// 3. Waiting and pending claims.
	var there []int
	for i := range o.Claims {
		c := &o.Claims[i]
		switch c.State {
		case Waiting:
			switch vs[i] {
			case There:
				there = append(there, i)
			case Gone:
				c.State = Pending
				c.ExpiresAt = minTime(c.CreatedAt.Add(WaitingLife), now.Add(PendingLife))
				o.Changed[i] = true
				o.Events = append(o.Events, Event{Index: i, Action: Pending})
			}
		case Pending:
			if vs[i] == There {
				there = append(there, i)
			}
		}
	}
	// Ranked: waiting before pending, then the oldest, then the id.
	sort.SliceStable(there, func(a, b int) bool {
		ca, cb := &o.Claims[there[a]], &o.Claims[there[b]]
		if (ca.State == Waiting) != (cb.State == Waiting) {
			return ca.State == Waiting
		}
		if !ca.CreatedAt.Equal(cb.CreatedAt) {
			return ca.CreatedAt.Before(cb.CreatedAt)
		}
		return string(ca.ID[:]) < string(cb.ID[:])
	})
	// 4. Replacement.
	// The holder's record must be gone in this very look: one service that
	// still, or again, sees it leaves the answer unknown.
	if h := o.Holder; h >= 0 && o.Claims[h].State == Paused && vs[h] == Gone && len(there) > 0 {
		c := &o.Claims[h]
		if c.ReplaceAfter.IsZero() {
			c.ReplaceAfter = now.Add(Notice)
			o.Changed[h] = true
		} else if !now.Before(c.ReplaceAfter) {
			o.Replace = true
			o.Candidates = there
		}
	}
	// 5. With no holder, activation.
	if o.Holder < 0 {
		o.Candidates = there
	}
	// Those found but not offered the thread wait.
	offered := map[int]bool{}
	for _, i := range o.Candidates {
		offered[i] = true
	}
	for _, i := range there {
		if !offered[i] {
			o.Wait(i)
		}
	}
	return o
}

// Wait moves a found claim that does not take the thread to waiting.
func (o *Outcome) Wait(i int) {
	c := &o.Claims[i]
	if c.State == Pending {
		c.State = Waiting
		c.ExpiresAt = c.CreatedAt.Add(WaitingLife)
		o.Changed[i] = true
		o.Events = append(o.Events, Event{Index: i, Action: Waiting})
	}
}

// Activate makes candidate i the holder, ending the holder first when the
// outcome replaces it.
func (o *Outcome) Activate(i int, now time.Time) {
	if o.Replace && o.Holder >= 0 {
		o.end(o.Holder, Replaced, now)
		o.LookNow = false // the thread has its new holder
	}
	c := &o.Claims[i]
	c.State = Active
	c.ActiveAt = now
	c.ExpiresAt = time.Time{}
	c.ReplaceAfter = time.Time{}
	renew(c, now)
	o.Changed[i] = true
	o.Holder = i
	o.Events = append(o.Events, Event{Index: i, Action: Active})
}

// Refuse settles a candidate the guards refused: the cap keeps it waiting;
// denied or banned ends it.
func (o *Outcome) Refuse(i int, reason string, now time.Time) {
	if reason == "" {
		o.Wait(i)
		return
	}
	o.end(i, reason, now)
}

// NextLook is the host's next look after an outcome (§2.5 "When it
// looks"): the earliest of what its live claims need. jitter returns a
// duration in [0, n).
func NextLook(now time.Time, claims []Claim, holderVerdict Verdict, retryOK bool, jitter func(time.Duration) time.Duration) time.Time {
	var next time.Time
	take := func(t time.Time) {
		if next.IsZero() || t.Before(next) {
			next = t
		}
	}
	live := false
	for i := range claims {
		c := &claims[i]
		switch c.State {
		case Active:
			live = true
			switch {
			case now.Before(c.ActiveAt.Add(firstRecheck)):
				take(c.ActiveAt.Add(firstRecheck))
			case now.Before(c.ActiveAt.Add(secondRecheck)):
				take(c.ActiveAt.Add(secondRecheck))
			default:
				take(now.Add(22*time.Hour + jitter(4*time.Hour)))
			}
			if holderVerdict == Unknown && retryOK {
				take(now.Add(15*time.Minute + jitter(75*time.Minute)))
			}
		case Paused:
			live = true
			take(now.Add(6 * time.Hour))
		case Waiting:
			live = true
			take(now.Add(24 * time.Hour))
		case Pending:
			live = true
			take(nextPending(now, c.CreatedAt))
		}
		if (c.State == Pending || c.State == Waiting) && !c.ExpiresAt.IsZero() {
			take(c.ExpiresAt)
		}
		if c.Holds() && !c.EffectsUntil.IsZero() {
			take(c.EffectsUntil)
		}
		if c.State == Paused && c.ReplaceAfter.After(now) {
			take(c.ReplaceAfter) // once it has passed, the paused schedule rules
		}
	}
	if !live {
		return now.Add(24 * time.Hour)
	}
	return next
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

// Jitter is the production jitter: a uniform duration in [0, n).
func Jitter(n time.Duration) time.Duration {
	if n <= 0 {
		return 0
	}
	return time.Duration(rand.Int64N(int64(n)))
}
