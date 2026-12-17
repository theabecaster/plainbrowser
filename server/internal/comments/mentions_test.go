package comments_test

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
	"unicode/utf16"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/reportalerts"
	"plainbrowser.com/server/internal/wordlist"
)

// Mentions of friends (docs/research/comment-mentions-design.md §1, tests
// S1 to S15).

// friends makes a and b friends as the server counts them: each accepted
// the other, and both are accepted members of a DM.
func (e *env) friends(a, b *user) ids.ID {
	e.t.Helper()
	now := e.clock.Now()
	e.exec(`INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3) ON CONFLICT DO NOTHING`, a.id, b.id, now)
	conv := ids.NewV4()
	hash := sha256.Sum256(conv[:])
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at) VALUES ($1, 'dm', 1, $2, 0, $3)`,
		conv, hash[:], now)
	e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role) VALUES ($1, $2, 'member'), ($1, $3, 'member')`, conv, a.id, b.id)
	return conv
}

// at is the range of the first occurrence of words in body, in UTF-16 code
// units.
func at(body, words string) (int, int) {
	units := utf16.Encode([]rune(body))
	w := utf16.Encode([]rune(words))
	for i := 0; i+len(w) <= len(units); i++ {
		match := true
		for j := range w {
			if units[i+j] != w[j] {
				match = false
				break
			}
		}
		if match {
			return i, len(w)
		}
	}
	panic("no " + words + " in " + body)
}

func mention(u *user, body, words string, name any) map[string]any {
	s, l := at(body, words)
	m := map[string]any{"account_id": u.id, "s": s, "l": l}
	if name != nil {
		m["name"] = name
	}
	return m
}

func (e *env) postMentions(u *user, host, body string, mentions ...map[string]any) resp {
	e.t.Helper()
	e.clock.Advance(time.Second)
	b := postBody(ids.NewV7(e.clock.Now()), host, body, nil, nil)
	b["mentions"] = mentions
	return e.call("POST", "/v1/comments", u.token, b)
}

// mentionsOf is the answer's mentions of a comment object; ok is false when
// the member is absent.
func mentionsOf(c map[string]any) ([]map[string]any, bool) {
	raw, ok := c["mentions"]
	if !ok {
		return nil, false
	}
	var out []map[string]any
	for _, v := range raw.([]any) {
		out = append(out, v.(map[string]any))
	}
	return out, true
}

func (e *env) shownMentions(host string, id ids.ID) []map[string]any {
	e.t.Helper()
	r := e.want(e.one(host, id), 200, "")
	list, ok := mentionsOf(r.obj("comment"))
	if !ok {
		e.t.Fatalf("no mentions member: %s", r.Raw)
	}
	return list
}

func idOf(r resp) ids.ID {
	id, err := ids.Parse(r.Body["id"].(string))
	if err != nil {
		panic(err)
	}
	return id
}

// S1, S7: a mention of a friend is stored and answered, with the current
// handle, in the post's answer and every read.
func TestMentionOfFriend(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	body := "look @robin, this one"
	r := e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "Robin García")), 201, "")
	list, ok := mentionsOf(r.Body)
	if !ok || len(list) != 1 || list[0]["name"] != "Robin García" || list[0]["handle"] != "robin" || list[0]["account_id"] != rob.id.String() {
		t.Fatalf("answer: %s", r.Raw)
	}
	id := idOf(r)
	if r.Body["body"] != body {
		t.Fatalf("the words changed: %v", r.Body["body"])
	}
	for _, c := range e.read(host).list("comments") {
		if l, ok := mentionsOf(c); !ok || len(l) != 1 {
			t.Fatalf("read: %v", c)
		}
	}
	// S7: a handle rename shows at once; the stored words keep the old.
	e.exec(`UPDATE accounts SET handle = 'robin2' WHERE id = $1`, rob.id)
	if got := e.shownMentions(host, id); len(got) != 1 || got[0]["handle"] != "robin2" || got[0]["name"] != "Robin García" {
		t.Fatalf("after rename: %v", got)
	}
	// A mention with no name: shown, without a name.
	ben := e.old("ben")
	e.friends(ana, ben)
	body2 := "@ben hi"
	r2 := e.want(e.postMentions(ana, host, body2, mention(ben, body2, "@ben", nil)), 201, "")
	if l, _ := mentionsOf(r2.Body); len(l) != 1 || l[0]["name"] != nil {
		t.Fatalf("no name: %s", r2.Raw)
	}
	// A comment without mentions carries an empty list.
	r3 := e.want(e.tryPost(ana, host, "plain words"), 201, "")
	if l, ok := mentionsOf(r3.Body); !ok || len(l) != 0 {
		t.Fatalf("empty: %s", r3.Raw)
	}
}

