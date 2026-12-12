package notices_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgconn"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/notices"
)

// The fixes after the ninth review (independent, adversarial): each test
// failed before its fix.

// A hidden comment removed late: its report hold runs from the removal,
// so the removal's appeal window never outlives its evidence.
func TestARemovalRestartsItsReportHold(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held, removed months later")
	r := e.report(ben, c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.clock.Advance(170 * day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2", "--rev", itoa(ev.Rev))
	removed := e.clock.Now()
	var at time.Time
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT at FROM report_holds WHERE kind = 'comment' AND report_id = $1`, r).Scan(&at); err != nil {
		t.Fatal(err)
	}
	if !at.Equal(removed) {
		t.Fatalf("the hold runs from %v, not the removal at %v", at, removed)
	}
	e.clock.Advance(20 * day) // 190 days after the hold, 20 after the removal
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, r) != 1 ||
		e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, r) != 1 {
		t.Fatal("the removal's evidence went while its appeal window is open")
	}
}

// A report id is the client's: once a report is purged, another
// reporter may send one with the same id. Their outcome is theirs; the
// first reporter's entry never changes.
func TestAReusedReportIDNeverReachesAnotherReportersEntry(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported, closed")
	r := e.report(ben, c)
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	if e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id) != 1 {
		t.Fatal("ben has no entry")
	}
	// The report is purged (90 days); ben's entry still names its id, so
	// no new report takes it (review 12), whoever sends it.
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	d := e.post(ana, "another comment")
	e.want(e.call("POST", "/v1/comments/"+d.String()+"/report", cy.token, map[string]any{"report_id": r, "category": 4}), 409, "id_reused")
	e.want(e.call("POST", "/v1/comments/"+d.String()+"/report", ben.token, map[string]any{"report_id": r, "category": 4}), 409, "id_reused")
	// Were one stored anyway (the database refuses it too, report_revisions' trigger: its
	// trigger off here), its close reaches its own reporter's entry only.
	e.exec(`ALTER TABLE comment_reports DISABLE TRIGGER comment_reports_id_unused`)
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, r, d, cy.id, host, ana.id, e.clock.Now())
	e.exec(`ALTER TABLE comment_reports ENABLE TRIGGER comment_reports_id_unused`)
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	if e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, cy.id) != 1 {
		t.Fatal("cy's report has no entry: the close reached ben's")
	}
	if e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2 AND rev = 1`, r, ben.id) != 1 {
		t.Fatal("ben's entry changed")
	}
}

// A session signed out while its appeal was on its way: the appeal is
// refused under the account's lock, and the person's one appeal is not
// spent.
func TestAnAppealFromASessionSignedOutMidRequestIsRefused(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.seen(ana, ev.ID, ev.Rev)
	// A day later: authenticating slides the session (last_seen_at),
	// which says the request passed its first check.
	e.clock.Advance(2 * day)
	before := e.str(`SELECT last_seen_at::text FROM sessions WHERE account_id = $1`, ana.id)
	body, send := io.Pipe()
	req, err := http.NewRequest("POST", e.base+"/v1/account/notices/"+ev.ID+"/appeal", body)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Plain-Client", "ios/412/1")
	req.Header.Set("X-Real-IP", "10.9.9.9")
	req.Header.Set("Authorization", "Bearer "+ana.token)
	done := make(chan *http.Response, 1)
	go func() {
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			done <- nil
			return
		}
		done <- res
	}()
	passed := false
	for i := 0; i < 500 && !passed; i++ {
		time.Sleep(10 * time.Millisecond)
		passed = e.str(`SELECT last_seen_at::text FROM sessions WHERE account_id = $1`, ana.id) != before
	}
	if !passed {
		t.Fatal("the request never authenticated")
	}
	// Signed out while the body is on its way.
	e.exec(`DELETE FROM sessions WHERE account_id = $1`, ana.id)
	raw, _ := json.Marshal(map[string]any{"text": "I did nothing wrong at all.", "phase": "ban", "rev": ev.Rev})
	if _, err := send.Write(raw); err != nil {
		t.Fatal(err)
	}
	_ = send.Close()
	res := <-done
	if res == nil {
		t.Fatal("no answer")
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("status %d, want 401", res.StatusCode)
	}
	if e.count(`SELECT count(*) FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != 0 {
		t.Fatal("the appeal was spent")
	}
}

// A reopening email still waiting when the account is closed again is
// never sent: the later ban replaces it.
func TestAReopeningNeverArrivesAfterANewBan(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	e.seen(ana, ev.ID, ev.Rev)
	e.mustOps("unban", "@ana", "--rev", itoa(ev.Rev))
	e.clock.Advance(time.Minute) // the reopening is held for 10 minutes
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account", "--rev", e.banRev(ana))
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	for _, m := range e.mail.Sent() {
		if m.Subject == "Your Plain account is open again" {
			t.Fatal("the reopening went after the account was closed again")
		}
	}
	if e.count(`SELECT count(*) FROM mod_outbox WHERE event_id::text = $1 AND channel = 'email' AND rev = $2 AND outcome = 'moved_on'`, ev.ID, ev.Rev+1) != 1 {
		t.Fatalf("the reopening: %s", e.str(`SELECT string_agg(channel || rev || ':' || coalesce(outcome, state), ',' ORDER BY id) FROM mod_outbox WHERE event_id::text = $1`, ev.ID))
	}
	if n := len(e.mail.Sent()); n != 2 || e.mail.Sent()[1].Subject != "Your Plain account was closed" {
		t.Fatalf("%d mails", n)
	}
}

// A comment move and its audit row commit together: a hold, a removal and
// a restore each leave exactly one ops_log row, and a repeat hold none.
func TestCommentMovesLogInTheirTransaction(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "moved three times")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2", "--rev", itoa(ev.Rev))
	ev = e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(ev.Rev), "--mistake")
	got := e.str(`SELECT string_agg(command, ',' ORDER BY at, id) FROM ops_log WHERE command LIKE 'comments %' AND note LIKE $1 || '%'`, c.String())
	if got != "comments hold,comments remove,comments restore" {
		t.Fatalf("log: %s", got)
	}
}

// The fixes after the tenth review (correctness of the ninth's).

// A report closed on its own while its comment was held stays the
// removal's evidence: the removal holds it again, from the removal.
func TestARemovalKeepsAReportClosedWhileHeld(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held, its report closed, removed late")
	r := e.report(ben, c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	ev := e.commentEvent(c)
	e.clock.Advance(170 * day)
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "2", "--rev", itoa(ev.Rev))
	removed := e.clock.Now()
	var at time.Time
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT at FROM report_holds WHERE kind = 'comment' AND report_id = $1`, r).Scan(&at); err != nil {
		t.Fatal(err)
	}
	if !at.Equal(removed) {
		t.Fatalf("the closed report's hold runs from %v, not the removal at %v", at, removed)
	}
	e.clock.Advance(20 * day)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, r) != 1 {
		t.Fatal("the removal's evidence went")
	}
}

