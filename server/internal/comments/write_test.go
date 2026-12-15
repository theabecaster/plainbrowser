package comments_test

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
)

func (e *env) tryPost(u *user, host, body string) resp {
	e.t.Helper()
	e.clock.Advance(time.Second)
	return e.call("POST", "/v1/comments", u.token, postBody(ids.NewV7(e.clock.Now()), host, body, nil, nil))
}

func (e *env) like(u *user, id ids.ID) resp {
	return e.call("PUT", "/v1/comments/"+id.String()+"/like", u.token, nil)
}

func (e *env) unlike(u *user, id ids.ID) resp {
	return e.call("DELETE", "/v1/comments/"+id.String()+"/like", u.token, nil)
}

func (e *env) del(u *user, id ids.ID) resp {
	return e.call("DELETE", "/v1/comments/"+id.String(), u.token, nil)
}

func (e *env) report(u *user, id ids.ID) resp {
	return e.call("POST", "/v1/comments/"+id.String()+"/report", u.token,
		map[string]any{"report_id": ids.NewV7(e.clock.Now()), "category": 2})
}

func (e *env) state(id ids.ID) string {
	e.t.Helper()
	if e.count(`SELECT count(*) FROM comments WHERE id = $1`, id) == 0 {
		return "gone"
	}
	return e.text(`SELECT state FROM comments WHERE id = $1`, id)
}

// counter sets a rate counter of the current window.
func (e *env) counter(u *user, kind, scope string, window time.Duration, n int) {
	e.t.Helper()
	e.exec(`INSERT INTO rate_counters (account_id, kind, scope, window_start, n) VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (account_id, kind, scope, window_start) DO UPDATE SET n = $5`, u.id, kind, scope, e.clock.Now().Truncate(window), n)
}

