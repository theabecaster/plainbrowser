package notices_test

import (
	"bytes"
	"context"
	"testing"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
)

// Review 91 and 92 (Codex, 2026-12-11): each test failed before its fix.

// oldBan and oldUnban are the previous build's ban and unban, as raw SQL:
// no decision.
func (e *env) oldBan(u *user) {
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, u.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, u.id, e.clock.Now())
}

func (e *env) oldUnban(u *user) {
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, u.id)
	e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, u.id, e.clock.Now())
}

// 91-1: a generation never repeats. The previous build bans and unbans an
// account (no decision), and retention forgets its ban count: the
// generation read before the ban is refused.
func TestAGenerationNeverRepeatsOnceItsCountIsForgotten(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	read := e.generation(ana)
	e.oldBan(ana)
	e.oldUnban(ana)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM (SELECT target FROM target_changes UNION ALL SELECT target FROM target_stamps) t WHERE target = 'b:' || $1::text`, ana.id) != 0 {
		t.Fatal("the ban count was not forgotten")
	}
	if g := e.generation(ana); g == read {
		t.Fatalf("the generation %s came back after the ban count was forgotten", g)
	}
	e.refused("not as you read it", "ban", "@ana", "--rule", "3", "--reason", "account", "--generation", read)
}

// 91-2: account history never pairs a state with a later generation: a ban
// that lands between its reads leaves the token it prints stale.
func TestAccountHistoryNeverCertifiesALaterBan(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.afterRead = func(step string) {
		if step == "account" {
			e.afterRead = nil
			e.oldBan(ana)
		}
	}
	h := decode(t, e.mustOps("account", "history", "@ana", "--json"))
	if h["banned"] != false {
		t.Fatalf("the state was read after the ban: %v", h["banned"])
	}
	e.refused("not as you read it", "unban", "@ana", "--generation", h["generation"].(string))
}

// 91-4: a stale generation is refused on every path, even where the
// command would change nothing in the database: an account banned already,
// or not banned.
func TestAStaleGenerationIsRefusedOnEveryPath(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	read := e.generation(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.refused("not as you read it", "ban", "@ana", "--rule", "3", "--reason", "account", "--generation", read)
	readBen := e.generation(ben)
	e.oldBan(ben)
	e.oldUnban(ben)
	e.refused("not as you read it", "unban", "@ben", "--generation", readBen)
}

// stderrProbe calls f at each write.
type stderrProbe struct{ f func() }

func (p stderrProbe) Write(b []byte) (int, error) { p.f(); return len(b), nil }

// 91-5: the note's warning is written while the appeal still waits, before
// the answer is sent: checked at the moment it is written.
func TestTheNoteWarningIsWrittenBeforeTheAnswerCommits(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "ban", ev.Rev, "I did nothing wrong here."), 200, "")
	states := []string{}
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Operator: "owner", Notices: e.mode,
		ServerEnv: "prod", Version: "test", Warn: stderrProbe{func() {
			states = append(states, e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, ev.ID))
		}}}
	if err := env.Run(context.Background(), []string{"appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev), "--note", "the messages broke rule 3."}); err != nil {
		t.Fatal(err)
	}
	if len(states) == 0 || states[0] != "waiting" {
		t.Fatalf("the warning was written with the appeal %v, want waiting", states)
	}
}

// 92-1: comments show never pairs a comment's text with a later comment's
// incarnation: a comment deleted and posted again between its reads leaves
// the token it prints naming the comment it shows.
func TestCommentsShowNeverPairsTextWithALaterIncarnation(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	template := e.post(ana, "a template row")
	e.afterRead = func(step string) {
		if step == "comment" {
			e.afterRead = nil
			e.exec(`DELETE FROM comments WHERE id = $1`, c)
			e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
				SELECT $1, host, account_id, 'different words', '\x00', 'visible', author_tag, created_at, last_reply_at, expires_at FROM comments WHERE id = $2`,
				c, template)
		}
	}
	shown := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)
	if shown["text"] != "what the operator read" {
		t.Fatalf("the text was read after the repost: %v", shown["text"])
	}
	e.refused("not the one you read", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--incarnation", shown["incarnation"].(string))
}

// 92-2: a release replayed after a new hold never lifts it: every change
// of a report's hold moves its revision, so the retry's --rev is stale.
func TestAReplayedReleaseNeverLiftsANewHold(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	m := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, ben.id, m, ben.device, ids.NewV4(), ana.id, e.clock.Now())
	e.mustOps("reports", "hold", m.String(), "on", "--reason", "lawyer", "--rev", itoa(e.mrev(m)))
	release := []string{"reports", "hold", m.String(), "off", "--reason", "done", "--rev", itoa(e.mrev(m))}
	e.mustOps(release...)
	e.mustOps("reports", "hold", m.String(), "on", "--reason", "police", "--rev", itoa(e.mrev(m)))
	e.refused("revision", release...)
	if e.count(`SELECT count(*) FROM reports WHERE hold`) != 1 {
		t.Fatal("the replayed release lifted the new hold")
	}
}