// A hold an older build removed, repaired by the backfill 30 days later:
// the removal is dated when that build made it, so its reports are held
// from then, not from the repair.
func TestABackfilledRemovalHoldsFromItsOwnTime(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held, removed by an older build")
	r := e.report(ben, c)
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.clock.Advance(10 * day)
	removed := e.clock.Now()
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, removed, c.String())
	e.clock.Advance(30 * day)
	out := e.mustOps("notices", "backfill")
	if !strings.Contains(out, "holds that became removals 1") {
		t.Fatalf("backfill: %s", out)
	}
	var at time.Time
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT at FROM report_holds WHERE kind = 'comment' AND report_id = $1`, r).Scan(&at); err != nil {
		t.Fatal(err)
	}
	if !at.Equal(removed) {
		t.Fatalf("the hold runs from %v, not the removal at %v", at, removed)
	}
	// A removal logged a minute ahead of this clock (another machine's) is
	// still the removal's time.
	d := e.post(ana, "held, removed by an older build ahead of this clock")
	s := e.report(ben, d)
	e.mustOps("comments", "hold", d.String(), "--account", "@ana")
	ahead := e.clock.Now().Add(time.Minute)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, d)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, ahead, d.String())
	e.mustOps("notices", "backfill")
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT at FROM report_holds WHERE kind = 'comment' AND report_id = $1`, s).Scan(&at); err != nil {
		t.Fatal(err)
	}
	if !at.Equal(ahead) {
		t.Fatalf("the hold runs from %v, not the removal at %v", at, ahead)
	}
}

// A ban's send holds the account's row: a new ban under way is waited
// for, and once it commits the old reopening is cancelled, never sent.
func TestABanSendWaitsForABanUnderWay(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	e.seen(ana, ev.ID, ev.Rev)
	e.mustOps("unban", "@ana", "--rev", itoa(ev.Rev))
	e.clock.Advance(10 * time.Minute)
	// A ban under way: the account's row is taken and banned, its decision not yet written.
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	var pid int
	if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`, ana.id); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- e.app.Jobs.RunNow(context.Background(), "mod_notices") }()
	waited := false
	for i := 0; i < 500 && !waited; i++ {
		select {
		case err := <-done:
			t.Fatalf("the send went past the ban under way (err %v)", err)
		case <-time.After(10 * time.Millisecond):
		}
		waited = e.blockers(pid) > 0
	}
	if !waited {
		t.Fatal("the send never waited for the ban")
	}
	if _, err := tx.Exec(ctx, `UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `INSERT INTO mod_events (id, account_id, kind, rule, at, state, rev, toast_rev, seen_rev, changed_at)
		VALUES ($1, $2, 'ban', 3, $3, 'active', 1, 1, 0, $3)`, ids.NewV7(e.clock.Now()), ana.id, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	for _, m := range e.mail.Sent() {
		if m.Subject == "Your Plain account is open again" {
			t.Fatal("the reopening went after the account was closed again")
		}
	}
}