func TestPostRules(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")

	// Sessions: none, and a banned account.
	e.want(e.call("POST", "/v1/comments", "", postBody(ids.NewV7(t0), host, "hi", nil, nil)), 401, "session_invalid")
	bad := e.old("bad")
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 1 WHERE id = $1`, bad.id, t0)
	e.want(e.tryPost(bad, host, "hi"), 403, "account_banned")
	e.want(e.like(bad, ids.NewV7(t0)), 403, "account_banned")

	// bad_host: anything the key steps would change or refuse.
	for _, h := range []string{"www.nytimes.com", "NYTimes.com", "nytimes.com.", "bücher.de", "192.168.1.1", "[::1]", "printer.local",
		"payroll.corp", "box.tail1234.ts.net", "example.com:8080", "u:p@example.com", "localhost", "com", "",
		"exa%2emple.com", "example.com%00", "%", "b%C3%BCcher.de", "[fe80::1%25en0]"} {
		e.want(e.tryPost(ana, h, "hi"), 400, "bad_host")
	}

	// The body: 1 to 500 scalars after trimming, no control or bidi
	// character but line feed, at most 10 line feeds, never 3 in a row.
	for _, b := range []string{"", "  \n ", strings.Repeat("a", 501), "a\x00b", "a\tb", "a\rb", "a\x7fb", "a\u0085b", "a\u061cb",
		"a\u200eb", "a\u202eb", "a\u2066b", "a\ufeffb", strings.Repeat("a\n", 11) + "a", "a\n\n\nb"} {
		e.want(e.tryPost(ana, "example.com", b), 400, "malformed")
	}
	for i, b := range []string{"  trimmed \n", strings.Repeat("é", 500), strings.Repeat("😀", 500), strings.Repeat("a\n", 10) + "a", "a\n\nb"} {
		e.want(e.tryPost(ana, fmt.Sprintf("ok%d.example.com", i), b), 201, "")
	}
	if got := e.text(`SELECT body FROM comments WHERE host = 'ok0.example.com'`); got != "trimmed" {
		t.Fatalf("stored %q", got)
	}
	// The id is a UUIDv7; reply_to needs a parent; the request is small.
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV4(), host, "hi", nil, nil)), 400, "malformed")
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV7(t0), host, "hi", nil, &ben.id)), 400, "malformed")
	e.want(e.call("POST", "/v1/comments", ana.token, []byte(`{"id":"`+ids.NewV7(t0).String()+`","host":"nytimes.com","body":"hi","pad":"`+
		strings.Repeat("a", 17<<10)+`"}`)), 413, "too_large")

	// A post retried after a lost answer returns the stored comment: not
	// duplicate, not a limit, and nothing is counted twice.
	e.clock.Advance(time.Hour)
	id := ids.NewV7(e.clock.Now())
	first := e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, "the first", nil, nil)), 201, "")
	if first.Body["id"] != id.String() || first.Body["body"] != "the first" || first.Body["state"] != "visible" ||
		first.obj("author")["handle"] != "ana" || first.num("like_count") != 0 || first.num("reply_count") != 0 {
		t.Fatalf("post answer: %s", first.Raw)
	}
	e.counter(ana, "comment_host_hour", host, time.Hour, 10) // the host's limit is spent
	e.clock.Advance(time.Minute)
	again := e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, " the first ", nil, nil)), 201, "")
	if again.Raw != first.Raw || e.count(`SELECT count(*) FROM comments WHERE host = $1`, host) != 1 {
		t.Fatalf("retry: %s", again.Raw)
	}
	if n := e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'comment_hour' AND window_start = $2`, ana.id, e.clock.Now().Truncate(time.Hour)); n != 1 {
		t.Fatalf("the retry counted: %d", n)
	}
	// The same id with other words, or from another account: id_reused.
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, "other words", nil, nil)), 409, "id_reused")
	e.want(e.call("POST", "/v1/comments", ben.token, postBody(id, host, "the first", nil, nil)), 409, "id_reused")
	e.exec(`DELETE FROM rate_counters`)

	// Duplicates: the same text by the same account on the same host
	// within 24 hours.
	e.want(e.tryPost(ana, host, "the first"), 422, "duplicate")
	e.want(e.tryPost(ana, host, "  the first\n"), 422, "duplicate")
	e.want(e.tryPost(ana, "example.org", "the first"), 201, "")
	e.want(e.tryPost(ben, host, "the first"), 201, "")
	e.clock.Advance(24 * time.Hour)
	e.want(e.tryPost(ana, host, "the first"), 201, "")

	// The word filter, by whole words, after width, case, accents and
	// punctuation are folded away (wordlist/filter_test.go has the rules).
	e.app.Cmts.SetBlockedWords([]string{"Zz-Bad Token"})
	e.want(e.tryPost(ana, host, "you ZZ-bad ＴＯＫＥＮ!"), 422, "blocked_text")
	e.want(e.tryPost(ana, host, "you zz b.a.d tokens"), 422, "blocked_text")
	e.want(e.tryPost(ana, host, "a zz bad tokenizer"), 201, "")
	e.want(e.tryPost(ana, host, "a fine comment"), 201, "")
	e.app.Cmts.SetBlockedWords(nil)

	// Links: none in an account's first 7 days; at most 2; no blocked host
	// or subdomain of one. Text that is no link is not counted.
	kid, week := e.user("kid", 7*day-time.Minute), e.user("week", 7*day+time.Minute)
	e.want(e.tryPost(kid, host, "see https://example.com/a"), 422, "links_not_allowed")
	e.want(e.tryPost(kid, host, "see www.example.com."), 422, "links_not_allowed")
	e.want(e.tryPost(kid, host, "see example.com or http://192.168.1.1/ or javascript:alert(1)"), 201, "")
	e.want(e.tryPost(week, host, "see https://example.com/a"), 201, "")
	e.want(e.tryPost(week, host, "https://example.com/1 www.example.org https://example.net"), 422, "too_many_links")
	e.want(e.tryPost(week, host, "https://example.com/1 and (www.example.org)."), 201, "")
	for _, link := range []string{"https://bit.ly/abc", "www.sub.bit.ly/x", "http://T.CO/abc", "https://www.tinyurl.com/x"} {
		e.want(e.tryPost(ana, "example.net", "look "+link), 422, "blocked_link")
	}
	e.want(e.tryPost(ana, "example.net", "look https://notbit.ly/abc"), 201, "")
}

func TestRepliesAndExpiry(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat, dan := e.old("ana"), e.old("ben"), e.old("cat"), e.old("dan")
	root := e.post(ana, host, "root")
	created := e.clock.Now()
	r1 := e.reply(ben, host, root, "r1", nil)
	r2 := e.reply(cat, host, root, "r2", &ben.id) // a reply to ben's reply
	r3 := e.reply(ben, host, root, "r3", &ana.id) // names the root's author

	list := e.want(e.replies(host, root), 200, "").list("replies")
	if got := strings.Join(idsOf(list), " "); got != r1.String()+" "+r2.String()+" "+r3.String() {
		t.Fatalf("replies are not oldest first: %s", got)
	}
	if list[0]["parent_id"] != root.String() || list[0]["reply_to_handle"] != nil || list[1]["reply_to_handle"] != "ben" ||
		list[2]["reply_to_handle"] != "ana" || list[1]["author"].(map[string]any)["handle"] != "cat" {
		t.Fatalf("replies: %v", list)
	}
	if c := e.read(host).list("comments"); len(c) != 1 || c[0]["reply_count"] != float64(3) {
		t.Fatalf("read: %v", c)
	}
	// one: a reply comes with its parent.
	o := e.want(e.one(host, r2), 200, "")
	if o.obj("comment")["id"] != r2.String() || o.obj("parent")["id"] != root.String() {
		t.Fatalf("one: %s", o.Raw)
	}
	if o = e.want(e.one(host, root), 200, ""); o.obj("comment")["id"] != root.String() || o.Body["parent"] != nil {
		t.Fatalf("one: %s", o.Raw)
	}
	e.want(e.one("example.org", root), 404, "not_found")
	e.want(e.replies("example.org", root), 404, "not_found")

	// A reply to a reply names the top-level comment as its parent.
	tryReply := func(u *user, h string, parent ids.ID, replyTo *ids.ID) resp {
		e.clock.Advance(time.Second)
		return e.call("POST", "/v1/comments", u.token, postBody(ids.NewV7(e.clock.Now()), h, "a reply", &parent, replyTo))
	}
	e.want(tryReply(dan, host, r1, nil), 400, "malformed")
	// reply_to is the parent's author or the author of a visible reply.
	e.want(tryReply(cat, host, root, &dan.id), 400, "malformed")
	e.mustOps("comments", "hold", r2.String())
	e.want(tryReply(dan, host, root, &cat.id), 400, "malformed") // cat's reply is held
	e.mustOps("comments", "restore", r2.String())
	// A parent of another host, a missing one, a held one.
	e.want(tryReply(dan, "example.org", root, nil), 404, "not_found")
	e.want(tryReply(dan, host, ids.NewV7(t0), nil), 404, "not_found")
	held := e.post(ana, host, "to be held")
	e.mustOps("comments", "hold", held.String())
	e.want(tryReply(dan, host, held, nil), 404, "not_found")
	e.mustOps("comments", "remove", held.String(), "--rule", "9")

	// Pages of 20, by the cursor.
	for i := 0; i < 22; i++ {
		e.clock.Advance(time.Second)
		e.exec(`INSERT INTO comments (id, host, parent_id, account_id, body, body_hash, state, created_at, last_reply_at)
			VALUES ($1, $2, $3, $4, 'more', '\x00', 'visible', $5, $5)`, ids.NewV7(e.clock.Now()), host, root, dan.id, e.clock.Now())
	}
	p1 := e.want(e.replies(host, root), 200, "")
	next, _ := p1.Body["next"].(string)
	if len(p1.list("replies")) != 20 || next == "" {
		t.Fatalf("replies page 1: %s", p1.Raw)
	}
	p2 := e.want(e.call("POST", "/v1/comments/replies", "", map[string]any{"host": host, "parent_id": root, "cursor": next}), 200, "")
	if _, more := p2.Body["next"]; more || len(p2.list("replies")) != 5 {
		t.Fatalf("replies page 2: %s", p2.Raw)
	}
	e.exec(`DELETE FROM comments WHERE body = 'more'`)

	// Expiry: min(created + 730 days, last reply + 365 days).
	expires := func() time.Time {
		var at time.Time
		if err := e.app.Pool.QueryRow(context.Background(), `SELECT expires_at FROM comments WHERE id = $1`, root).Scan(&at); err != nil {
			t.Fatal(err)
		}
		return at
	}
	e.clock.Set(created.Add(364 * day))
	late := e.reply(ben, host, root, "a year on", nil)
	if got := expires(); !got.Equal(e.clock.Now().Add(365 * day)) {
		t.Fatalf("after a reply at 364 days: %s", got)
	}
	e.want(e.like(cat, root), 200, "")
	if got := expires(); !got.Equal(created.Add(729*day + time.Second)) {
		t.Fatalf("a like moved the expiry: %s", got)
	}
	e.clock.Set(created.Add(700 * day))
	// A used session slides to 90 days from its use: keep them alive.
	e.exec(`UPDATE sessions SET expires_at = $1`, created.Add(3650*day))
	e.reply(ben, host, root, "two years on", nil)
	if got := expires(); !got.Equal(created.Add(730 * day)) {
		t.Fatalf("the cap: %s", got)
	}
	// It takes effect at expires_at, before the job runs.
	e.clock.Set(created.Add(730*day - time.Second))
	if read, _, get, one := e.seen(host, root); !read || !get || !one {
		t.Fatal("hidden before its expiry")
	}
	e.want(e.report(dan, late), 202, "")
	e.clock.Set(created.Add(730 * day))
	if read, _, get, one := e.seen(host, root); read || get || one {
		t.Fatal("readable at its expiry")
	}
	e.want(e.replies(host, root), 404, "not_found")
	e.want(e.one(host, late), 404, "not_found")
	e.want(tryReply(dan, host, root, nil), 404, "not_found")
	e.want(e.like(dan, late), 404, "not_found")
	e.want(e.unlike(cat, root), 200, "") // a like can always be taken back
	e.want(e.like(cat, root), 404, "not_found")
	if e.count(`SELECT count(*) FROM comments WHERE id = $1 OR parent_id = $1`, root) != 6 {
		t.Fatal("the rows went before the job")
	}
	// The job removes the thread: root, replies and likes. The report
	// keeps its copy.
	e.exec(`INSERT INTO comment_likes (comment_id, account_id, at) VALUES ($1, $2, $3)`, late, dan.id, e.clock.Now())
	e.clock.Advance(time.Second)
	fresh := e.post(dan, "example.org", "a thread that has not expired")
	e.run("expire_comments")
	if n := e.count(`SELECT (SELECT count(*) FROM comments WHERE id = $1 OR parent_id = $1) + (SELECT count(*) FROM comment_likes)`, root); n != 0 {
		t.Fatalf("%d rows left after the job", n)
	}
	if e.state(fresh) != "visible" {
		t.Fatal("the job removed a thread that has not expired")
	}
	if got := e.text(`SELECT body_copy FROM comment_reports WHERE comment_id = $1`, late); got != "a year on" {
		t.Fatalf("the report's copy: %q", got)
	}
}

func TestLikes(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "root")
	rep := e.reply(ben, host, root, "reply", nil)
	var users []*user
	for i := 0; i < 20; i++ {
		users = append(users, e.old(fmt.Sprintf("liker%d", i)))
	}
	// Every account likes twice, all at once: the count is exact.
	burst := func(fn func(*user, ids.ID) resp, id ids.ID) {
		var wg sync.WaitGroup
		for _, u := range users {
			for i := 0; i < 2; i++ {
				wg.Add(1)
				go func() {
					defer wg.Done()
					if r := fn(u, id); r.Status != 200 {
						t.Errorf("status %d %s", r.Status, r.Raw)
					}
				}()
			}
		}
		wg.Wait()
	}
	burst(e.like, root)
	burst(e.like, rep)
	for _, id := range []ids.ID{root, rep} {
		if n := e.count(`SELECT like_count FROM comments WHERE id = $1`, id); n != 20 || e.count(`SELECT count(*) FROM comment_likes WHERE comment_id = $1`, id) != 20 {
			t.Fatalf("like_count %d", n)
		}
	}
	// A repeat changes nothing and answers the count.
	if r := e.want(e.like(users[0], root), 200, ""); r.num("like_count") != 20 || r.Body["liked"] != true {
		t.Fatalf("like: %s", r.Raw)
	}
	if c := e.read(host).list("comments"); c[0]["like_count"] != float64(20) {
		t.Fatalf("read: %v", c)
	}
	// Each state change counted once toward the like limit.
	if n := e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'comment_like'`, users[0].id); n != 2 {
		t.Fatalf("like counter %d", n)
	}
	burst(e.unlike, root)
	if n := e.count(`SELECT like_count FROM comments WHERE id = $1`, root); n != 0 || e.count(`SELECT count(*) FROM comment_likes WHERE comment_id = $1`, root) != 0 {
		t.Fatalf("like_count %d after the unlikes", n)
	}
	if r := e.want(e.unlike(users[0], root), 200, ""); r.num("like_count") != 0 || r.Body["liked"] != false {
		t.Fatalf("unlike: %s", r.Raw)
	}
	e.want(e.like(ana, ids.NewV7(t0)), 404, "not_found")
	e.want(e.call("PUT", "/v1/comments/not-an-id/like", ana.token, nil), 404, "not_found")
	e.want(e.like(&user{}, root), 401, "session_invalid")

	// The limit: 60 an hour for a new account, 300 for an older one. An
	// unlike is never refused.
	kid := e.user("kid", day)
	e.counter(kid, "comment_like", "", time.Hour, 59)
	e.want(e.like(kid, root), 200, "")
	r := e.want(e.like(kid, rep), 429, "rate_limited")
	if r.num("retry_after_s") < 1 {
		t.Fatalf("no retry_after_s: %s", r.Raw)
	}
	e.want(e.like(kid, root), 200, "") // already liked: no change, no count
	e.want(e.unlike(kid, root), 200, "")
	e.counter(ana, "comment_like", "", time.Hour, 299)
	e.want(e.like(ana, rep), 200, "")
	e.want(e.like(ana, root), 429, "rate_limited")
	e.clock.Advance(time.Hour)
	e.want(e.like(ana, root), 200, "")
}

