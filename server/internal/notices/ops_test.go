package notices_test

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

func decode(t *testing.T, out string) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(out), &m); err != nil || m["v"] != float64(1) {
		t.Fatalf("not a v1 JSON object: %v %s", err, out)
	}
	return m
}

// appeals list and show, account history, the repeat marker, comments
// show's event, reports summary's appeals: the shapes of
// docs/moderation-cli.md.
func TestOperatorJSON(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "some ‮text")
	r := e.report(ben, c)
	cs := decode(t, e.mustOps("comments", "show", c.String(), "--json"))
	if cs["event"] != nil || cs["author_repeat"].(map[string]any)["removals_12m"] != float64(0) {
		t.Fatalf("comments show: %v", cs)
	}
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	cs = decode(t, e.mustOps("comments", "show", c.String(), "--json"))
	pin := cs["event"].(map[string]any)
	if pin["id"] != ev.ID || pin["rev"] != float64(1) || pin["can_retract"] != true || pin["phase"] != "removed" {
		t.Fatalf("event pin: %v", pin)
	}
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "This is ‮not spam, really."), 200, "")
	e.clock.Advance(15 * 24 * time.Hour)
	list := decode(t, e.mustOps("appeals", "list", "--json"))
	a := list["appeals"].([]any)[0].(map[string]any)
	if list["routes"] != "on" || a["event_id"] != ev.ID || a["overdue"] != true || a["own_decision"] != true || a["kind"] != "comment" ||
		a["account"].(map[string]any)["handle"] != "ana" || a["comment"].(map[string]any)["host"] != host {
		t.Fatalf("appeals list: %v", list)
	}
	logged := e.count(`SELECT count(*) FROM ops_log WHERE command = 'appeals show'`)
	show := decode(t, e.mustOps("appeals", "show", ev.ID, "--json"))
	ap := show["appeal"].(map[string]any)
	if ap["text"] != `This is not spam, really.` || ap["appeal_state"] != "waiting" || ap["report_ids"].([]any)[0] != r.String() ||
		ap["comment"].(map[string]any)["can_restore"] != true || ap["can_retract"] != false || ap["decided_by"] != "owner" ||
		e.count(`SELECT count(*) FROM ops_log WHERE command = 'appeals show'`) != logged+1 {
		t.Fatalf("appeals show: %v", ap)
	}
	if show["repeat"].(map[string]any)["removals_12m"] != float64(1) || len(show["history"].([]any)) != 1 {
		t.Fatalf("history in show: %v", show)
	}
	sum := decode(t, e.mustOps("reports", "summary", "--json"))
	if s := sum["appeals"].(map[string]any); s["waiting"] != float64(1) || s["overdue"] != float64(1) || s["oldest_waiting_s"] == nil {
		t.Fatalf("summary: %v", sum["appeals"])
	}
	// The history of a person who keeps getting these.
	for i := 0; i < 2; i++ {
		d := e.post(ana, "again")
		e.mustOps("comments", "hold", d.String(), "--account", "@ana")
		e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6", "--rev", "1")
	}
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	h := decode(t, e.mustOps("account", "history", "@ana", "--json"))
	counts, c12, rep := h["counts"].(map[string]any), h["counts_12m"].(map[string]any), h["repeat"].(map[string]any)
	if counts["removals"] != float64(3) || counts["bans"] != float64(1) || counts["appeals"].(map[string]any)["waiting"] != float64(1) ||
		c12["holds"] != float64(2) || c12["removals"] != float64(3) || c12["bans"] != float64(1) || rep["bans_12m"] != float64(1) ||
		h["banned"] != true || len(h["events"].([]any)) != 4 || len(h["sanctions"].([]any)) != 1 {
		t.Fatalf("history: %v", h)
	}
	if out := e.mustOps("account", "history", "@ana"); !strings.Contains(out, "REPEAT: 2 holds, 3 removals, 1 bans in 12 months") {
		t.Fatalf("human history: %s", out)
	}
	// The previous build's log rows name no account (review 58): a hold and
	// a removal of a comment still hers, logged before the upgrade, count;
	// one of a comment gone does not.
	e.exec(`UPDATE schema_migrations SET applied_at = $1 WHERE name = 'mod_notices'`, e.clock.Now().Add(time.Hour))
	old := e.post(ana, "before the upgrade")
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments auto-hold', $2), ($1, 'comments remove', $3), ($1, 'comments remove', $4)`,
		e.clock.Now(), old.String()+": 3 reporters (accounts 7+ days old, active, not banned, not blocked by the author)", old.String(), ids.NewV4().String())
	if out := e.mustOps("account", "history", "@ana"); !strings.Contains(out, "REPEAT: 3 holds, 4 removals, 1 bans in 12 months") {
		t.Fatalf("history with the previous build's rows: %s", out)
	}
	// After Delete Account the decisions go, and the log of comment
	// decisions and appeals no longer names the account (its ids and rules
	// stay); the ban's record and log keep it.
	unnamed := e.count(`SELECT count(*) FROM ops_log WHERE account_id IS NULL AND command = 'comments remove'`)
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	h = decode(t, e.mustOps("account", "history", ana.id.String(), "--json"))
	c12 = h["counts_12m"].(map[string]any)
	if h["deleted"] != true || len(h["events"].([]any)) != 0 || c12["removals"] != float64(0) || c12["holds"] != float64(0) || c12["bans"] != float64(1) {
		t.Fatalf("after deletion: %v", h)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE account_id = $1 AND (command LIKE 'comments %' OR command LIKE 'appeals %')`, ana.id); n != 0 {
		t.Fatalf("the log still names the deleted account on %d comment or appeal rows", n)
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE account_id = $1 AND command = 'ban'`, ana.id) != 1 ||
		e.count(`SELECT count(*) FROM ops_log WHERE account_id IS NULL AND command = 'comments remove'`) != unnamed+3 {
		t.Fatal("the ban's log row or the comment rows' ids went")
	}
}

