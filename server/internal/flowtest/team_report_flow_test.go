package flowtest_test

import (
	"crypto/ed25519"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// shownItem is a `team_shown` item: H signed under the label only such an
// item uses (protocol §12), with no membership version. change alters H
// before it is signed.
func shownItem(role string, sender *person, sd *device, recipient, conv ids.ID, at time.Time, body []byte, change ...func(h []byte)) map[string]any {
	h, _ := headerOf(protocol.ClassControl, protocol.NotifyNone, sender, sd, recipient, conv, at, body)
	clear(h[19:27])
	for _, f := range change {
		f(h)
	}
	return item(role, h, body, ed25519.Sign(sd.key, append(append([]byte{14}, "plain.shown.v1"...), h...)))
}

// Plain Team's answers can be reported (App Review 1.2, team-report): an
// answer it sent, by its own envelope; a line the app made itself, as the
// word of the reporter's own device, never as proof of anything.
func TestReportPlainTeamAnswers(t *testing.T) {
	e, team, td := teamEnv(t)
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(team, td, ana)
	other := e.dmChat(ana, ad, ben)
	teamOnly := []ids.ID{team.account}

	now := e.clock.Now()
	n := 0
	// verdict reports one item and returns what `reports show` says of it.
	verdict := func(conv ids.ID, reported []ids.ID, it map[string]any) (string, map[string]any, ids.ID) {
		t.Helper()
		n++
		if n%9 == 0 { // 10 reports a day
			e.exec(`DELETE FROM rate_counters WHERE kind = 'report'`)
		}
		body := reportBody(ana, ad, conv, 4, "", reported, []map[string]any{it}, now.Add(time.Duration(n)*time.Millisecond))
		id := body["report_id"].(ids.ID)
		e.want(e.call("POST", "/v1/reports", atok, body), 202, "")
		var shown map[string]any
		if err := json.Unmarshal([]byte(e.mustOps("reports", "show", id.String(), "--json")), &shown); err != nil {
			t.Fatal(err)
		}
		return e.mustOps("reports", "show", id.String()), shown["messages"].([]any)[0].(map[string]any), id
	}
	control := func(sender *person, sd *device, recipient, conv ids.ID, body string) map[string]any {
		h, sig := headerOf(protocol.ClassControl, protocol.NotifyNone, sender, sd, recipient, conv, now, []byte(body))
		return item("chosen", h, []byte(body), sig)
	}
	refused := func(name string, conv ids.ID, reported []ids.ID, it map[string]any, words string) {
		t.Helper()
		out, msg, id := verdict(conv, reported, it)
		if !strings.Contains(out, "[chosen] Could not be verified") || strings.Contains(out, words) || msg["verified"] != false || len(msg["lines"].([]any)) != 0 {
			t.Errorf("%s: shown:\n%s", name, out)
		}
		if _, err := e.ops("ban", team.account.String(), "--rule", "4", "--report", id.String()); err == nil {
			t.Errorf("%s: supports a ban", name)
		}
	}

	// 1. An answer Plain Team sent.
	answer := `{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"Open Settings.","ai":true}`
	out, msg, _ := verdict(c.id, teamOnly, control(team, td, ana.account, c.id, answer))
	if !strings.Contains(out, "[chosen] @teamhelp") || !strings.Contains(out, "AI answer: Open Settings.") || msg["verified"] != true ||
		msg["sender"] == nil {
		t.Fatalf("an answer does not show:\n%s", out)
	}
	refused("the AI choice", c.id, teamOnly,
		control(team, td, ana.account, c.id, `{"t":"team_a","v":1,"in_reply_to":"q1","kind":"consent","text":"none"}`), "none\n")
	refused("too long", c.id, teamOnly,
		control(team, td, ana.account, c.id, `{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"`+strings.Repeat("y", 1001)+`"}`), "yyyy")
	{
		h, sig := header(team, td, ana.account, c.id, now, []byte(answer))
		refused("as a message", c.id, teamOnly, item("chosen", h, []byte(answer), sig), "Open Settings.")
	}
	refused("another account's", other.id, []ids.ID{ben.account}, control(ben, bd, ana.account, other.id, answer), "Open Settings.")

	// 2. A line the app made itself: readable, said to be unproven, with no
	// sender, and it supports nothing.
	line := []byte(`{"t":"team_shown","v":1,"text":"Open Favorites.","ai":false}`)
	out, msg, id := verdict(c.id, teamOnly, shownItem("chosen", ana, ad, ana.account, c.id, now, line))
	if !strings.Contains(out, "[chosen] Not proven") || !strings.Contains(out, "What the reporter's app showed as Plain Team's answer (not proven)") ||
		!strings.Contains(out, "Automatic answer: Open Favorites.") || strings.Contains(out, "[chosen] @") {
		t.Fatalf("a shown line:\n%s", out)
	}
	if msg["verified"] != false || msg["sender"] != nil || msg["sent_at"] == nil || len(msg["lines"].([]any)) != 2 {
		t.Fatalf("json: %v", msg)
	}
	for _, who := range []*person{team, ana} {
		if _, err := e.ops("ban", who.account.String(), "--rule", "4", "--report", id.String()); err == nil {
			t.Fatal("a shown line supports a ban")
		}
	}
	// Signed by anyone else, or as an envelope.
	refused("signed by Plain Team", c.id, teamOnly, shownItem("chosen", team, td, ana.account, c.id, now, line), "Open Favorites.")
	refused("signed by another person", c.id, teamOnly, shownItem("chosen", ben, bd, ana.account, c.id, now, line), "Open Favorites.")
	forged := *ad
	forged.key = bd.key
	refused("another device's key", c.id, teamOnly, shownItem("chosen", ana, &forged, ana.account, c.id, now, line), "Open Favorites.")
	refused("under the envelope's label", c.id, teamOnly, control(ana, ad, ana.account, c.id, string(line)), "Open Favorites.")
	// A header that is not a shown line's: notify, membership version and
	// hash, prekey.
	for name, at := range map[string]int{"notify": 2, "membership version": 26, "membership hash": 27, "prekey": 123} {
		refused(name, c.id, teamOnly, shownItem("chosen", ana, ad, ana.account, c.id, now, line, func(h []byte) { h[at] = 1 }), "Open Favorites.")
	}
	// An envelope's body under the shown label proves nothing either.
	refused("an answer under the shown label", c.id, teamOnly, shownItem("chosen", team, td, ana.account, c.id, now, []byte(answer)), "Open Settings.")
	// In another chat, or about anyone but Plain Team.
	refused("another chat", other.id, teamOnly, shownItem("chosen", ana, ad, ana.account, other.id, now, line), "Open Favorites.")
	refused("about a friend", other.id, []ids.ID{ben.account}, shownItem("chosen", ana, ad, ana.account, other.id, now, line), "Open Favorites.")
	both := []ids.ID{team.account, ben.account}
	if strings.Compare(both[0].String(), both[1].String()) > 0 {
		both[0], both[1] = both[1], both[0]
	}
	refused("about two", c.id, both, shownItem("chosen", ana, ad, ana.account, c.id, now, line), "Open Favorites.")
	// More than the sheet showed.
	refused("with the person's words", c.id, teamOnly,
		shownItem("chosen", ana, ad, ana.account, c.id, now, []byte(`{"t":"team_shown","v":1,"text":"Open Favorites.","ai":false,"q":"mine"}`)), "mine")
	refused("too long", c.id, teamOnly,
		shownItem("chosen", ana, ad, ana.account, c.id, now, []byte(`{"t":"team_shown","v":1,"text":"`+strings.Repeat("y", 1001)+`","ai":false}`)), "yyyy")

	// 3. A server with no Plain Team takes neither.
	e.beforeTeam(team, func() {
		if out := e.mustOps("reports", "show", id.String()); !strings.Contains(out, "Could not be verified") {
			t.Fatalf("shown with no Plain Team:\n%s", out)
		}
	})
	if n := e.count(`SELECT count(*) FROM accounts WHERE banned_at IS NOT NULL`); n != 0 {
		t.Fatalf("%d bans", n)
	}
}