func TestDeleteRules(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")

	// A visible top-level comment without replies goes.
	alone := e.post(ana, host, "alone")
	e.want(e.del(ben, alone), 403, "forbidden")
	e.want(e.del(ana, alone), 204, "")
	e.want(e.del(ana, alone), 204, "")
	if e.state(alone) != "gone" {
		t.Fatal("not deleted")
	}
	e.want(e.call("DELETE", "/v1/comments/not-an-id", ana.token, nil), 404, "not_found")

	// A visible reply goes, and the count follows.
	root := e.post(ana, host, "root")
	r1 := e.reply(ben, host, root, "r1", nil)
	r2 := e.reply(cat, host, root, "r2", nil)
	e.want(e.like(cat, root), 200, "")
	e.want(e.del(cat, r2), 204, "")
	if e.state(r2) != "gone" || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 1 {
		t.Fatal("reply delete")
	}
	// With replies it becomes "Deleted comment": no author, no text, and
	// its sub-thread keeps its place.
	e.want(e.del(ana, root), 204, "")
	e.want(e.del(ana, root), 204, "")
	c := e.read(host).list("comments")
	if len(c) != 1 || c[0]["id"] != root.String() || c[0]["state"] != "deleted" || c[0]["reply_count"] != float64(1) || c[0]["like_count"] != float64(0) {
		t.Fatalf("read: %v", c)
	}
	if _, has := c[0]["author"]; has {
		t.Fatal("a deleted comment names its author")
	}
	if _, has := c[0]["body"]; has || e.text(`SELECT body FROM comments WHERE id = $1`, root) != "<null>" {
		t.Fatal("a deleted comment keeps its text")
	}
	if list := e.want(e.replies(host, root), 200, "").list("replies"); len(list) != 1 || list[0]["id"] != r1.String() {
		t.Fatalf("replies: %v", list)
	}
	e.want(e.one(host, root), 404, "not_found") // gone, for a card
	if o := e.want(e.one(host, r1), 200, ""); o.obj("parent")["state"] != "deleted" {
		t.Fatalf("one: %s", o.Raw)
	}
	e.want(e.like(cat, root), 404, "not_found")
	e.want(e.report(cat, root), 404, "not_found")
	e.reply(cat, host, root, "still a thread", nil)
	// Nothing moves it back.
	if _, err := e.ops("comments", "restore", root.String()); err == nil {
		t.Fatal("a deleted comment was restored")
	}

	// A held comment (which its author no longer sees) becomes removed,
	// with its text cleared. Removed is final.
	held := e.post(ana, host, "held one")
	e.reply(ben, host, held, "under it", nil)
	e.mustOps("comments", "hold", held.String())
	e.want(e.del(ana, held), 204, "")
	if e.state(held) != "removed" || e.text(`SELECT body FROM comments WHERE id = $1`, held) != "<null>" {
		t.Fatal("a held comment's delete")
	}
	for _, cmd := range []string{"restore", "hold"} {
		if _, err := e.ops("comments", cmd, held.String()); err == nil {
			t.Fatalf("%s of a removed comment passed", cmd)
		}
	}
	if read, _, get, one := e.seen(host, held); read || get || one {
		t.Fatal("a removed comment is readable")
	}
}

// A held, removed, banned or expired root hides itself and its replies on
// read, replies, get, one and the index.
func TestHiddenOnEveryRoute(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	root := e.post(ana, host, "the target")
	rep := e.reply(ben, host, root, "its reply", nil)
	e.want(e.like(ana, rep), 200, "")
	e.seed(cat, host, 31) // the target is now past the first page, in the index
	shown := func() bool {
		t.Helper()
		read, index, get, one := e.seen(host, root)
		p2 := e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host, "cursor": e.read(host).Body["next"]}), 200, "")
		read = has(p2.list("comments"), root)
		replies := e.replies(host, root)
		oneReply := e.one(host, rep).Status == 200
		all := read && index && get && one && replies.Status == 200 && has(replies.list("replies"), rep) && oneReply
		none := !read && !index && !get && !one && replies.Status == 404 && !oneReply
		if all == none {
			t.Fatalf("half hidden: read %v index %v get %v one %v replies %d one(reply) %v", read, index, get, one, replies.Status, oneReply)
		}
		return all
	}
	if !shown() {
		t.Fatal("not shown at the start")
	}
	// Held, and restored.
	e.mustOps("comments", "hold", root.String())
	if shown() {
		t.Fatal("a held root is readable")
	}
	e.mustOps("comments", "restore", root.String())
	if !shown() {
		t.Fatal("a restored root is hidden")
	}
	// A ban hides, an unban shows; the ban removes the account's likes for
	// good.
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	if shown() {
		t.Fatal("a banned author's root is readable")
	}
	if e.count(`SELECT like_count FROM comments WHERE id = $1`, rep) != 0 || e.count(`SELECT count(*) FROM comment_likes WHERE account_id = $1`, ana.id) != 0 {
		t.Fatal("the ban kept the account's likes")
	}
	e.mustOps("unban", ana.id.String())
	if !shown() {
		t.Fatal("an unbanned author's root is hidden")
	}
	if e.count(`SELECT like_count FROM comments WHERE id = $1`, rep) != 0 {
		t.Fatal("the unban brought likes back")
	}
	// Expired, before the job.
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, root, e.clock.Now())
	if shown() {
		t.Fatal("an expired root is readable")
	}
	e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, root, e.clock.Now().Add(day))

	// A held or banned reply is hidden alone; the count follows the hold.
	replyShown := func() bool {
		return has(e.want(e.replies(host, root), 200, "").list("replies"), rep) && e.one(host, rep).Status == 200
	}
	e.mustOps("comments", "hold", rep.String())
	if replyShown() || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 0 {
		t.Fatal("a held reply")
	}
	e.mustOps("comments", "restore", rep.String())
	if !replyShown() || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 1 {
		t.Fatal("a restored reply")
	}
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	if replyShown() || !shown2(e, root) {
		t.Fatal("a banned author's reply")
	}
	e.mustOps("unban", ben.id.String())
	e.mustOps("comments", "remove", rep.String(), "--rule", "2")
	if replyShown() || e.state(rep) != "removed" || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 0 {
		t.Fatal("a removed reply")
	}
	// A removal can be undone (mod-notices: restore takes removed too),
	// and done again.
	e.mustOps("comments", "restore", rep.String())
	if !replyShown() || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 1 {
		t.Fatal("a restored reply")
	}
	e.mustOps("comments", "remove", rep.String(), "--rule", "2")
	// The removed root, for good.
	e.mustOps("comments", "remove", root.String(), "--rule", "2")
	if read, index, get, one := e.seen(host, root); read || index || get || one {
		t.Fatal("a removed root is readable")
	}
}