// capabilities, comments sites and free text as base64url (only --note-b64
// and --reason-b64; NUL, duplicates and both forms refused).
func TestCapabilitiesAndB64(t *testing.T) {
	e := newEnv(t)
	caps := decode(t, e.mustOps("capabilities", "--json"))
	names := []string{}
	for _, c := range caps["capabilities"].([]any) {
		names = append(names, c.(string))
	}
	if strings.Join(names, " ") != "b64 sites guards targets appeals silent mistake history report_rev report_kind target_rev incarnation generation write_json dry_run notices" || caps["env"] != "prod" ||
		caps["version"] != "test" || len(caps["tells"].([]any)) != 3 {
		t.Fatalf("capabilities: %v", caps)
	}
	reason := "owner asked; $(reboot) `x` 'q' \x1b[31m"
	e.mustOps("comments", "host", host, "slow", "--reason-b64", base64.RawURLEncoding.EncodeToString([]byte(reason)))
	if e.str(`SELECT reason FROM comment_hosts WHERE host = $1`, host) != reason {
		t.Fatal("the reason was not stored as written")
	}
	sites := decode(t, e.mustOps("comments", "sites", "--json"))
	s := sites["sites"].([]any)[0].(map[string]any)
	if s["host"] != host || s["state"] != "slow" || strings.ContainsRune(s["reason"].(string), 0x1b) {
		t.Fatalf("sites: %v", sites)
	}
	for _, args := range [][]string{
		{"comments", "host", host, "off", "--reason", "a", "--reason-b64", "Yg"},
		{"comments", "host", host, "off", "--reason-b64", "not base64!"},
		{"comments", "host", host, "off", "--reason-b64", base64.RawURLEncoding.EncodeToString([]byte{0xff})},
		{"comments", "host", host, "off", "--reason-b64", base64.RawURLEncoding.EncodeToString([]byte("a\x00b"))},
		{"comments", "host", host, "off", "--host-b64", "Yg"},
		{"comments", "host", host, "off", "--reason", "a", "--reason", "b"},
	} {
		e.refused("", args...)
	}
	// A note through base64url reaches the guard as written.
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "removed", 1, "Please look at it again."), 200, "")
	e.refused("link", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note-b64", base64.RawURLEncoding.EncodeToString([]byte("see www.x.org")))
	e.mustOps("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--note-b64", base64.RawURLEncoding.EncodeToString([]byte("It's spam; sorry.")))
	if e.str(`SELECT answer_note FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != "It's spam; sorry." {
		t.Fatal("note")
	}
}

// The backfill (migration and notices backfill): standing holds, recent
// removals and bans get their decision, unshown and without a toast; run
// twice, it adds nothing; it repairs what an older build left.
func TestBackfill(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.user("ana"), e.user("ben"), e.user("cat")
	held, removed, old := e.post(ana, "held"), e.post(ana, "removed"), e.post(ana, "removed long ago")
	// What an older build did, without decisions.
	now := e.clock.Now()
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, held)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments auto-hold', $2)`, now, held.String()+": 3 reporters")
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = ANY($1)`, []ids.ID{removed, old})
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 6, $2), ($3, 'comments remove', 2, $4)`,
		now, removed.String(), now.Add(-100*day), old.String())
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 4 WHERE id = $1`, ben.id, now)
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 4, $2)`, ben.id, now)
	// An orphan event (an old build's Delete Account) and a ban event of an
	// account an old build unbanned.
	e.mustOps("ban", "@cat", "--rule", "3", "--reason", "account")
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, cat.id)
	e.exec(`INSERT INTO mod_events (id, account_id, kind, at, state, changed_at) VALUES ($1, $2, 'ban', $3, 'active', $3)`, ids.NewV4(), ids.NewV4(), now)
	out := e.mustOps("notices", "backfill")
	if !strings.Contains(out, "ban events added 1, hidden 1, removed 1; events reversed 1") || !strings.Contains(out, "removed 1") {
		t.Fatalf("backfill: %s", out)
	}
	if ev := e.commentEvent(held); ev.Phase != "hidden" || ev.ToastRev != 0 || e.str(`SELECT auto::text FROM mod_events WHERE comment_id = $1`, held) != "true" {
		t.Fatalf("held: %+v", ev)
	}
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, old) != 0 || e.str(`SELECT rule::text FROM mod_events WHERE comment_id = $1`, removed) != "6" {
		t.Fatal("removals")
	}
	if ev := e.banEvent(ben); ev.State != "active" || ev.ToastRev != 0 || e.banEvent(cat).State != "reversed" {
		t.Fatal("bans")
	}
	before := e.rows()
	if out := e.mustOps("notices", "backfill"); !strings.HasPrefix(out, "ban events added 0, hidden 0, removed 0; events reversed 0, closed 0; events of deleted accounts removed 0") {
		t.Fatalf("second run: %s", out)
	}
	if e.rows() != before {
		t.Fatal("the second run changed something")
	}
	// A backfilled entry has its whole window when first shown, and no
	// toast.
	n := e.notices(ben).list("notices")[0]
	if n["toast"] != false || n["appeal_until"] != nil {
		t.Fatalf("backfilled ban: %v", n)
	}
}