// The fixes after the twelfth review (independent, adversarial).

// A silent removal's reason stays on its decision alone: the log keeps
// ids, so the reason goes with the decision and the account.
func TestASilentReasonIsNotLogged(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "bulk spam")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "same text as 40 others from @ana")
	if n := e.count(`SELECT count(*) FROM ops_log WHERE note LIKE '%40 others%'`); n != 0 {
		t.Fatal("the silent reason is in the log")
	}
	if e.str(`SELECT note FROM ops_log WHERE command = 'comments remove'`) != c.String()+": silent" {
		t.Fatalf("log: %s", e.str(`SELECT note FROM ops_log WHERE command = 'comments remove'`))
	}
}

// A report purged and sent again under the same id while the operator's
// close waits: the close refuses, never closing the new report with the old
// one's revision. The close waits at the reporter's account (its first
// lock), so it reads the new row and compares: another reporter, or the
// same reporter at another time. And at the report's own row lock, where
// the old row is gone.
func TestACloseRefusesAReportReplacedUnderIt(t *testing.T) {
	cases := []struct {
		name   string
		lockAt string // what the replacing transaction holds while the close waits
		again  string // who sends the report again
	}{
		{"another reporter", "account", "cy"},
		{"the same reporter later", "account", "ben"},
		{"gone at its row", "report", "cy"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := newEnv(t)
			ctx := context.Background()
			ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
			x := ids.NewV7(e.clock.Now())
			insert := func(q interface {
				Exec(context.Context, string, ...any) (pgconn.CommandTag, error)
			}, reporter *user, at time.Time) {
				if _, err := q.Exec(ctx, `INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
					VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, reporter.id, x, reporter.device, ids.NewV4(), ana.id, at); err != nil {
					t.Fatal(err)
				}
			}
			first := e.clock.Now()
			insert(e.app.Pool, ben, first)
			read := e.mrev(x)
			tx, err := e.app.Pool.Begin(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer tx.Rollback(ctx)
			var pid int
			if err := tx.QueryRow(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
				t.Fatal(err)
			}
			lock := `SELECT 1 FROM accounts WHERE id = $1 FOR UPDATE`
			arg := any(ben.id)
			if tc.lockAt == "report" {
				lock, arg = `SELECT 1 FROM reports WHERE report_id = $1 FOR UPDATE`, x
			}
			if _, err := tx.Exec(ctx, lock, arg); err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() {
				_, err := e.ops("reports", "close", x.String(), "--outcome", "no_action", "--rev", itoa(read))
				done <- err
			}()
			waited := false
			for i := 0; i < 500 && !waited; i++ {
				select {
				case err := <-done:
					t.Fatalf("the close went past the lock (err %v)", err)
				case <-time.After(10 * time.Millisecond):
				}
				waited = e.blockers(pid) > 0
			}
			if !waited {
				t.Fatal("the close never waited")
			}
			if _, err := tx.Exec(ctx, `DELETE FROM reports WHERE report_id = $1`, x); err != nil {
				t.Fatal(err)
			}
			again := cy
			if tc.again == "ben" {
				again = ben
			}
			insert(tx, again, first.Add(time.Minute))
			if err := tx.Commit(ctx); err != nil {
				t.Fatal(err)
			}
			// The identity check refuses, before the revision (another
			// report's, from the one sequence) is even compared.
			want := "changed since you read it"
			if tc.lockAt == "report" {
				want = "is gone"
			}
			if err := <-done; err == nil || !strings.Contains(err.Error(), want) {
				t.Fatalf("the close: %v", err)
			}
			if e.str(`SELECT state FROM reports WHERE report_id = $1`, x) != "open" {
				t.Fatal("the new report was closed with the old one's revision")
			}
		})
	}
}

// The fixes after the fourteenth review (independent, adversarial).

// A ban rests on the report the command checked: purged since, or purged
// and sent again under its id, the ban is refused and nothing is written,
// the deletion-list object included.
func TestABanRefusesEvidenceGoneOrReplaced(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	c := e.post(ana, "reported")
	r := e.report(ben, c)
	read := auth.Evidence{ID: r, Reporter: ben.id}
	if err := e.app.Pool.QueryRow(ctx, `SELECT created_at FROM comment_reports WHERE id = $1`, r).Scan(&read.Received); err != nil {
		t.Fatal(err)
	}
	// Sent again under its id by cy after a purge.
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	e.clock.Advance(time.Minute)
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, r, c, cy.id, host, ana.id, e.clock.Now())
	before := e.snapshot()
	if _, err := e.app.Auth.Ban(ctx, ana.id, 2, &read, nil, nil, "comments", "owner", nil, nil, nil, nil); err == nil || !strings.Contains(err.Error(), "gone or changed") {
		t.Fatalf("a replaced report: %v", err)
	}
	if e.snapshot() != before {
		t.Fatal("a refused ban changed something")
	}
	// Purged, nothing in its place.
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	before = e.snapshot()
	if _, err := e.app.Auth.Ban(ctx, ana.id, 2, &read, nil, nil, "comments", "owner", nil, nil, nil, nil); err == nil || !strings.Contains(err.Error(), "gone or changed") {
		t.Fatalf("a purged report: %v", err)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, ana.id) != 0 {
		t.Fatal("a refused ban changed something")
	}
	if _, err := e.bucket.Get(ctx, "banned/"+ana.id.String()+".json"); err == nil {
		t.Fatal("a refused ban wrote its object")
	}
}

// A previous build, during a deploy, lifts a ban and bans again under
// another rule without touching decisions. The old decision is neither
// answered nor sent; the backfill ends it as reversed and gives the ban
// now its own decision.
func TestABanThePreviousBuildBannedAgainIsRepaired(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "2", "--reason", "account")
	old := e.str(`SELECT id::text FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, ana.id)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id)
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, ana.id, e.clock.Now())
	e.refused("changed since this decision", "appeals", "uphold", old, "--account", "@ana", "--rev", "1", "--answer", "kept")
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "ban events added 1") || !strings.Contains(out, "events reversed 1") {
		t.Fatalf("backfill: %s", out)
	}
	if e.str(`SELECT state FROM mod_events WHERE id = $1`, old) != "reversed" {
		t.Fatal("the old decision still stands")
	}
	if e.count(`SELECT count(*) FROM mod_events e JOIN accounts a ON a.id = e.account_id
		WHERE e.account_id = $1 AND e.kind = 'ban' AND e.state = 'active' AND e.rule = 3 AND e.at = a.banned_at`, ana.id) != 1 {
		t.Fatal("the ban now has no decision of its own")
	}
	// Nothing left to repair.
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "ban events added 0") || !strings.Contains(out, "events reversed 0") {
		t.Fatalf("a second backfill repaired again: %s", out)
	}
}

