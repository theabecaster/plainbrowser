package main

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// The consent card's wire (team-ai-consent, 2026-12-20): nothing reaches the
// provider without the account's yes, and every device hears the choice.

func cardQuestion(id string, expires int64, lang string) string {
	return fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":"how do I make sites dark","build":2612200000,"lang":%q,"provider":"auto","epoch":0,"expires":%d,"can":["device-rows","consent"]}`, id, lang, expires)
}

func consentBody(state string, epoch int64) string {
	return fmt.Sprintf(`{"t":"team_consent","v":1,"provider":"auto","card_v":3,"state":%q,"epoch":%d}`, state, epoch)
}

// outboxBodies is every outbox row's key, device and body, oldest first.
func outboxBodies(t *testing.T, fx *teamFixture) (keys, devices []string, bodies []map[string]any) {
	t.Helper()
	rows, err := fx.team.db.Query(`SELECT key, device, body FROM outbox ORDER BY created, rowid`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	for rows.Next() {
		var k, d string
		var b []byte
		if err := rows.Scan(&k, &d, &b); err != nil {
			t.Fatal(err)
		}
		var m map[string]any
		json.Unmarshal(b, &m)
		keys, devices, bodies = append(keys, k), append(devices, d), append(bodies, m)
	}
	return
}

// Without a yes, a question from a build with the card is never asked: the
// asking device hears the account's state ("none": show the card; "no": the
// "goes to the team" line).
func TestNoYesQuestionFromACardBuildGetsTheState(t *testing.T) {
	for _, state := range []string{"", "no"} {
		fx := newTeamFixture(t)
		fx.ai.noYes, fx.ai.state = true, state
		p := fx.fs.person()
		id := proto.NewV4().String()
		if err := fx.deliver(p, cardQuestion(id, fx.clock.now().Add(5*time.Second).Unix(), "en")); err != nil {
			t.Fatal(err)
		}
		for fx.team.answerOne(fx.ctx) {
		}
		if len(fx.ai.asked) != 0 {
			t.Fatalf("%q: asked without a yes: %+v", state, fx.ai.asked)
		}
		m := answerBody(t, fx, id)
		want := map[string]string{"": "none", "no": "no"}[state]
		if m["kind"] != consentKind || m["text"] != want || m["in_reply_to"] != id {
			t.Fatalf("%q: answer %v", state, m)
		}
		if fx.count(`SELECT count(*) FROM questions WHERE id = ?`, id) != 0 {
			t.Fatalf("%q: the question was kept for the provider", state)
		}
	}
}

// An older build (no card, 2026-12-17 to 12-20) without a yes gets the
// update line with Send to the Team, in its language; never the provider.
func TestNoYesQuestionFromAnOldBuildGetsTheUpdateLine(t *testing.T) {
	for _, c := range []struct{ lang, want string }{{"en", lineUpdateForAI}, {"es", lineUpdateForAIES}} {
		fx := newTeamFixture(t)
		fx.ai.noYes = true
		p := fx.fs.person()
		id := proto.NewV4().String()
		if err := fx.deliver(p, autoQuestion(id, fx.clock.now().Add(5*time.Second).Unix(), c.lang)); err != nil {
			t.Fatal(err)
		}
		for fx.team.answerOne(fx.ctx) {
		}
		if len(fx.ai.asked) != 0 {
			t.Fatalf("asked without a yes: %+v", fx.ai.asked)
		}
		if m := answerBody(t, fx, id); m["text"] != c.want || m["offer"] != "report" || m["kind"] != "unknown" {
			t.Fatalf("%s: answer %v", c.lang, m)
		}
	}
}

// "ask" changes nothing and answers the asking device alone.
func TestConsentAskAnswersTheAskingDevice(t *testing.T) {
	fx := newTeamFixture(t)
	fx.ai.noYes, fx.ai.state = true, "no"
	p := fx.fs.person()
	if err := fx.deliver(p, consentBody("ask", 0)); err != nil {
		t.Fatal(err)
	}
	if len(fx.ai.consents) != 0 {
		t.Fatalf("ask recorded a choice: %+v", fx.ai.consents)
	}
	_, devices, bodies := outboxBodies(t, fx)
	if len(bodies) != 1 || bodies[0]["kind"] != consentKind || bodies[0]["text"] != "no" || bodies[0]["epoch"] != float64(9) ||
		bodies[0]["in_reply_to"] != "consent" || devices[0] != p.dev.String() {
		t.Fatalf("devices %v, bodies %v", devices, bodies)
	}
}

// A choice with provider "auto" is about the assistant's own provider, and
// every device of the account hears the result.
func TestConsentAutoIsTheOwnProviderAndEveryDeviceHears(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	if err := fx.deliver(p, consentBody("yes", 100)); err != nil {
		t.Fatal(err)
	}
	if len(fx.ai.consents) != 1 || fx.ai.consents[0].Provider != "openai" || fx.ai.consents[0].CardV != 3 || fx.ai.consents[0].State != "yes" {
		t.Fatalf("consents %+v", fx.ai.consents)
	}
	_, devices, bodies := outboxBodies(t, fx)
	if len(bodies) != 1 || bodies[0]["kind"] != consentKind || bodies[0]["text"] != "yes" || devices[0] != "" {
		t.Fatalf("devices %v, bodies %v", devices, bodies)
	}
}

// A malformed state is dropped.
func TestConsentBadStateIsDropped(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	_ = fx.deliver(p, consentBody("maybe", 1))
	if len(fx.ai.consents) != 0 || fx.count(`SELECT count(*) FROM outbox`) != 0 {
		t.Fatal("a bad state did something")
	}
}

// Migration 11 takes the accounts that had written, once: a later writer is
// not in it.
func TestTheBackfillSnapshotsEarlyWriters(t *testing.T) {
	path := t.TempDir() + "/m.db"
	db, err := sql.Open("sqlite", "file:"+path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for i := 0; i < 10; i++ {
		if _, err := db.Exec(migrations[i]); err != nil {
			t.Fatalf("migration %d: %v", i+1, err)
		}
	}
	if _, err := db.Exec(`PRAGMA user_version = 10; INSERT INTO wrote (account, at) VALUES ('early', 1)`); err != nil {
		t.Fatal(err)
	}
	if err := migrate(db); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO wrote (account, at) VALUES ('later', 2)`); err != nil {
		t.Fatal(err)
	}
	if err := migrate(db); err != nil { // again: nothing more
		t.Fatal(err)
	}
	var got []string
	rows, _ := db.Query(`SELECT account FROM allow_backfill ORDER BY account`)
	for rows.Next() {
		var a string
		rows.Scan(&a)
		got = append(got, a)
	}
	rows.Close()
	if len(got) != 1 || got[0] != "early" {
		t.Fatalf("backfill %v", got)
	}
}

// Every early writer gets a yes on the current card, a no on the old card
// included; one with a yes keeps it; one deleted since is skipped; a second
// run does nothing.
func TestAllowEarlyWritersIsIdempotent(t *testing.T) {
	fx := newTeamFixture(t)
	fx.ai.noYes = true
	for _, a := range []string{"a-none", "a-gone"} {
		if _, err := fx.team.db.Exec(`INSERT INTO allow_backfill (account) VALUES (?)`, a); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := fx.team.db.Exec(`INSERT INTO wrote (account, at) VALUES ('a-none', 1)`); err != nil {
		t.Fatal(err)
	}
	n, err := fx.team.allowEarlyWriters(fx.ctx)
	if err != nil || n != 1 {
		t.Fatalf("allowed %d, %v", n, err)
	}
	if len(fx.ai.consents) != 1 || fx.ai.consents[0].State != "yes" || fx.ai.consents[0].Provider != "openai" || fx.ai.consents[0].CardV != 3 {
		t.Fatalf("consents %+v", fx.ai.consents)
	}
	if fx.count(`SELECT count(*) FROM allow_backfill`) != 0 {
		t.Fatal("rows left")
	}
	if n, err := fx.team.allowEarlyWriters(fx.ctx); err != nil || n != 0 || len(fx.ai.consents) != 1 {
		t.Fatalf("second run: %d %v %+v", n, err, fx.ai.consents)
	}
	// An account with a yes already is left as it is.
	fx2 := newTeamFixture(t)
	fx2.team.db.Exec(`INSERT INTO allow_backfill (account) VALUES ('a-yes')`)
	fx2.team.db.Exec(`INSERT INTO wrote (account, at) VALUES ('a-yes', 1)`)
	if n, err := fx2.team.allowEarlyWriters(fx2.ctx); err != nil || n != 0 || len(fx2.ai.consents) != 0 {
		t.Fatalf("a yes was written again: %d %v %+v", n, err, fx2.ai.consents)
	}
}

// A yes is for good: a no from the card after it changes nothing, and every
// device hears the yes (two devices answering at once: the other's card folds
// to the yes).
func TestANoAfterAYesChangesNothing(t *testing.T) {
	fx := newTeamFixture(t) // fakeAI: the account has a yes
	p := fx.fs.person()
	if err := fx.deliver(p, consentBody("no", 200)); err != nil {
		t.Fatal(err)
	}
	if len(fx.ai.consents) != 0 {
		t.Fatalf("a no after a yes was recorded: %+v", fx.ai.consents)
	}
	_, devices, bodies := outboxBodies(t, fx)
	if len(bodies) != 1 || bodies[0]["text"] != "yes" || devices[0] != "" {
		t.Fatalf("devices %v, bodies %v", devices, bodies)
	}
}