// Retention (design §9): standing holds and bans, waiting appeals and open
// windows keep an event; otherwise 90 days after the last change, a year
// when unseen; silent ones 90 days; report holds at most 180 days; outbox
// rows 7 days.
func TestRetention(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	hold := e.post(ana, "held forever")
	e.mustOps("comments", "hold", hold.String(), "--account", "@ana")
	seen := e.post(ana, "seen removal")
	e.mustOps("comments", "remove", seen.String(), "--account", "@ana", "--rule", "6")
	sev := e.commentEvent(seen)
	e.seen(ana, sev.ID, 1)
	unseen := e.post(ana, "unseen removal")
	e.mustOps("comments", "remove", unseen.String(), "--account", "@ana", "--rule", "6")
	appealed := e.post(ana, "appealed")
	e.mustOps("comments", "remove", appealed.String(), "--account", "@ana", "--rule", "6")
	aev := e.commentEvent(appealed)
	e.seen(ana, aev.ID, 1)
	e.want(e.appeal(ana, aev.ID, "removed", 1, "Look at it once more."), 200, "")
	silent := e.post(ana, "silent")
	e.mustOps("comments", "remove", silent.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk")
	e.mustOps("ban", "@ana", "--rule", "6", "--reason", "account")
	has := func(c ids.ID) bool { return e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c) == 1 }
	e.clock.Advance(91 * day)
	e.runJob("expire_mod_events")
	// The seen removal: its window closed and it last changed over 90 days
	// ago, so it goes; the unseen one waits a year; the silent one goes.
	if has(seen) || !has(unseen) || !has(appealed) || has(silent) || !has(hold) {
		t.Fatalf("at 91 days: seen %v unseen %v appealed %v silent %v hold %v", has(seen), has(unseen), has(appealed), has(silent), has(hold))
	}
	if e.count(`SELECT count(*) FROM mod_outbox`) != 0 {
		t.Fatal("outbox rows kept")
	}
	e.clock.Advance(275 * day)
	e.runJob("expire_mod_events")
	if has(unseen) || !has(appealed) || !has(hold) || e.count(`SELECT count(*) FROM mod_events WHERE kind = 'ban'`) != 1 {
		t.Fatal("at a year: the unseen removal stays, or a standing one went")
	}
}