// A report a previous build closed during the deploy gets its reporter's
// entry: from the backfill, and from a repeat of the same close.
func TestAReportThePreviousBuildClosedGetsItsEntry(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	e.exec(`UPDATE schema_migrations SET applied_at = $1 WHERE name = 'mod_notices'`, e.clock.Now())
	e.clock.Advance(time.Minute)
	entries := func(r ids.ID) int {
		return e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id)
	}
	c := e.post(ana, "x")
	r := e.report(ben, c)
	e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE id = $1`, r, e.clock.Now())
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 1") || entries(r) != 1 {
		t.Fatalf("backfill: %s", out)
	}
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 0") || entries(r) != 1 {
		t.Fatalf("second backfill: %s", out)
	}
	// Seen, then gone with retention 90 days on, its report still held:
	// never written again.
	e.clock.Advance(91 * day)
	e.exec(`DELETE FROM mod_events WHERE kind = 'report' AND report_id = $1`, r)
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 0") || entries(r) != 0 {
		t.Fatalf("backfill after retention: %s", out)
	}
	d := e.post(ana, "y")
	r2 := e.report(ben, d)
	e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE id = $1`, r2, e.clock.Now())
	if out := e.mustOps("reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r2))); !strings.Contains(out, "already") || entries(r2) != 1 {
		t.Fatalf("repeat close: %s (entries %d)", out, entries(r2))
	}
}

// A report this build closed (the reporter's entry says no action) that a
// previous build then closed again as removed: the backfill corrects the
// entry, once.
func TestABackfillCorrectsAnOutcomeThePreviousBuildChanged(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	e.exec(`UPDATE schema_migrations SET applied_at = $1 WHERE name = 'mod_notices'`, e.clock.Now())
	e.clock.Advance(time.Minute)
	outcome := func(r ids.ID) string {
		return e.str(`SELECT coalesce(outcome, '') FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id)
	}
	c := e.post(ana, "x")
	r := e.report(ben, c)
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	if got := outcome(r); got != "no_action" {
		t.Fatalf("entry after the close: %q", got)
	}
	// The previous build closes it again, as removed, and writes no entry.
	e.exec(`UPDATE comment_reports SET outcome = 'removed', closed_at = $2 WHERE id = $1`, r, e.clock.Now())
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 1") || outcome(r) != "acted" {
		t.Fatalf("backfill: %s (entry %q)", out, outcome(r))
	}
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 0") || outcome(r) != "acted" {
		t.Fatalf("second backfill: %s", out)
	}
}

// A push one device took and another could not: the retry goes to the
// one that could not, never again to the one that took it.
func TestAPushRetriesOnlyTheDeviceThatMissedIt(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	other := ids.NewV4()
	otherToken := fmt.Sprintf("%064x", other[:])
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment)
		VALUES ($1, $2, '\x02', 1, $3, 'production')`, other, ana.id, otherToken)
	down := true
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		if n.Token == otherToken && down {
			return apns.Result{Status: 503, Reason: "ServiceUnavailable"}, nil
		}
		return apns.Result{Status: 200}, nil
	})
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if e.str(`SELECT state || ' ' || outcome FROM mod_outbox WHERE event_id::text = $1 AND channel = 'push'`, ev.ID) != "pending retry:apns" {
		t.Fatal("a device that missed the push was not tried again")
	}
	down = false
	e.clock.Advance(2 * time.Minute)
	e.runJob("mod_notices")
	if e.str(`SELECT state FROM mod_outbox WHERE event_id::text = $1 AND channel = 'push'`, ev.ID) != "sent" {
		t.Fatal("the retry did not finish the row")
	}
	sends := map[string]int{}
	for _, s := range e.push.Sent() {
		sends[s.N.Token]++
	}
	if sends[otherToken] != 2 || sends[fmt.Sprintf("%064x", ana.device[:])] != 1 {
		t.Fatalf("sends by device: %v", sends)
	}
}

