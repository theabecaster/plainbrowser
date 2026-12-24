package flowtest_test

import (
	"bytes"
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Plain Team, everyone's first friend (docs/research/team-friend-design.md
// §7, §8.2, §8.4, §8.6, §11, §18).

var teamSecret = bytes.Repeat([]byte{0x5a}, 32)

// teamEnv is a device env whose Plain Team is @teamhelp with one device,
// the server restarted with PLAIN_TEAM_* set. Every account made after that
// starts friends with Plain Team (no switch, lead ruling 2026-12-15).
func teamEnv(t *testing.T, edit ...func(*config.Config)) (*env, *person, *device) {
	t.Helper()
	e := newDeviceEnv(t)
	e.gateOff()
	team, _, ttok := e.signUp("teamhelp")
	td := team.first(ttok)
	e.secret(b(teamSecret))
	e.restart(func(c *config.Config) {
		c.Team = teamConfig(team)
		for _, f := range edit {
			f(c)
		}
	})
	return e, team, td
}

// teamConfig is the test server's Plain Team: the account, the bot's secret
// and the provider with its processor.
func teamConfig(team *person) config.Team {
	return config.Team{Account: team.account, Secret: teamSecret, Provider: "anthropic", Processors: map[string]string{"anthropic": "Example Co."},
		RetentionDays: 30}
}

// beforeTeam runs f on the server as it was before it had a Plain Team (the
// accounts f makes are the existing accounts backfill greets), then puts
// Plain Team back.
func (e *env) beforeTeam(team *person, f func()) {
	e.t.Helper()
	e.restart(func(c *config.Config) { c.Team = config.Team{} })
	f()
	e.restart(func(c *config.Config) { c.Team = teamConfig(team) })
}

func (e *env) friendsWithTeam(team, p *person) bool {
	e.t.Helper()
	return e.count(`SELECT count(*) FROM accepted WHERE (a = $1 AND b = $2) OR (a = $2 AND b = $1)`, team.account, p.account) == 2
}

func (e *env) greeting(p *person) (state string, tries int) {
	e.t.Helper()
	_ = e.app.Pool.QueryRow(context.Background(), `SELECT state, tries FROM team_greetings WHERE account_id = $1`, p.account).Scan(&state, &tries)
	return state, tries
}

// greets counts the team_greet rows naming p in the device's queue.
func (e *env) greets(d *device, p *person) int {
	e.t.Helper()
	return e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1 AND kind = 'team_greet' AND body->>'account_id' = $2`, d.id, p.account.String())
}

// Sign-up friendship: every new account, both ways, made once, never later
// (an account from before Plain Team is backfill's).
func TestTeamSignupFriendship(t *testing.T) {
	e, team, _ := teamEnv(t)
	var ana *person
	var apk *passkey
	e.beforeTeam(team, func() { ana, apk, _ = e.signUp("ana") })
	if e.friendsWithTeam(team, ana) {
		t.Fatal("an account from before Plain Team is a friend")
	}
	ben, _, _ := e.signUp("ben")
	if !e.friendsWithTeam(team, ben) {
		t.Fatal("no friendship at sign-up")
	}
	// The email path makes accounts through the same transaction.
	eva, _ := e.emailPerson("eva@example.com", "eva")
	if !e.friendsWithTeam(team, eva) {
		t.Fatal("no friendship at an email sign-up")
	}
	// An existing account is not made a friend by a later sign-in.
	if _, r := e.passkeySignIn(apk); r.Status != 200 || e.friendsWithTeam(team, ana) {
		t.Fatal("an existing account became friends")
	}
	// A banned team befriends no one.
	e.mustOps("ban", team.account.String(), "--rule", "4", "--reason", "account")
	dan, _, _ := e.signUp("dan")
	if e.count(`SELECT count(*) FROM accepted WHERE a = $1 OR b = $1`, dan.account) != 0 {
		t.Fatal("friends with a banned team")
	}
}

// The first identity greets: one pending row, one team_greet row to the
// team's devices only. Start Fresh, a new device and a republish never
// greet again; an account that is not a friend is never greeted.
func TestTeamGreetingFirstIdentityOnly(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	if st, tries := e.greeting(ana); st != "pending" || tries != 0 {
		t.Fatalf("greeting %q %d", st, tries)
	}
	if e.greets(td, ana) != 1 {
		t.Fatal("no team_greet row on the team's device")
	}
	if n := e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'team_greet' AND device_id <> $1`, td.id); n != 0 {
		t.Fatalf("%d team_greet rows outside the team's devices", n)
	}
	row := e.lastRow(td.token)
	if row["kind"] != "team_greet" || row["account_id"] != ana.account.String() || row["q"] == nil || row["at"] == nil {
		t.Fatalf("row %v", row)
	}
	_ = ad
	// A new device.
	if _, r := ana.enroll(apk); r.Status != 200 {
		t.Fatal(r.Body)
	}
	// Start Fresh: a replaced identity.
	eva, ed := e.emailPerson("eva@example.com", "eva")
	_ = ed
	if e.greets(td, eva) != 1 {
		t.Fatal("eva not greeted")
	}
	e.clock.Advance(2 * time.Minute) // the resend wait
	tok := e.emailSignIn("eva@example.com", 200)
	if _, r := eva.replaceKey(tok); r.Status != 200 {
		t.Fatal(r.Body)
	}
	if e.greets(td, ana) != 1 || e.greets(td, eva) != 1 || e.count(`SELECT count(*) FROM team_greetings`) != 2 {
		t.Fatal("a second greeting")
	}
	// An account from before Plain Team (owner, 2026-12-16: every account has
	// the chat): its first identity makes it a friend and greets it.
	var ben *person
	var btok string
	e.beforeTeam(team, func() { ben, _, btok = e.signUp("ben") })
	if e.friendsWithTeam(team, ben) {
		t.Fatal("a friend before its first identity")
	}
	ben.first(btok)
	if st, _ := e.greeting(ben); st != "pending" || !e.friendsWithTeam(team, ben) || e.greets(td, ben) != 1 {
		t.Fatalf("an old account at its first identity: greeting %q, friends %v", st, e.friendsWithTeam(team, ben))
	}
	if n := e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'team_greet'`); n != 3 {
		t.Fatalf("%d team_greet rows", n)
	}
}

// The greeting is done when the team's first message bundle in the DM is
// stored, and that one is not pushed; the next one is.
func TestTeamWelcomeNoPushAndDone(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.registerPush(ad.token, 7, false)
	c := e.dmChat(team, td, ana)
	e.noPush() // the DM create of friends is no request
	c.say(team, td.token, protocol.NotifyNormal)
	e.noPush()
	if st, _ := e.greeting(ana); st != "done" {
		t.Fatalf("greeting %q", st)
	}
	if e.count(`SELECT count(*) FROM unread_items WHERE account_id = $1`, ana.account) != 1 {
		t.Fatal("the welcome is not unread")
	}
	c.say(team, td.token, protocol.NotifyNormal)
	e.onePush()
	// Anyone else's first message pushes as before.
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	bc := e.dmChat(ben, bd, ana)
	bc.say(ben, bd.token, protocol.NotifyNormal)
	e.onePush()
}

// A ban, a block either way and Delete Account cancel a pending greeting;
// the team's DM create toward a banned account is refused.
func TestTeamGreetingCancelled(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	e.mustOps("ban", "@ana", "--rule", "4", "--reason", "account")
	if st, _ := e.greeting(ana); st != "cancelled" {
		t.Fatalf("after a ban: %q", st)
	}
	conv := protocol.DMConversationID(team.account, ana.account)
	body, _ := e.signCommit(td, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: team.account, Members: members(admin(team.account), admin(ana.account))})
	e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", td.token, body), 403, "not_allowed")

	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), bd.token, nil), 204, "")
	if st, _ := e.greeting(ben); st != "cancelled" {
		t.Fatalf("after ben blocked the team: %q", st)
	}
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.want(e.call("PUT", "/v1/blocks/"+cat.account.String(), td.token, nil), 204, "")
	if st, _ := e.greeting(cat); st != "cancelled" {
		t.Fatalf("after the team blocked cat: %q", st)
	}
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	if err := e.app.Auth.DeleteWithoutSession(context.Background(), dan.account, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if st, _ := e.greeting(dan); st != "" {
		t.Fatalf("after Delete Account the greeting row stays: %q", st)
	}
	// Each cancel voided its queued row, and the job never queues a cancelled one again.
	e.clock.Advance(2 * time.Hour)
	e.run("team_greetings")
	if n := e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'team_greet'`); n != 0 {
		t.Fatalf("%d team_greet rows after the cancels and the job", n)
	}
	// Unblocked, ben is still never greeted again (the row stays).
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), bd.token, nil), 204, "")
	if st, _ := e.greeting(ben); st != "cancelled" {
		t.Fatalf("after the unblock: %q", st)
	}
}

