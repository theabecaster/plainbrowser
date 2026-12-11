package notices_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ops"
)

// One token, one owner: properties of every path that uses an op token
// (the eight writes and ops cancel), driven by one table.

// opPath is one token-using command, set up afresh: its arguments, and
// whether its effect stands now.
type opPath struct {
	name  string
	setup func() (args []string, applied func() bool)
}

// world is every row of every table, whole, and every bucket object with
// its contents: "nothing changed" means nothing.
func (e *env) world() string {
	e.t.Helper()
	ctx := context.Background()
	var b strings.Builder
	for _, table := range strings.Split(e.str(`SELECT string_agg(table_name, ',' ORDER BY table_name) FROM information_schema.tables
		WHERE table_schema = current_schema() AND table_type = 'BASE TABLE'`), ",") {
		b.WriteString(table + ":" + e.str(`SELECT coalesce(string_agg(t::text, ',' ORDER BY t::text), '') FROM `+pgx.Identifier{table}.Sanitize()+` t`) + "\n")
	}
	objs, err := e.bucket.List(ctx, "")
	if err != nil {
		e.t.Fatal(err)
	}
	sort.Slice(objs, func(i, j int) bool { return objs[i].Key < objs[j].Key })
	for _, o := range objs {
		body, err := e.bucket.Get(ctx, o.Key)
		if err != nil {
			e.t.Fatal(err)
		}
		b.WriteString(o.Key + "=" + string(body) + "\n")
	}
	return b.String()
}

// runOps runs one command on an Env of its own (safe beside another), with
// an optional AfterWrite seam; it returns stdout and the error.
func (e *env) runOps(after func(), args ...string) (string, error) {
	return e.runEnv(func(env *ops.Env) { env.AfterWrite = after }, args...)
}

// runEnv is runOps with the Env's seams set by set.
func (e *env) runEnv(set func(*ops.Env), args ...string) (string, error) {
	var out bytes.Buffer
	env := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Warn: io.Discard,
		Operator: "owner", Notices: e.mode, ServerEnv: "prod", Version: "test"}
	if set != nil {
		set(env)
	}
	err := env.Run(context.Background(), args)
	return out.String(), err
}

func withOp(args []string, token string) []string {
	return append(append([]string{}, args...), "--json", "--op", token)
}

func (e *env) paths() []opPath {
	n := 0
	fresh := func() *user {
		n++
		return e.user("p" + itoa(n))
	}
	reporter := fresh()
	appealed := func(phase string) (string, func() string) {
		a := fresh()
		c := e.post(a, "appealed")
		if phase == "hidden" {
			e.mustOps("comments", "hold", c.String(), "--account", "@"+a.handle)
		} else {
			e.mustOps("comments", "remove", c.String(), "--account", "@"+a.handle, "--rule", "6")
		}
		ev := e.commentEvent(c)
		e.seen(a, ev.ID, 1)
		e.want(e.appeal(a, ev.ID, phase, 1, "This is fine, really."), 200, "")
		return ev.ID, func() string { return "@" + a.handle }
	}
	appealState := func(id string) func() string {
		return func() string { return e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1`, id) }
	}
	return []opPath{
		{"reports close", func() ([]string, func() bool) {
			r := e.report(reporter, e.post(fresh(), "reported"))
			return []string{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))},
				func() bool { return e.str(`SELECT state FROM comment_reports WHERE id = $1`, r) == "closed" }
		}},
		{"comments hold", func() ([]string, func() bool) {
			a := fresh()
			c := e.post(a, "x")
			return []string{"comments", "hold", c.String(), "--account", "@" + a.handle}, func() bool { return e.state(c) == "held" }
		}},
		{"comments remove", func() ([]string, func() bool) {
			a := fresh()
			c := e.post(a, "x")
			return []string{"comments", "remove", c.String(), "--account", "@" + a.handle, "--rule", "6"}, func() bool { return e.state(c) == "removed" }
		}},
		{"comments restore", func() ([]string, func() bool) {
			a := fresh()
			c := e.post(a, "x")
			e.mustOps("comments", "hold", c.String(), "--account", "@"+a.handle)
			return []string{"comments", "restore", c.String(), "--account", "@" + a.handle, "--rev", e.commentRev(c)},
				func() bool { return e.state(c) == "visible" }
		}},
		{"ban", func() ([]string, func() bool) {
			a := fresh()
			return []string{"ban", "@" + a.handle, "--rule", "3", "--reason", "account"}, func() bool {
				return e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, a.id) == 1 ||
					e.bucket.Has("banned/"+a.id.String()+".json")
			}
		}},
		{"unban", func() ([]string, func() bool) {
			a := fresh()
			e.mustOps("ban", "@"+a.handle, "--rule", "3", "--reason", "account")
			return []string{"unban", "@" + a.handle, "--rev", e.banRev(a)}, func() bool {
				return e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL`, a.id) == 1 ||
					!e.bucket.Has("banned/"+a.id.String()+".json")
			}
		}},
		{"appeals uphold", func() ([]string, func() bool) {
			id, who := appealed("removed")
			return []string{"appeals", "uphold", id, "--account", who(), "--rev", "1"}, func() bool { return appealState(id)() == "upheld" }
		}},
		{"appeals reverse", func() ([]string, func() bool) {
			id, who := appealed("hidden")
			return []string{"appeals", "reverse", id, "--account", who(), "--rev", "1"}, func() bool { return appealState(id)() == "reversed" }
		}},
	}
}

