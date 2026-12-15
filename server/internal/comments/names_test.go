package comments_test

import (
	"net/url"
	"testing"

	"plainbrowser.com/server/internal/ids"
)

// Your Name in Comments (docs/research/comment-mentions-design.md §1.4a,
// tests S19 to S23): GET /v1/comments/mentions.

// names reads u's list from cursor (nil: the first page).
func (e *env) names(u *user, cursor *string) resp {
	e.t.Helper()
	path := "/v1/comments/mentions"
	if cursor != nil {
		path += "?cursor=" + url.QueryEscape(*cursor)
	}
	return e.call("GET", path, u.token, nil)
}

// nameIDs is the comment ids of an answer's rows, in order.
func nameIDs(r resp) []string {
	var out []string
	list, _ := r.Body["mentions"].([]any)
	for _, x := range list {
		out = append(out, x.(map[string]any)["comment_id"].(string))
	}
	return out
}

// mentionRow stores u's mention in comment id straight away, as a post
// with the mention would (the rule under test is the read's).
func (e *env) mentionRow(id ids.ID, u *user) {
	e.t.Helper()
	e.exec(`INSERT INTO comment_mentions (comment_id, account_id, s, l, name) VALUES ($1, $2, 0, 2, NULL)`, id, u.id)
}

// S19: the session's own rows only, newest first, with the site, the
// author's handle and the time, and the count on the first page.
func TestNamesOwnRowsOnly(t *testing.T) {
	e := newEnv(t)
	ana, rob, cy := e.old("ana"), e.old("robin"), e.old("cy")
	e.friends(ana, rob)
	e.friends(cy, rob)
	e.friends(ana, cy)
	first := idOf(e.want(e.postMentions(ana, "example.com", "hi @robin", mention(rob, "hi @robin", "@robin", "R")), 201, ""))
	e.clock.Advance(1e9)
	second := idOf(e.want(e.postMentions(cy, "nytimes.com", "yo @robin", mention(rob, "yo @robin", "@robin", "R")), 201, ""))
	e.want(e.postMentions(rob, "example.com", "and @ana", mention(ana, "and @ana", "@ana", "A")), 201, "")

	r := e.want(e.names(rob, nil), 200, "")
	if got := nameIDs(r); len(got) != 2 || got[0] != second.String() || got[1] != first.String() {
		t.Fatalf("robin's list %v: %s", got, r.Raw)
	}
	row := r.Body["mentions"].([]any)[0].(map[string]any)
	if row["host"] != "nytimes.com" || row["author_handle"] != "cy" || row["created_at"] == nil {
		t.Fatalf("row %v", row)
	}
	for _, k := range []string{"body", "name", "page", "account_id"} {
		if _, ok := row[k]; ok {
			t.Fatalf("row carries %q: %v", k, row)
		}
	}
	if r.Body["count"] != float64(2) || r.Body["cursor"] != nil {
		t.Fatalf("count and cursor: %s", r.Raw)
	}
	if got := nameIDs(e.want(e.names(ana, nil), 200, "")); len(got) != 1 {
		t.Fatalf("ana's list %v", got)
	}
	if got := nameIDs(e.want(e.names(cy, nil), 200, "")); len(got) != 0 {
		t.Fatalf("cy's list %v", got)
	}
	// Removed, it leaves the list.
	e.want(e.call("DELETE", "/v1/comments/"+second.String()+"/mention", rob.token, nil), 204, "")
	if got := nameIDs(e.want(e.names(rob, nil), 200, "")); len(got) != 1 || got[0] != first.String() {
		t.Fatalf("after removal %v", got)
	}
}

// S20: 50 a page, keyset paging on the comment's time, the count on the
// first page only.
func TestNamesPaging(t *testing.T) {
	e := newEnv(t)
	ana, rob := e.old("ana"), e.old("robin")
	seeded := e.seed(ana, "example.com", 53)
	for _, id := range seeded {
		e.mentionRow(id, rob)
	}
	r := e.want(e.names(rob, nil), 200, "")
	page1 := nameIDs(r)
	if len(page1) != 50 || page1[0] != seeded[52].String() || page1[49] != seeded[3].String() {
		t.Fatalf("page 1: %d rows, %v", len(page1), page1[:1])
	}
	if r.Body["count"] != float64(53) {
		t.Fatalf("count %v", r.Body["count"])
	}
	cursor, ok := r.Body["cursor"].(string)
	if !ok {
		t.Fatalf("no cursor: %s", r.Raw)
	}
	r = e.want(e.names(rob, &cursor), 200, "")
	page2 := nameIDs(r)
	if len(page2) != 3 || page2[0] != seeded[2].String() || page2[2] != seeded[0].String() {
		t.Fatalf("page 2 %v", page2)
	}
	if _, has := r.Body["count"]; has || r.Body["cursor"] != nil {
		t.Fatalf("page 2 carries count or cursor: %s", r.Raw)
	}
}