// S2, S9a: only friends; anyone else is dropped and the comment stored.
func TestMentionNotFriendDropped(t *testing.T) {
	e := newEnv(t)
	ana, host := e.old("ana"), "example.com"
	cases := map[string]func(b *user){
		"none": func(b *user) {},
		"one way": func(b *user) {
			e.exec(`INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3)`, ana.id, b.id, e.clock.Now())
		},
		"no dm": func(b *user) {
			e.exec(`INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3)`, ana.id, b.id, e.clock.Now())
		},
		"blocked": func(b *user) {
			e.friends(ana, b)
			e.exec(`INSERT INTO blocks VALUES ($1, $2, $3)`, b.id, ana.id, e.clock.Now())
		},
		"blocker": func(b *user) {
			e.friends(ana, b)
			e.exec(`INSERT INTO blocks VALUES ($1, $2, $3)`, ana.id, b.id, e.clock.Now())
		},
		"banned": func(b *user) { e.friends(ana, b); e.exec(`UPDATE accounts SET banned_at = now() WHERE id = $1`, b.id) },
		"dm deleted": func(b *user) {
			conv := e.friends(ana, b)
			e.exec(`UPDATE conversation_members SET state = 'deleted' WHERE conversation_id = $1 AND account_id = $2`, conv, b.id)
		},
		"request": func(b *user) {
			conv := e.friends(ana, b)
			e.exec(`UPDATE conversation_members SET state = 'request' WHERE conversation_id = $1 AND account_id = $2`, conv, ana.id)
		},
	}
	n := 0
	for name, setup := range cases {
		n++
		b := e.old("bee" + string(rune('a'+n)))
		setup(b)
		body := "hey @" + b.handle + " " + name
		r := e.want(e.postMentions(ana, host, body, mention(b, body, "@"+b.handle, "B")), 201, "")
		if l, _ := mentionsOf(r.Body); len(l) != 0 {
			t.Errorf("%s: stored %s", name, r.Raw)
		}
		if r.Body["body"] != body {
			t.Errorf("%s: words changed", name)
		}
	}
	// Oneself, and an unknown account.
	body := "me @ana"
	r := e.want(e.postMentions(ana, host, body, mention(ana, body, "@ana", "Ana")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 0 {
		t.Errorf("self stored")
	}
	ghost := &user{id: ids.NewV4(), handle: "ghost"}
	body = "boo @ghost"
	r = e.want(e.postMentions(ana, host, body, mention(ghost, body, "@ghost", "G")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 0 {
		t.Errorf("unknown stored")
	}
	if e.count(`SELECT count(*) FROM comment_mentions`) != 0 {
		t.Fatal("rows stored")
	}
}

// S3: the range must spell "@" and the current handle, at a handle's
// boundaries, outside a link.
func TestMentionRangeMustSpellHandle(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	for _, c := range []struct{ body, words string }{
		{"hi @robert", "@robert"},              // another handle
		{"hi @robins", "@robin"},               // continues after
		{"hi x@robin", "@robin"},               // continues before
		{"hi a.@robin", "@robin"},              // a dot before continues a handle
		{"see https://x.com/@robin", "@robin"}, // inside a link
		{"hi @robin.garcia", "@robin"},         // a dot then a handle character: another handle
		{"hi @ROBİN", "@ROBİN"},                // no Unicode folding (U+0130)
	} {
		r := e.want(e.postMentions(ana, host, c.body, mention(rob, c.body, c.words, "R")), 201, "")
		if l, _ := mentionsOf(r.Body); len(l) != 0 {
			t.Errorf("%q: stored", c.body)
		}
	}
	// No Unicode look-alike folds to ASCII: U+017F for "s".
	sam := e.old("sam")
	e.friends(ana, sam)
	body := "hi @ſam"
	r := e.want(e.postMentions(ana, host, body, mention(sam, body, "@ſam", "S")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 0 {
		t.Errorf("%q: stored", body)
	}
	// Case ignored, a trailing dot and punctuation end it. An hour on, so
	// the posting limit of the posts above decides nothing.
	e.clock.Advance(time.Hour)
	for _, body := range []string{"hi @Robin", "bye @robin.", "(@robin)", "@robin. Next"} {
		r := e.want(e.postMentions(ana, host, body, mention(rob, body, map[bool]string{true: "@Robin", false: "@robin"}[body == "hi @Robin"], "R")), 201, "")
		if l, _ := mentionsOf(r.Body); len(l) != 1 {
			t.Errorf("%q: dropped: %s", body, r.Raw)
		}
	}
}

// S4: structural faults are 400 malformed; S4a: ranges move with the trim.
func TestMentionStructure(t *testing.T) {
	e := newEnv(t)
	ana, host := e.old("ana"), "example.com"
	var people []*user
	for _, h := range []string{"aa", "bb", "cc", "dd", "ee", "ff"} {
		p := e.old(h)
		e.friends(ana, p)
		people = append(people, p)
	}
	six := "@aa @bb @cc @dd @ee @ff"
	var all []map[string]any
	for _, p := range people {
		all = append(all, mention(p, six, "@"+p.handle, nil))
	}
	e.want(e.postMentions(ana, host, six, all...), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa @aa", mention(people[0], "@aa @aa", "@aa", nil),
		map[string]any{"account_id": people[0].id, "s": 4, "l": 3}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": 0, "l": 9}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": "0", "l": 3}), 400, "malformed")
	e.want(e.postMentions(ana, host, "x @aa", map[string]any{"account_id": people[0].id, "s": 0, "l": 3}), 400, "malformed") // not at "@"
	e.want(e.postMentions(ana, host, "@aa @bb", mention(people[0], "@aa @bb", "@aa", nil),
		map[string]any{"account_id": people[1].id, "s": 2, "l": 3}), 400, "malformed") // overlap
	// Numbers past every bound never overflow into a valid range.
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": int64(9223372036854775807), "l": 2}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": 0, "l": int64(9223372036854775807)}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": -1, "l": 3}), 400, "malformed")
	// s and l are required: absent or null is no zero (a mention at the start).
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "l": 3}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": nil, "l": 3}), 400, "malformed")
	e.want(e.postMentions(ana, host, "@aa", map[string]any{"account_id": people[0].id, "s": 0}), 400, "malformed")
	// mentions must be a list: explicit null or any non-list is 400 malformed on
	// a new comment (Codex round 46, item 5).
	for _, nonList := range []any{nil, "anything", map[string]any{}} {
		e.clock.Advance(time.Second)
		b := postBody(ids.NewV7(e.clock.Now()), host, "@aa", nil, nil)
		b["mentions"] = nonList
		e.want(e.call("POST", "/v1/comments", ana.token, b), 400, "malformed")
	}
	// A name that breaks a name rule is dropped, never a fault: the post
	// is stored and the handle shows (a friend may pick "Robin.dev").
	// Each case has its own writer, so no duplicate or posting limit of
	// an earlier case decides it.
	for i, bad := range []string{"", " Ana", "Ana ", "a\nb", "Robin\u2028Admin", "Robin\u2029Admin", "a\u202eb", "see www.example.com", "https://x.com", strings.Repeat("a", 65)} {
		w := e.old(fmt.Sprintf("writer%d", i))
		e.friends(w, people[0])
		r := e.want(e.postMentions(w, host, "@aa", mention(people[0], "@aa", "@aa", bad)), 201, "")
		if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != nil {
			t.Errorf("name %q: %s", bad, r.Raw)
		}
	}
	if e.count(`SELECT coalesce(sum(n), 0)::int FROM rate_limits WHERE bucket = 'mention_name_dropped'`) != 0 {
		t.Fatal("a broken name spent the filter counter")
	}
	// A name with a dot is no link (ParseLinks reads only http://, https://
	// and www.): it is kept.
	w := e.old("dotwriter")
	e.friends(w, people[0])
	r0 := e.want(e.postMentions(w, host, "@aa", mention(people[0], "@aa", "@aa", "Robin.dev")), 201, "")
	if l, _ := mentionsOf(r0.Body); len(l) != 1 || l[0]["name"] != "Robin.dev" {
		t.Fatalf("Robin.dev: %s", r0.Raw)
	}
	// S4a: leading spaces are trimmed; the range moves with them.
	r := e.want(e.postMentions(ana, host, "   @aa hi ", map[string]any{"account_id": people[0].id, "s": 3, "l": 3, "name": "A"}), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["s"] != float64(0) {
		t.Fatalf("trim: %s", r.Raw)
	}
	// A range in the trimmed space is a fault.
	e.want(e.postMentions(ana, host, " @aa", map[string]any{"account_id": people[0].id, "s": 0, "l": 3}), 400, "malformed")
	// Emoji before a mention: UTF-16 units.
	body := "😀 é @bb"
	r = e.want(e.postMentions(ana, host, body, mention(people[1], body, "@bb", "Bé")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 {
		t.Fatalf("emoji: %s", r.Raw)
	}
	// Five is fine.
	five := "@aa @bb @cc @dd @ee"
	r = e.want(e.postMentions(ana, host, five, all[:5]...), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 5 {
		t.Fatalf("five: %s", r.Raw)
	}
}

// S5, S5a: a name the word filter refuses is dropped, never refuses the
// post and never charges blocked_text; once its own counter is full every
// name is dropped without asking the filter.
func TestMentionNameFiltered(t *testing.T) {
	e := newEnvWith(t, func(c *config.Config, _ *app.Deps) {
		c.BlockedWords = wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"frobnitz"}}
	})
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	dropped := func() int {
		return e.count(`SELECT coalesce(sum(n), 0)::int FROM rate_limits WHERE bucket = 'mention_name_dropped' AND key = $1`, ana.id[:])
	}
	body := "hi @robin"
	r := e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "Frobnitz García")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != nil {
		t.Fatalf("name kept: %s", r.Raw)
	}
	if e.blockedCount(ana) != 0 || dropped() != 1 {
		t.Fatalf("blocked_text %d, dropped %d", e.blockedCount(ana), dropped())
	}
	// A clean name is kept while the counter has room.
	b2 := "and @robin"
	r = e.want(e.postMentions(ana, host, b2, mention(rob, b2, "@robin", "Robin")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != "Robin" {
		t.Fatalf("clean name dropped: %s", r.Raw)
	}
	// S5a: full counter: a clean name is dropped too, the post stored.
	e.exec(`UPDATE rate_limits SET n = 10 WHERE bucket = 'mention_name_dropped' AND key = $1`, ana.id[:])
	b3 := "again @robin"
	r = e.want(e.postMentions(ana, host, b3, mention(rob, b3, "@robin", "Robin")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != nil {
		t.Fatalf("full counter kept a name: %s", r.Raw)
	}
	if e.blockedCount(ana) != 0 {
		t.Fatal("blocked_text charged")
	}
	// The counter fills inside one post: at 9, a filtered first name
	// makes it 10, and the second name never reaches the filter.
	cy := e.old("cy")
	e.friends(ana, cy)
	e.exec(`UPDATE rate_limits SET n = 9 WHERE bucket = 'mention_name_dropped' AND key = $1`, ana.id[:])
	// A mention dropped as not eligible never asks the filter.
	stranger := e.old("stranger")
	b5 := "hey @stranger"
	e.want(e.postMentions(ana, host, b5, mention(stranger, b5, "@stranger", "Frobnitz")), 201, "")
	if dropped() != 9 {
		t.Fatal("an ineligible mention spent the counter")
	}
	b4 := "@robin and @cy"
	r = e.want(e.postMentions(ana, host, b4, mention(rob, b4, "@robin", "Frobnitz"), mention(cy, b4, "@cy", "Cy")), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 2 || l[0]["name"] != nil || l[1]["name"] != nil {
		t.Fatalf("a name passed the full counter: %s", r.Raw)
	}
	if dropped() != 10 {
		t.Fatalf("dropped %d, want 10", dropped())
	}
}

// S6: a retry of the same id answers the stored comment and mentions.
func TestMentionRetry(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	body := "hi @robin"
	id := ids.NewV7(e.clock.Now())
	b := postBody(id, host, body, nil, nil)
	b["mentions"] = []map[string]any{mention(rob, body, "@robin", "Robin")}
	e.want(e.call("POST", "/v1/comments", ana.token, b), 201, "")
	b["mentions"] = []map[string]any{}
	r := e.want(e.call("POST", "/v1/comments", ana.token, b), 201, "")
	if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != "Robin" {
		t.Fatalf("retry: %s", r.Raw)
	}
	// A retry whose mentions are now malformed still gets the stored
	// comment: the post did happen.
	for _, bad := range []any{
		[]map[string]any{{"account_id": rob.id, "s": 0, "l": 99}},
		[]map[string]any{mention(rob, body, "@robin", "a\nb")},
		"anything",
		nil,
	} {
		b["mentions"] = bad
		r = e.want(e.call("POST", "/v1/comments", ana.token, b), 201, "")
		if l, _ := mentionsOf(r.Body); len(l) != 1 || l[0]["name"] != "Robin" {
			t.Fatalf("retry with %v: %s", bad, r.Raw)
		}
	}
	// The same fault on a new comment is refused; explicit null is malformed too
	// (Codex round 46, item 5), while an absent member means none.
	b2 := postBody(ids.NewV7(e.clock.Now()), host, "hey @robin", nil, nil)
	b2["mentions"] = []map[string]any{{"account_id": rob.id, "s": 0, "l": 99}}
	e.want(e.call("POST", "/v1/comments", ana.token, b2), 400, "malformed")
	b2["mentions"] = nil
	e.want(e.call("POST", "/v1/comments", ana.token, b2), 400, "malformed")
	delete(b2, "mentions")
	e.want(e.call("POST", "/v1/comments", ana.token, b2), 201, "")
}

// S8, S11: Delete Account and deleted comments take the rows with them.
func TestMentionRowsGo(t *testing.T) {
	e := newEnv(t)
	ana, rob, cy, host := e.old("ana"), e.old("robin"), e.old("cy"), "example.com"
	e.friends(ana, rob)
	e.friends(cy, rob)
	e.friends(ana, cy)
	body := "hi @robin"
	lone := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "R")), 201, ""))
	withReply := idOf(e.want(e.postMentions(ana, host, "yo @robin", mention(rob, "yo @robin", "@robin", "R")), 201, ""))
	e.reply(cy, host, withReply, "a reply", nil)
	byCy := idOf(e.want(e.postMentions(cy, host, "and @ana", mention(ana, "and @ana", "@ana", "A")), 201, ""))
	e.want(e.del(ana, lone), 204, "")
	e.want(e.del(ana, withReply), 204, "")
	if n := e.count(`SELECT count(*) FROM comment_mentions WHERE comment_id = ANY($1)`, []ids.ID{lone, withReply}); n != 0 {
		t.Fatalf("deleted comments keep %d rows", n)
	}
	if e.state(withReply) != "deleted" {
		t.Fatal("the root with a reply should stay as Deleted comment")
	}
	// Robin, then Cy, delete their accounts.
	again := idOf(e.want(e.postMentions(ana, host, "again @robin", mention(rob, "again @robin", "@robin", "R")), 201, ""))
	e.deleteAccount(rob)
	if n := e.count(`SELECT count(*) FROM comment_mentions WHERE account_id = $1`, rob.id); n != 0 {
		t.Fatalf("Delete Account left %d rows", n)
	}
	_ = again
	e.deleteAccount(cy)
	if n := e.count(`SELECT count(*) FROM comment_mentions WHERE comment_id = $1`, byCy); n != 0 {
		t.Fatalf("the author's deletion left %d rows", n)
	}
}

// deleteAccount runs comments' part of Delete Account as the devices layer
// does: the account row locked, then the step; accepted rows go too.
func (e *env) deleteAccount(u *user) {
	e.t.Helper()
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, u.id); err != nil {
		e.t.Fatal(err)
	}
	if err := comments.DeleteAccountTx(ctx, tx, u.id); err != nil {
		e.t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `DELETE FROM accepted WHERE a = $1 OR b = $1`, u.id); err != nil {
		e.t.Fatal(err)
	}
	if err := tx.Commit(ctx); err != nil {
		e.t.Fatal(err)
	}
}

// S9, S10: a block deletes for good (and an unblock deletes a raced row);
// a ban hides while it stands.
func TestMentionBlockAndBan(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	body := "hi @robin"
	id := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "R")), 201, ""))
	// Ban: hidden, then back.
	e.mustOps("ban", "@robin", "--rule", "3", "--reason", "account")
	if got := e.shownMentions(host, id); len(got) != 0 {
		t.Fatalf("banned shown: %v", got)
	}
	// While banned, the route still removes nothing it should not, and
	// works: a second comment's mention is removed by the banned friend.
	body2 := "two @robin"
	e.mustOps("unban", rob.id.String())
	id2 := idOf(e.want(e.postMentions(ana, host, body2, mention(rob, body2, "@robin", "R")), 201, ""))
	e.mustOps("ban", "@robin", "--rule", "3", "--reason", "account")
	e.want(e.call("DELETE", "/v1/comments/"+id2.String()+"/mention", rob.token, nil), 204, "")
	e.mustOps("unban", rob.id.String())
	if got := e.shownMentions(host, id2); len(got) != 0 {
		t.Fatalf("removed while banned came back: %v", got)
	}
	if got := e.shownMentions(host, id); len(got) != 1 {
		t.Fatalf("unbanned hidden: %v", got)
	}
	// A block by either side, through the real routes (PUT and DELETE
	// /v1/blocks), Ana staying the comment's author.
	raced := func() {
		e.exec(`INSERT INTO comment_mentions (comment_id, account_id, s, l, name) VALUES ($1, $2, 3, 6, 'R')`, id, rob.id)
	}
	for _, d := range []struct{ by, other *user }{{rob, ana}, {ana, rob}} {
		if e.count(`SELECT count(*) FROM comment_mentions`) == 0 {
			raced()
		}
		// The block's transaction deletes the rows between the two for good.
		e.want(e.call("PUT", "/v1/blocks/"+d.other.id.String(), d.by.token, nil), 204, "")
		if got := e.shownMentions(host, id); len(got) != 0 || e.count(`SELECT count(*) FROM comment_mentions`) != 0 {
			t.Fatalf("block by %s kept: %v", d.by.handle, got)
		}
		// A row stored while the block stood (a raced post) is hidden by reads.
		raced()
		if got := e.shownMentions(host, id); len(got) != 0 {
			t.Fatalf("hidden under a block by %s: %v", d.by.handle, got)
		}
		// The unblock's transaction deletes the raced row: it never comes back.
		e.want(e.call("DELETE", "/v1/blocks/"+d.other.id.String(), d.by.token, nil), 204, "")
		if got := e.shownMentions(host, id); len(got) != 0 || e.count(`SELECT count(*) FROM comment_mentions`) != 0 {
			t.Fatalf("back after unblock by %s: %v", d.by.handle, got)
		}
	}
}

