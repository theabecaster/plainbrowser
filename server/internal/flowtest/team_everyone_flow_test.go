package flowtest_test

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/protocol"
)

// Plain Team for every account (owner, 2026-12-16: "once it's live all users
// should have plain team as a thread on messages"): the first identity of an
// account from before Plain Team, the daily re-arm of a greeting that could
// not be done, and the hourly backfill. A block, a ban and a chat the person
// deleted stay final, and nobody is greeted twice.

// An account from before Plain Team that blocked it (a block row written
// before its first identity, as a block made on another server state would
// leave), or is a review account, is not made a friend at its first identity.
func TestTeamFirstIdentityKeepsBlocksAndReview(t *testing.T) {
	e, team, td := teamEnv(t)
	var ann *person
	var atok string
	e.beforeTeam(team, func() { ann, _, atok = e.signUp("ann") })
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, ann.account, team.account, e.clock.Now())
	ann.first(atok)
	if e.friendsWithTeam(team, ann) || e.greets(td, ann) != 0 {
		t.Fatal("an account that blocked Plain Team became its friend")
	}
	// An account whose greeting was cancelled (a block since lifted) is never befriended again.
	var bob *person
	var btok string
	e.beforeTeam(team, func() { bob, _, btok = e.signUp("bob") })
	e.exec(`INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at, cancelled_at) VALUES ($1, 'cancelled', 'block', $2, $2, $2)`,
		bob.account, e.clock.Now())
	bob.first(btok)
	if e.friendsWithTeam(team, bob) || e.greets(td, bob) != 0 {
		t.Fatal("a cancelled greeting was made again")
	}
	// A review account (made before Plain Team, its review flag set) is not
	// befriended at its first identity.
	var rev *person
	var rtok string
	e.beforeTeam(team, func() { rev, _, rtok = e.signUp("rev") })
	e.exec(`INSERT INTO email_identities (account_id, email, created_at, verified_at, review) VALUES ($1, 'rev@plainbrowser.com', $2, $2, true)`,
		rev.account, e.clock.Now())
	rev.first(rtok)
	if e.friendsWithTeam(team, rev) || e.greets(td, rev) != 0 {
		t.Fatal("a review account was befriended")
	}
	// Banned before any greeting, then unbanned: never befriended or greeted.
	var cal *person
	var cpk *passkey
	e.beforeTeam(team, func() { cal, cpk, _ = e.signUp("cal") })
	e.mustOps("ban", cal.account.String(), "--rule", "4", "--reason", "account")
	if st, _ := e.greeting(cal); st != "cancelled" {
		t.Fatalf("a ban before any greeting left %q", st)
	}
	e.mustOps("unban", cal.account.String())
	e.clock.Advance(2 * time.Minute)
	tok, r := e.passkeySignIn(cpk)
	e.want(r, 200, "")
	cal.first(tok)
	e.run("team_backfill")
	if e.friendsWithTeam(team, cal) || e.greets(td, cal) != 0 {
		t.Fatal("an unbanned account was greeted")
	}
}

// A greeting armed again is queued once, with two server replicas running
// the job at the same moment, and a welcome that lands ends it for good.
func TestTeamRearmOnceAcrossReplicas(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.exec(`UPDATE team_greetings SET state = 'expired', tries = 3 WHERE account_id = $1`, ana.account)
	e.clock.Advance(25 * time.Hour)
	other := &devices.Service{Pool: e.app.Pool, Clock: e.clock, Auth: e.app.Auth}
	var wg sync.WaitGroup
	errs := make([]error, 4)
	for i := range errs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if i%2 == 0 {
				errs[i] = e.app.Devs.RequeueGreetings(context.Background())
			} else {
				errs[i] = other.RequeueGreetings(context.Background())
			}
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if st, tries := e.greeting(ana); st != "pending" || tries != 0 || e.greets(td, ana) != 2 {
		t.Fatalf("armed: %q tries %d rows %d", st, tries, e.greets(td, ana))
	}
	// The welcome lands: done, never armed or greeted again.
	c := e.dmChat(team, td, ana)
	c.say(team, td.token, protocol.NotifyNormal)
	if st, _ := e.greeting(ana); st != "done" {
		t.Fatalf("after the welcome: %q", st)
	}
	for i := 0; i < 3; i++ {
		e.clock.Advance(25 * time.Hour)
		e.run("team_greetings")
		e.run("team_backfill")
	}
	if st, _ := e.greeting(ana); st != "done" || e.greets(td, ana) != 2 {
		t.Fatalf("after the welcome and three days: %q rows %d", st, e.greets(td, ana))
	}
	_ = ad
}