// shown2: the root alone is readable by get and one.
func shown2(e *env, root ids.ID) bool {
	_, _, get, one := e.seen(host, root)
	return get && one
}

func TestReportsAndOwnerCommands(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	root := e.post(ana, host, "something rude")
	e.want(e.like(ana, e.post(ben, host, "ben's own")), 200, "")

	// One report per reporter per comment: a repeat, with any report_id,
	// answers the first and changes nothing.
	first := ids.NewV7(e.clock.Now())
	path := "/v1/comments/" + root.String() + "/report"
	r := e.want(e.call("POST", path, ben.token, map[string]any{"report_id": first, "category": 2, "note": "rude"}), 202, "")
	if r.Body["report_id"] != first.String() || r.Body["status"] != "received" {
		t.Fatalf("report: %s", r.Raw)
	}
	r = e.want(e.call("POST", path, ben.token, map[string]any{"report_id": ids.NewV7(e.clock.Now()), "category": 5}), 202, "")
	if r.Body["report_id"] != first.String() || e.count(`SELECT count(*) FROM comment_reports`) != 1 ||
		e.count(`SELECT category FROM comment_reports`) != 2 || e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'report'`, ben.id) != 1 {
		t.Fatalf("a repeated report changed something: %s", r.Raw)
	}
	// Shape, and what cannot be reported.
	e.want(e.call("POST", path, cat.token, map[string]any{"report_id": ids.NewV4(), "category": 2}), 400, "malformed")
	e.want(e.call("POST", path, cat.token, map[string]any{"report_id": ids.NewV7(t0), "category": 6}), 400, "malformed")
	e.want(e.call("POST", path, cat.token, map[string]any{"report_id": ids.NewV7(t0), "category": 1, "note": "a\u202eb"}), 400, "malformed")
	e.want(e.call("POST", path, cat.token, map[string]any{"report_id": ids.NewV7(t0), "category": 1, "note": strings.Repeat("a", 281)}), 400, "malformed")
	e.want(e.report(ana, root), 400, "malformed") // one's own
	e.want(e.report(cat, ids.NewV7(t0)), 404, "not_found")
	e.want(e.call("POST", path, "", map[string]any{"report_id": ids.NewV7(t0), "category": 1}), 401, "session_invalid")
	// The daily limit is shared with Messages reports.
	e.counter(cat, "report", "", day, 10)
	e.want(e.report(cat, root), 429, "rate_limited")
	e.exec(`DELETE FROM rate_counters WHERE account_id = $1`, cat.id)
	e.want(e.report(cat, root), 202, "")

	// Reports never hide by themselves.
	if read, _, get, one := e.seen(host, root); !read || !get || !one {
		t.Fatal("a report hid the comment")
	}
	// The owner's list and views.
	out := e.mustOps("reports", "list")
	for _, want := range []string{"0 reports", "comment", first.String(), "@ben", "@ana", host, root.String(), "2 comment reports"} {
		if !strings.Contains(out, want) {
			t.Fatalf("reports list lacks %q:\n%s", want, out)
		}
	}
	out = e.mustOps("comments", "show", root.String())
	for _, want := range []string{"visible", "host " + host, "Author: @ana", "Text: something rude", "Note: rude", "Text when reported: something rude", "2 reports"} {
		if !strings.Contains(out, want) {
			t.Fatalf("comments show lacks %q:\n%s", want, out)
		}
	}
	if out = e.mustOps("reports", "show", first.String()); !strings.Contains(out, "Comment report") || !strings.Contains(out, "something rude") {
		t.Fatalf("reports show:\n%s", out)
	}

	// The copy outlives the author's delete.
	e.want(e.del(ana, root), 204, "")
	if e.state(root) != "gone" || e.text(`SELECT body_copy FROM comment_reports WHERE id = $1`, first) != "something rude" {
		t.Fatal("the report lost its copy")
	}

	// ban --comment-report: the reported comment's author must be the
	// account.
	if _, err := e.ops("ban", "@cat", "--rule", "2", "--comment-report", first.String()); err == nil || !strings.Contains(err.Error(), "not written by that account") {
		t.Fatalf("a ban on someone else's comment report: %v", err)
	}
	if _, err := e.ops("ban", "@ana", "--rule", "2", "--comment-report", first.String(), "--reason", "account"); err == nil {
		t.Fatal("two kinds of evidence were accepted")
	}
	e.mustOps("ban", "@ana", "--rule", "2", "--comment-report", first.String())
	if e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1 AND report_id = $2`, ana.id, first) != 1 ||
		e.count(`SELECT count(*) FROM comment_likes WHERE account_id = $1`, ana.id) != 0 || e.count(`SELECT sum(like_count) FROM comments`) != 0 {
		t.Fatal("the ban")
	}
	e.mustOps("reports", "close", first.String(), "--outcome", "banned")
	e.mustOps("reports", "hold", first.String(), "on", "--reason", "lawyer")
	if e.text(`SELECT state || ' ' || outcome || ' ' || hold::text FROM comment_reports WHERE id = $1`, first) != "closed banned true" {
		t.Fatal("close and hold of a comment report")
	}

	// remove closes the comment's reports; restore closes with no_action.
	bad := e.post(ben, host, "to remove")
	e.want(e.report(cat, bad), 202, "")
	if _, err := e.ops("comments", "remove", bad.String()); err == nil {
		t.Fatal("remove without --rule passed")
	}
	e.mustOps("comments", "remove", bad.String(), "--rule", "10")
	okay := e.post(ben, host, "to restore")
	e.want(e.report(cat, okay), 202, "")
	e.mustOps("comments", "hold", okay.String())
	e.mustOps("comments", "restore", okay.String())
	if e.text(`SELECT outcome FROM comment_reports WHERE comment_id = $1`, bad) != "removed" ||
		e.text(`SELECT state || ' ' || outcome FROM comment_reports WHERE comment_id = $1`, okay) != "closed no_action" || e.state(okay) != "visible" {
		t.Fatal("the reports were not closed")
	}
	if _, err := e.ops("comments", "hold", ids.NewV7(t0).String()); err == nil {
		t.Fatal("hold of a missing comment passed")
	}

	// Every command wrote ops_log, and none wrote a comment's text.
	for cmd, n := range map[string]int{"comments show": 1, "comments hold": 1, "comments remove": 1, "comments restore": 1, "ban": 1,
		"reports show": 1, "reports close banned": 1, "reports hold on": 1} {
		if got := e.count(`SELECT count(*) FROM ops_log WHERE command = $1`, cmd); got != n {
			t.Fatalf("ops_log holds %d rows of %q", got, cmd)
		}
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE note LIKE '%rude%' OR note LIKE '%to remove%'`) != 0 {
		t.Fatal("ops_log holds a comment's text")
	}

	// expire_reports: 90 days, a held one never, one a decision rests on
	// while that decision can be appealed (at most 180 days after it).
	e.clock.Advance(91 * day)
	e.run("expire_reports")
	if e.count(`SELECT count(*) FROM comment_reports r WHERE r.id <> $1 AND NOT EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = 'comment' AND h.report_id = r.id)`, first) != 0 ||
		e.count(`SELECT count(*) FROM comment_reports r WHERE EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = 'comment' AND h.report_id = r.id)`) == 0 ||
		e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, first) != 1 {
		t.Fatal("expire_reports at 91 days")
	}
	e.clock.Advance(90 * day)
	e.run("expire_mod_events")
	e.run("expire_reports")
	if e.count(`SELECT count(*) FROM comment_reports`) != 1 || e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, first) != 1 {
		t.Fatal("expire_reports")
	}
}

func TestModes(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "root")
	rep := e.reply(ben, host, root, "reply", nil)
	e.want(e.like(ben, root), 200, "")
	other := e.post(ana, "example.org", "another host")

	// off, opted out and global off: the mode alone, and every other read
	// and every write refused, except report, unlike and the author's
	// delete.
	closed := func(mode string) {
		t.Helper()
		if got := e.read(host); got.Raw != `{"mode":"`+mode+`"}` {
			t.Fatalf("read in %s: %s", mode, got.Raw)
		}
		e.want(e.replies(host, root), 403, "comments_off")
		e.want(e.one(host, root), 403, "comments_off")
		e.want(e.get(host, root), 403, "comments_off")
		e.want(e.tryPost(ana, host, "more in "+mode), 403, "comments_off")
		e.clock.Advance(time.Second)
		e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV7(e.clock.Now()), host, "a reply in "+mode, &root, nil)), 403, "comments_off")
		e.want(e.like(ana, rep), 403, "comments_off")
		open(e, ana, ben)
	}
	e.mustOps("comments", "host", host, "off", "--reason", "owner asked")
	closed("off")
	if e.read("example.org").Body["mode"] != "open" {
		t.Fatal("the switch crossed hosts")
	}
	e.mustOps("comments", "host", host, "open")
	if got := e.read(host); got.Body["mode"] != "open" || len(got.list("comments")) < 1 {
		t.Fatalf("after open: %s", got.Raw)
	}

	// The opted-out list, through the command and the handler.
	out := e.mustOps("comments", "optout", host, "add", "--note", "asked by mail")
	if !strings.Contains(out, "opted out") {
		t.Fatalf("optout: %s", out)
	}
	closed("opted_out")
	e.mustOps("comments", "optout", host, "add") // again: no change
	if e.count(`SELECT count(*) FROM comment_optouts WHERE host = $1 AND note = 'asked by mail'`, host) != 1 {
		t.Fatal("the opted-out row")
	}
	if e.count(`SELECT count(*) FROM comments WHERE host = $1`, host) == 0 {
		t.Fatal("opting out deleted comments")
	}
	e.mustOps("comments", "optout", host, "remove")
	if got := e.read(host); got.Body["mode"] != "open" || len(got.list("comments")) < 1 {
		t.Fatalf("after optout remove: %s", got.Raw)
	}

	// Global off.
	e.mustOps("comments", "mode", "off")
	closed("global_off")
	if got := e.read("example.org"); got.Raw != `{"mode":"global_off"}` {
		t.Fatalf("global off on another host: %s", got.Raw)
	}

	// Read-only: reads work; posts, replies and likes do not.
	e.mustOps("comments", "mode", "read-only")
	if got := e.read(host); got.Body["mode"] != "read_only" || len(got.list("comments")) < 1 {
		t.Fatalf("read-only: %s", got.Raw)
	}
	e.want(e.replies(host, root), 200, "")
	e.want(e.one(host, root), 200, "")
	e.want(e.tryPost(ana, host, "paused"), 403, "read_only")
	e.want(e.like(ana, rep), 403, "read_only")
	open(e, ana, ben)

	// The strongest wins: global off, opted out, host off, read-only,
	// slow, open.
	mode := func() string { return e.read(host).Body["mode"].(string) }
	e.mustOps("comments", "host", host, "slow")
	if mode() != "read_only" {
		t.Fatal("read-only over slow")
	}
	e.mustOps("comments", "host", host, "off")
	if mode() != "off" {
		t.Fatal("host off over read-only")
	}
	e.mustOps("comments", "optout", host, "add")
	if mode() != "opted_out" {
		t.Fatal("opted out over host off")
	}
	e.mustOps("comments", "mode", "off")
	if mode() != "global_off" {
		t.Fatal("global off over opted out")
	}
	e.mustOps("comments", "mode", "on")
	e.mustOps("comments", "optout", host, "remove")

	// Slow: one comment per 10 minutes per account on that host.
	e.mustOps("comments", "host", host, "slow")
	if mode() != "slow" {
		t.Fatal("slow")
	}
	e.clock.Set(e.clock.Now().Truncate(10 * time.Minute).Add(10 * time.Minute))
	e.want(e.tryPost(ana, host, "slow one"), 201, "")
	r := e.want(e.tryPost(ana, host, "slow two"), 429, "rate_limited")
	if r.num("retry_after_s") < 590 || r.num("retry_after_s") > 600 {
		t.Fatalf("slow retry: %s", r.Raw)
	}
	e.want(e.tryPost(ben, host, "slow, another account"), 201, "")
	e.want(e.tryPost(ana, "example.org", "another host is not slow"), 201, "")
	e.clock.Advance(10 * time.Minute)
	e.want(e.tryPost(ana, host, "slow two"), 201, "")
	_ = other

	// The commands take a key only, and log.
	for _, args := range [][]string{{"comments", "host", "www.nytimes.com", "off"}, {"comments", "optout", "NYTimes.com", "add"},
		{"comments", "host", host, "closed"}, {"comments", "mode", "paused"}, {"comments", "optout", host}} {
		if _, err := e.ops(args...); err == nil {
			t.Fatalf("%v passed", args)
		}
	}
	for cmd, n := range map[string]int{"comments host off": 2, "comments host open": 1, "comments host slow": 2, "comments optout add": 3,
		"comments optout remove": 2, "comments mode": 4} {
		if got := e.count(`SELECT count(*) FROM ops_log WHERE command = $1`, cmd); got != n {
			t.Fatalf("ops_log holds %d rows of %q, want %d", got, cmd, n)
		}
	}
}

// open checks what works in every mode: a report, an unlike and the
// author's delete.
func open(e *env, ana, ben *user) {
	e.t.Helper()
	e.exec(`DELETE FROM comment_reports`)
	e.exec(`DELETE FROM rate_counters WHERE kind = 'report'`)
	// A comment by ana with a like and a reply by ben, made past the
	// switches.
	c := e.seed(ana, host, 1)[0]
	e.exec(`INSERT INTO comment_likes (comment_id, account_id, at) VALUES ($1, $2, $3)`, c, ben.id, e.clock.Now())
	e.exec(`UPDATE comments SET like_count = 1 WHERE id = $1`, c)
	if r := e.want(e.report(ben, c), 202, ""); e.count(`SELECT count(*) FROM comment_reports WHERE comment_id = $1`, c) != 1 {
		e.t.Fatalf("report: %s", r.Raw)
	}
	if r := e.want(e.unlike(ben, c), 200, ""); r.num("like_count") != 0 {
		e.t.Fatalf("unlike: %s", r.Raw)
	}
	e.want(e.del(ana, c), 204, "")
	if e.state(c) != "gone" {
		e.t.Fatal("the delete did nothing")
	}
}

func TestLimits(t *testing.T) {
	e := newEnv(t)
	e.clock.Set(t0.Truncate(time.Hour).Add(time.Minute))
	kid, old := e.user("kid", day), e.old("old")
	n := 0
	words := func() string { n++; return fmt.Sprintf("comment %d", n) }

	// A new account: 3 an hour on one host, 5 an hour in all.
	for i := 0; i < 3; i++ {
		e.want(e.tryPost(kid, "example.com", words()), 201, "")
	}
	r := e.want(e.tryPost(kid, "example.com", words()), 429, "rate_limited")
	if s := r.num("retry_after_s"); s < 3500 || s > 3540 || r.Header.Get("Retry-After") != fmt.Sprint(s) {
		t.Fatalf("retry: %s", r.Raw)
	}
	e.want(e.tryPost(kid, "example.org", words()), 201, "")
	e.want(e.tryPost(kid, "example.org", words()), 201, "")
	e.want(e.tryPost(kid, "example.net", words()), 429, "rate_limited")
	// A refused post counted nothing.
	if got := e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'comment_hour'`, kid.id); got != 5 {
		t.Fatalf("comment_hour %d", got)
	}
	if got := e.count(`SELECT count(*) FROM rate_counters WHERE account_id = $1 AND scope = 'example.net'`, kid.id); got != 0 {
		t.Fatal("a refused post left a host counter")
	}
	// Across the window: the next hour is free again.
	e.clock.Advance(time.Hour)
	e.want(e.tryPost(kid, "example.com", words()), 201, "")
	// 20 a day.
	e.counter(kid, "comment_day", "", day, 19)
	e.want(e.tryPost(kid, "example.net", words()), 201, "")
	e.clock.Advance(time.Hour)
	e.want(e.tryPost(kid, "example.net", words()), 429, "rate_limited")

	// An older account: 10 an hour on one host, 30 an hour, 200 a day.
	e.clock.Set(e.clock.Now().Truncate(day).Add(day + time.Minute))
	for i := 0; i < 10; i++ {
		e.want(e.tryPost(old, "example.com", words()), 201, "")
	}
	e.want(e.tryPost(old, "example.com", words()), 429, "rate_limited")
	e.counter(old, "comment_hour", "", time.Hour, 29)
	e.want(e.tryPost(old, "example.org", words()), 201, "")
	e.want(e.tryPost(old, "example.org", words()), 429, "rate_limited")
	e.clock.Advance(time.Hour)
	e.counter(old, "comment_day", "", day, 199)
	e.want(e.tryPost(old, "example.org", words()), 201, "")
	e.want(e.tryPost(old, "example.org", words()), 429, "rate_limited")
	// A reply counts as a comment.
	e.clock.Advance(day)
	root := e.post(old, "example.com", words())
	e.counter(old, "comment_host_hour", "example.com", time.Hour, 10)
	e.clock.Advance(time.Second)
	e.want(e.call("POST", "/v1/comments", old.token, postBody(ids.NewV7(e.clock.Now()), "example.com", words(), &root, nil)), 429, "rate_limited")
}