// S12: Remove My Name.
func TestRemoveMyName(t *testing.T) {
	e := newEnv(t)
	ana, rob, cy, host := e.old("ana"), e.old("robin"), e.old("cy"), "example.com"
	e.friends(ana, rob)
	e.friends(ana, cy)
	body := "hi @robin and @cy"
	id := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "R"), mention(cy, body, "@cy", "C")), 201, ""))
	path := "/v1/comments/" + id.String() + "/mention"
	// Anyone else, the author included: nothing changes, 204.
	e.want(e.call("DELETE", path, ana.token, nil), 204, "")
	if len(e.shownMentions(host, id)) != 2 {
		t.Fatal("the author removed a mention")
	}
	e.want(e.call("DELETE", path, rob.token, nil), 204, "")
	got := e.shownMentions(host, id)
	if len(got) != 1 || got[0]["handle"] != "cy" {
		t.Fatalf("after removal: %v", got)
	}
	e.want(e.call("DELETE", path, rob.token, nil), 204, "") // a repeat
	e.want(e.call("DELETE", "/v1/comments/"+ids.NewV7(e.clock.Now()).String()+"/mention", rob.token, nil), 204, "")
	e.want(e.call("DELETE", path, "", nil), 401, "session_invalid")
	// A banned account and a read-only mode: it still works.
	e.mustOps("ban", "@cy", "--rule", "3", "--reason", "account")
	e.want(e.call("DELETE", path, cy.token, nil), 204, "")
	if e.count(`SELECT count(*) FROM comment_mentions WHERE comment_id = $1`, id) != 0 {
		t.Fatal("banned removal failed")
	}
}