// Repairs answer what they end: a waiting appeal of a decision a previous
// build reversed, closed or turned into a removal; and reports are held
// from the decision's own time, never again past 180 days.
func TestBackfillRepairsAppeals(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat := e.user("ana"), e.user("ben"), e.user("cat")
	// Ana's hold, appealed; an old build removes the comment (rule 2).
	c := e.post(ana, "held then removed")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "This is fine, really."), 200, "")
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, e.clock.Now(), c.String())
	// Ben's ban, appealed; an old build lifts it.
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	bev := e.banEvent(ben)
	e.seen(ben, bev.ID, 1)
	e.want(e.appeal(ben, bev.ID, "ban", 1, "Please lift my ban now."), 200, "")
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ben.id)
	out := e.mustOps("notices", "backfill")
	if !strings.Contains(out, "events reversed 1") || !strings.Contains(out, "holds that became removals 1") {
		t.Fatalf("backfill: %s", out)
	}
	ev = e.commentEvent(c)
	if ev.Phase != "removed" || ev.Rev != 2 || ev.ToastRev != 2 || e.str(`SELECT rule::text FROM mod_events WHERE id::text = $1`, ev.ID) != "2" ||
		e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, ev.ID) != "upheld" {
		t.Fatalf("hold to removal: %+v", ev)
	}
	if e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, bev.ID) != "reversed" || e.banEvent(ben).State != "reversed" {
		t.Fatal("the lifted ban's appeal still waits")
	}
	if e.count(`SELECT count(*) FROM mod_appeals WHERE state = 'waiting'`) != 0 {
		t.Fatal("a waiting appeal on an inactive decision")
	}
	// A new ban of Cat while an old build's lifted ban left her decision
	// active: refused until the backfill decides again (the account changed
	// since that decision), then it bans, and the object matches the database.
	e.mustOps("ban", "@cat", "--rule", "3", "--reason", "account")
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, cat.id)
	_ = e.bucket.Delete(t.Context(), "banned/"+cat.id.String()+".json")
	e.refused("changed since this decision", "ban", "@cat", "--rule", "6", "--reason", "account", "--rev", e.banRev(cat))
	if e.bucket.Has("banned/" + cat.id.String() + ".json") {
		t.Fatal("a refused ban wrote its object")
	}
	e.mustOps("notices", "backfill")
	e.mustOps("ban", "@cat", "--rule", "6", "--reason", "account", "--rev", e.banRev(cat))
	if e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1 AND kind = 'ban' AND state = 'active'`, cat.id) != 1 ||
		e.count(`SELECT count(*) FROM mod_events WHERE account_id = $1 AND kind = 'ban' AND state = 'reversed'`, cat.id) != 1 {
		t.Fatal("the stale ban decision")
	}
	// Report holds of a backfilled decision count from the decision's time.
	d := e.post(ana, "old held")
	r := e.report(ben, d)
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, d)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, e.clock.Now().Add(-200*day), d.String())
	e.mustOps("notices", "backfill")
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1`, r) != 0 {
		t.Fatal("a 200-day-old decision held its report again")
	}
}

