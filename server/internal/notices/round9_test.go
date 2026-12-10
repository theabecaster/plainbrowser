package notices_test

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgconn"

	"plainbrowser.com/server/internal/ids"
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
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", "1")
	if e.count(`SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1 AND account_id = $2`, r, ben.id) != 1 {
		t.Fatal("ben has no entry")
	}
	// The report is purged (90 days); ben's entry still names its id, so
	// no new report takes it (review 12), whoever sends it.
	e.exec(`DELETE FROM comment_reports WHERE id = $1`, r)
	d := e.post(ana, "another comment")
	e.want(e.call("POST", "/v1/comments/"+d.String()+"/report", cy.token, map[string]any{"report_id": r, "category": 4}), 409, "id_reused")
	e.want(e.call("POST", "/v1/comments/"+d.String()+"/report", ben.token, map[string]any{"report_id": r, "category": 4}), 409, "id_reused")
	// Were one sent anyway (an entry that outlived its report and an id
	// taken before it), its close reaches its own reporter's entry only.
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, $4, $5, 'x', $6)`, r, d, cy.id, host, ana.id, e.clock.Now())
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", "1")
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
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "x")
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
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "x")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	e.seen(ana, ev.ID, ev.Rev)
	e.mustOps("unban", "@ana", "--rev", itoa(ev.Rev))
	e.clock.Advance(time.Minute) // the reopening is held for 10 minutes
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "y")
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
	got := e.str(`SELECT string_agg(command, ',' ORDER BY at) FROM ops_log WHERE command LIKE 'comments %' AND note LIKE $1 || '%'`, c.String())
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
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", "1")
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
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "x")
	ev := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	e.seen(ana, ev.ID, ev.Rev)
	e.mustOps("unban", "@ana", "--rev", itoa(ev.Rev))
	e.clock.Advance(10 * time.Minute)
	// A ban under way: the account's row is taken, its decision not yet written.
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
				_, err := e.ops("reports", "close", x.String(), "--outcome", "no_action", "--rev", "1")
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
			if err := <-done; err == nil || !strings.Contains(err.Error(), "refused") {
				t.Fatalf("the close: %v", err)
			}
			if e.str(`SELECT state FROM reports WHERE report_id = $1`, x) != "open" {
				t.Fatal("the new report was closed with the old one's revision")
			}
		})
	}
}
