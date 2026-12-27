package notices_test

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The app's routes: always on without any setting, the list's order and
// pages, the acknowledgment's revision rules, the appeal's limits, and what
// a banned session may call.

// Notices are always on without any setting: the app's routes answer 200
// and the mod_notices job sends the account push.
func TestNoticesRoutesAndPushNeedNoSetting(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.want(e.call("GET", "/v1/account/notices", ana.token, nil), 200, "")
	e.want(e.call("GET", "/v1/account/notices/"+ev.ID, ana.token, nil), 200, "")
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 1}}}), 200, "")
	e.want(e.appeal(ana, ev.ID, "removed", 1, "Please look again at this."), 200, "")
	if ev.State != "active" {
		t.Fatalf("event state %q, want active", ev.State)
	}
	if out := e.mustOps("appeals", "list", "--json"); !strings.Contains(out, `"routes":"on"`) {
		t.Fatalf("appeals list: %s", out)
	}
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if n := e.count(`SELECT count(*) FROM mod_outbox WHERE state = 'pending'`); n != 0 {
		t.Fatalf("%d pending outbox rows", n)
	}
	if len(e.push.Sent()) != 1 {
		t.Fatalf("sent %d pushes, want 1", len(e.push.Sent()))
	}
	if len(e.mail.Sent()) != 1 {
		t.Fatalf("sent %d emails, want 1", len(e.mail.Sent()))
	}
}

// The order (design §6): the standing ban, then waiting appeals, then
// unseen, then the rest, each newest change first; 50 a page; the cursor
// walks it all without repeats. 60 entries bury nothing.
func TestListOrderAndPages(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	var first string
	for i := 0; i < 60; i++ {
		c := e.post(ana, fmt.Sprintf("comment %d", i))
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
		ev := e.commentEvent(c)
		if i == 0 {
			first = ev.ID
		}
		e.exec(`UPDATE mod_events SET seen_rev = rev, shown_at = $2, appeal_until = $3 WHERE id::text = $1`, ev.ID, e.clock.Now(), e.clock.Now().Add(90*day))
	}
	// The oldest gets an appeal: it comes first after the ban.
	e.want(e.appeal(ana, first, "removed", 1, "The oldest one, please look."), 200, "")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	r := e.notices(ana)
	list := r.list("notices")
	if len(list) != 50 || list[0]["kind"] != "ban" || list[1]["id"] != first || r.Body["next"] == nil {
		t.Fatalf("page 1: %d, %v %v, next %v", len(list), list[0]["kind"], list[1]["id"], r.Body["next"])
	}
	if r.Body["unseen"] != float64(1) {
		t.Fatalf("unseen %v", r.Body["unseen"])
	}
	seenIDs := map[string]bool{}
	for _, n := range list {
		seenIDs[n["id"].(string)] = true
	}
	r2 := e.want(e.call("GET", "/v1/account/notices?before="+r.Body["next"].(string), ana.token, nil), 200, "")
	for _, n := range r2.list("notices") {
		if seenIDs[n["id"].(string)] {
			t.Fatal("a repeat across pages")
		}
		seenIDs[n["id"].(string)] = true
	}
	if len(seenIDs) != 61 || r2.Body["next"] != nil {
		t.Fatalf("walked %d entries, next %v", len(seenIDs), r2.Body["next"])
	}
	e.want(e.call("GET", "/v1/account/notices?before=bogus", ana.token, nil), 400, "bad_request")
	// Another person's entry is not found; reading changes nothing.
	ben := e.user("ben")
	e.want(e.call("GET", "/v1/account/notices/"+first, ben.token, nil), 404, "not_found")
	if len(e.notices(ben).list("notices")) != 0 {
		t.Fatal("ben sees ana's entries")
	}
}

// Seen: only the current revision counts; an older one changes nothing
// and the answer carries the newer entry; a higher one refuses the call.
// Two devices: one acknowledging an old revision never hides a newer one.
func TestSeenRevisions(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	// Device A read rev 1; the operator removes (rev 2) before A
	// acknowledges.
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", "1")
	n := e.seen(ana, ev.ID, 1)
	if n["rev"] != float64(2) || n["seen"] != false || n["toast"] != true || n["appeal_until"] != nil {
		t.Fatalf("an old revision counted: %v", n)
	}
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 3}}}), 400, "bad_request")
	if e.commentEvent(c).SeenRev != 0 {
		t.Fatal("a refused call changed something")
	}
	n = e.seen(ana, ev.ID, 2)
	if n["seen"] != true || n["toast"] != false || n["can_appeal"] != true {
		t.Fatalf("current revision: %v", n)
	}
	until := n["appeal_until"].(float64)
	// A second acknowledgment never moves the window.
	e.clock.Advance(day)
	if n = e.seen(ana, ev.ID, 2); n["appeal_until"].(float64) != until {
		t.Fatal("the window moved")
	}
	// More than 50 entries in one call, or none: refused.
	many := []any{}
	for i := 0; i < 51; i++ {
		many = append(many, map[string]any{"id": ev.ID, "rev": 2})
	}
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": many}), 400, "bad_request")
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{}}), 400, "bad_request")
	// A retracted or another's id is left out of the answer.
	r := e.want(e.call("POST", "/v1/account/notices/seen", e.user("ben").token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 2}}}), 200, "")
	if len(r.list("notices")) != 0 {
		t.Fatal("another person's entry")
	}
}