// reports close: the same outcome again changes nothing and writes no
// second log row; the reporter's entry stays at its revision.
func TestReportCloseRepeat(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "x")
	r := e.report(ben, c)
	read := itoa(e.crev(r))
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", read)
	before := e.snapshot()
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", read); !strings.Contains(out, "already") {
		t.Fatalf("repeat: %s", out)
	}
	if e.snapshot() != before || e.count(`SELECT count(*) FROM ops_log WHERE command = 'reports close no_action'`) != 1 ||
		e.count(`SELECT rev FROM mod_events WHERE report_id = $1`, r) != 1 {
		t.Fatal("a repeated close changed something")
	}
}

// Revisions outlive retention: a decision deleted by the retention job (or
// a backfill after a deploy) leaves its last revision, so a new decision on
// the same account starts past it and an old --rev never matches. status
// names a ban without its decision.
func TestRevisionsOutliveRetention(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.mustOps("unban", "@ana", "--rev", "1")
	e.exec(`DELETE FROM mod_events WHERE account_id = $1`, ana.id) // as retention does
	// No decision is left to name (review 86): a new ban takes no --rev,
	// and starts past the floor.
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	if ev := e.banEvent(ana); ev.Rev != 3 {
		t.Fatalf("a new ban after retention starts at rev %d", ev.Rev)
	}
	e.refused("revision 3, not 1", "unban", "@ana", "--rev", "1")
	// A ban an old build made: status says so; the backfill's decision
	// starts past the kept revision too, and its repair is announced.
	e.exec(`DELETE FROM mod_events WHERE account_id = $1`, ana.id)
	if out := e.mustOps("status"); !strings.Contains(out, "1 banned accounts without a ban decision") {
		t.Fatalf("status: %s", out)
	}
	e.mustOps("notices", "backfill")
	if ev := e.banEvent(ana); ev.Rev != 4 || ev.ToastRev != 0 {
		t.Fatalf("backfilled ban: %+v", ev)
	}
	if out := e.mustOps("status"); !strings.Contains(out, "every ban has its decision") {
		t.Fatalf("status: %s", out)
	}
	// An old build lifts it: the repair reverses the decision and tells the
	// person as an unban does (push and email queued).
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id)
	e.mustOps("notices", "backfill")
	ev := e.banEvent(ana)
	if ev.State != "reversed" || e.outbox(ev.ID) != "push5pending,email5pending" {
		t.Fatalf("repaired unban: %+v %s", ev, e.outbox(ev.ID))
	}
}