// The brigade brake: 60 comments a minute on one host, all accounts
// together. Of 61 at once exactly 60 pass.
func TestHostBusy(t *testing.T) {
	e := newEnv(t)
	const busy = "busy.example.com"
	var users []*user
	for i := 0; i < 62; i++ {
		users = append(users, e.old(fmt.Sprintf("user%d", i)))
	}
	results := make([]resp, 61)
	var wg sync.WaitGroup
	for i := 0; i < 61; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[i] = e.call("POST", "/v1/comments", users[i].token,
				postBody(ids.NewV7(t0), busy, fmt.Sprintf("comment %d", i), nil, nil))
		}()
	}
	wg.Wait()
	passed, refused := 0, 0
	for _, r := range results {
		switch {
		case r.Status == 201:
			passed++
		case r.Status == 429 && r.code() == "host_busy" && r.num("retry_after_s") == 30 && r.Header.Get("Retry-After") == "30":
			refused++
		default:
			t.Fatalf("got %d %s", r.Status, r.Raw)
		}
	}
	if passed != 60 || refused != 1 || e.count(`SELECT count(*) FROM comments WHERE host = $1`, busy) != 60 {
		t.Fatalf("%d passed, %d refused", passed, refused)
	}
	// Another host is not busy; the next minute is free.
	e.want(e.tryPost(users[61], "example.org", "elsewhere"), 201, "")
	e.want(e.tryPost(users[61], busy, "still busy"), 429, "host_busy")
	e.clock.Advance(30 * time.Second)
	e.want(e.tryPost(users[61], busy, "the next minute"), 201, "")
}