// No group holds Plain Team: create or add is refused.
func TestTeamNotInGroups(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben, team)
	_, r := e.group(ad, ana, team)
	e.want(r, 403, "not_allowed")
	_, r = e.group(td, team, ana)
	e.want(r, 403, "not_allowed")
	g, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	body, _ := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpAdd, ActorAccount: ana.account,
		PredVersion: 1, PredHash: g.hash, Targets: []ids.ID{team.account},
		Members: members(admin(ana.account), member(ben.account), member(team.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", ad.token, body), 403, "not_allowed")
}

// The job queues a pending greeting again after an hour, at most 3 times.
func TestTeamGreetingRequeue(t *testing.T) {
	e, _, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	e.clock.Advance(30 * time.Minute)
	e.run("team_greetings")
	if e.greets(td, ana) != 1 {
		t.Fatal("queued again before the hour")
	}
	for i := 1; i <= 3; i++ {
		e.clock.Advance(61 * time.Minute)
		e.run("team_greetings")
	}
	if st, tries := e.greeting(ana); st != "pending" || tries != 3 || e.greets(td, ana) != 4 {
		t.Fatalf("%q tries %d rows %d", st, tries, e.greets(td, ana))
	}
	// Its tries spent, it expires an hour later: it stops holding the
	// watchdog's greeting_late, and is never tried again.
	e.clock.Advance(61 * time.Minute)
	e.run("team_greetings")
	e.clock.Advance(61 * time.Minute)
	e.run("team_greetings")
	if st, _ := e.greeting(ana); st != "expired" || e.greets(td, ana) != 4 {
		t.Fatalf("%q rows %d", st, e.greets(td, ana))
	}
	if p, err := e.app.Devs.TeamProblems(context.Background()); err != nil || strings.Contains(strings.Join(p, ","), "greeting_late") {
		t.Fatalf("%v %v", p, err)
	}
	// An account whose devices all signed out has its greeting expired, not
	// cancelled: nothing refuses Plain Team's chat later.
	ben, bpk, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.exec(`UPDATE devices SET signed_out_at = $2 WHERE device_id = $1`, bd.id, e.clock.Now())
	e.clock.Advance(61 * time.Minute)
	e.run("team_greetings")
	if st, _ := e.greeting(ben); st != "expired" || e.greets(td, ben) != 1 {
		t.Fatalf("signed out: %q rows %d", st, e.greets(td, ben))
	}
	// A day later: ben, still signed out, is not armed again; ana's spent
	// greeting is (she never got a welcome, and she can be welcomed), tries
	// from 0, and the watchdog's two hours count from now, not from her sign-up.
	e.clock.Advance(25 * time.Hour)
	e.run("team_greetings")
	if st, _ := e.greeting(ben); st != "expired" || e.greets(td, ben) != 1 {
		t.Fatalf("still signed out: %q rows %d", st, e.greets(td, ben))
	}
	if st, tries := e.greeting(ana); st != "pending" || tries != 0 || e.greets(td, ana) != 5 {
		t.Fatalf("ana armed again: %q tries %d rows %d", st, tries, e.greets(td, ana))
	}
	if p, err := e.app.Devs.TeamProblems(context.Background()); err != nil || strings.Contains(strings.Join(p, ","), "greeting_late") {
		t.Fatalf("late at once after the re-arm: %v %v", p, err)
	}
	e.clock.Advance(121 * time.Minute)
	if p, err := e.app.Devs.TeamProblems(context.Background()); err != nil || !strings.Contains(strings.Join(p, ","), "greeting_late") {
		t.Fatalf("not late 2 hours after the re-arm: %v %v", p, err)
	}
	// Ben back on a new device: within a day he is armed again, tries from 0.
	if _, r := ben.enroll(bpk); r.Status != 200 {
		t.Fatal(r.Body)
	}
	e.clock.Advance(25 * time.Hour)
	e.run("team_greetings")
	if st, tries := e.greeting(ben); st != "pending" || tries != 0 || e.greets(td, ben) != 2 {
		t.Fatalf("back: %q tries %d rows %d", st, tries, e.greets(td, ben))
	}
}

// Neon finding 3: a person who writes first ends their greeting: the bot
// answers instead of welcoming, and the queued row is withdrawn.
func TestTeamPersonWritesFirst(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	c := e.dmChat(ana, ad, team)
	c.say(ana, ad.token, protocol.NotifyNormal)
	if st, _ := e.greeting(ana); st != "done" || e.greets(td, ana) != 0 {
		t.Fatalf("%q rows %d", st, e.greets(td, ana))
	}
	c.say(team, td.token, protocol.NotifyNormal) // the answer goes
}

// Neon finding 9: a clear mail waiting for the day's budget leaves no
// problem behind; the status says the mail waits.
func TestTeamWatchdogClearWaits(t *testing.T) {
	e, _, td := teamEnv(t, func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	e.exec(`UPDATE device_queues SET acked_through = last_q WHERE device_id = $1`, td.id)
	for i := 0; i < 4; i++ {
		e.run("team_watch")
		e.clock.Advance(5 * time.Minute)
	}
	if e.count(`SELECT count(*) FROM team_state WHERE alerted_at IS NOT NULL`) != 1 {
		t.Fatal("no alert")
	}
	s := e.open(td.token, -1, false)
	s.next()
	e.exec(`UPDATE report_alert_state SET day_count = 8`)
	e.run("team_watch")
	if e.count(`SELECT cardinality(problems) FROM team_state`) != 0 {
		t.Fatal("problems stayed while the clear mail waits")
	}
	if out := e.mustOps("team", "status"); !strings.Contains(out, "mail waits") {
		t.Fatalf("status:\n%s", out)
	}
}

// Neon finding 6: a new Plain Team device enrolling at 10,000 DMs (a lost
// volume and bucket, §8.2) re-sends every head commit in one transaction.
// Measured only with PLAIN_TEST_TEAM_SCALE=1: it is slow by design.
func TestTeamEnrollAtManyDMs(t *testing.T) {
	if os.Getenv("PLAIN_TEST_TEAM_SCALE") == "" {
		t.Skip("set PLAIN_TEST_TEAM_SCALE=1 to measure")
	}
	e := newDeviceEnv(t)
	e.gateOff()
	team, tpk, ttok := e.signUp("teamhelp")
	team.first(ttok)
	const n = 10000
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		SELECT gen_random_uuid(), 'dm', 1, '\x00'::bytea, 1, now() FROM generate_series(1, $1)`, n)
	e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state) SELECT id, $1, 'admin', 'accepted' FROM conversations`, team.account)
	e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state) SELECT id, gen_random_uuid(), 'admin', 'accepted' FROM conversations`)
	e.exec(`INSERT INTO commits (conversation_id, version, seq, commit, sig, commit_hash, at)
		SELECT id, 1, 1, '\x01'::bytea, '\x02'::bytea, gen_random_uuid()::text::bytea, now() FROM conversations`)
	start := time.Now()
	d, r := team.enroll(tpk)
	took := time.Since(start)
	e.want(r, 200, "")
	t.Logf("a new Plain Team device enrolling at %d DMs: %v (the API's write timeout is 60 s)", n, took)
	if got := e.count(`SELECT count(*) FROM queue_rows WHERE device_id = $1 AND kind = 'commit'`, d.id); got != n {
		t.Fatalf("%d head commits queued", got)
	}
}

// POST /v1/auth/team: the secret binds the bot's existing device; a fresh
// device id gets an unbound session; everything else is refused, counted
// per address, and never locks the bot out.
func TestTeamSignIn(t *testing.T) {
	e, team, td := teamEnv(t)
	secret := b(teamSecret)
	call := func(addr string, account, device ids.ID, s string) resp {
		return e.callFrom(addr, "POST", "/v1/auth/team", "", map[string]any{"account_id": account, "device_id": device, "secret": s})
	}
	r := e.want(call("", team.account, td.id, secret), 200, "")
	tok := e.secret(r.str("session_token"))
	if r.Body["created"] != false || r.str("account", "id") != team.account.String() {
		t.Fatalf("%v", r.Body)
	}
	if exp := int64(r.Body["session_expires_at"].(float64)); exp != e.clock.Now().Add(90*24*time.Hour).UnixMilli() {
		t.Fatalf("bound session expiry %d", exp)
	}
	e.want(e.call("GET", "/v1/queue?after=0", tok, nil), 200, "")                     // bound to the device
	e.want(e.call("GET", "/v1/queue?after=0", td.token, nil), 401, "session_invalid") // the old session ended
	if e.count(`SELECT count(*) FROM device_queues WHERE device_id = $1`, td.id) != 1 {
		t.Fatal("the device lost its queue")
	}
	td.token = tok
	// A fresh device id: an unbound session, to enroll it.
	r = e.want(call("", team.account, ids.NewV4(), secret), 200, "")
	e.want(e.call("GET", "/v1/queue?after=0", e.secret(r.str("session_token")), nil), 403, "device_required")
	// Refusals.
	wrong := b(bytes.Repeat([]byte{1}, 32))
	e.want(call("", team.account, td.id, wrong), 401, "team_secret_wrong")
	e.want(call("", ids.NewV4(), td.id, secret), 401, "team_secret_wrong")
	e.want(call("", team.account, td.id, b(teamSecret[:16])), 401, "team_secret_wrong")
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	e.want(call("", team.account, ad.id, secret), 401, "session_invalid")
	// Failures count per address only: the attacker's address is limited,
	// the bot's is not.
	e.limitsOn()
	limited := false
	for i := 0; i < 40 && !limited; i++ {
		limited = call("10.99.0.1", team.account, td.id, wrong).Status == 429
	}
	if !limited {
		t.Fatal("wrong secrets are not rate limited")
	}
	r = e.want(call("10.99.0.2", team.account, td.id, secret), 200, "")
	e.secret(r.str("session_token"))
	if !strings.Contains(e.logs.String(), `"kind":"team_sign_in"`) {
		t.Fatal("team sign-ins are not logged")
	}
	// No secret set: no route.
	e.restart(func(c *config.Config) {
		c.Team = config.Team{Account: team.account, Provider: "anthropic", Processors: map[string]string{"anthropic": "Example Co."}}
	})
	e.want(call("", team.account, td.id, secret), 404, "not_found")
}

// No switch (lead ruling 2026-12-15): with a Plain Team the app is told
// "on" and the provider's id, never the processor's name (the policy page
// names it); the old
// switch command is gone; `team status` says the same.
func TestTeamAssistFollowsTheConfiguration(t *testing.T) {
	e, _, _ := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	r := e.want(e.call("GET", "/v1/account/status", atok, nil), 200, "")
	if r.str("team_assist") != "on" || r.str("team_ai_provider") != "anthropic" || r.Body["team_ai_processor"] != nil {
		t.Fatalf("%v", r.Body)
	}
	if _, err := e.ops("team", "assist", "articles"); err == nil {
		t.Fatal("the switch command still runs")
	}
	if out := e.mustOps("team", "status"); !strings.Contains(out, "assist    on (anthropic)") || !strings.Contains(out, "1 pending") {
		t.Fatalf("status:\n%s", out)
	}
}

// The watchdog: a problem lasting 15 minutes sends one email from the
// report alerts' budget, and its end one more.
func TestTeamWatchdog(t *testing.T) {
	e, _, td := teamEnv(t, func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	mails := func() int { return len(e.mail.Sent()) }
	ack := func() { e.exec(`UPDATE device_queues SET acked_through = last_q WHERE device_id = $1`, td.id) }
	ack()
	base := mails()
	// No stream open: failing from the first run, mailed at 15 minutes.
	for i := 0; i < 3; i++ {
		e.run("team_watch")
		e.clock.Advance(5 * time.Minute)
	}
	if mails() != base {
		t.Fatal("mailed before 15 minutes")
	}
	// The day's alert budget is spent: the mail waits.
	e.exec(`UPDATE report_alert_state SET day = $1, day_count = 8`, e.clock.Now().UTC().Truncate(24*time.Hour))
	e.run("team_watch")
	if mails() != base {
		t.Fatal("mailed past the day's budget")
	}
	e.exec(`UPDATE report_alert_state SET day_count = 7`)
	e.run("team_watch")
	if mails() != base+1 {
		t.Fatalf("%d mails", mails()-base)
	}
	m := e.mail.Sent()[mails()-1]
	if m.Subject != "Plain Team is not working" || !strings.Contains(m.Text, "no open event stream") {
		t.Fatalf("%+v", m)
	}
	e.clock.Advance(5 * time.Minute)
	e.run("team_watch")
	if mails() != base+1 {
		t.Fatal("a second alert for one failure")
	}
	// The bot connects: one clear mail (the budget is spent now: it waits),
	// then nothing.
	s := e.open(td.token, -1, false)
	s.next()
	e.exec(`UPDATE report_alert_state SET day_count = 0`)
	e.run("team_watch")
	if mails() != base+2 || e.mail.Sent()[mails()-1].Subject != "Plain Team is working again" {
		t.Fatalf("%d mails", mails()-base)
	}
	e.run("team_watch")
	if mails() != base+2 {
		t.Fatal("mailed again")
	}
	// A late greeting and a late queue row are problems too.
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	e.clock.Advance(2*time.Hour + time.Minute)
	problems, err := e.app.Devs.TeamProblems(context.Background())
	if err != nil || strings.Join(problems, ",") != "queue_late,greeting_late" {
		t.Fatalf("%v %v", problems, err)
	}
}

// Backfill (§7.4): only eligible accounts, 200 a day, a dry run writes
// nothing, --account limits it to one, and never twice.
func TestTeamBackfill(t *testing.T) {
	e, team, td := teamEnv(t)
	var ana, ben, rev, bad, blk, dm, old *person
	e.beforeTeam(team, func() {
		var atok, btok, badtok, blktok, dmtok, oldtok string
		ana, _, atok = e.signUp("ana") // eligible
		ana.first(atok)
		ben, _, btok = e.signUp("ben") // eligible
		ben.first(btok)
		e.signUp("nokeys") // no identity
		rev, _ = e.emailPerson("rev@plainbrowser.com", "rev")
		e.exec(`UPDATE email_identities SET review = true WHERE account_id = $1`, rev.account)
		bad, _, badtok = e.signUp("bad")
		bad.first(badtok)
		e.mustOps("ban", "@bad", "--rule", "4", "--reason", "account")
		blk, _, blktok = e.signUp("blk")
		bd := blk.first(blktok)
		e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), bd.token, nil), 204, "")
		dm, _, dmtok = e.signUp("dmer")
		dmd := dm.first(dmtok)
		e.friends(dm, team)
		e.dm(dm, dmd, team)
		old, _, oldtok = e.signUp("old")
		old.first(oldtok)
		e.exec(`INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at) VALUES ($1, 'cancelled', 'identity', $2, $2)`,
			old.account, e.clock.Now())
	})

	out := e.mustOps("team", "backfill", "--dry-run")
	if !strings.Contains(out, "would greet 2 of 2 eligible") || !strings.Contains(out, ana.account.String()) || !strings.Contains(out, ben.account.String()) {
		t.Fatalf("dry run:\n%s", out)
	}
	if e.count(`SELECT count(*) FROM team_greetings WHERE source = 'backfill'`) != 0 || e.friendsWithTeam(team, ana) {
		t.Fatal("the dry run wrote")
	}
	out = e.mustOps("team", "backfill", "--account", ben.account.String())
	if !strings.Contains(out, "greeted 1 of 1 eligible") || !e.friendsWithTeam(team, ben) || e.friendsWithTeam(team, ana) || e.greets(td, ben) != 1 {
		t.Fatalf("--account:\n%s", out)
	}
	// The day's cap: 198 more were greeted today, so one goes.
	for i := 0; i < 198; i++ {
		e.exec(`INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at) VALUES ($1, 'done', 'backfill', $2, $2)`,
			ids.NewV4(), e.clock.Now())
	}
	var cat *person
	e.beforeTeam(team, func() {
		var ctok string
		cat, _, ctok = e.signUp("cat")
		cat.first(ctok)
	})
	out = e.mustOps("team", "backfill")
	if !strings.Contains(out, "greeted 1 of 2 eligible; 0 left today") || !e.friendsWithTeam(team, ana) || e.greets(td, ana) != 1 {
		t.Fatalf("capped run:\n%s", out)
	}
	e.clock.Advance(24 * time.Hour)
	out = e.mustOps("team", "backfill")
	if !strings.Contains(out, "greeted 1 of 1 eligible") || e.greets(td, cat) != 1 {
		t.Fatalf("next day:\n%s", out)
	}
	out = e.mustOps("team", "backfill")
	if !strings.Contains(out, "greeted 0 of 0 eligible") {
		t.Fatalf("again:\n%s", out)
	}
	for _, p := range []*person{rev, bad, blk, dm, old} {
		if e.greets(td, p) != 0 {
			t.Fatalf("%s greeted", p.account)
		}
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'team backfill'`) != 4 {
		t.Fatal("not logged")
	}
}

