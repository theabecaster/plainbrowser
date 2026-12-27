package claims_test

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The owner's tools (design §3, §5.2) through the real routes: Hide, Pin,
// Off and Slow, what a reader sees of them, and what undoes them.

func (e *env) say(u *user, h, body string, parent string) string {
	e.t.Helper()
	e.clock.Advance(time.Second)
	id := ids.NewV7(e.clock.Now()).String()
	b := map[string]any{"id": id, "host": h, "body": body}
	if parent != "" {
		b["parent_id"] = parent
	}
	e.want(e.call("POST", "/v1/comments", u, b), 201, "")
	return id
}

// toolsMember tells a build that sends site_tools that this server takes
// site claims.
const toolsMember = `,"site_tools":true`

// ask is a read as the new app sends it; askOld as every build before it.
func (e *env) ask(path string, body map[string]any) resp {
	e.t.Helper()
	with := map[string]any{"site_tools": true}
	for k, v := range body {
		with[k] = v
	}
	return e.call("POST", "/v1/comments/"+path, nil, with)
}

func (e *env) askOld(path string, body map[string]any) resp {
	e.t.Helper()
	return e.call("POST", "/v1/comments/"+path, nil, body)
}

func (e *env) act(u *user, method, id, what string) resp {
	e.t.Helper()
	return e.call(method, "/v1/comments/"+id+"/"+what, u, nil)
}

func (e *env) mode(u *user, c started, mode string) resp {
	e.t.Helper()
	return e.call("PUT", "/v1/sites/claims/"+c.id+"/mode", u, map[string]any{"mode": mode})
}

func list(r resp, key string) []map[string]any {
	raw, _ := r.Body[key].([]any)
	var out []map[string]any
	for _, x := range raw {
		m, _ := x.(map[string]any)
		out = append(out, m)
	}
	return out
}

func idList(l []map[string]any) string {
	var out []string
	for _, c := range l {
		s, _ := c["id"].(string)
		out = append(out, s)
	}
	return strings.Join(out, ",")
}

// entries are the hidden list's comment ids, each with ">parent" for a reply.
func (e *env) hiddenList(h string) string {
	e.t.Helper()
	r := e.want(e.askOld("hidden", map[string]any{"host": h}), 200, "")
	var out []string
	for _, x := range list(r, "entries") {
		c, _ := x["comment"].(map[string]any)
		if c["hidden"] != true {
			e.t.Fatalf("an entry is not marked hidden: %s", r.Raw)
		}
		s, _ := c["id"].(string)
		if p, ok := x["parent"].(map[string]any); ok {
			s += ">" + p["id"].(string)
		}
		out = append(out, s)
	}
	return strings.Join(out, ",")
}

func eight(id string) []string {
	out := []string{id}
	for i := 0; len(out) < 8; i++ {
		out = append(out, ids.NewV7(t0.Add(time.Duration(i)*time.Hour)).String())
	}
	return out
}

// everything is every public read of a host, one after another.
func (e *env) everything(ask func(string, map[string]any) resp, h string, roots ...string) string {
	all := ask("read", map[string]any{"host": h}).Raw
	for _, r := range roots {
		all += ask("replies", map[string]any{"host": h, "parent_id": r}).Raw + ask("one", map[string]any{"host": h, "id": r}).Raw +
			ask("get", map[string]any{"host": h, "ids": eight(r)}).Raw
	}
	return all
}