// The window: 90 days from the first acknowledgment; past it, closed.
func TestAppealWindowAndPhase(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "Wrong phase in this draft."), 409, "changed")
	r := e.want(e.appeal(ana, ev.ID, "removed", 2, "Wrong revision here."), 409, "changed")
	if r.obj("notice")["rev"] != float64(1) {
		t.Fatalf("409 changed carries no notice: %s", r.Raw)
	}
	e.clock.Advance(90*day + time.Second)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "Too late for an appeal."), 409, "appeal_closed")
	// A reversed or retracted decision: closed, or not found.
	d := e.post(ana, "y")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6")
	dev := e.commentEvent(d)
	e.seen(ana, dev.ID, 1)
	e.mustOps("comments", "restore", d.String(), "--account", "@ana", "--rev", "1")
	e.want(e.appeal(ana, dev.ID, "removed", 2, "It is back already."), 409, "appeal_closed")
	f := e.post(ana, "z")
	e.mustOps("comments", "remove", f.String(), "--account", "@ana", "--rule", "6")
	fev := e.commentEvent(f)
	e.mustOps("comments", "restore", f.String(), "--account", "@ana", "--rev", "1", "--mistake")
	e.want(e.appeal(ana, fev.ID, "removed", 1, "Was never shown to me."), 404, "not_found")
	e.want(e.appeal(ana, ids.NewV4().String(), "removed", 1, "No such entry at all."), 404, "not_found")
}

// Appeal text: cleaned, then 10 to 1,000 characters and at most 4,000
// bytes; control, format and bidi characters dropped.
func TestAppealText(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	var evs []string
	for i := 0; i < 3; i++ {
		c := e.post(ana, "x")
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
		ev := e.commentEvent(c)
		e.seen(ana, ev.ID, 1)
		evs = append(evs, ev.ID)
	}
	e.want(e.appeal(ana, evs[0], "removed", 1, "  short‮​  "), 400, "bad_request")
	e.want(e.appeal(ana, evs[0], "removed", 1, strings.Repeat("a", 1001)), 400, "bad_request")
	e.want(e.appeal(ana, evs[0], "removed", 1, strings.Repeat("𝐀", 1001)), 400, "bad_request")
	e.want(e.call("POST", "/v1/account/notices/"+evs[0]+"/appeal", ana.token, map[string]any{"text": "a long enough text", "phase": "removed"}), 400, "bad_request")
	e.want(e.appeal(ana, evs[0], "removed", 1, "line one\nline⁦ two\x1b[31m"), 200, "")
	if got := e.str(`SELECT text FROM mod_appeals WHERE event_id::text = $1`, evs[0]); got != "line one line two[31m" {
		t.Fatalf("stored %q", got)
	}
	e.want(e.appeal(ana, evs[1], "removed", 1, strings.Repeat("é", 1000)), 200, "")
	e.want(e.appeal(ana, evs[2], "removed", 1, strings.Repeat("a", 10)), 200, "")
}