// (a) A cancel taken first: the write changes nothing anywhere.
func TestOpPropertyCancelFirst(t *testing.T) {
	e := newEnv(t)
	for i, p := range e.paths() {
		args, applied := p.setup()
		token := e.tok("first" + itoa(i))
		if m := e.opsJSON("ops", "cancel", "--op", token, "--json"); m["status"] != "cancelled" {
			t.Fatalf("%s: cancel: %v", p.name, m)
		}
		before := e.world()
		m := e.opsJSON(withOp(args, token)...)
		if m["code"] != "op_used" || m["changed"] != false || e.world() != before || applied() {
			t.Fatalf("%s after a cancel: %v", p.name, m)
		}
	}
}

// (b) Two commands with one token at once, a write and another write (or
// the cancel): never do both effects stand; exactly one answers ok.
func TestOpPropertyOneTokenTwoCommands(t *testing.T) {
	e := newEnv(t)
	paths := e.paths()
	race := func(a, b []string) [2]map[string]any {
		var wg sync.WaitGroup
		start := make(chan struct{})
		outs := make([]string, 2)
		for k, args := range [][]string{a, b} {
			wg.Add(1)
			go func() {
				defer wg.Done()
				<-start
				outs[k], _ = e.runOps(nil, args...)
			}()
		}
		close(start)
		wg.Wait()
		return [2]map[string]any{decode(t, outs[0]), decode(t, outs[1])}
	}
	for i, p := range paths {
		// Against another write.
		q := paths[(i+1)%len(paths)]
		token := e.tok("race" + itoa(i))
		aArgs, aDone := p.setup()
		bArgs, bDone := q.setup()
		got := race(withOp(aArgs, token), withOp(bArgs, token))
		oks := 0
		for _, m := range got {
			if m["ok"] == true {
				oks++
			} else if m["code"] != "op_used" {
				t.Fatalf("%s with %s: %v", p.name, q.name, got)
			}
		}
		if oks != 1 || aDone() == bDone() || e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 1 {
			t.Fatalf("%s with %s on one token: %v (effects %v %v)", p.name, q.name, got, aDone(), bDone())
		}
		// Against the cancel.
		token = e.tok("cancel" + itoa(i))
		aArgs, aDone = p.setup()
		got = race(withOp(aArgs, token), []string{"ops", "cancel", "--op", token, "--json"})
		cancelled := got[1]["status"] == "cancelled"
		if got[1]["ok"] != true || cancelled == aDone() || (cancelled && got[0]["code"] != "op_used") || (!cancelled && got[0]["ok"] != true) {
			t.Fatalf("%s with ops cancel on one token: %v (effect %v)", p.name, got, aDone())
		}
	}
}