// S21: exactly what a reader of the thread sees now. Hidden rows come back
// when the comment shows again; gone ones do not.
func TestNamesFilters(t *testing.T) {
	e := newEnv(t)
	ana, rob, cy := e.old("ana"), e.old("robin"), e.old("cy")
	host := "example.com"
	root := e.seed(ana, host, 1)[0]
	e.mentionRow(root, rob)
	reply := e.reply(cy, host, root, "a reply", nil)
	e.mentionRow(reply, rob)
	listed := func() int {
		e.t.Helper()
		return len(nameIDs(e.want(e.names(rob, nil), 200, "")))
	}
	if n := listed(); n != 2 {
		t.Fatalf("start: %d", n)
	}
	hidden := []struct {
		name       string
		hide, show string
		want       int
		args       []any
	}{
		{"robin blocks ana", `INSERT INTO blocks VALUES ($1, $2, now())`, `DELETE FROM blocks`, 1, []any{rob.id, ana.id}},
		{"ana blocks robin", `INSERT INTO blocks VALUES ($1, $2, now())`, `DELETE FROM blocks`, 1, []any{ana.id, rob.id}},
		{"the reply's author banned", `UPDATE accounts SET banned_at = now() WHERE id = $1`, `UPDATE accounts SET banned_at = NULL WHERE id = $1`, 1, []any{cy.id}},
		{"the root's author banned", `UPDATE accounts SET banned_at = now() WHERE id = $1`, `UPDATE accounts SET banned_at = NULL WHERE id = $1`, 0, []any{ana.id}},
		{"the reply held", `UPDATE comments SET state = 'held' WHERE id = $1`, `UPDATE comments SET state = 'visible' WHERE id = $1`, 1, []any{reply}},
		{"the reply removed", `UPDATE comments SET state = 'removed' WHERE id = $1`, `UPDATE comments SET state = 'visible' WHERE id = $1`, 1, []any{reply}},
	}
	for _, h := range hidden {
		e.exec(h.hide, h.args...)
		if n := listed(); n != h.want {
			t.Fatalf("%s: %d listed, want %d", h.name, n, h.want)
		}
		if h.show == `DELETE FROM blocks` {
			e.exec(h.show)
		} else {
			e.exec(h.show, h.args[0])
		}
		if n := listed(); n != 2 {
			t.Fatalf("%s undone: %d listed", h.name, n)
		}
	}
	// Robin's own ban hides nothing from Robin.
	e.exec(`UPDATE accounts SET banned_at = now() WHERE id = $1`, rob.id)
	if n := listed(); n != 2 {
		t.Fatalf("robin banned: %d listed", n)
	}
	e.exec(`UPDATE accounts SET banned_at = NULL WHERE id = $1`, rob.id)
	// An expired root takes its reply with it.
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, root, e.clock.Now())
	if n := listed(); n != 0 {
		t.Fatalf("expired root: %d listed", n)
	}
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, root, e.clock.Now().Add(day))
	// The reply deleted by its author, then the root's author gone.
	e.want(e.del(cy, reply), 204, "")
	if n := listed(); n != 1 {
		t.Fatalf("reply deleted: %d listed", n)
	}
	e.deleteAccount(ana)
	if n := listed(); n != 0 {
		t.Fatalf("author gone: %d listed", n)
	}
}

// S22: a banned account reads its own list (it can still remove its name).
func TestNamesBannedSession(t *testing.T) {
	e := newEnv(t)
	ana, rob := e.old("ana"), e.old("robin")
	e.mentionRow(e.seed(ana, "example.com", 1)[0], rob)
	e.mustOps("ban", "@robin", "--rule", "3", "--reason", "account")
	if got := nameIDs(e.want(e.names(rob, nil), 200, "")); len(got) != 1 {
		t.Fatalf("banned: %v", got)
	}
}

// Codex round 45, item 2: a banned account with an unbound session (fresh
// install, enrollment refused) still gets 200 on its list and 204 on
// removing its own name.
func TestNamesUnboundBannedSession(t *testing.T) {
	e := newEnv(t)
	ana, rob := e.old("ana"), e.old("robin")
	id := e.seed(ana, "example.com", 1)[0]
	e.mentionRow(id, rob)
	e.mustOps("ban", "@robin", "--rule", "3", "--reason", "account")
	e.exec(`UPDATE sessions SET device_id = NULL WHERE account_id = $1`, rob.id)

	r := e.want(e.names(rob, nil), 200, "")
	if got := nameIDs(r); len(got) != 1 || got[0] != id.String() {
		t.Fatalf("unbound banned list %v: %s", got, r.Raw)
	}
	e.want(e.call("DELETE", "/v1/comments/"+id.String()+"/mention", rob.token, nil), 204, "")
	if got := nameIDs(e.want(e.names(rob, nil), 200, "")); len(got) != 0 {
		t.Fatalf("after unbound removal %v", got)
	}
}

// S23: a session is required; a bad cursor or any other query is refused.
func TestNamesRefusals(t *testing.T) {
	e := newEnv(t)
	rob := e.old("robin")
	e.want(e.call("GET", "/v1/comments/mentions", "", nil), 401, "session_invalid")
	bad := "not-a-cursor"
	e.want(e.names(rob, &bad), 400, "malformed")
	e.want(e.call("GET", "/v1/comments/mentions?account=x", rob.token, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/comments/mentions?cursor=a&cursor=b", rob.token, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/comments/mentions?cursor=%ZZ", rob.token, nil), 400, "malformed")
}