// The appeal limits: 3 a day per account, 3 per device, 10 per address;
// a refusal counts nothing.
func TestAppealLimits(t *testing.T) {
	e := newEnv(t)
	mk := func(u *user, n int) []string {
		var out []string
		for i := 0; i < n; i++ {
			c := e.post(u, "x")
			e.mustOps("comments", "remove", c.String(), "--account", u.id.String(), "--rule", "6")
			ev := e.commentEvent(c)
			e.seen(u, ev.ID, 1)
			out = append(out, ev.ID)
		}
		return out
	}
	text := "Please look at this again."
	ana := e.user("ana")
	evs := mk(ana, 5)
	// A refused appeal (bad text, conflict) counts nothing.
	for i := 0; i < 5; i++ {
		e.want(e.appeal(ana, evs[0], "removed", 1, "short"), 400, "bad_request")
		e.want(e.appeal(ana, evs[0], "removed", 9, text), 409, "changed")
	}
	for i := 0; i < 3; i++ {
		e.want(e.appeal(ana, evs[i], "removed", 1, text), 200, "")
	}
	e.want(e.appeal(ana, evs[3], "removed", 1, text), 429, "rate_limited")
	// The next day: one more.
	e.clock.Advance(day)
	e.want(e.appeal(ana, evs[3], "removed", 1, text), 200, "")

	// Per device: a second account signed in on the same device.
	// One phone, signed in to one account after another: the session moves
	// to the device each time.
	onPhone := func(u *user) {
		e.exec(`UPDATE sessions SET device_id = NULL WHERE device_id = $1`, ana.device)
		e.exec(`UPDATE sessions SET device_id = $2 WHERE account_id = $1`, u.id, ana.device)
	}
	ben := e.user("ben")
	bevs := mk(ben, 1)
	onPhone(ben)
	e.want(e.appeal(ben, bevs[0], "removed", 1, text), 200, "")
	cat := e.user("cat")
	cevs := mk(cat, 2)
	onPhone(cat)
	// The device's day: ana 1, ben 1, cat 1, then full; cat's own count is 1.
	e.want(e.appeal(cat, cevs[0], "removed", 1, text), 200, "")
	e.want(e.appeal(cat, cevs[1], "removed", 1, text), 429, "rate_limited")

	// Per address: unbound sessions from one address, 10 a day.
	addr := "192.0.2.7"
	n := 0
	for i := 0; n < 11; i++ {
		u := e.user(fmt.Sprintf("u%d", i))
		e.exec(`UPDATE sessions SET device_id = NULL WHERE account_id = $1`, u.id)
		ev := mk(u, 1)[0]
		r := e.callFrom(addr, "POST", "/v1/account/notices/"+ev+"/appeal", u.token, map[string]any{"text": text, "phase": "removed", "rev": 1})
		n++
		if n <= 10 {
			e.want(r, 200, "")
		} else {
			e.want(r, 429, "rate_limited")
		}
	}
}

// Reads and acknowledgments: 120 an hour per account.
func TestReadAndSeenLimits(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.clock.Set(time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC))
	for i := 0; i < 120; i++ {
		path := "/v1/account/notices"
		if i%2 == 1 {
			path += "/" + ev.ID
		}
		e.want(e.call("GET", path, ana.token, nil), 200, "")
	}
	e.want(e.call("GET", "/v1/account/notices", ana.token, nil), 429, "rate_limited")
	for i := 0; i < 120; i++ {
		e.seen(ana, ev.ID, 1)
	}
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 1}}}), 429, "rate_limited")
}

// What a banned session reaches (design §7): exactly the allow-list. Every
// other route of the API answers 403 account_banned; reading Site
// Comments takes no session at all.
func TestBannedSessionRoutes(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	allowed := map[string]bool{
		"GET /v1/account": true, "GET /v1/account/status": true,
		"POST /v1/auth/apple/nonce": true, "POST /v1/auth/apple": true,
		"POST /v1/auth/email/start": true, "POST /v1/auth/email/finish": true,
		"POST /v1/auth/passkey/sign-in/begin": true, "POST /v1/auth/passkey/sign-in/finish": true,
		"POST /v1/auth/sign-out": true, "POST /v1/account/delete": true,
		"GET /v1/account/notices": true, "GET /v1/account/notices/{id}": true,
		"POST /v1/account/notices/seen": true, "POST /v1/account/notices/{id}/appeal": true,
		// Comment mentions (docs/research/comment-mentions-design.md §1.4, §1.4a, S10,
		// S16): a banned account still finds its name in comments and removes it.
		"GET /v1/comments/mentions": true, "DELETE /v1/comments/{id}/mention": true,
		"GET /v1/comments/{id}/mine": true,
	}
	// Routes that take no session: a banned token is not read there.
	sessionless := map[string]bool{
		"POST /v1/auth/signup": true, "POST /v1/invites/preview": true,
		"POST /v1/comments/read": true, "POST /v1/comments/replies": true, "POST /v1/comments/get": true, "POST /v1/comments/one": true,
		// What a site's owner hid is everyone's to read (site-claim-design §5.3).
		"POST /v1/comments/hidden": true,
		"POST /v1/ai-reports":      true,
		// Plain Team's bot signs in with its secret, not a session (404 where it is not set).
		"POST /v1/auth/team": true,
		// The agents' CLI signs in with its secret too (404 where it is not set).
		"POST /v1/auth/agent": true,
		// The provider the privacy policy names, for the bot's check-config (audit B3).
		"GET /v1/team/provider": true,
	}
	// Covered by passkey_flow_test: its finish checks the ceremony before
	// the session, and refuses a banned one there.
	sessionless["POST /v1/auth/passkey/register/finish"] = true
	if len(e.app.Patterns) < 70 {
		t.Fatalf("only %d routes", len(e.app.Patterns))
	}
	// A body most routes accept far enough to read the session.
	body := map[string]any{"seq": 1, "until": nil, "generation": 1, "purpose": "link"}
	// Delete Account last: a test account without a sign-in method needs
	// no second step, so it really goes.
	patterns := []string{}
	for _, p := range e.app.Patterns {
		if p != "POST /v1/account/delete" {
			patterns = append(patterns, p)
		}
	}
	patterns = append(patterns, "POST /v1/account/delete")
	if list := e.notices(ana).list("notices"); len(list) != 1 || list[0]["kind"] != "ban" || list[0]["basis"] != "account" {
		t.Fatalf("banned list: %v", list)
	}
	for _, p := range patterns {
		// A fresh session for every route: sign-out and delete end theirs.
		tok := e.session(ana)
		method, path, _ := strings.Cut(p, " ")
		for _, w := range []string{"{id}", "{account_id}", "{q}"} {
			path = strings.ReplaceAll(path, w, ids.NewV4().String())
		}
		path = strings.ReplaceAll(path, "{handle}", "someone")
		var r resp
		if allowed[p] {
			r = e.call(method, path, tok, map[string]any{})
		} else {
			r = e.call(method, path, tok, body)
		}
		banned := r.Status == http.StatusForbidden && r.code() == "account_banned"
		switch {
		case allowed[p] && banned:
			t.Errorf("%s: a banned session is refused", p)
		case sessionless[p]:
		case !allowed[p] && !banned:
			t.Errorf("%s: a banned session got %d %s", p, r.Status, r.code())
		}
	}
}