func TestDeleteAccountAndPendingCase(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	visible := e.post(ana, host, "visible with replies")
	held := e.post(ana, host, "held with replies")
	removed := e.post(ana, host, "removed with replies")
	alone := e.post(ana, host, "no replies")
	for i, id := range []ids.ID{visible, held, removed} {
		e.reply(ben, host, id, fmt.Sprintf("ben under it %d", i), nil)
	}
	bens := e.post(ben, host, "ben's root")
	anasReply := e.reply(ana, host, bens, "ana under ben", nil)
	e.reply(cat, host, bens, "cat to ana", &ana.id)
	e.want(e.like(ana, bens), 200, "")
	e.want(e.like(cat, visible), 200, "")
	e.want(e.like(cat, anasReply), 200, "")
	e.mustOps("comments", "hold", held.String())
	e.mustOps("comments", "remove", removed.String(), "--rule", "2")
	// A "Deleted comment" of ben's whose only reply is ana's.
	gone := e.post(ben, host, "ben deletes this")
	e.reply(ana, host, gone, "its last reply", nil)
	e.want(e.del(ben, gone), 204, "")
	e.seed(cat, host, 31) // push the rest past the first page, into the index

	if err := e.app.Auth.DeleteWithoutSession(ctx, ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	// Of her roots, only the visible one with replies is readable, as
	// "Deleted comment", and the index holds no tag for it.
	p1 := e.read(host)
	p2 := e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host, "cursor": p1.Body["next"]}), 200, "")
	got := map[string]map[string]any{}
	for _, c := range p2.list("comments") {
		got[c["id"].(string)] = c
	}
	if len(got) != 3 || got[visible.String()]["state"] != "deleted" || got[visible.String()]["author"] != nil ||
		got[visible.String()]["body"] != nil || got[visible.String()]["like_count"] != float64(0) {
		t.Fatalf("after the deletion: %v", p2.list("comments"))
	}
	index := e.indexIDs(p1)
	if _, in := index[visible.String()]; in || len(index) != 2 {
		t.Fatalf("the index: %v", index)
	}
	// Counts follow: her reply and her like are gone from ben's root.
	if b := got[bens.String()]; b["reply_count"] != float64(1) || b["like_count"] != float64(0) {
		t.Fatalf("ben's root: %v", b)
	}
	if list := e.want(e.replies(host, bens), 200, "").list("replies"); len(list) != 1 || list[0]["reply_to_handle"] != nil {
		t.Fatalf("the reply to her: %v", list)
	}
	// A deletion never makes a hidden sub-thread readable.
	for id, want := range map[ids.ID]string{visible: "deleted", held: "removed", removed: "removed", alone: "gone", anasReply: "gone", gone: "gone"} {
		if s := e.state(id); s != want {
			t.Fatalf("state %s, want %s", s, want)
		}
	}
	e.want(e.replies(host, held), 404, "not_found")
	e.want(e.replies(host, removed), 404, "not_found")
	if n := e.count(`SELECT (SELECT count(*) FROM comments WHERE account_id = $1) + (SELECT count(*) FROM comment_likes WHERE account_id = $1)
		+ (SELECT count(*) FROM comments WHERE account_id IS NULL AND (author_tag IS NOT NULL OR body IS NOT NULL))
		+ (SELECT count(*) FROM comment_likes WHERE comment_id = $2)`, ana.id, visible); n != 0 {
		t.Fatalf("%d rows still name the account", n)
	}

	// A banned author's deletion leaves every root removed.
	dan := e.old("dan")
	dans := e.post(dan, host, "dan's root")
	e.reply(ben, host, dans, "under dan", nil)
	e.mustOps("ban", "@dan", "--rule", "3", "--reason", "account")
	if err := e.app.Auth.DeleteWithoutSession(ctx, dan.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if e.state(dans) != "removed" || e.replies(host, dans).Status != 404 {
		t.Fatal("a banned author's root survived its deletion readable")
	}

	// An open comment report counts as an open report: a reported account
	// that deletes itself leaves a pending case and can still be banned.
	eve := e.old("eve")
	eves := e.post(eve, host, "eve's comment")
	rep := ids.NewV7(e.clock.Now())
	e.want(e.call("POST", "/v1/comments/"+eves.String()+"/report", ben.token, map[string]any{"report_id": rep, "category": 1}), 202, "")
	if err := e.app.Auth.DeleteWithoutSession(ctx, eve.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM pending_cases WHERE account_id = $1`, eve.id) != 1 {
		t.Fatal("no pending case for an open comment report")
	}
	e.run("expire_reports")
	if e.count(`SELECT count(*) FROM pending_cases WHERE account_id = $1`, eve.id) != 1 {
		t.Fatal("the job dropped a pending case an open comment report names")
	}
	if out := e.mustOps("ban", eve.id.String(), "--rule", "2", "--comment-report", rep.String()); !strings.Contains(out, "banned") {
		t.Fatalf("ban of a deleted account: %s", out)
	}
	// An account no report names leaves none.
	fay := e.old("fay")
	e.post(fay, host, "fay's comment")
	if err := e.app.Auth.DeleteWithoutSession(ctx, fay.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM pending_cases WHERE account_id = $1`, fay.id) != 0 {
		t.Fatal("a pending case without a report")
	}
}

