package comments_test

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
)

const host = "nytimes.com"

// The wire fixtures the app decodes against.
func TestWireFixtures(t *testing.T) {
	load := func(name string, v any) {
		b, err := os.ReadFile("../../../docs/messages-fixtures/" + name)
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(b, v); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	var fx struct {
		Tags []struct {
			Host      string `json:"host"`
			AccountID ids.ID `json:"account_id"`
			TagHex    string `json:"tag_hex"`
		} `json:"tags"`
		Index   string `json:"index"`
		Records []struct {
			TagHex string `json:"tag_hex"`
			ID     ids.ID `json:"id"`
		} `json:"records"`
	}
	load("comment-index.json", &fx)
	if len(fx.Tags) < 3 || len(fx.Records) < 3 {
		t.Fatal("the index fixture is short")
	}
	for _, c := range fx.Tags {
		if got := hex.EncodeToString(comments.AuthorTag(c.Host, c.AccountID)); got != c.TagHex {
			t.Errorf("tag of %s on %s: %s, want %s", c.AccountID, c.Host, got, c.TagHex)
		}
	}
	raw, err := enc.DecodeString(fx.Index)
	if err != nil || len(raw) != 20*len(fx.Records) {
		t.Fatalf("index: %d bytes", len(raw))
	}
	for i, r := range fx.Records {
		rec := raw[i*20 : i*20+20]
		if hex.EncodeToString(rec[:4]) != r.TagHex || !bytes.Equal(rec[4:], r.ID[:]) {
			t.Errorf("record %d differs", i)
		}
	}
	// The answers decode into the server's own comment type and encode
	// back to the same members.
	var read struct {
		Comments []comments.Comment `json:"comments"`
	}
	load("comment-read-response.json", &read)
	if len(read.Comments) != 2 || read.Comments[0].Author == nil || read.Comments[1].Author != nil || read.Comments[1].Body != nil {
		t.Fatalf("read fixture: %+v", read.Comments)
	}
	var one struct {
		Comment comments.Comment  `json:"comment"`
		Parent  *comments.Comment `json:"parent"`
	}
	load("comment-one-response.json", &one)
	if one.Parent == nil || one.Comment.ParentID == nil || *one.Comment.ParentID != one.Parent.ID || one.Comment.ReplyToHandle == nil {
		t.Fatalf("one fixture: %+v", one)
	}
}

func TestReadPagesIndexAndGet(t *testing.T) {
	e := newEnv(t)
	var users []*user
	for i := 0; i < 5; i++ {
		users = append(users, e.old(fmt.Sprintf("user%d", i)))
	}
	// 75 comments, oldest first, authors in turn.
	var all []ids.ID
	for i := 0; i < 75; i++ {
		all = append(all, e.seed(users[i%5], host, 1)...)
	}
	e.seed(users[0], "cooking.nytimes.com", 1) // another host's thread

	p1 := e.read(host)
	if p1.Body["mode"] != "open" || len(p1.list("comments")) != 30 || p1.list("comments")[0]["id"] != all[74].String() {
		t.Fatalf("page 1: %s", p1.Raw)
	}
	c := p1.list("comments")[0]
	author, _ := c["author"].(map[string]any)
	if author["handle"] != "user4" || author["account_id"] != users[4].id.String() || c["state"] != "visible" ||
		c["body"] != "seeded user4 0" && !strings.HasPrefix(c["body"].(string), "seeded user4") || c["parent_id"] != nil {
		t.Fatalf("comment: %v", c)
	}
	// Times are integer Unix milliseconds.
	if ms, _ := c["created_at"].(float64); int64(ms) != e.clock.Now().Add(-time.Second).UnixMilli() {
		t.Fatalf("created_at %v", c["created_at"])
	}
	// The index: the 45 older comments, newest first, each with its
	// author's tag.
	index := e.indexIDs(p1)
	if len(index) != 45 {
		t.Fatalf("index holds %d", len(index))
	}
	for i := 0; i < 45; i++ {
		tag, ok := index[all[i].String()]
		if !ok || !bytes.Equal(tag, comments.AuthorTag(host, users[i%5].id)) {
			t.Fatalf("index entry %d: %x %v", i, tag, ok)
		}
	}
	raw, _ := enc.DecodeString(p1.Body["index"].(string))
	if !bytes.Equal(raw[4:20], all[44][:]) {
		t.Fatal("the index is not newest first")
	}
	// Page 2 and 3 by the cursor: no index, and no next on the last.
	next, _ := p1.Body["next"].(string)
	p2 := e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host, "cursor": next}), 200, "")
	if _, has := p2.Body["index"]; has || len(p2.list("comments")) != 30 || p2.list("comments")[0]["id"] != all[44].String() {
		t.Fatalf("page 2: %s", p2.Raw)
	}
	next, _ = p2.Body["next"].(string)
	p3 := e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host, "cursor": next}), 200, "")
	if _, has := p3.Body["next"]; has || len(p3.list("comments")) != 15 || p3.list("comments")[14]["id"] != all[0].String() {
		t.Fatalf("page 3: %s", p3.Raw)
	}
	e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": host, "cursor": "nope"}), 400, "malformed")

	// An empty thread: an empty list and an empty index.
	empty := e.read("example.org")
	if empty.Raw != `{"comments":[],"index":"","mentions":true,"mode":"open"}` {
		t.Fatalf("empty thread: %s", empty.Raw)
	}

	// get: exactly 8 distinct ids; at most 8 comments, of this host only.
	eight := append([]ids.ID(nil), all[:8]...)
	g := e.want(e.call("POST", "/v1/comments/get", "", map[string]any{"host": host, "ids": eight}), 200, "")
	if len(g.list("comments")) != 8 {
		t.Fatalf("get: %s", g.Raw)
	}
	e.want(e.call("POST", "/v1/comments/get", "", map[string]any{"host": host, "ids": all[:7]}), 400, "malformed")
	e.want(e.call("POST", "/v1/comments/get", "", map[string]any{"host": host, "ids": all[:9]}), 400, "malformed")
	dup := append(append([]ids.ID(nil), all[:7]...), all[0])
	e.want(e.call("POST", "/v1/comments/get", "", map[string]any{"host": host, "ids": dup}), 400, "malformed")
	g = e.want(e.call("POST", "/v1/comments/get", "", map[string]any{"host": "cooking.nytimes.com", "ids": eight}), 200, "")
	if len(g.list("comments")) != 0 {
		t.Fatalf("get crossed hosts: %s", g.Raw)
	}

	// bad_host on every read route for anything that is not a key.
	for _, h := range []string{"www.nytimes.com", "NYTimes.com", "192.168.1.1", "printer.local", "example.com:8080", "localhost", "",
		"exa%2emple.com", "example.com%00", "%", "b%C3%BCcher.de", "[fe80::1%25en0]"} {
		e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": h}), 400, "bad_host")
		e.want(e.replies(h, all[0]), 400, "bad_host")
		e.want(e.one(h, all[0]), 400, "bad_host")
		e.want(e.get(h, all[0]), 400, "bad_host")
	}
	e.want(e.call("POST", "/v1/comments/read", "", []byte(`{"host":"nytimes.com"`)), 400, "malformed")
	e.want(e.call("POST", "/v1/comments/read", "", []byte(`{"host":"nytimes.com","pad":"`+strings.Repeat("a", 17<<10)+`"}`)), 413, "too_large")
}