// S14: a report keeps the words and a snapshot of the mentions.
func TestMentionReportSnapshot(t *testing.T) {
	e := newEnv(t)
	ana, rob, ben, host := e.old("ana"), e.old("robin"), e.old("ben"), "example.com"
	e.friends(ana, rob)
	body := "hi @robin"
	id := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "Totally Not Robin")), 201, ""))
	e.want(e.report(ben, id), 202, "")
	e.want(e.call("DELETE", "/v1/comments/"+id.String()+"/mention", rob.token, nil), 204, "")
	if got := e.text(`SELECT body_copy FROM comment_reports WHERE comment_id = $1`, id); got != body {
		t.Fatalf("body_copy %q", got)
	}
	var snap []map[string]any
	if err := json.Unmarshal([]byte(e.text(`SELECT mentions_copy::text FROM comment_reports WHERE comment_id = $1`, id)), &snap); err != nil {
		t.Fatal(err)
	}
	if len(snap) != 1 || snap[0]["account_id"] != rob.id.String() || snap[0]["handle"] != "robin" || snap[0]["name"] != "Totally Not Robin" {
		t.Fatalf("snapshot %v", snap)
	}
	// The moderator sees the name the readers saw, and the account it
	// pointed at, after Robin removed it: in reports show and the alert.
	rid := e.text(`SELECT id::text FROM comment_reports WHERE comment_id = $1`, id)
	if out := e.mustOps("reports", "show", rid); !strings.Contains(out, "@robin") || !strings.Contains(out, "\u201cTotally Not Robin\u201d") || !strings.Contains(out, rob.id.String()) {
		t.Fatalf("reports show:\n%s", out)
	}
	items, err := reportalerts.OpenReports(context.Background(), e.app.Pool)
	if err != nil {
		t.Fatal(err)
	}
	seen := false
	for _, it := range items {
		if it.Comment == id {
			seen = strings.Contains(it.Text, `@robin `+rob.id.String()+` (units 3+6) shown as "Totally Not Robin"`)
		}
	}
	if !seen {
		t.Fatalf("alert text lacks the snapshot: %+v", items)
	}
	// comments show prints the stored mentions while they stand.
	other := idOf(e.want(e.postMentions(ana, host, "yo @robin", mention(rob, "yo @robin", "@robin", "Robin R")), 201, ""))
	if out := e.mustOps("comments", "show", other.String()); !strings.Contains(out, "Robin R") || !strings.Contains(out, "@robin") {
		t.Fatalf("comments show:\n%s", out)
	}
	// No mentions: no snapshot.
	plain := e.post(ana, host, "no one")
	e.want(e.report(ben, plain), 202, "")
	if got := e.text(`SELECT mentions_copy::text FROM comment_reports WHERE comment_id = $1`, plain); got != "<null>" {
		t.Fatalf("snapshot of none: %s", got)
	}
}