// Review round 1.

// A reply is returned only under a live root, judged in the same
// statement. The owner keeps one of the two hidden at every moment (the
// root held, or the reply held), so the reply is never readable; a read
// that judged the root and the replies at different moments could return
// it.
func TestRepliesReadWithTheirRoot(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "root")
	rep := e.reply(ben, host, root, "reply", nil)
	hold := func(id ids.ID, by *user) error {
		// A hold after an earlier decision names that decision's last
		// revision, as the operator's command does.
		var rev *int
		if last := e.count(`SELECT coalesce(max(rev), 0) FROM mod_events WHERE comment_id = $1`, id); last > 0 {
			rev = &last
		}
		_, err := comments.Hold(ctx, e.app.Pool, id, comments.Target{Account: &by.id, Rev: rev, Now: e.clock.Now()})
		return err
	}
	restore := func(id ids.ID, by *user) error {
		rev := e.count(`SELECT rev FROM mod_events WHERE comment_id = $1 AND state = 'active'`, id)
		_, err := comments.Restore(ctx, e.app.Pool, id, comments.Target{Account: &by.id, Rev: &rev, Now: e.clock.Now()}, false)
		return err
	}
	if err := hold(rep, ben); err != nil {
		t.Fatal(err)
	}
	stop := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			// root visible, reply held: hold the root, restore the reply,
			// hold the reply, restore the root.
			steps := []func() error{
				func() error { return hold(root, ana) },
				func() error { return restore(rep, ben) },
				func() error { return hold(rep, ben) },
				func() error { return restore(root, ana) },
			}
			for _, step := range steps {
				if err := step(); err != nil {
					t.Error(err)
					return
				}
			}
			select {
			case <-stop:
				return
			default:
			}
		}
	}()
	for i := 0; i < 300; i++ {
		if r := e.replies(host, root); r.Status == 200 && has(r.list("replies"), rep) {
			t.Errorf("replies returned a reply that was never readable (round %d)", i)
			break
		}
		if r := e.one(host, rep); r.Status == 200 {
			t.Errorf("one returned a reply that was never readable (round %d)", i)
			break
		}
	}
	close(stop)
	wg.Wait()
	// At rest: the root is visible and the reply held.
	if r := e.want(e.replies(host, root), 200, ""); len(r.list("replies")) != 0 {
		t.Fatalf("at rest: %s", r.Raw)
	}
	e.want(e.one(host, rep), 404, "not_found")
	e.want(e.one(host, root), 200, "")
}

// reply_count is the number of replies a reader can open: a ban of a
// reply's author lowers it, an unban raises it, and nothing lowers it
// twice.
func TestReplyCountFollowsBans(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	root := e.post(ana, host, "root")
	rep := e.reply(ben, host, root, "ben's reply", nil)
	count := func() int {
		t.Helper()
		c := e.read(host).list("comments")
		if len(c) != 1 {
			t.Fatalf("read: %v", c)
		}
		n := int(c[0]["reply_count"].(float64))
		if got := len(e.want(e.replies(host, root), 200, "").list("replies")); got != n {
			t.Fatalf("reply_count %d, but %d replies open", n, got)
		}
		return n
	}
	ban := func(u *user) { t.Helper(); e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account") }
	if count() != 1 {
		t.Fatal("at the start")
	}
	ban(ben)
	if count() != 0 {
		t.Fatal("a banned author's reply is counted")
	}
	ban(ben) // the command is safe to repeat
	if count() != 0 || e.count(`SELECT reply_count FROM comments WHERE id = $1`, root) != 0 {
		t.Fatal("a repeated ban moved the count")
	}
	e.mustOps("unban", ben.id.String())
	if count() != 1 {
		t.Fatal("an unban did not bring the reply back")
	}
	e.mustOps("unban", ben.id.String()) // not banned: nothing to raise
	if count() != 1 {
		t.Fatal("a repeated unban moved the count")
	}
	// The owner's moves on a banned author's reply leave the count to the
	// unban, which counts what is visible then.
	e.reply(cat, host, root, "cat's reply", nil)
	ban(ben)
	e.mustOps("comments", "hold", rep.String())
	if count() != 1 {
		t.Fatal("a hold under a ban moved the count")
	}
	e.mustOps("unban", ben.id.String())
	if count() != 1 {
		t.Fatal("an unban counted a held reply")
	}
	e.mustOps("comments", "restore", rep.String())
	if count() != 2 {
		t.Fatal("a restore after the unban")
	}
	// Ban, then Delete Account: lowered once, never below what is there.
	ban(ben)
	if count() != 1 {
		t.Fatal("the ban")
	}
	if err := e.app.Auth.DeleteWithoutSession(context.Background(), ben.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if count() != 1 || e.state(rep) != "gone" {
		t.Fatal("a banned account's deletion lowered the count twice")
	}
	// The same on a root whose only reply is the banned author's.
	dan := e.old("dan")
	only := e.reply(dan, "example.org", e.post(ana, "example.org", "another root"), "dan's reply", nil)
	ban(dan)
	if err := e.app.Auth.DeleteWithoutSession(context.Background(), dan.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if c := e.read("example.org").list("comments"); len(c) != 1 || c[0]["reply_count"] != float64(0) || e.state(only) != "gone" ||
		e.count(`SELECT count(*) FROM comments WHERE reply_count < 0`) != 0 {
		t.Fatalf("after ban and deletion: %v", c)
	}
}

// A used id is answered before the new request is judged: the stored
// comment for the same account and content, else id_reused, never
// malformed.
func TestUsedIDComesBeforeValidation(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	id := e.post(ana, host, "the stored one")
	send := func(u *user, h, body string) resp {
		return e.call("POST", "/v1/comments", u.token, postBody(id, h, body, nil, nil))
	}
	for _, body := range []string{"", "   ", strings.Repeat("a", 501), "a\x00b", "a\n\n\nb"} {
		e.want(send(ana, host, body), 409, "id_reused")
		e.want(send(ben, host, body), 409, "id_reused")
	}
	e.want(send(ana, "www.nytimes.com", "the stored one"), 409, "id_reused") // not bad_host
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, "the stored one", nil, &ben.id)), 409, "id_reused")
	if r := e.want(send(ana, host, "the stored one"), 201, ""); r.Body["id"] != id.String() {
		t.Fatalf("the retry: %s", r.Raw)
	}
	// A new id is judged as before, and the session still comes first.
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV7(e.clock.Now()), host, "", nil, nil)), 400, "malformed")
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV7(e.clock.Now()), "www.nytimes.com", "hi", nil, nil)), 400, "bad_host")
	e.want(e.call("POST", "/v1/comments", "", postBody(id, host, "", nil, nil)), 401, "session_invalid")
	if e.count(`SELECT count(*) FROM comments`) != 1 {
		t.Fatal("a refused post stored something")
	}
}