// The previous build's ban names its report by id alone, and a client picks
// report ids: only a report that names the banned account and came before
// the ban is kept as its evidence; one about someone else, or a later one,
// is not.
func TestBackfillKeepsOnlyTheBansOwnReport(t *testing.T) {
	e := newEnv(t)
	ana, ben, cat, dan := e.user("ana"), e.user("ben"), e.user("cat"), e.user("dan")
	c := e.post(ana, "words")
	now := e.clock.Now()
	other, later, own := ids.NewV4(), ids.NewV4(), ids.NewV4()
	msg := func(id ids.ID, about *user, at time.Time) {
		e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
			VALUES ($1, $2, $1, $3, 4, '\x00', '{}', ARRAY[$4]::uuid[], 1, $5)`, ana.id, id, ids.NewV4(), about.id, at)
	}
	// ben's ban names a report about ana's comment; cat's names one about
	// cat received after the ban; dan's names one about dan from before.
	e.exec(`INSERT INTO comment_reports (id, comment_id, reporter, category, host, author, body_copy, created_at)
		VALUES ($1, $2, $3, 4, 'example.org', $4, 'x', $5)`, other, c, dan.id, ana.id, now.Add(-time.Hour))
	msg(later, cat, now.Add(time.Hour))
	msg(own, dan, now.Add(-time.Hour))
	for id, a := range map[ids.ID]*user{other: ben, later: cat, own: dan} {
		e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 4 WHERE id = $1`, a.id, now)
		e.exec(`INSERT INTO sanctions (account_id, kind, rule, report_id, at) VALUES ($1, 'ban', 4, $2, $3)`, a.id, id, now)
	}
	e.mustOps("notices", "backfill")
	if n := e.count(`SELECT count(*) FROM report_holds WHERE report_id = ANY($1)`, []ids.ID{other, later}); n != 0 {
		t.Fatalf("%d holds on reports the bans do not rest on", n)
	}
	if e.count(`SELECT count(*) FROM report_holds WHERE report_id = $1 AND kind = 'message'`, own) != 1 {
		t.Fatal("dan's report is not held")
	}
	basis := func(a *user) string {
		return e.str(`SELECT coalesce(basis, '') FROM mod_events WHERE account_id = $1 AND kind = 'ban'`, a.id)
	}
	if basis(ben) != "" || basis(cat) != "" || basis(dan) != "messages" {
		t.Fatalf("bases: ben %q, cat %q, dan %q", basis(ben), basis(cat), basis(dan))
	}
}