// A chat the person deleted stays deleted: the delete is the phone's, so
// the server still holds Plain Team's message, and a greeting expired
// beside it (a welcome that landed after the tries ran out) is never armed
// again; the backfill skips the account (it has the DM).
func TestTeamDeletedChatStaysDeleted(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	e.exec(`UPDATE team_greetings SET state = 'expired', tries = 3 WHERE account_id = $1`, ana.account)
	c := e.dmChat(team, td, ana)
	c.say(team, td.token, protocol.NotifyNormal) // landed late: the greeting is done
	if st, _ := e.greeting(ana); st != "done" {
		t.Fatalf("a late welcome: %q", st)
	}
	// Even an expired row beside the chat (state forced) is never armed.
	e.exec(`UPDATE team_greetings SET state = 'expired' WHERE account_id = $1`, ana.account)
	for i := 0; i < 3; i++ {
		e.clock.Advance(25 * time.Hour)
		e.run("team_greetings")
		e.run("team_backfill")
	}
	if st, _ := e.greeting(ana); st != "expired" || e.greets(td, ana) != 1 {
		t.Fatalf("a deleted chat greeted again: %q rows %d", st, e.greets(td, ana))
	}
}

// A block either way and a ban stay final: never armed again, never
// backfilled, whatever days pass; an unblock changes nothing.
func TestTeamBlockAndBanStayFinal(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.mustOps("ban", "@ben", "--rule", "4", "--reason", "account")
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.want(e.call("PUT", "/v1/blocks/"+cat.account.String(), td.token, nil), 204, "")
	for i := 0; i < 3; i++ {
		e.clock.Advance(25 * time.Hour)
		e.run("team_greetings")
		e.run("team_backfill")
	}
	for _, p := range []*person{ana, ben, cat} {
		if st, _ := e.greeting(p); st != "cancelled" || e.greets(td, p) != 0 {
			t.Fatalf("%s: %q rows %d", p.account, st, e.greets(td, p))
		}
	}
	// Starting expired: a block then an unblock, and a ban then an unban,
	// end the greeting for good too.
	dan, _, dtok := e.signUp("dan")
	dd := dan.first(dtok)
	eve, _, etok := e.signUp("eve")
	eve.first(etok)
	e.exec(`UPDATE team_greetings SET state = 'expired', tries = 3 WHERE account_id = ANY($1)`, []any{dan.account, eve.account})
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), dd.token, nil), 204, "")
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), dd.token, nil), 204, "")
	e.mustOps("ban", eve.account.String(), "--rule", "4", "--reason", "account")
	e.mustOps("unban", eve.account.String())
	for i := 0; i < 3; i++ {
		e.clock.Advance(25 * time.Hour)
		e.run("team_greetings")
		e.run("team_backfill")
	}
	for _, p := range []*person{dan, eve} {
		if st, _ := e.greeting(p); st != "cancelled" || e.greets(td, p) != 0 { // the cancel voids the queued row
			t.Fatalf("%s after expired: %q rows %d", p.account, st, e.greets(td, p))
		}
	}
}

// The person writes first while the greeting is expired: it is done, and
// never armed again.
func TestTeamExpiredGreetingDoneWhenPersonWrites(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.exec(`UPDATE team_greetings SET state = 'expired', tries = 3 WHERE account_id = $1`, ana.account)
	c := e.dmChat(ana, ad, team)
	c.say(ana, ad.token, protocol.NotifyNormal)
	if st, _ := e.greeting(ana); st != "done" {
		t.Fatalf("%q", st)
	}
	e.clock.Advance(25 * time.Hour)
	e.run("team_greetings")
	if st, _ := e.greeting(ana); st != "done" || e.greets(td, ana) != 0 {
		t.Fatalf("%q rows %d", st, e.greets(td, ana))
	}
}