// A restore from a snapshot taken during ban A, while the bucket holds a
// later ban B of the account (lifted and banned again after the snapshot,
// same rule): B stands with its own time, A's decision ends as reversed
// and B gets its own, so an appeal of A never touches B. A later unban
// with A's revision is refused before that repair.
func TestARestoreKeepsTheBanTheBucketHolds(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	a := e.banEvent(ana)
	key := "banned/" + ana.id.String() + ".json"
	raw, err := e.bucket.Get(ctx, key)
	if err != nil {
		t.Fatal(err)
	}
	var obj auth.BannedObject
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatal(err)
	}
	obj.At += (2 * time.Hour).Milliseconds()
	raw, _ = json.Marshal(obj)
	if err := e.bucket.Put(ctx, key, raw); err != nil {
		t.Fatal(err)
	}
	list, err := e.app.Auth.ReadDeletionList(ctx)
	if err != nil {
		t.Fatal(err)
	}
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.app.Auth.RestoreIdentities(ctx, tx, list, e.clock.Now()); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if e.str(`SELECT state FROM mod_events WHERE id::text = $1`, a.ID) != "reversed" {
		t.Fatal("ban A's decision still stands")
	}
	if e.count(`SELECT count(*) FROM mod_events e JOIN accounts x ON x.id = e.account_id
		WHERE e.account_id = $1 AND e.kind = 'ban' AND e.state = 'active' AND e.at = x.banned_at`, ana.id) != 1 ||
		e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND (extract(epoch FROM banned_at) * 1000)::bigint = $2`, ana.id, obj.At) != 1 {
		t.Fatal("ban B has no decision of its own, or not its own time")
	}
}

// A previous build's unban and ban (a replacement) before the backfill: a
// delayed unban with the old decision's revision is refused, never lifting
// the ban that replaced it.
func TestAnUnbanOfAReplacedBanIsRefused(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "2", "--reason", "account")
	old := e.banEvent(ana)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 2 WHERE id = $1`, ana.id, e.clock.Now())
	e.refused("changed since this decision", "unban", "@ana", "--rev", itoa(old.Rev))
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, ana.id) != 1 {
		t.Fatal("the replacement ban was lifted")
	}
}