// During the overlap a previous build restores a held comment and holds it
// again. The decision of the first hold no longer stands for anything: an
// answer to its appeal is refused (it would restore the new hold), and the
// backfill reverses it, as that restore would have, and gives the hold in
// force its own decision, with its own appeal, from that build's log.
func TestAPreviousBuildsRestoreAndHoldIsANewDecision(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	first := e.commentEvent(c)
	e.seen(ana, first.ID, 1)
	e.want(e.appeal(ana, first.ID, "hidden", 1, "This was a fair comment."), 200, "")
	// The previous build: restore, then hold again, each with its log row.
	// Its machine's clock is behind (the restore's logged time is before the
	// first hold's): the comment's own count of lifts says what happened.
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, e.clock.Now().Add(-3*time.Hour), c.String())
	e.clock.Advance(time.Hour)
	held := e.clock.Now()
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, held, c.String())
	e.refused("changed since this decision", "appeals", "reverse", first.ID, "--account", "@ana", "--rev", "1")
	e.refused("changed since this decision", "comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", "1")
	// A delayed restore of the first hold, plain or as a mistake, never lifts the hold in force.
	e.refused("changed since this decision", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	e.refused("changed since this decision", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1", "--mistake")
	if e.state(c) != "held" {
		t.Fatal("a refused command changed the comment")
	}
	out := e.mustOps("notices", "backfill")
	if !strings.Contains(out, "hidden 1") || !strings.Contains(out, "events reversed 1") {
		t.Fatalf("backfill: %s", out)
	}
	if got := e.str(`SELECT state || ':' || restored::text FROM mod_events WHERE id::text = $1`, first.ID); got != "reversed:false" {
		t.Fatalf("the first hold's decision: %s", got)
	}
	// Revisions count per comment: the first decision's 1 and its reversal's 2, then 3.
	var now event
	if now = e.eventOf(`comment_id = $1 AND kind = 'comment' AND state = 'active'`, c); now.ID == "" || now.ID == first.ID || now.Phase != "hidden" || now.Rev != 3 {
		t.Fatalf("the hold in force: %+v", now)
	}
	if e.count(`SELECT count(*) FROM mod_events WHERE id::text = $1 AND at = $2`, now.ID, held) != 1 {
		t.Fatal("the new decision is not dated by that build's hold")
	}
	// A second run changes nothing, and the new decision is answerable.
	if out := e.mustOps("notices", "backfill"); !strings.HasPrefix(out, "ban events added 0, hidden 0, removed 0; events reversed 0") {
		t.Fatalf("second run: %s", out)
	}
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", "3")
	// The same with a removal: this build removes, the previous build
	// restores and removes again under another rule.
	d := e.post(ana, "more words")
	e.mustOps("comments", "remove", d.String(), "--account", "@ana", "--rule", "6")
	old := e.commentEvent(d)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, d)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, e.clock.Now(), d.String())
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, d)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, e.clock.Now(), d.String())
	e.refused("changed since this decision", "comments", "restore", d.String(), "--account", "@ana", "--rev", "1")
	e.refused("changed since this decision", "comments", "unsilence", d.String(), "--account", "@ana", "--rev", "1")
	// A silent removal (rule 6) the previous build restored and removed again: a delayed
	// unsilence of it is refused for that, not for being quiet.
	q := e.post(ana, "bulk words")
	e.mustOps("comments", "remove", q.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk spam")
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, q)
	e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, e.clock.Now(), q.String())
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, q)
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, e.clock.Now(), q.String())
	e.refused("changed since this decision", "comments", "unsilence", q.String(), "--account", "@ana", "--rev", "1")
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "removed 2") || !strings.Contains(out, "events reversed 2") {
		t.Fatalf("backfill of the removals: %s", out)
	}
	if e.str(`SELECT state FROM mod_events WHERE id::text = $1`, old.ID) != "reversed" ||
		e.str(`SELECT phase || ':' || rule::text FROM mod_events WHERE comment_id = $1 AND state = 'active'`, d) != "removed:2" {
		t.Fatal("the removal in force has no decision of its own")
	}
	// The previous build restores and holds a third comment again, and its
	// thread expires before any backfill: an answer is refused until the
	// daily job's backfill takes the decision as it stands, alone (nothing
	// is left to restore), as a new revision (review 69): then an answer at
	// that revision applies, and one at the old revision is still refused.
	// The count outlives the comment while the decision names it.
	f := e.post(ana, "third words")
	e.mustOps("comments", "hold", f.String(), "--account", "@ana")
	fev := e.commentEvent(f)
	e.seen(ana, fev.ID, 1)
	e.want(e.appeal(ana, fev.ID, "hidden", 1, "This was a fair comment."), 200, "")
	e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, f)
	e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, f)
	e.exec(`DELETE FROM comments WHERE id = $1`, f)
	e.refused("changed since this decision", "appeals", "reverse", fev.ID, "--account", "@ana", "--rev", "1")
	e.runJob("expire_mod_events")
	if e.str(`SELECT n || ':' || last FROM target_changes WHERE target = 'c:' || $1::text`, f) != "4:delete" {
		t.Fatal("the count of a gone comment a decision names is not kept")
	}
	e.refused("not 1", "appeals", "reverse", fev.ID, "--account", "@ana", "--rev", "1")
	e.mustOps("appeals", "reverse", fev.ID, "--account", "@ana", "--rev", "2")
	if e.str(`SELECT state FROM mod_events WHERE id::text = $1`, fev.ID) != "reversed" {
		t.Fatal("the answer to a decision whose comment is gone did not apply")
	}
}