func TestHide(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	r1 := e.say(ben, host, "one", "")
	r1a := e.say(cat, host, "one a", r1)
	r1b := e.say(ben, host, "one b", r1)
	r2 := e.say(cat, host, "two", "")
	r2a := e.say(ben, host, "two a", r2)
	before := e.everything(e.askOld, host, r1, r2)
	// site_tools on the first page of read is the one thing a new build gets here.
	got := e.everything(e.ask, host, r1, r2)
	if strings.Count(got, toolsMember) != 1 || strings.Contains(before, "site_tools") {
		t.Fatalf("who is told of site_tools:\n%s\n%s", before, got)
	}
	if got = strings.Replace(got, toolsMember, "", 1); got != before {
		t.Fatalf("an unclaimed host answers a new build differently:\n%s\n%s", before, got)
	}
	// Nobody holds it: everyone is refused, and nothing says a claim exists.
	e.want(e.act(ana, "PUT", r1, "hide"), 403, "forbidden")
	c := e.prove(ana, host)
	e.want(e.act(ben, "PUT", r1, "hide"), 403, "forbidden")
	e.want(e.act(ana, "PUT", ids.NewV7(t0).String(), "hide"), 404, "not_found")

	r := e.want(e.ask("read", map[string]any{"host": host}), 200, "")
	if r.Body["claimed"] != true || r.Body["hidden_count"] != nil || r.Body["pinned"] != nil {
		t.Fatalf("claimed, nothing hidden: %s", r.Raw)
	}
	// A hidden reply leaves its thread and the shown count.
	if r := e.want(e.act(ana, "PUT", r1a, "hide"), 200, ""); r.Body["hidden_count"] != 1.0 {
		t.Fatalf("%s", r.Raw)
	}
	r = e.ask("read", map[string]any{"host": host})
	if idList(list(r, "comments")) != r2+","+r1 || list(r, "comments")[1]["reply_count"] != 1.0 || r.Body["hidden_count"] != 1.0 {
		t.Fatalf("hidden reply: %s", r.Raw)
	}
	if r := e.ask("replies", map[string]any{"host": host, "parent_id": r1}); idList(list(r, "replies")) != r1b {
		t.Fatalf("replies: %s", r.Raw)
	}
	if got := e.hiddenList(host); got != r1a+">"+r1 {
		t.Fatalf("hidden list: %s", got)
	}
	// Its root hidden too: one entry, whole inside, with the reply's own mark.
	e.want(e.act(ana, "PUT", r1, "hide"), 200, "")
	if got := e.hiddenList(host); got != r1 {
		t.Fatalf("nested hides: %s", got)
	}
	r = e.ask("read", map[string]any{"host": host})
	if idList(list(r, "comments")) != r2 || r.Body["hidden_count"] != 1.0 {
		t.Fatalf("hidden root: %s", r.Raw)
	}
	r = e.ask("replies", map[string]any{"host": host, "parent_id": r1})
	if l := list(r, "replies"); idList(l) != r1a+","+r1b || l[0]["hidden"] != true || l[1]["hidden"] != nil {
		t.Fatalf("replies of a hidden root: %s", r.Raw)
	}
	if r := e.ask("get", map[string]any{"host": host, "ids": eight(r1)}); len(list(r, "comments")) != 0 {
		t.Fatalf("get: %s", r.Raw)
	}
	r = e.want(e.ask("one", map[string]any{"host": host, "id": r1b}), 200, "")
	if p, _ := r.Body["parent"].(map[string]any); p["hidden"] != true || p["reply_count"] != 2.0 {
		t.Fatalf("one: %s", r.Raw)
	}
	// Hidden is not gone: replies, likes and reports work, and nothing stored
	// but the hide changed. An older build sees the whole thread throughout.
	r1c := e.say(cat, host, "one c", r1)
	e.want(e.act(cat, "PUT", r1, "like"), 200, "")
	e.want(e.call("POST", "/v1/comments/"+r1+"/report", cat, map[string]any{"report_id": ids.NewV7(e.clock.Now()).String(), "category": 4}), 202, "")
	if n := e.count(`SELECT reply_count FROM comments WHERE id = $1`, r1); n != 3 {
		t.Fatalf("the stored count is %d", n)
	}
	if r := e.askOld("read", map[string]any{"host": host}); idList(list(r, "comments")) != r2+","+r1 || strings.Contains(r.Raw, "hidden") || strings.Contains(r.Raw, "claimed") {
		t.Fatalf("an old build: %s", r.Raw)
	}
	// Repeats change nothing and are not counted.
	acts := e.count(`SELECT coalesce(sum(n), 0) FROM rate_counters WHERE kind = 'claim_act'`)
	e.want(e.act(ana, "PUT", r1, "hide"), 200, "")
	e.want(e.act(ana, "DELETE", r2, "hide"), 200, "")
	if n := e.count(`SELECT coalesce(sum(n), 0) FROM rate_counters WHERE kind = 'claim_act'`); n != acts || acts != 2 {
		t.Fatalf("counted %d then %d", acts, n)
	}
	// A hidden root its author deletes stays as a placeholder and can still
	// be unhidden.
	e.want(e.call("DELETE", "/v1/comments/"+r1, ben, nil), 204, "")
	if got := e.hiddenList(host); got != r1 {
		t.Fatalf("a deleted root: %s", got)
	}
	e.want(e.act(ana, "PUT", r1, "hide"), 404, "not_found")
	e.want(e.act(ana, "DELETE", r1, "hide"), 200, "")
	if got := e.hiddenList(host); got != r1a+">"+r1 {
		t.Fatalf("after Unhide: %s", got)
	}
	// Removed by Plain, or by its author: out of the list and the count.
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, r1a)
	if r := e.ask("read", map[string]any{"host": host}); r.Body["hidden_count"] != nil {
		t.Fatalf("removed: %s", r.Raw)
	}
	e.want(e.act(ana, "PUT", r2a, "hide"), 200, "")
	e.want(e.call("DELETE", "/v1/comments/"+r2a, ben, nil), 204, "")
	if n := e.count(`SELECT count(*) FROM site_claim_hides WHERE comment_id = $1`, r2a); n != 0 {
		t.Fatal("a deleted comment keeps its hide")
	}
	// The claim's end gives everything back at once.
	e.want(e.act(ana, "PUT", r1c, "hide"), 200, "")
	e.want(e.call("DELETE", "/v1/sites/claims/"+c.id, ana, nil), 204, "")
	if a, b := e.everything(e.ask, host, r1, r2), e.everything(e.askOld, host, r1, r2); strings.Replace(a, toolsMember, "", 1) != b || strings.Contains(a, "hidden") {
		t.Fatalf("after Stop Managing:\n%s\n%s", a, b)
	}
	e.want(e.act(ana, "PUT", r2, "hide"), 403, "forbidden")
	// The next holder starts clean, and may hide the same comment.
	e.zone.set(name(host))
	e.prove(cat, host)
	if got := e.hiddenList(host); got != "" {
		t.Fatalf("the next holder inherits: %s", got)
	}
	e.want(e.act(cat, "PUT", r1c, "hide"), 200, "")
	if err := e.app.Claims.Sweep(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got, n := e.hiddenList(host), e.count(`SELECT count(*) FROM site_claim_hides`); got != r1c+">"+r1 || n != 1 {
		t.Fatalf("after the sweep: %s, %d rows", got, n)
	}
}