// S15: the friend's Delete Account holds the row while the post runs: the
// post waits on the friend's row, then finds no friend; no row survives
// and no deadlock is reported.
func TestMentionRacesDeleteAccount(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, rob.id); err != nil {
		t.Fatal(err)
	}
	if err := comments.DeleteAccountTx(ctx, tx, rob.id); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `DELETE FROM accepted WHERE a = $1 OR b = $1`, rob.id); err != nil {
		t.Fatal(err)
	}
	done := make(chan resp, 1)
	body := "hi @robin"
	go func() { done <- e.postMentions(ana, host, body, mention(rob, body, "@robin", "R")) }()
	// The barrier: the post is waiting on a lock.
	waiting := false
	for i := 0; i < 200 && !waiting; i++ {
		waiting = e.count(`SELECT count(*) FROM pg_locks WHERE NOT granted`) > 0
		if !waiting {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if !waiting {
		t.Fatal("the post never waited on the friend's row")
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	r := <-done
	if r.Status != 201 {
		t.Fatalf("post: %d %s", r.Status, r.Raw)
	}
	if n := e.count(`SELECT count(*) FROM comment_mentions WHERE account_id = $1`, rob.id); n != 0 {
		t.Fatalf("%d rows survived the deletion", n)
	}
	if strings.Contains(e.logs.String(), "deadlock") {
		t.Fatal("a deadlock was logged")
	}
}

// The read loads comments, then mentions, in two statements. A comment
// hidden between them gets no mentions, so a name is never published at a
// moment the comment itself was not readable: Robin is banned when the
// comment is read, the comment is held and Robin unbanned before the
// mentions are read.
func TestMentionsReadInOneMoment(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	body := "hi @robin"
	id := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "Robin")), 201, ""))
	var created time.Time
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT created_at FROM comments WHERE id = $1`, id).Scan(&created); err != nil {
		t.Fatal(err)
	}
	attach := func() []comments.Mention {
		c := (&comments.Comment{ID: id, Body: &body, Author: &comments.Author{}}).SetCreated(created)
		if err := e.app.Cmts.AttachMentions(context.Background(), e.app.Pool, c); err != nil {
			t.Fatal(err)
		}
		return *c.Mentions
	}
	if len(attach()) != 1 {
		t.Fatal("visible comment: no mention")
	}
	e.mustOps("comments", "hold", id.String())
	if l := attach(); len(l) != 0 {
		t.Fatalf("held comment published %v", l)
	}
	e.mustOps("comments", "restore", id.String())
	if len(attach()) != 1 {
		t.Fatal("restored comment: no mention")
	}
	// The author banned: the comment is hidden, so are its mentions.
	e.mustOps("ban", "@ana", "--rule", "11", "--reason", "account")
	if l := attach(); len(l) != 0 {
		t.Fatalf("banned author's comment published %v", l)
	}
}

// Codex round 44, item 5: attachMentions matches both id and stored posting
// time, so a comment deleted and replaced under the same id between the two
// reads never attaches the replacement's mentions to the original comment.
func TestAttachMentionsMatchesIncarnation(t *testing.T) {
	e := newEnv(t)
	ana, rob, host := e.old("ana"), e.old("robin"), "example.com"
	e.friends(ana, rob)
	body := "hi @robin"
	id := idOf(e.want(e.postMentions(ana, host, body, mention(rob, body, "@robin", "Robin")), 201, ""))
	var created time.Time
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT created_at FROM comments WHERE id = $1`, id).Scan(&created); err != nil {
		t.Fatal(err)
	}
	stale := (&comments.Comment{ID: id, Body: &body, Author: &comments.Author{}}).SetCreated(created.Add(-time.Second))
	if err := e.app.Cmts.AttachMentions(context.Background(), e.app.Pool, stale); err != nil {
		t.Fatal(err)
	}
	if stale.Mentions == nil || len(*stale.Mentions) != 0 {
		t.Fatalf("different created_at attached mentions: %v", stale.Mentions)
	}
	same := (&comments.Comment{ID: id, Body: &body, Author: &comments.Author{}}).SetCreated(created)
	if err := e.app.Cmts.AttachMentions(context.Background(), e.app.Pool, same); err != nil {
		t.Fatal(err)
	}
	if same.Mentions == nil || len(*same.Mentions) != 1 || (*same.Mentions)[0].AccountID != rob.id || (*same.Mentions)[0].Handle != "robin" {
		t.Fatalf("matching created_at: %v", same.Mentions)
	}
}