// A push some devices took counts toward the day's two from its first
// delivery, while it still retries the others; and whatever ends it later
// (moved on, a worker that was down past a day) leaves it sent, partial.
func TestAPartialPushCountsAndStaysSent(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	other := ids.NewV4()
	otherToken := fmt.Sprintf("%064x", other[:])
	e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in, push_token, push_environment)
		VALUES ($1, $2, '\x02', 1, $3, 'production')`, other, ana.id, otherToken)
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		if n.Token == otherToken {
			return apns.Result{Status: 503, Reason: "ServiceUnavailable"}, nil
		}
		return apns.Result{Status: 200}, nil
	})
	push := func(ev string) string {
		return e.str(`SELECT state || ' ' || coalesce(outcome, '-') FROM mod_outbox WHERE event_id::text = $1 AND channel = 'push' ORDER BY rev DESC LIMIT 1`, ev)
	}
	// Three shown removals reversed: three pushes owed, each taken by one
	// device only.
	c1, c2, c3 := e.post(ana, "one"), e.post(ana, "two"), e.post(ana, "three")
	for _, c := range []ids.ID{c1, c2, c3} {
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
		e.seen(ana, e.commentEvent(c).ID, 1)
		e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	}
	e.clock.Advance(11 * time.Minute)
	e.runJob("mod_notices")
	got := []string{push(e.commentEvent(c1).ID), push(e.commentEvent(c2).ID), push(e.commentEvent(c3).ID)}
	if e.count(`SELECT count(*) FROM mod_outbox WHERE channel = 'push' AND first_pushed_at IS NOT NULL`) != 2 ||
		e.count(`SELECT count(*) FROM mod_outbox WHERE channel = 'push' AND outcome = 'day_limit'`) != 1 {
		t.Fatalf("a third push went while two were still retrying: %v", got)
	}
	// The worker down for two days: the partial rows end sent.
	e.clock.Advance(48 * time.Hour)
	e.runJob("mod_notices")
	if n := e.count(`SELECT count(*) FROM mod_outbox WHERE channel = 'push' AND state = 'sent' AND outcome = 'partial'`); n != 2 {
		t.Fatalf("partial rows after an outage: %d sent", n)
	}
}

// A push one device took, still retrying another, when its decision closes
// (the author deletes the comment): it ends sent, partial, not cancelled.
func TestAPartialPushEndsSentWhenItsDecisionCloses(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "held, then deleted")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.exec(`INSERT INTO mod_outbox (event_id, account_id, rev, channel, not_before, created_at, pushed_to, first_pushed_at)
		VALUES ($1::uuid, $2, 1, 'push', $3, $3, ARRAY[$4]::uuid[], $3)`, ev.ID, ana.id, e.clock.Now(), ana.device)
	e.want(e.call("DELETE", "/v1/comments/"+c.String(), ana.token, nil), 204, "")
	if got := e.str(`SELECT state || ' ' || outcome FROM mod_outbox WHERE event_id::text = $1`, ev.ID); got != "sent partial" {
		t.Fatalf("a delivered push after its decision closed: %s", got)
	}
}

// A command read before a retraction is refused after it: the retraction
// moves the decision's revision, for a comment and for a ban.
func TestACommandReadBeforeARetractionIsRefused(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "held by a slip")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1", "--mistake")
	if ev := e.commentEvent(c); ev.State != "retracted" || ev.Rev != 2 {
		t.Fatalf("retraction: %+v", ev)
	}
	e.refused("revision 2, not 1", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", "1")
	e.refused("revision 2, not 1", "comments", "hold", c.String(), "--account", "@ana", "--rev", "1")
	e.mustOps("ban", "@ben", "--rule", "6", "--reason", "account")
	e.mustOps("unban", "@ben", "--rev", "1", "--mistake")
	if ev := e.banEvent(ben); ev.State != "retracted" || ev.Rev != 2 {
		t.Fatalf("ban retraction: %+v", ev)
	}
	e.refused("revision 2, not 1", "ban", "@ben", "--rule", "6", "--reason", "account", "--rev", "1")
}

// A reporter's entry goes 90 days after its report arrived, seen or not:
// never longer than the report it tells of.
func TestAReportersEntryGoesWithItsReportsTime(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported")
	r := e.report(ben, c)
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	entry := `SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`
	if e.count(entry, r, ben.id) != 1 {
		t.Fatal("no entry")
	}
	received := e.clock.Now()
	e.exec(`UPDATE mod_events SET at = $3 WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id, received)
	e.clock.Set(received.Add(90*day - time.Second))
	e.runJob("expire_mod_events")
	if e.count(entry, r, ben.id) != 1 {
		t.Fatal("the entry went before 90 days")
	}
	// At exactly 90 days the entry goes, as no entry is written then.
	e.clock.Set(received.Add(90 * day))
	e.runJob("expire_mod_events")
	if e.count(entry, r, ben.id) != 0 {
		t.Fatal("an unseen reporter's entry outlived 90 days")
	}
	// A report held past 90 days and closed late, by the command and by a
	// previous build (the backfill): no entry, now or after the job.
	d := e.post(ana, "reported, held")
	r2 := e.report(ben, d)
	e.clock.Advance(91 * day)
	e.mustOps("reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r2)))
	if e.count(entry, r2, ben.id) != 0 {
		t.Fatal("a late close wrote an entry")
	}
	// Months on: the sessions were in use meanwhile (one unused for 90 days ends).
	e.exec(`UPDATE sessions SET last_seen_at = $1, expires_at = $1::timestamptz + interval '90 days'`, e.clock.Now())
	d3 := e.post(ana, "reported, closed by the previous build")
	r3 := e.report(ben, d3)
	e.clock.Advance(91 * day)
	e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE id = $1`, r3, e.clock.Now())
	e.exec(`UPDATE schema_migrations SET applied_at = $1 WHERE name = 'mod_notices'`, e.clock.Now().Add(-time.Hour))
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "reporters' entries added or corrected 0") {
		t.Fatalf("backfill wrote an old report's entry: %s", out)
	}
	e.runJob("expire_mod_events")
	if e.count(entry, r2, ben.id) != 0 || e.count(entry, r3, ben.id) != 0 {
		t.Fatal("a report older than 90 days got an entry")
	}
}

// Two phones of one account acknowledge the same revision: only the one
// whose acknowledgment counted it gets the entry back claimed, and keeps
// it claimed on later reads; the other never does.
func TestOnlyThePhoneThatCountedItClaimsTheToast(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	other := e.session(ana)
	c := e.post(ana, "removed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	ack := func(token string) map[string]any {
		r := e.call("POST", "/v1/account/notices/seen", token, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 1}}})
		e.want(r, 200, "")
		return r.list("notices")[0]
	}
	first, second := ack(ana.token), ack(other)
	if first["claimed"] != true || second["claimed"] != false || second["seen"] != true {
		t.Fatalf("claims: %v %v", first, second)
	}
	for token, want := range map[string]bool{ana.token: true, other: false} {
		got := e.call("GET", "/v1/account/notices/"+ev.ID, token, nil)
		e.want(got, 200, "")
		if got.obj("notice")["claimed"] != want {
			t.Fatalf("read again: %v, want claimed %v", got.obj("notice"), want)
		}
	}
	// A newer revision is claimed by whichever phone counts it first.
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	r := e.call("POST", "/v1/account/notices/seen", other, map[string]any{"seen": []any{map[string]any{"id": ev.ID, "rev": 2}}})
	e.want(r, 200, "")
	if r.list("notices")[0]["claimed"] != true {
		t.Fatal("the second phone did not claim the newer revision")
	}
}

// A ban a previous build made during the deploy on a report the purge is
// due to take: the purge job repairs the decisions first, so the report
// the ban rests on is held, never purged before its hold exists.
func TestThePurgeHoldsAPreviousBuildsBanReportFirst(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported long ago")
	r := e.report(ben, c)
	e.clock.Advance(91 * day)
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 3, $2, $3)`, ana.id, r, e.clock.Now())
	e.runJob("expire_reports")
	if e.count(`SELECT count(*) FROM comment_reports WHERE id = $1`, r) != 1 || e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, r) != 1 {
		t.Fatal("the purge took the report a previous build's ban rests on")
	}
	if ev := e.banEvent(ana); ev.State != "active" {
		t.Fatalf("no decision for the ban: %+v", ev)
	}
}