// §2.5's two clocks, read on every use with the job stopped: powers and the
// first line end 72 hours after the last confirmation, settings after 7 days.
func TestToolsClocks(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.say(ben, host, "a", "")
	b := e.say(ben, host, "b", "")
	c := e.prove(ana, host)
	e.want(e.act(ana, "PUT", a, "hide"), 200, "")
	e.want(e.mode(ana, c, "slow"), 200, "")
	e.clock.Advance(72*time.Hour - time.Minute)
	e.want(e.act(ana, "PUT", b, "pin"), 200, "")
	e.clock.Advance(2 * time.Minute)
	e.want(e.act(ana, "PUT", b, "hide"), 403, "forbidden")
	e.want(e.act(ana, "DELETE", a, "hide"), 403, "forbidden")
	e.want(e.mode(ana, c, "open"), 403, "forbidden")
	r := e.ask("read", map[string]any{"host": host})
	if r.Body["claimed"] != nil || r.Body["hidden_count"] != 1.0 || r.Body["pinned"] == nil || r.str("mode") != "slow" {
		t.Fatalf("past the powers: %s", r.Raw)
	}
	g := e.call("GET", "/v1/sites/claims", ana, nil)
	if strings.Contains(g.Raw, "can_manage") || !strings.Contains(g.Raw, `"mode":"slow"`) {
		t.Fatalf("past the powers: %s", g.Raw)
	}
	e.clock.Advance(4 * day)
	r = e.ask("read", map[string]any{"host": host})
	if r.str("mode") != "open" || strings.Replace(r.Raw, toolsMember, "", 1) != e.askOld("read", map[string]any{"host": host}).Raw {
		t.Fatalf("past the settings: %s", r.Raw)
	}
}