// S16: GET /v1/comments/{id}/mine settles a Delete whose answer was lost:
// present while the own comment stands (held included), false once deleted
// (with or without replies), false for anyone else's, and it works while
// banned.
func TestMine(t *testing.T) {
	e := newEnv(t)
	ana, ben, host := e.old("ana"), e.old("ben"), "example.com"
	mine := func(u *user, id ids.ID) bool {
		r := e.want(e.call("GET", "/v1/comments/"+id.String()+"/mine", u.token, nil), 200, "")
		return r.Body["present"] == true
	}
	lone := e.post(ana, host, "lone")
	root := e.post(ana, host, "root")
	e.reply(ben, host, root, "a reply", nil)
	if !mine(ana, lone) || !mine(ana, root) || mine(ben, lone) {
		t.Fatal("present")
	}
	e.mustOps("comments", "hold", lone.String())
	if !mine(ana, lone) {
		t.Fatal("held reads as gone")
	}
	// Deleting it while held keeps the row "removed" with no words: gone.
	heldRoot := e.post(ana, host, "held root")
	e.reply(ben, host, heldRoot, "a reply to it", nil)
	e.mustOps("comments", "hold", heldRoot.String())
	e.want(e.del(ana, heldRoot), 204, "")
	if mine(ana, heldRoot) {
		t.Fatal("a deleted held comment reads as present")
	}
	e.mustOps("comments", "restore", lone.String())
	e.want(e.del(ana, lone), 204, "")
	e.want(e.del(ana, root), 204, "")
	if mine(ana, lone) || mine(ana, root) {
		t.Fatal("deleted reads as present")
	}
	if mine(ana, ids.NewV7(e.clock.Now())) {
		t.Fatal("unknown id reads as present")
	}
	kept := e.post(ana, host, "kept")
	e.mustOps("ban", "@ana", "--rule", "11", "--reason", "account")
	if !mine(ana, kept) {
		t.Fatal("banned: no answer")
	}
	e.want(e.call("GET", "/v1/comments/"+kept.String()+"/mine", "", nil), 401, "session_invalid")
}

// S18: a thread's answer says the server takes mentions, even with no
// comment yet: "mentions": true on read and one.
func TestMentionsThreadMark(t *testing.T) {
	e := newEnv(t)
	if e.read("example.org").Body["mentions"] != true {
		t.Fatal("empty thread: no mark")
	}
	ana := e.old("ana")
	id := e.post(ana, "example.com", "hi")
	if e.want(e.one("example.com", id), 200, "").Body["mentions"] != true {
		t.Fatal("one: no mark")
	}
}