// (c) A repeat that still changes something records changed: true, in its
// own transaction: a close that writes the reporter's missing entry, a ban
// that writes its missing object again, an unban that removes a leftover.
func TestOpPropertyNoOpWithSideEffects(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	r := e.report(ben, e.post(ana, "reported"))
	e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
	entries := `SELECT count(*) FROM mod_events WHERE kind = 'report' AND report_id = $1`
	e.exec(`DELETE FROM mod_events WHERE kind = 'report' AND report_id = $1`, r)
	m := e.opsJSON("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)), "--json", "--op", e.tok("entry"))
	if m["changed"] != true || e.count(entries, r) != 1 || e.str(`SELECT changed::text FROM ops_log WHERE op_id = $1`, e.tok("entry")) != "true" {
		t.Fatalf("close writing the entry: %v", m)
	}
	m = e.opsJSON("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)), "--json", "--op", e.tok("entry2"))
	if m["changed"] != false {
		t.Fatalf("close with the entry there: %v", m)
	}
	key := "banned/" + ana.id.String() + ".json"
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	if err := e.bucket.Delete(t.Context(), key); err != nil {
		t.Fatal(err)
	}
	m = e.opsJSON("ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", e.tok("rewrite"))
	if m["changed"] != true || m["result"] != "already_banned" || !e.bucket.Has(key) || e.str(`SELECT changed::text FROM ops_log WHERE op_id = $1`, e.tok("rewrite")) != "true" {
		t.Fatalf("ban writing the object again: %v", m)
	}
	if m = e.opsJSON("ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", e.tok("rewrite2")); m["changed"] != false {
		t.Fatalf("ban with the object there: %v", m)
	}
	e.mustOps("unban", "@ana", "--rev", e.banRev(ana))
	if err := e.bucket.Put(t.Context(), key, []byte("{}")); err != nil {
		t.Fatal(err)
	}
	m = e.opsJSON("unban", "@ana", "--json", "--op", e.tok("leftover"))
	if m["changed"] != true || m["result"] != "not_banned_leftover_removed" || e.bucket.Has(key) {
		t.Fatalf("unban removing a leftover: %v", m)
	}
	if m = e.opsJSON("unban", "@ana", "--json", "--op", e.tok("leftover2")); m["changed"] != false || m["result"] != "not_banned" {
		t.Fatalf("unban with nothing left: %v", m)
	}
}

// (d) The object says what the write's transaction committed, though a
// change lands right after the commit (AfterWrite).
func TestOpPropertyFieldsFromTheTransaction(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	run := func(after func(), args ...string) map[string]any {
		t.Helper()
		out, err := e.runOps(after, args...)
		if err != nil {
			t.Fatalf("%v: %v %s", args, err, out)
		}
		return decode(t, out)
	}
	// A hold, then a removal right after.
	c := e.post(ana, "x")
	var want map[string]any
	m := run(func() {
		ev := e.commentEvent(c)
		want = map[string]any{"id": ev.ID, "rev": float64(ev.Rev), "state": ev.State}
		e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", itoa(ev.Rev))
	}, withOp([]string{"comments", "hold", c.String(), "--account", "@ana"}, e.tok("hold"))...)
	if !mapsEqual(m["decision"], want) || m["comment"].(map[string]any)["state"] != "held" {
		t.Fatalf("hold: %v, want %v", m, want)
	}
	// A report's close, then its hold (which moves its revision).
	r := e.report(ben, e.post(ana, "reported"))
	var rev int
	m = run(func() {
		rev = e.crev(r)
		e.mustOps("reports", "hold", r.String(), "on", "--reason", "kept", "--rev", itoa(rev))
	}, withOp([]string{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))}, e.tok("close"))...)
	if m["report"].(map[string]any)["rev"] != float64(rev) || e.crev(r) == rev {
		t.Fatalf("close: %v, want rev %d", m, rev)
	}
	// A ban, then a new handle and an unban.
	var gen, dec string
	m = run(func() {
		gen = decode(t, e.mustOps("account", "history", "@ben", "--json"))["generation"].(string)
		dec = e.banEvent(ben).ID
		e.exec(`UPDATE accounts SET handle = 'renamed' WHERE id = $1`, ben.id)
		e.mustOps("unban", "@renamed", "--rev", e.banRev(ben))
	}, withOp([]string{"ban", "@ben", "--rule", "3", "--reason", "account"}, e.tok("ban"))...)
	d := m["decision"].(map[string]any)
	if m["generation"] != gen || m["account"].(map[string]any)["handle"] != "ben" || d["id"] != dec || d["state"] != "active" {
		t.Fatalf("ban: %v, want generation %s decision %s", m, gen, dec)
	}
	// An appeal upheld, then its decision restored.
	c = e.post(ana, "appealed")
	e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, ev.Rev)
	e.want(e.appeal(ana, ev.ID, "removed", ev.Rev, "This is fine, really."), 200, "")
	m = run(func() {
		now := e.commentEvent(c)
		want = map[string]any{"id": now.ID, "rev": float64(now.Rev), "state": now.State, "phase": "removed"}
		e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(now.Rev))
	}, withOp([]string{"appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(ev.Rev)}, e.tok("uphold"))...)
	if !mapsEqual(m["decision"], want) || m["answer"] != "kept" || m["comment"].(map[string]any)["state"] != "removed" {
		t.Fatalf("uphold: %v, want %v", m, want)
	}
}

func mapsEqual(a any, b map[string]any) bool {
	x, _ := json.Marshal(a)
	y, _ := json.Marshal(b)
	return bytes.Equal(x, y)
}

// (e) A token is taken only within its date window: 30 days back to one
// day ahead of the server's date, both ends included.
func TestOpPropertyTokenWindow(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	day := func(d int) string {
		return e.clock.Now().UTC().AddDate(0, 0, d).Format("20060102") + "-window" + strings.Repeat("0", 10) + strings.Repeat("a", max(0, d+40)%10)
	}
	for _, d := range []int{-30, 1} {
		c := e.post(ana, "x")
		if m := e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", day(d)); m["ok"] != true {
			t.Fatalf("day %d: %v", d, m)
		}
	}
	for _, d := range []int{-31, 2} {
		c := e.post(ana, "x")
		e.opFails("invalid", "comments", "hold", c.String(), "--account", "@ana", "--json", "--op", day(d))
		if m := e.opsJSON("ops", "cancel", "--op", day(d), "--json"); m["code"] != "invalid" {
			t.Fatalf("cancel on day %d: %v", d, m)
		}
	}
	// log --op reads any token of the form.
	if l := decode(t, e.mustOps("log", "--op", day(-31), "--json")); l["status"] != "unknown" {
		t.Fatalf("log --op: %v", l)
	}
	// Near midnight the window is still whole days.
	e.clock.Set(time.Date(2026, 12, 9, 23, 59, 59, 0, time.UTC))
	c := e.post(ana, "late")
	e.clock.Set(time.Date(2026, 12, 10, 0, 0, 1, 0, time.UTC))
	if m := e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", "20261109-midnight00000000"); m["code"] != "invalid" {
		t.Fatalf("31 days back by the date: %v", m)
	}
	if m := e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", "20261110-midnight00000000"); m["ok"] != true {
		t.Fatalf("30 days back by the date: %v", m)
	}
}