// Every appeal call answers with the entry: a refusal (a stale revision)
// counts as a read, so it cannot be repeated without bound.
func TestRefusedAppealsCountAsReads(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.clock.Set(time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC))
	for i := 0; i < 120; i++ {
		e.want(e.appeal(ana, ev.ID, "hidden", 1, "Not the decision I read."), 409, "changed")
	}
	e.want(e.appeal(ana, ev.ID, "removed", 1, "Now the decision I read."), 429, "rate_limited")
}

// A push leaves only after told_at is committed: had the send's own
// transaction been lost after it, --mistake still never retracts silently.
// A row a day old is never tried, whatever its retries' times.
func TestToldIsCommittedBeforeAnythingLeaves(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	var told []string
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		told = append(told, e.str(`SELECT told_at::text FROM mod_events WHERE id::text = $1`, ev.ID))
		return apns.Result{Status: 200}, nil
	})
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(told) != 1 || told[0] == "<null>" {
		t.Fatalf("told_at as the push left: %v", told)
	}
	// A retry pushed past the day (a long outage): finished, never sent.
	e.mustOps("unban", "@ana", "--note", "x", "--rev", e.banRev(ana))
	e.exec(`UPDATE mod_outbox SET tries = 3, not_before = $2 WHERE event_id::text = $1 AND state = 'pending'`, ev.ID, e.clock.Now().Add(25*time.Hour))
	e.clock.Advance(25 * time.Hour)
	before := len(e.push.Sent())
	e.runJob("mod_notices")
	if len(e.push.Sent()) != before || e.count(`SELECT count(*) FROM mod_outbox WHERE event_id::text = $1 AND state = 'pending'`, ev.ID) != 0 {
		t.Fatalf("a day-old row was sent or left: %s", e.outbox(ev.ID))
	}
}

// A device that gets its push token between a send's mark (which found
// nobody to tell) and its send: nothing leaves in that run; the next marks
// told_at first, then pushes.
func TestARecipientAfterTheMarkWaitsForTheNextRun(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.exec(`UPDATE devices SET in_list = false WHERE account_id = $1`, ana.id)
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ev := e.banEvent(ana)
	notices.SetBetweenSteps(e.app.Notes, func() {
		e.exec(`UPDATE devices SET in_list = true WHERE account_id = $1`, ana.id)
	})
	var told []string
	e.push.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		told = append(told, e.str(`SELECT told_at::text FROM mod_events WHERE id::text = $1`, ev.ID))
		return apns.Result{Status: 200}, nil
	})
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if len(e.push.Sent()) != 0 {
		t.Fatal("pushed before told_at was committed")
	}
	notices.SetBetweenSteps(e.app.Notes, nil)
	e.runJob("mod_notices")
	if len(told) != 1 || told[0] == "<null>" {
		t.Fatalf("told_at as the push left: %v", told)
	}
}