// The team account at 10,000 DMs (§7.2): GET /v1/conversations answers in
// one unpaginated list; this measures it.
func TestTeamAtManyDMs(t *testing.T) {
	e, team, td := teamEnv(t)
	const n = 10000
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
		SELECT gen_random_uuid(), 'dm', 1, '\x00'::bytea, 1, now() FROM generate_series(1, $1)`, n)
	e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state)
		SELECT id, $1, 'admin', 'accepted' FROM conversations WHERE kind = 'dm'`, team.account)
	e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role, state)
		SELECT id, gen_random_uuid(), 'admin', 'accepted' FROM conversations WHERE kind = 'dm'`)
	start := time.Now()
	r := e.want(e.call("GET", "/v1/conversations", td.token, nil), 200, "")
	took := time.Since(start)
	if got := len(r.Body["conversations"].([]any)); got != n {
		t.Fatalf("%d conversations", got)
	}
	t.Logf("GET /v1/conversations with %d DMs: %v", n, took)
	if took > 10*time.Second {
		t.Fatalf("listing %d DMs took %v", n, took)
	}
	// A greeting still goes out at that size.
	ana, _, atok := e.signUp("ana")
	start = time.Now()
	ana.first(atok)
	t.Logf("a first identity with the team at %d DMs: %v", n, time.Since(start))
	if e.greets(td, ana) != 1 {
		t.Fatal("no greeting")
	}
}

// Review round 1, finding 2: a cancelled greeting is withdrawn from the
// bot's queue (block, then unblock before the bot read it), and Plain Team
// cannot open a DM toward an account whose greeting was cancelled.
func TestTeamCancelWithdrawsQueuedGreeting(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	if e.greets(td, ana) != 1 {
		t.Fatal("no greeting queued")
	}
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	if e.greets(td, ana) != 0 {
		t.Fatal("the cancelled greeting is still in the bot's queue")
	}
	for _, k := range e.kinds(td.token, 0) {
		if k == "team_greet" {
			t.Fatal("the bot still reads a team_greet row")
		}
	}
	conv := protocol.DMConversationID(team.account, ana.account)
	body, _ := e.signCommit(td, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: team.account, Members: members(admin(team.account), admin(ana.account))})
	e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", td.token, body), 403, "not_allowed")
	// The person may still open the chat themselves.
	body, _ = e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: ana.account, Members: members(admin(team.account), admin(ana.account))})
	e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", ad.token, body), 200, "")
}

// Finding 3: an account that blocks Plain Team before any greeting is never
// greeted later: not by backfill, not after an unblock.
func TestTeamBlockBeforeGreetingIsForever(t *testing.T) {
	e, team, td := teamEnv(t)
	var ana *person
	var ad *device
	e.beforeTeam(team, func() {
		var atok string
		ana, _, atok = e.signUp("ana")
		ad = ana.first(atok)
	})
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	if st, _ := e.greeting(ana); st != "cancelled" {
		t.Fatalf("greeting %q after a block", st)
	}
	out := e.mustOps("team", "backfill")
	if !strings.Contains(out, "greeted 0 of 0 eligible") || e.greets(td, ana) != 0 || e.friendsWithTeam(team, ana) {
		t.Fatalf("backfill after a block:\n%s", out)
	}
}

// Finding 5: the day's 200 hold across runs at once.
func TestTeamBackfillCapConcurrent(t *testing.T) {
	e, team, _ := teamEnv(t)
	var people []*person
	e.beforeTeam(team, func() {
		for _, h := range []string{"ana", "ben", "cat", "dan"} {
			p, _, tok := e.signUp(h)
			p.first(tok)
			people = append(people, p)
		}
	})
	for i := 0; i < 199; i++ {
		e.exec(`INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at) VALUES ($1, 'done', 'backfill', $2, $2)`,
			ids.NewV4(), e.clock.Now())
	}
	done := make(chan error, len(people))
	for _, p := range people {
		go func() {
			_, err := e.ops("team", "backfill", "--account", p.account.String())
			done <- err
		}()
	}
	for range people {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	if n := e.count(`SELECT count(*) FROM team_greetings WHERE source = 'backfill'`); n != 200 {
		t.Fatalf("%d backfill greetings today, cap 200", n)
	}
}

// Finding 6 (round 1), and round 2's finding 3: the watchdog's mail takes
// one place in the day's budget before its first try and keeps it through
// failed tries; it never takes a second one.
func TestTeamWatchdogBudgetShared(t *testing.T) {
	e, _, td := teamEnv(t, func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	e.exec(`UPDATE device_queues SET acked_through = last_q WHERE device_id = $1`, td.id)
	today := e.clock.Now().UTC().Truncate(24 * time.Hour)
	e.exec(`UPDATE report_alert_state SET day = $1, day_count = 7`, today)
	e.mail.SetFail(errors.New("resend is down"))
	for i := 0; i < 4; i++ {
		_ = e.app.Jobs.RunNow(context.Background(), "team_watch") // the failed send is the job's error
		e.clock.Advance(5 * time.Minute)
	}
	if n := e.count(`SELECT day_count FROM report_alert_state`); n != 8 {
		t.Fatalf("failed tries took %d places", n-7)
	}
	e.mail.SetFail(nil)
	e.run("team_watch")
	if n := e.count(`SELECT day_count FROM report_alert_state`); n != 8 || len(e.mail.Sent()) == 0 {
		t.Fatalf("day_count %d after the alert", n)
	}
}

// Review round 2, finding 2: the bot may already hold a welcome when the
// greeting is cancelled (it opened the DM, then the person blocked and
// unblocked): Plain Team's first message bundle in that DM is refused. Once
// the person writes, the bot's answers go as usual.
func TestTeamCancelledWelcomeRefusedAtSend(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	c := e.dmChat(team, td, ana)
	e.want(e.call("PUT", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	e.want(e.call("DELETE", "/v1/blocks/"+team.account.String(), ad.token, nil), 204, "")
	e.want(c.send(team, td.token, protocol.ClassMessage, protocol.NotifyNormal), 403, "not_allowed")
	if e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, c.id) != 0 {
		t.Fatal("the refused welcome was recorded")
	}
	c.say(ana, ad.token, protocol.NotifyNormal)
	c.say(team, td.token, protocol.NotifyNormal)
	// A greeting that is still pending is not refused.
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.dmChat(team, td, ben).say(team, td.token, protocol.NotifyNormal)
}

// Finding 3: a watchdog mail whose answer was lost is sent again with the
// same bytes and key, and takes one place in the day's budget, not two.
func TestTeamWatchdogRetrySameMail(t *testing.T) {
	e, _, td := teamEnv(t, func(c *config.Config) { c.ReportAlertEmail = "ops@plainbrowser.com" })
	e.exec(`UPDATE device_queues SET acked_through = last_q WHERE device_id = $1`, td.id)
	run := func() { _ = e.app.Jobs.RunNow(context.Background(), "team_watch") }
	budget := func() int { return e.count(`SELECT day_count FROM report_alert_state`) }
	base := len(e.mail.Sent())
	for i := 0; i < 3; i++ {
		run()
		e.clock.Advance(5 * time.Minute)
	}
	e.mail.SetLoseReply(true)
	run()
	e.mail.SetLoseReply(false)
	e.clock.Advance(5 * time.Minute)
	run()
	sent := e.mail.Sent()[base:]
	if len(sent) != 2 || sent[0] != sent[1] || sent[0].IdempotencyKey == "" {
		t.Fatalf("the retry differs from the first send: %+v", sent)
	}
	if budget() != 1 {
		t.Fatalf("day_count %d after one alert sent twice", budget())
	}
	run()
	if len(e.mail.Sent()) != base+2 {
		t.Fatal("mailed again after the alert went")
	}
	// The clear mail: the same.
	s := e.open(td.token, -1, false)
	s.next()
	e.mail.SetLoseReply(true)
	run()
	e.mail.SetLoseReply(false)
	e.clock.Advance(5 * time.Minute)
	run()
	sent = e.mail.Sent()[base+2:]
	if len(sent) != 2 || sent[0] != sent[1] || sent[0].Subject != "Plain Team is working again" || sent[0].IdempotencyKey == "" {
		t.Fatalf("clear mails: %+v", sent)
	}
	if budget() != 2 {
		t.Fatalf("day_count %d", budget())
	}
	run()
	if len(e.mail.Sent()) != base+4 {
		t.Fatal("mailed again after the clear went")
	}
}

// Volume (design §8.5): Plain Team answers every asker from one account, so
// its bundle rates are ten times a person's; a person's stay as they were.
func TestTeamSendsAtTenTimesAPersonsRate(t *testing.T) {
	e, team, td := teamEnv(t)
	var ana *person
	var ad *device
	e.beforeTeam(team, func() {
		var atok string
		ana, _, atok = e.signUp("ana")
		ad = ana.first(atok)
	})
	e.friends(team, ana)
	c := e.dmChat(team, td, ana)
	for i := 0; i < 31; i++ {
		e.want(c.send(team, td.token, protocol.ClassMessage, protocol.NotifyNormal), 200, "")
	}
	for i := 0; i < 30; i++ {
		e.want(c.send(ana, ad.token, protocol.ClassMessage, protocol.NotifyNormal), 200, "")
	}
	e.want(c.send(ana, ad.token, protocol.ClassMessage, protocol.NotifyNormal), 429, "rate_limited")
	for i := 31; i < 300; i++ {
		e.want(c.send(team, td.token, protocol.ClassMessage, protocol.NotifyNormal), 200, "")
	}
	e.want(c.send(team, td.token, protocol.ClassMessage, protocol.NotifyNormal), 429, "rate_limited")
}

// App Review audit A12 (guideline 5.1.1(v)): Delete Account removes Plain
// Team's record of its DM with the account; another person's stays.
func TestTeamDMsGoWithDeleteAccount(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	ca := e.dmChat(team, td, ana)
	ca.say(team, td.token, protocol.NotifyNormal)
	cb := e.dmChat(team, td, ben)
	cb.say(team, td.token, protocol.NotifyNormal)
	if e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, ca.id) != 1 {
		t.Fatal("Plain Team's DM was not recorded")
	}
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", ad.token, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, ca.id) != 0 {
		t.Fatal("team_dms kept the deleted account's conversation")
	}
	if e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, cb.id) != 1 {
		t.Fatal("another person's Plain Team DM was deleted")
	}
	// A reply the bot had on its way does not bring the row back (review r1).
	late := &chat{e: e, id: ca.id, version: ca.version, hash: ca.hash, people: []*person{team}}
	if r := late.send(team, td.token, protocol.ClassMessage, protocol.NotifyNormal); r.Status == 200 &&
		e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, ca.id) != 0 {
		t.Fatal("a late reply recorded the deleted account's DM again")
	}
	// A row an older build left is swept by the daily job; a live one stays.
	e.exec(`INSERT INTO team_dms (conversation_id, first_at) VALUES ($1, $2) ON CONFLICT DO NOTHING`, ca.id, e.clock.Now())
	e.run("expire_history")
	if e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, ca.id) != 0 ||
		e.count(`SELECT count(*) FROM team_dms WHERE conversation_id = $1`, cb.id) != 1 {
		t.Fatal("the sweep kept the deleted account's row or took a live one")
	}
}

// Audit B3: GET /v1/team/provider, with no session, names the provider whose
// processor the privacy policy names, or null on a server with no Plain Team.
func TestTeamProviderRoute(t *testing.T) {
	e, team, _ := teamEnv(t)
	r := e.want(e.call("GET", "/v1/team/provider", "", nil), 200, "")
	if r.Body["provider"] != "anthropic" || len(r.Body) != 1 {
		t.Fatalf("with Plain Team: %v", r.Body)
	}
	e.beforeTeam(team, func() {
		r := e.want(e.call("GET", "/v1/team/provider", "", nil), 200, "")
		if v, ok := r.Body["provider"]; !ok || v != nil {
			t.Fatalf("without Plain Team: %v", r.Body)
		}
	})
}