func TestPin(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	first := e.say(ben, host, "first", "")
	reply := e.say(ana, host, "reply", first)
	var last string
	for i := 0; i < 31; i++ { // first leaves the first page
		if i == 9 || i == 18 || i == 27 {
			e.clock.Advance(time.Hour)
		}
		last = e.say(ana, host, fmt.Sprint("filler ", i), "")
	}
	c := e.prove(ana, host)
	e.want(e.act(ben, "PUT", first, "pin"), 403, "forbidden")
	e.want(e.act(ana, "PUT", reply, "pin"), 404, "not_found")
	pinned := func() string {
		r := e.ask("read", map[string]any{"host": host})
		p, _ := r.Body["pinned"].(map[string]any)
		s, _ := p["id"].(string)
		return s
	}
	e.want(e.act(ana, "PUT", first, "pin"), 200, "")
	if pinned() != first {
		t.Fatal("a pin from a later page is missing")
	}
	e.want(e.act(ana, "PUT", last, "pin"), 200, "")
	if r := e.ask("read", map[string]any{"host": host}); pinned() != last || !strings.HasPrefix(idList(list(r, "comments")), last) {
		t.Fatal("the pin did not move, or left its place in the list")
	}
	if strings.Contains(e.askOld("read", map[string]any{"host": host}).Raw, "pinned") {
		t.Fatal("an old build got a pin")
	}
	e.want(e.act(ana, "DELETE", first, "pin"), 200, "") // not the pinned one
	if pinned() != last {
		t.Fatal("unpinning another comment took the pin")
	}
	// Hide takes the pin off, and a hidden comment cannot be pinned.
	e.want(e.act(ana, "PUT", last, "hide"), 200, "")
	e.want(e.act(ana, "PUT", last, "pin"), 404, "not_found")
	if pinned() != "" {
		t.Fatal("a hidden comment is pinned")
	}
	// An author who deletes the pinned comment and posts other words under
	// its id does not get the pin.
	e.want(e.act(ana, "PUT", first, "pin"), 200, "")
	e.exec(`DELETE FROM comments WHERE id = $1`, first)
	e.clock.Advance(time.Second)
	e.want(e.call("POST", "/v1/comments", ben, map[string]any{"id": first, "host": host, "body": "buy this"}), 201, "")
	if pinned() != "" {
		t.Fatal("bait and switch")
	}
	e.want(e.act(ana, "PUT", first, "pin"), 200, "")
	e.want(e.call("DELETE", "/v1/sites/claims/"+c.id, ana, nil), 204, "")
	if pinned() != "" {
		t.Fatal("the pin outlived the claim")
	}
}