// Nobody to tell (no push sender, mail turned off, no mail sender): told_at
// stays unset, nothing is sent, and each row ends cancelled with why, as the
// senders themselves would say it.
func TestNobodyToTellEndsEachRowWithWhy(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	e.withEmail(ana)
	e.withEmail(ben)
	e.app.Notes.Push = nil
	e.app.Notes.Mail = mail.Off{}
	row := func(id, channel string) string {
		return e.str(`SELECT state || ':' || coalesce(outcome, '') || ':' || (done_at IS NOT NULL)::text FROM mod_outbox
			WHERE event_id::text = $1 AND channel = $2`, id, channel)
	}
	told := func(id string) string { return e.str(`SELECT told_at::text FROM mod_events WHERE id::text = $1`, id) }
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	a := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if row(a.ID, "push") != "cancelled:no_push:true" || row(a.ID, "email") != "cancelled:mail_off:true" || told(a.ID) != "<null>" {
		t.Fatalf("mail off: push %s, email %s, told %s", row(a.ID, "push"), row(a.ID, "email"), told(a.ID))
	}
	// No mail sender at all.
	e.app.Notes.Mail = nil
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	b := e.banEvent(ben)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	if row(b.ID, "push") != "cancelled:no_push:true" || row(b.ID, "email") != "cancelled:no_email:true" || told(b.ID) != "<null>" {
		t.Fatalf("no mail: push %s, email %s, told %s", row(b.ID, "push"), row(b.ID, "email"), told(b.ID))
	}
	if len(e.mail.Sent()) != 0 || len(e.push.Sent()) != 0 {
		t.Fatal("something was sent")
	}
}

// The previous build checks a new row's id only against its own tables:
// during the deploy overlap it could give an expired comment's or a purged
// report's id to a new row, which the old decision, its appeal and the
// operator's commands would then act on (review 51). The database refuses
// it with the unique violation each old handler answers as a reused id; a
// decision whose comment row is now someone else's is refused as well.
func TestAPreviousBuildNeverTakesANamedID(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	reused := func(err error, constraint string) bool {
		var pg *pgconn.PgError
		return errors.As(err, &pg) && pg.Code == "23505" && pg.ConstraintName == constraint
	}
	// An appealed removal whose thread expired.
	c := e.post(ana, "gone soon")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "This was not spam at all."), 200, "")
	e.exec(`DELETE FROM comments WHERE id = $1`, c)
	// The previous build's post, with that id, by ben.
	const insert = `INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
		VALUES ($1, $2, $3, 'not the same words', '\x00', 'visible', $4, $5, $5, $6)`
	now := e.clock.Now()
	if _, err := e.app.Pool.Exec(ctx, insert, c, host, ben.id, comments.AuthorTag(host, ben.id), now, now.Add(365*day)); !reused(err, "comments_pkey") {
		t.Fatalf("the previous build's comment with a decided id: %v", err)
	}
	// A comment report closed (cy's entry names it), then purged.
	d := e.post(ana, "reported, closed")
	r := e.report(cy, d)
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	if _, err := e.app.Pool.Exec(ctx, `INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, r, d, ben.id, host, ana.id, now); !reused(err, "comment_reports_pkey") {
		t.Fatalf("the previous build's comment report with a named id: %v", err)
	}
	// A Messages report id a keep still names.
	m := ids.NewV4()
	e.exec(`INSERT INTO report_keeps (kind, report_id, kept_until) VALUES ('message', $1, $2)`, m, now.Add(day))
	const report = `INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`
	if _, err := e.app.Pool.Exec(ctx, report, cy.id, m, cy.device, ids.NewV4(), ana.id, now); !reused(err, "reports_id") {
		t.Fatalf("the previous build's Messages report with a kept id: %v", err)
	}
	// Ids nothing names still go in, each kind under its own name: the same
	// id as a comment report is a new Messages report.
	e.exec(report, cy.id, r, cy.device, ids.NewV4(), ana.id, now)
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, m, d, ben.id, host, ana.id, now)
	e.post(ben, "a new comment")
	// Past the database (its trigger off, as on a database before report_revisions): the
	// decision on ana's comment never acts on ben's, whose insert moved the id's count.
	e.exec(`ALTER TABLE comments DISABLE TRIGGER comments_id_unused`)
	e.exec(insert, c, host, ben.id, comments.AuthorTag(host, ben.id), now, now.Add(365*day))
	e.exec(`ALTER TABLE comments ENABLE TRIGGER comments_id_unused`)
	// Removed by the previous build too, so a restore reaches the decision.
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	before := e.snapshot()
	e.refused("changed since this decision", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1")
	e.refused("changed since this decision", "appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "1")
	// The comment's own commands already check its author against --account.
	e.refused("the comment's author is not the account given", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	if e.snapshot() != before {
		t.Fatal("a refused command changed something")
	}
}