// The team_backfill job greets accounts from before Plain Team seen in the
// last 14 days, in the command's 200 a day; one away longer is greeted the
// hour after it is seen again; no Plain Team, nothing and no error. It waits
// until Plain Team has a live device and has delivered one welcome it wrote
// (not a greeting done because the person wrote first); the command does not
// wait, so the owner's own check opens it.
func TestTeamBackfillJob(t *testing.T) {
	e, team, td := teamEnv(t)
	var own, ana, ben *person
	e.beforeTeam(team, func() {
		var otok, atok, btok string
		own, _, otok = e.signUp("own")
		own.first(otok)
		ana, _, atok = e.signUp("ana")
		ana.first(atok)
		ben, _, btok = e.signUp("ben")
		ben.first(btok)
	})
	e.exec(`UPDATE sessions SET last_seen_at = $2 WHERE account_id = $1`, ben.account, e.clock.Now().Add(-20*24*time.Hour))
	if out := e.mustOps("team", "backfill", "--dry-run"); !strings.Contains(out, "would greet 2 of 2 eligible") {
		t.Fatalf("dry run:\n%s", out)
	}
	// Closed: no welcome delivered yet.
	e.run("team_backfill")
	if e.friendsWithTeam(team, ana) || e.friendsWithTeam(team, own) {
		t.Fatal("the job ran before Plain Team delivered a welcome")
	}
	// A greeting done because the person wrote first does not open it.
	pat, _, ptok := e.signUp("pat")
	pd := pat.first(ptok)
	pc := e.dmChat(pat, pd, team)
	pc.say(pat, pd.token, protocol.NotifyNormal)
	pc.say(team, td.token, protocol.NotifyNormal) // the bot's answer
	if st, _ := e.greeting(pat); st != "done" {
		t.Fatalf("pat %q", st)
	}
	e.run("team_backfill")
	if e.friendsWithTeam(team, ana) {
		t.Fatal("the job opened on a greeting the person ended by writing")
	}
	// The owner's own check: the command greets him, Plain Team's welcome lands.
	if out := e.mustOps("team", "backfill", "--account", own.account.String()); !strings.Contains(out, "greeted 1 of 1 eligible") {
		t.Fatalf("--account:\n%s", out)
	}
	oc := e.dmChat(team, td, own)
	oc.say(team, td.token, protocol.NotifyNormal)
	if st, _ := e.greeting(own); st != "done" {
		t.Fatalf("own %q", st)
	}
	// Plain Team's device signed out: still closed.
	e.exec(`UPDATE devices SET signed_out_at = $2 WHERE device_id = $1`, td.id, e.clock.Now())
	e.run("team_backfill")
	if e.friendsWithTeam(team, ana) {
		t.Fatal("the job ran with no live device of Plain Team")
	}
	e.exec(`UPDATE devices SET signed_out_at = NULL WHERE device_id = $1`, td.id)
	e.run("team_backfill")
	if !e.friendsWithTeam(team, ana) || e.greets(td, ana) != 1 || e.friendsWithTeam(team, ben) || e.greets(td, ben) != 0 {
		t.Fatal("the job: ana greeted, ben (away 20 days) not")
	}
	e.run("team_backfill")
	if e.greets(td, ana) != 1 {
		t.Fatal("greeted twice")
	}
	// Ben is seen again.
	e.exec(`UPDATE sessions SET last_seen_at = $2 WHERE account_id = $1`, ben.account, e.clock.Now())
	e.clock.Advance(time.Hour)
	e.run("team_backfill")
	if !e.friendsWithTeam(team, ben) || e.greets(td, ben) != 1 {
		t.Fatal("ben not greeted once seen again")
	}
	if n := e.count(`SELECT count(*) FROM team_greetings WHERE source = 'backfill'`); n != 3 {
		t.Fatalf("%d backfill greetings", n)
	}
	// The day's cap is shared with the command.
	e.clock.Advance(24 * time.Hour)
	for i := 0; i < 200; i++ {
		e.exec(`INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at) VALUES (gen_random_uuid(), 'done', 'backfill', $1, $1)`,
			e.clock.Now())
	}
	var cat *person
	e.beforeTeam(team, func() {
		var ctok string
		cat, _, ctok = e.signUp("cat")
		cat.first(ctok)
	})
	e.run("team_backfill")
	if e.greets(td, cat) != 0 {
		t.Fatal("past the day's cap")
	}
	// No Plain Team: the job does nothing and fails nothing.
	e.restart(func(c *config.Config) { c.Team = config.Team{} })
	e.run("team_backfill")
}
