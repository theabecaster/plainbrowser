package notices_test

import (
	"strings"
	"testing"
)

// The lead's rulings on reviews 72/73 and 70 (2026-12-11): each test failed
// before its fix.

// A hold or removal never acts on another comment than the one the
// operator read: its author deleted it and posted again under the same id
// between the read and the command. comments show gives the comment's
// incarnation; a command given a stale one is refused and changes nothing.
// Without --incarnation it still acts, with a warning on stderr.
func TestAHoldNeverActsOnACommentPostedAgain(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	read := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"]
	token, _ := read.(string)
	if token == "" {
		t.Fatalf("comments show --json gives no incarnation: %v", read)
	}
	e.exec(`DELETE FROM comments WHERE id = $1`, c) // its author deletes it...
	now := e.clock.Now()
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		SELECT $1, host, account_id, 'different words', '\x00', 'visible', author_tag, $2, $2, expires_at FROM comments WHERE id = $3`,
		c, now, e.post(ana, "a template row")) // ...and posts again under the same id
	for _, verb := range []string{"hold", "remove"} {
		args := []string{"comments", verb, c.String(), "--account", "@ana", "--incarnation", token}
		if verb == "remove" {
			args = append(args, "--rule", "6")
		}
		e.refused("not the one you read", args...)
	}
	fresh := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	if fresh == token {
		t.Fatal("the comment posted again has the same incarnation")
	}
	e.mustOps("comments", "hold", c.String(), "--account", "@ana", "--incarnation", fresh)
	if e.state(c) != "held" {
		t.Fatal("the hold with the comment's own incarnation did not act")
	}
	e.warned.Reset()
	d := e.post(ana, "held without the flag")
	if out := e.mustOps("comments", "hold", d.String(), "--account", "@ana"); strings.Contains(out, "warning") {
		t.Fatalf("the warning went to stdout: %s", out)
	}
	if !strings.Contains(e.warned.String(), "--incarnation") || e.state(d) != "held" {
		t.Fatalf("without the flag: state %s, stderr %q", e.state(d), e.warned.String())
	}
}

// ban --reason takes a code where Plain saw it first-hand (account or
// comments), never free text: ops_log keeps no words. The code is the
// decision's basis, as the notice says it.
func TestABanReasonIsACodeNotText(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.refused("no free text", "ban", "@ana", "--rule", "3", "--reason", "harassment in DMs to @ben")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "comments")
	if got := e.str(`SELECT basis FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, ana.id); got != "comments" {
		t.Fatalf("the ban's basis is %s", got)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE command = 'ban' AND note IS NOT NULL AND note NOT IN ('account', 'comments')`); n != 0 {
		t.Fatal("a ban's log row holds free text")
	}
}

// Review 89-1: two comments under one id never share an incarnation, even
// posted again in the same microsecond (a clock stepped back, or the
// previous build's insert): the database numbers every comment it inserts.
func TestARepostInTheSameMicrosecondHasItsOwnIncarnation(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	token := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	created := e.str(`SELECT created_at::text FROM comments WHERE id = $1`, c)
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		SELECT $1, host, account_id, 'different words', '\x00', 'visible', author_tag, $2::timestamptz, $2::timestamptz, expires_at FROM comments WHERE id = $3`,
		c, created, e.post(ana, "a template row")) // the same instant
	e.refused("not the one you read", "comments", "hold", c.String(), "--account", "@ana", "--incarnation", token)
}