// §5.2 "Mode": the strictest of Plain's switches and the owner's wins, and
// no claim touches Plain's own.
func TestOwnerMode(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	e.say(ben, host, "hello", "")
	c := e.prove(ana, host)
	e.want(e.mode(ben, c, "off"), 404, "not_found")
	e.want(e.mode(ana, c, "read_only"), 400, "malformed")
	for _, tc := range []struct{ global, plain, opted, owner, want string }{
		{"on", "", "", "off", "opted_out"}, {"on", "", "", "slow", "slow"}, {"on", "", "", "", "open"},
		{"on", "off", "", "slow", "off"}, {"on", "off", "", "off", "off"}, {"on", "slow", "", "", "slow"}, {"on", "slow", "", "off", "opted_out"},
		{"read_only", "", "", "slow", "read_only"}, {"read_only", "", "", "off", "opted_out"},
		{"off", "", "", "off", "global_off"}, {"off", "", "", "", "global_off"}, {"on", "", "yes", "", "opted_out"},
	} {
		e.exec(`UPDATE settings SET comments_mode = $1`, tc.global)
		e.exec(`DELETE FROM comment_hosts`)
		e.exec(`DELETE FROM comment_optouts`)
		if tc.plain != "" {
			e.exec(`INSERT INTO comment_hosts (host, state, changed_at) VALUES ($1, $2, $3)`, host, tc.plain, t0)
		}
		if tc.opted != "" {
			e.exec(`INSERT INTO comment_optouts (host, requested_at) VALUES ($1, $2)`, host, t0)
		}
		e.exec(`UPDATE site_claims SET owner_mode = NULLIF($2, '') WHERE id = $1`, c.id, tc.owner)
		if a, b := e.ask("read", map[string]any{"host": host}), e.askOld("read", map[string]any{"host": host}); a.str("mode") != tc.want || b.str("mode") != tc.want {
			t.Errorf("%+v: %s / %s", tc, a.str("mode"), b.str("mode"))
		}
		canTurnOn := strings.Contains(e.call("GET", "/v1/sites/claims", ana, nil).Raw, `"can_turn_on":true`)
		if want := tc.owner == "off" && tc.global != "off" && tc.plain != "off" && tc.opted == ""; canTurnOn != want {
			t.Errorf("%+v: can_turn_on %v", tc, canTurnOn)
		}
	}
	e.exec(`UPDATE settings SET comments_mode = 'on'`)
	e.exec(`DELETE FROM comment_hosts`)
	e.exec(`DELETE FROM comment_optouts`)
	e.exec(`UPDATE site_claims SET owner_mode = NULL`)

	if r := e.want(e.mode(ana, c, "off"), 200, ""); r.str("mode") != "off" || r.Body["can_turn_on"] != true || r.Body["can_manage"] != true {
		t.Fatalf("%s", r.Raw)
	}
	e.want(e.askOld("replies", map[string]any{"host": host, "parent_id": c.id}), 403, "comments_off")
	e.want(e.call("POST", "/v1/comments", ben, map[string]any{"id": ids.NewV7(e.clock.Now()).String(), "host": host, "body": "x"}), 403, "comments_off")
	if n := e.count(`SELECT count(*) FROM comment_optouts`); n != 0 {
		t.Fatal("the owner's Off wrote Plain's opt-out list")
	}
	// Slow holds the owner too.
	e.want(e.mode(ana, c, "slow"), 200, "")
	e.say(ana, host, "one", "")
	e.want(e.call("POST", "/v1/comments", ana, map[string]any{"id": ids.NewV7(e.clock.Now()).String(), "host": host, "body": "two"}), 429, "rate_limited")
	// L24: 6 changes a day, repeats free; Stop Managing counts, and works.
	e.want(e.mode(ana, c, "slow"), 200, "")
	for _, m := range []string{"open", "off", "open", "slow"} {
		e.want(e.mode(ana, c, m), 200, "")
	}
	e.want(e.mode(ana, c, "open"), 429, "rate_limited")
	e.want(e.call("DELETE", "/v1/sites/claims/"+c.id, ana, nil), 204, "")
	if n := e.count(`SELECT n FROM rate_counters WHERE kind = 'claim_mode'`); n != 7 {
		t.Fatalf("%d mode changes counted", n)
	}
	if r := e.askOld("read", map[string]any{"host": host}); r.str("mode") != "open" {
		t.Fatalf("the mode outlived the claim: %s", r.Raw)
	}
}

// §3.5: with everything set, the holder, a stranger and nobody at all get
// the same bytes from every public route, and no answer or push says whose
// claim it is.
func TestNobodyLearnsWho(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.say(ben, host, "a", "")
	b := e.say(ben, host, "b", "")
	d := e.device(ana)
	c := e.prove(ana, host)
	e.want(e.act(ana, "PUT", a, "hide"), 200, "")
	e.want(e.act(ana, "PUT", b, "pin"), 200, "")
	for _, q := range []struct {
		path string
		body map[string]any
	}{{"read", map[string]any{"host": host}}, {"replies", map[string]any{"host": host, "parent_id": a}},
		{"one", map[string]any{"host": host, "id": a}}, {"hidden", map[string]any{"host": host}}} {
		q.body["site_tools"] = true
		var got []string
		for _, u := range []*user{nil, ana, ben} {
			got = append(got, e.call("POST", "/v1/comments/"+q.path, u, q.body).Raw)
		}
		if got[0] != got[1] || got[1] != got[2] {
			t.Errorf("%s depends on who asks: %q", q.path, got)
		}
		if strings.Contains(got[0], ana.id.String()) || strings.Contains(got[0], "ana") || strings.Contains(got[0], c.id) {
			t.Errorf("%s names the holder: %s", q.path, got[0])
		}
	}
	if got := e.text(`SELECT site FROM push_jobs WHERE device_id = $1`, d); got != host {
		t.Fatalf("the push's site: %q", got)
	}
	// Delete Account: the log keeps the acts, not the account.
	if n := e.count(`SELECT count(*) FROM site_claim_log WHERE action IN ('hid', 'pinned') AND actor = $1`, ana.id); n != 2 {
		t.Fatalf("%d acts logged", n)
	}
}