// Every comment route has the 16 KiB limit, the ones without a body too,
// with or without a Content-Length.
func TestBodyLimitOnEveryRoute(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "root")
	e.want(e.like(ben, root), 200, "")
	big := []byte(`{"pad":"` + strings.Repeat("a", 17<<10) + `"}`)
	id := root.String()
	routes := []struct {
		method, path, token string
	}{
		{"DELETE", "/v1/comments/" + id, ana.token},
		{"PUT", "/v1/comments/" + id + "/like", ana.token},
		{"DELETE", "/v1/comments/" + id + "/like", ben.token},
		{"POST", "/v1/comments/" + id + "/report", ben.token},
		{"POST", "/v1/comments", ana.token},
		{"POST", "/v1/comments/read", ""},
		{"POST", "/v1/comments/replies", ""},
		{"POST", "/v1/comments/get", ""},
		{"POST", "/v1/comments/one", ""},
	}
	for _, rt := range routes {
		e.want(e.call(rt.method, rt.path, rt.token, big), 413, "too_large")
		e.want(e.callFrom("10.7.7.7", map[string]string{"Content-Type": "application/json"}, rt.method, rt.path, rt.token, chunked(big)), 413, "too_large")
	}
	// Nothing happened, and a small body on a route that takes none is
	// read and dropped.
	if e.state(root) != "visible" || e.count(`SELECT like_count FROM comments WHERE id = $1`, root) != 1 {
		t.Fatal("a refused request acted")
	}
	e.want(e.call("PUT", "/v1/comments/"+id+"/like", ana.token, []byte(`{}`)), 200, "")
	e.want(e.callFrom("10.7.7.8", nil, "DELETE", "/v1/comments/"+id+"/like", ana.token, chunked(`{"x":1}`)), 200, "")
	e.want(e.call("DELETE", "/v1/comments/"+id, ana.token, []byte(`{}`)), 204, "")
}

// Audit 2026-12-08 (owner rule: user data follows the account): the
// comments an account likes come back to any of its sessions, newest like
// first, paged; never another account's, never a deleted comment's.
func TestLikedFollowsTheAccount(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.old("ana"), e.old("ben"), e.old("cat")
	host := "liked.example.com"
	seeded := e.seed(cat, host, 3)
	// A second session of ana's: another phone.
	phone := e.user("ana2", 30*day)
	e.exec(`UPDATE sessions SET account_id = $1 WHERE account_id = $2`, ana.id, phone.id)
	e.exec(`DELETE FROM accounts WHERE id = $1`, phone.id)

	e.want(e.call("GET", "/v1/comments/liked", "", nil), 401, "session_invalid")
	if r := e.want(e.call("GET", "/v1/comments/liked", ana.token, nil), 200, ""); len(r.list("liked")) != 0 || r.Body["next"] != nil ||
		!strings.Contains(r.Raw, `"liked":[]`) {
		t.Fatalf("before any like: %s", r.Raw)
	}
	for _, id := range seeded {
		e.clock.Advance(time.Second)
		e.want(e.like(ana, id), 200, "")
	}
	e.want(e.like(ben, seeded[0]), 200, "")
	e.want(e.unlike(ana, seeded[1]), 200, "")
	r := e.want(e.call("GET", "/v1/comments/liked", phone.token, nil), 200, "")
	got, _ := r.Body["liked"].([]any)
	if len(got) != 2 || got[0] != seeded[2].String() || got[1] != seeded[0].String() || r.Body["next"] != nil {
		t.Fatalf("liked on the other phone: %s", r.Raw)
	}
	// The author deletes a comment: its like goes from the list.
	e.want(e.call("DELETE", "/v1/comments/"+seeded[2].String(), cat.token, nil), 204, "")
	if r := e.want(e.call("GET", "/v1/comments/liked", ana.token, nil), 200, ""); !strings.Contains(r.Raw, `"liked":["`+seeded[0].String()+`"]`) {
		t.Fatalf("after the delete: %s", r.Raw)
	}
	// Pages of 1,000, by cursor; a bad cursor or another query is malformed.
	many := e.seed(cat, host, 1001)
	later := e.clock.Now()
	for i, id := range many {
		e.exec(`INSERT INTO comment_likes (comment_id, account_id, at) VALUES ($1, $2, $3)`, id, ben.id, later.Add(time.Duration(i)*time.Second))
	}
	first := e.want(e.call("GET", "/v1/comments/liked", ben.token, nil), 200, "")
	next, _ := first.Body["next"].(string)
	page, _ := first.Body["liked"].([]any)
	if len(page) != 1000 || next == "" || page[0] != many[1000].String() {
		t.Fatalf("first page: %d %q", len(page), next)
	}
	second := e.want(e.call("GET", "/v1/comments/liked?cursor="+next, ben.token, nil), 200, "")
	rest, _ := second.Body["liked"].([]any)
	if len(rest) != 2 || rest[0] != many[0].String() || rest[1] != seeded[0].String() || second.Body["next"] != nil {
		t.Fatalf("second page: %s", second.Raw)
	}
	e.want(e.call("GET", "/v1/comments/liked?cursor=x", ben.token, nil), 400, "malformed")
	e.want(e.call("GET", "/v1/comments/liked?host="+host, ben.token, nil), 400, "malformed")
}

// A comment move and its audit row are one transaction: when the row
// cannot be written, the move does not happen (the hold, its decision and
// its report holds are all rolled back).
func TestAMoveWhoseAuditRowFailsChangesNothing(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana := e.old("ana")
	c := e.post(ana, host, "held, then not")
	failed := errors.New("the audit row could not be written")
	moved := false
	_, err := comments.Hold(ctx, e.app.Pool, c, comments.Target{Account: &ana.id, Now: e.clock.Now(),
		Moved: func(ctx context.Context, tx pgx.Tx, res *comments.Result) error {
			moved = res.State == "held"
			return failed
		}})
	if !errors.Is(err, failed) || !moved {
		t.Fatalf("err %v, moved %v", err, moved)
	}
	if e.count(`SELECT count(*) FROM comments WHERE id = $1 AND state = 'visible'`, c) != 1 ||
		e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c) != 0 {
		t.Fatal("the hold stayed without its audit row")
	}
}

// A comment id a moderation decision still names (its comment expired
// while an appeal waits, say) is never taken by a new comment: the old
// decision and its commands would act on it. Another account and the same
// one are both refused.
func TestACommentIDADecisionNamesIsNotTakenAgain(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	c := e.post(ana, host, "held, then expired")
	if _, err := comments.Hold(context.Background(), e.app.Pool, c, comments.Target{Account: &ana.id, Now: e.clock.Now()}); err != nil {
		t.Fatal(err)
	}
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // its thread expired
	e.want(e.call("POST", "/v1/comments", ben.token, postBody(c, host, "a new comment under an old id", nil, nil)), 409, "id_reused")
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(c, host, "held, then expired", nil, nil)), 409, "id_reused")
}