// A silent removal restored later still goes 90 days after the removal: its
// copied text and reason are not kept another 90 days from the restore.
func TestASilentDecisionGoesNinetyDaysAfterTheAction(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "silent")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk")
	e.clock.Advance(89 * day)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1 AND silent AND state = 'reversed'`, c) != 1 {
		t.Fatal("the restore did not reverse the silent decision")
	}
	e.clock.Advance(2 * day)
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c); n != 0 {
		t.Fatalf("%d silent decisions kept past 90 days after the removal", n)
	}
}

// This build's command waits behind a previous build's transaction that
// restored a held comment and held it again (its row lock), then sees the
// changes it counted: the first hold's decision is not taken as current.
func TestADecisionWaitingBehindARestoreSeesItsChanges(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `UPDATE comments SET state = 'visible' WHERE id = $1`, c); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := e.ops("comments", "remove", c.String(), "--account", "@ana", "--rule", "3", "--rev", "1")
		done <- err
	}()
	// The command waits on the comment's row: seen from the database, not a guess.
	for deadline := time.Now().Add(10 * time.Second); ; {
		if e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0`) > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the command never waited behind the restore")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if _, err := tx.Exec(ctx, `UPDATE comments SET state = 'held' WHERE id = $1`, c); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err == nil || !strings.Contains(err.Error(), "changed since this decision") {
		t.Fatalf("remove after the restore: %v", err)
	}
	if e.state(c) != "held" {
		t.Fatal("the refused removal changed the comment")
	}
}

// Review 59: a log row Delete Account cleared names no account, like the
// previous build's rows. It never counts for the next account that posts
// under its comment's id: only a row logged before the upgrade counts, and
// only for a comment that was there when it was logged.
func TestAClearedLogRowNeverCountsForTheNextAuthor(t *testing.T) {
	e := newEnv(t)
	e.exec(`UPDATE schema_migrations SET applied_at = $1 WHERE name = 'mod_notices'`, e.clock.Now().Add(-time.Hour))
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments hold' AND account_id IS NULL AND note = $1`, c.String()) != 1 {
		t.Fatal("the deletion did not clear the hold's log row")
	}
	repost := func(id ids.ID) {
		now := e.clock.Now()
		e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, $2, $3, 'mine now', '\x00', 'visible', '\x00000000', $4, $4, $5)`, id, host, ben.id, now, now.Add(365*day))
	}
	repost(c)
	if out := e.mustOps("account", "history", "@ben"); strings.Contains(out, "REPEAT") {
		t.Fatalf("ben counts ana's cleared hold: %s", out)
	}
	// A row from before the upgrade counts only for a comment that was there then.
	d := ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 3, $2)`, e.clock.Now().Add(-2*time.Hour), d.String())
	repost(d)
	if out := e.mustOps("account", "history", "@ben"); strings.Contains(out, "REPEAT") {
		t.Fatalf("ben counts an older removal of his comment's id: %s", out)
	}
}

// A refused appeal answer prints nothing on stdout, the note's warning
// included (docs/moderation-cli.md: failure is nothing on stdout, one line
// on stderr): a stale revision, and a hidden comment's uphold with a note.
func TestARefusedAnswerWithANotePrintsNothing(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	ban := e.banEvent(ana)
	e.seen(ana, ban.ID, ban.Rev)
	e.want(e.appeal(ana, ban.ID, "ban", ban.Rev, "I did nothing wrong here."), 200, "")
	c := e.post(e.user("ben"), "words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ben")
	hold := e.commentEvent(c)
	for _, args := range [][]string{
		{"appeals", "uphold", ban.ID, "--account", "@ana", "--rev", itoa(ban.Rev + 5), "--answer", "kept", "--note", "We looked again."},
		{"appeals", "reverse", ban.ID, "--account", "@ana", "--rev", itoa(ban.Rev + 5), "--note", "Sorry, our mistake."},
		{"appeals", "uphold", hold.ID, "--account", "@ben", "--rev", itoa(hold.Rev), "--rule", "3", "--note", "We looked again."},
	} {
		before := e.snapshot()
		out, err := e.ops(args...)
		if err == nil {
			t.Fatalf("plain-server %v went through: %s", args, out)
		}
		if out != "" {
			t.Fatalf("plain-server %v refused (%v) with stdout %q", args, err, out)
		}
		if e.snapshot() != before {
			t.Fatalf("plain-server %v changed something", args)
		}
	}
}
