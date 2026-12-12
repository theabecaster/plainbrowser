package notices_test

import (
	"strings"
	"testing"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
)

// Review 90-1: the note's warning and the note as the person will read it
// go to stderr before the answer is sent, so the operator sees them even
// when the answer is refused; stdout stays empty on a refusal and holds
// only the answer's line on success.
func TestTheNoteWarningComesBeforeTheAnswer(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "ban", ev.Rev, "I did nothing wrong here."), 200, "")
	e.warned.Reset()
	out, err := e.ops("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev+5), "--note", "the messages broke rule 3.")
	if err == nil || out != "" {
		t.Fatalf("a stale answer: %v, stdout %q", err, out)
	}
	if w := e.warned.String(); !strings.Contains(w, "Shown to the person.") || !strings.Contains(w, "the messages broke rule 3.") {
		t.Fatalf("the refused answer showed no warning and preview first: %q", w)
	}
	e.warned.Reset()
	out = e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev), "--note", "the messages‮ broke rule 3.")
	if strings.Contains(out, "Shown to the person.") || !strings.Contains(out, "upheld") {
		t.Fatalf("stdout: %q", out)
	}
	if w := e.warned.String(); !strings.Contains(w, "Shown to the person.") || !strings.Contains(w, "the messages broke rule 3.") {
		t.Fatalf("stderr: %q", w)
	}
}

// The sweep (lead, 2026-12-11): a comments restore never acts on a comment
// posted again under the id since the operator read it. A comment the
// previous build held has no decision, so no --rev names it: restore takes
// --incarnation as hold and remove do.
func TestARestoreNeverActsOnACommentPostedAgain(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "what the operator read")
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c) // the previous build's hold
	token := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	now := e.clock.Now()
	e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, $2, $3, 'different words', '\x00', 'held', $4, $5, $5, $6)`, c, host, ana.id, comments.AuthorTag(host, ana.id), now, now.Add(365*day))
	e.refused("not the one you read", "comments", "restore", c.String(), "--account", "@ana", "--incarnation", token)
	fresh := decode(t, e.mustOps("comments", "show", c.String(), "--json"))["comment"].(map[string]any)["incarnation"].(string)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--incarnation", fresh)
	if e.state(c) != "visible" {
		t.Fatal("the restore with the comment's own incarnation did not act")
	}
}

// The sweep: reports hold never acts on another report than the one read.
// A report purged and sent again under its id (a client picks it) has a
// new revision: reports hold takes --rev, refuses a stale one, and without
// it acts and warns on stderr.
func TestAReportHoldNeverActsOnAReportSentAgain(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	m := ids.NewV7(e.clock.Now())
	insert := func(reporter *user) {
		e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
			VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, reporter.id, m, reporter.device, ids.NewV4(), ana.id, e.clock.Now())
	}
	insert(ben)
	read := e.mrev(m)
	e.exec(`DELETE FROM reports WHERE report_id = $1`, m) // purged...
	insert(cy)                                            // ...and sent again under its id
	e.refused("revision", "reports", "hold", m.String(), "on", "--reason", "lawyer", "--rev", itoa(read))
	if e.count(`SELECT count(*) FROM reports WHERE hold`) != 0 {
		t.Fatal("a stale hold set the flag")
	}
	e.mustOps("reports", "hold", m.String(), "on", "--reason", "lawyer", "--rev", itoa(e.mrev(m)))
	e.warned.Reset()
	if out := e.mustOps("reports", "hold", m.String(), "off", "--reason", "done"); strings.Contains(out, "warning") {
		t.Fatalf("the warning went to stdout: %s", out)
	}
	if !strings.Contains(e.warned.String(), "--rev") || e.count(`SELECT count(*) FROM reports WHERE hold`) != 0 {
		t.Fatalf("without --rev: stderr %q", e.warned.String())
	}
}