// L23: 120 acts an hour together, and the 121st changes nothing.
func TestToolsLimit(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	a := e.say(ben, host, "a", "")
	e.prove(ana, host)
	e.exec(`INSERT INTO rate_counters (account_id, kind, scope, window_start, n) VALUES ($1, 'claim_act', $2, $3, 119)`,
		ana.id, host, e.clock.Now().Truncate(time.Hour))
	e.want(e.act(ana, "PUT", a, "hide"), 200, "")
	e.want(e.act(ana, "DELETE", a, "hide"), 429, "rate_limited")
	if e.hiddenList(host) != a {
		t.Fatal("a refused act changed something")
	}
}

// The hidden list pages, newest first, with no entry lost or repeated.
func TestHiddenPages(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	c := e.prove(ana, host)
	var want []string
	for i := 0; i < 65; i++ {
		e.clock.Advance(time.Second)
		id := ids.NewV7(e.clock.Now())
		e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, created_at, last_reply_at, expires_at)
			VALUES ($1, $2, $3, 'x', '\x00', 'visible', $4, $4, $5)`, id, host, ben.id, e.clock.Now(), e.clock.Now().Add(365*day))
		e.exec(`INSERT INTO site_claim_hides (comment_id, claim_id, at) VALUES ($1, $2, $3)`, id, c.id, e.clock.Now())
		want = append([]string{id.String()}, want...)
	}
	var got []string
	body := map[string]any{"host": host}
	for pages := 0; pages < 5; pages++ {
		r := e.want(e.askOld("hidden", body), 200, "")
		for _, x := range list(r, "entries") {
			got = append(got, x["comment"].(map[string]any)["id"].(string))
		}
		next, ok := r.Body["next"].(string)
		if !ok {
			break
		}
		body["cursor"] = next
	}
	if a, b := strings.Join(got, ","), strings.Join(want, ","); a != b {
		t.Fatalf("got %d, want %d", len(got), len(want))
	}
}

// A hide racing the claim's end, a comment's delete and the daily sweep:
// nothing deadlocks, and nothing stays hidden after.
func TestHideRaces(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	for round := 0; round < 8; round++ {
		h := fmt.Sprintf("race%d.com", round)
		root := e.say(ben, h, "root", "")
		reply := e.say(ana, h, "reply", root)
		e.clock.Advance(day)
		c := e.prove(ana, h)
		var wg sync.WaitGroup
		run := func(f func()) { wg.Add(1); go func() { defer wg.Done(); f() }() }
		check := func(r resp) {
			if r.Status >= 500 {
				t.Errorf("%d %s", r.Status, r.Raw)
			}
		}
		run(func() { check(e.act(ana, "PUT", root, "hide")) })
		run(func() { check(e.act(ana, "PUT", reply, "hide")) })
		run(func() { check(e.act(ana, "PUT", root, "pin")) })
		run(func() { check(e.call("DELETE", "/v1/sites/claims/"+c.id, ana, nil)) })
		run(func() { check(e.call("DELETE", "/v1/comments/"+reply, ana, nil)) })
		run(func() {
			if err := e.app.Claims.Sweep(context.Background()); err != nil {
				t.Error(err)
			}
		})
		wg.Wait()
		if e.state(c) != "ended" {
			t.Fatalf("round %d: %s", round, e.state(c))
		}
		if r := e.ask("read", map[string]any{"host": h}); r.Body["hidden_count"] != nil || r.Body["pinned"] != nil || len(list(r, "comments")) != 1 {
			t.Fatalf("round %d: %s", round, r.Raw)
		}
	}
}