// (f) A database error never reaches the caller's message: "internal",
// with a fixed text, and nothing changed.
func TestOpPropertyNoRawErrors(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	e.exec(`CREATE FUNCTION test_refuse_op() RETURNS trigger AS $$ BEGIN
		IF NEW.op_id IS NOT NULL THEN RAISE EXCEPTION 'secret-detail-42'; END IF; RETURN NEW; END $$ LANGUAGE plpgsql`)
	e.exec(`CREATE TRIGGER test_refuse_op BEFORE INSERT ON ops_log FOR EACH ROW EXECUTE FUNCTION test_refuse_op()`)
	m := e.opFails("internal", "comments", "hold", c.String(), "--account", "@ana", "--json", "--op", e.tok("raw"))
	if m["message"] != "internal error; nothing more is known" || strings.Contains(m["message"].(string), "secret") || m["changed"] != false {
		t.Fatalf("raw error: %v", m)
	}
	m = e.opFails("internal", "ops", "cancel", "--op", e.tok("raw2"), "--json")
	if strings.Contains(m["message"].(string), "secret") {
		t.Fatalf("raw error: %v", m)
	}
	e.exec(`DROP TRIGGER test_refuse_op ON ops_log`)
	e.exec(`DROP FUNCTION test_refuse_op()`)
	if e.state(c) != "visible" {
		t.Fatal("the failed hold changed the comment")
	}
	// Parse errors still answer in JSON, with the one token echoed.
	out, err := e.runOps(nil, "--json", "comments", "hold", c.String(), "--account", "@ana", "--account", "@ana", "--op", e.tok("dup"))
	if m = decode(t, out); !errors.Is(err, ops.ErrReported) || m["code"] != "invalid" || m["op"] != e.tok("dup") {
		t.Fatalf("a flag given twice: %v %v", err, m)
	}
}