// A retraction racing an acknowledgment: one wins; a retracted entry is
// never acknowledged (so never toasted), and an acknowledged one is never
// retracted.
func TestRetractionRacesSeen(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	for i := 0; i < 20; i++ {
		c := e.post(ana, "race")
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
		ev := e.commentEvent(c)
		var wg sync.WaitGroup
		var seenStatus int
		var seenList []map[string]any
		wg.Add(2)
		go func() {
			defer wg.Done()
			r := e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 1}}})
			seenStatus, seenList = r.Status, r.list("notices")
		}()
		go func() {
			defer wg.Done()
			_, _ = e.ops("comments", "restore", c.String(), "--account", "@ana", "--rev", "1", "--mistake")
		}()
		wg.Wait()
		ev = e.commentEvent(c)
		switch ev.State {
		case "retracted":
			if ev.SeenRev != 0 || len(seenList) != 0 {
				t.Fatalf("retracted yet acknowledged: %+v %v", ev, seenList)
			}
		case "reversed":
			if ev.SeenRev != 1 || len(seenList) != 1 || seenStatus != 200 {
				t.Fatalf("acknowledged yet: %+v", ev)
			}
		default:
			t.Fatalf("state %s", ev.State)
		}
		e.clock.Advance(time.Minute)
	}
}

// Delete Account racing an appeal: either the appeal is stored and then
// deleted with the account, or the appeal finds no session; never an
// orphan.
func TestDeletionRacesAppeal(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_ = e.appeal(ana, ev.ID, "removed", 1, "Racing my own deletion.")
	}()
	go func() {
		defer wg.Done()
		_ = e.app.Auth.DeleteWithoutSession(context.Background(), ana.id, true, nil, nil)
	}()
	wg.Wait()
	if e.count(`SELECT count(*) FROM mod_appeals WHERE account_id = $1`, ana.id)+e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1`, ana.id) != 0 {
		t.Fatal("an appeal or event outlived the account")
	}
}

// Acknowledging the first page before reading the next (what the app
// does) never repeats an entry on the next page.
func TestPagesStableWhileSeen(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	for i := 0; i < 60; i++ {
		c := e.post(ana, fmt.Sprintf("c%d", i))
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	}
	r := e.notices(ana)
	got := map[string]bool{}
	var seen []any
	for _, n := range r.list("notices") {
		got[n["id"].(string)] = true
		seen = append(seen, map[string]any{"id": n["id"], "rev": n["rev"]})
	}
	e.want(e.call("POST", "/v1/account/notices/seen", ana.token, map[string]any{"seen": seen}), 200, "")
	e.clock.Advance(time.Second)
	r2 := e.want(e.call("GET", "/v1/account/notices?before="+r.Body["next"].(string), ana.token, nil), 200, "")
	for _, n := range r2.list("notices") {
		if got[n["id"].(string)] {
			t.Fatal("an acknowledged entry came again on the next page")
		}
		got[n["id"].(string)] = true
	}
	if len(got) != 60 {
		t.Fatalf("walked %d of 60", len(got))
	}
}