// A read never looks at Authorization: with a valid token, a dead one or
// garbage, the answer is the same as without, and nothing about the read
// is stored.
func TestReadsCarryNoAccount(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, host, "first")
	rep := e.reply(ben, host, root, "second", nil)
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 1 WHERE id = $1`, ben.id, e.clock.Now())
	sessions := e.count(`SELECT count(*) FROM sessions WHERE last_seen_at > $1`, t0.Add(time.Hour))
	e.clock.Advance(48 * time.Hour) // a session used now would slide
	bodies := map[string]map[string]any{
		"/v1/comments/read":    {"host": host},
		"/v1/comments/replies": {"host": host, "parent_id": root},
		"/v1/comments/one":     {"host": host, "id": root},
		"/v1/comments/get": {"host": host, "ids": []ids.ID{root, rep, ids.NewV4(), ids.NewV4(), ids.NewV4(), ids.NewV4(),
			ids.NewV4(), ids.NewV4()}},
	}
	for path, body := range bodies {
		plain := e.want(e.call("POST", path, "", body), 200, "")
		// ben is banned: a route that parsed the header would answer
		// account_banned; a dead token would answer session_invalid.
		for _, auth := range []string{"Bearer " + ana.token, "Bearer " + ben.token, "Bearer " + strings.Repeat("A", 43), "garbage", "Basic eDp5"} {
			got := e.callFrom("10.9.9.9", map[string]string{"Authorization": auth}, "POST", path, "", body)
			if got.Status != 200 || got.Raw != plain.Raw {
				t.Fatalf("%s with %q: %d %s, want %s", path, auth[:6], got.Status, got.Raw, plain.Raw)
			}
		}
	}
	if n := e.count(`SELECT count(*) FROM sessions WHERE last_seen_at > $1`, t0.Add(time.Hour)); n != sessions {
		t.Fatal("a read touched a session")
	}
	if n := e.count(`SELECT (SELECT count(*) FROM rate_limits) + (SELECT count(*) FROM rate_counters WHERE kind NOT LIKE 'comment%' AND kind <> 'host_minute')`); n != 0 {
		t.Fatalf("a read stored %d rate rows", n)
	}
}

// 120 reads a minute per address, in memory; the next minute is free.
func TestReadLimit(t *testing.T) {
	e := newEnv(t)
	body := map[string]any{"host": host}
	for i := 0; i < 120; i++ {
		e.want(e.callFrom("10.1.1.1", nil, "POST", "/v1/comments/read", "", body), 200, "")
	}
	r := e.want(e.callFrom("10.1.1.1", nil, "POST", "/v1/comments/read", "", body), 429, "rate_limited")
	if r.num("retry_after_s") != 30 || r.Header.Get("Retry-After") != "30" {
		t.Fatalf("retry: %s", r.Raw)
	}
	// The limit is shared by the read routes and is per address.
	e.want(e.callFrom("10.1.1.1", nil, "POST", "/v1/comments/one", "", map[string]any{"host": host, "id": ids.NewV4()}), 429, "rate_limited")
	e.want(e.callFrom("10.1.1.2", nil, "POST", "/v1/comments/read", "", body), 200, "")
	e.clock.Advance(30 * time.Second)
	e.want(e.callFrom("10.1.1.1", nil, "POST", "/v1/comments/read", "", body), 200, "")
	if n := e.count(`SELECT (SELECT count(*) FROM rate_limits) + (SELECT count(*) FROM rate_counters)`); n != 0 {
		t.Fatal("the read limiter wrote to the database")
	}
}

// No log line holds a host or a comment's text (operations 9.4): the
// route template, status and duration only.
func TestLogsHoldNoHostOrText(t *testing.T) {
	e := newEnv(t)
	const sentinelHost, sentinelText = "sentinel-host-zz.com", "sentinel-text-qq"
	ana, ben := e.old("ana"), e.old("ben")
	root := e.post(ana, sentinelHost, sentinelText)
	rep := e.reply(ben, sentinelHost, root, sentinelText+" reply", nil)
	e.read(sentinelHost)
	e.want(e.replies(sentinelHost, root), 200, "")
	e.want(e.one(sentinelHost, rep), 200, "")
	e.want(e.get(sentinelHost, root), 200, "")
	e.want(e.call("PUT", "/v1/comments/"+root.String()+"/like", ben.token, nil), 200, "")
	e.want(e.call("POST", "/v1/comments/"+root.String()+"/report", ben.token,
		map[string]any{"report_id": ids.NewV7(e.clock.Now()), "category": 1, "note": sentinelText}), 202, "")
	e.want(e.call("POST", "/v1/comments", ana.token, postBody(ids.NewV7(e.clock.Now()), sentinelHost, sentinelText, nil, nil)), 422, "duplicate")
	// Mentions (comment mentions design row 47; independent round 41): no name,
	// handle or page of a mention either, through the post, the list, the mine
	// check and Remove My Name.
	const sentinelName, sentinelHandle = "Sentinel-Name-ww", "zzmentionsentinel"
	mentioned := e.old(sentinelHandle)
	e.friends(ana, mentioned)
	mentionBody := sentinelText + " for @" + sentinelHandle
	named := idOf(e.want(e.postMentions(ana, sentinelHost, mentionBody, mention(mentioned, mentionBody, "@"+sentinelHandle, sentinelName)), 201, ""))
	e.want(e.names(mentioned, nil), 200, "")
	e.want(e.call("GET", "/v1/comments/"+named.String()+"/mine", ana.token, nil), 200, "")
	e.want(e.call("DELETE", "/v1/comments/"+named.String()+"/mention", mentioned.token, nil), 204, "")
	e.want(e.call("POST", "/v1/comments/read", "", map[string]any{"host": "www." + sentinelHost}), 400, "bad_host")
	e.mustOps("comments", "optout", sentinelHost, "add")
	e.read(sentinelHost)
	e.want(e.call("DELETE", "/v1/comments/"+rep.String(), ben.token, nil), 204, "")
	logs := e.logs.String()
	if !strings.Contains(logs, `"route":"/v1/comments/read"`) || !strings.Contains(logs, `"route":"/v1/comments/{id}/report"`) {
		t.Fatalf("the routes are not logged by template:\n%s", logs)
	}
	for _, s := range []string{sentinelHost, sentinelHandle, "sentinel", "Sentinel", root.String(), rep.String(), named.String(), ana.id.String(), mentioned.id.String(), "10.0.0."} {
		if strings.Contains(logs, s) {
			t.Fatalf("the log holds %q", s)
		}
	}
}
