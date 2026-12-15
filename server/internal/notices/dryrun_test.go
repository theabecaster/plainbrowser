package notices_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"reflect"
	"slices"
	"sort"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ops"
)

// Dry runs (docs/moderation-cli.md, "Dry runs"): a write's --dry-run runs
// its path and keeps nothing; the write gives the same effects and digest,
// and --expect-effects binds it to them.

// dry runs args with --json --dry-run.
func (e *env) dry(args []string) map[string]any {
	e.t.Helper()
	return e.opsJSON(append(slices.Clone(args), "--json", "--dry-run")...)
}

// advisory counts the advisory locks held by this test's database's
// sessions (other tests share the cluster).
func (e *env) advisory() int {
	return e.count(`SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
		WHERE l.locktype = 'advisory' AND a.datname = current_database()`)
}

// waiting counts the locks this test's database's sessions wait for.
func (e *env) waiting() int {
	return e.count(`SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
		WHERE NOT l.granted AND a.datname = current_database()`)
}

// summary is an effects object in a few words, for the cases' wants:
// "person entry alert push email" for each person, "reporter xN entry ..."
// for each group, then the reports closed, the bucket and the conditions.
func summary(t *testing.T, eff any) string {
	t.Helper()
	m, ok := eff.(map[string]any)
	if !ok {
		t.Fatalf("effects: %v", eff)
	}
	var parts []string
	yes := func(b any) string {
		if b == true {
			return "alert"
		}
		return "-"
	}
	for _, x := range m["recipients"].([]any) {
		r := x.(map[string]any)
		head := r["role"].(string)
		if r["role"] == "reporter" {
			if r["account"] != nil {
				t.Fatalf("a reporter group names an account: %v", r)
			}
			head += fmt.Sprintf(" x%v", r["count"])
		} else if r["account"] == nil || r["count"] != float64(1) {
			t.Fatalf("a person without its account: %v", r)
		}
		if r["shown"] != "now" {
			t.Fatalf("shown: %v", r)
		}
		parts = append(parts, fmt.Sprintf("%s %s %s push:%s email:%s", head, r["entry"], yes(r["app_alert"]), r["push"], r["email"]))
	}
	var cond []string
	for _, x := range m["conditional"].([]any) {
		c := x.(map[string]any)
		cond = append(cond, c["effect"].(string)+":"+c["if"].(string))
	}
	parts = append(parts, fmt.Sprintf("closed %v", m["reports_closed"]), "bucket "+m["bucket"].(string), "if "+strings.Join(cond, ","))
	return strings.Join(parts, "; ")
}

// dryThenWrite runs args as a dry run, checks that it changed nothing (the
// database, the bucket, the locks), then as the write bound to its digest,
// and checks that both say the same.
func (e *env) dryThenWrite(name string, args []string, token string) (d, m map[string]any) {
	e.t.Helper()
	before, locks := e.world(), e.advisory()
	d = e.dry(args)
	if d["ok"] != true || d["dry_run"] != true || d["op"] != nil || d["log_id"] != nil || d["command"] != m2s(args) {
		e.t.Fatalf("%s: the dry run: %v", name, d)
	}
	if after := e.world(); after != before {
		e.t.Fatalf("%s: the dry run changed something:\n%s\n---\n%s", name, before, after)
	}
	if n := e.advisory(); n != locks {
		e.t.Fatalf("%s: the dry run left %d advisory locks, %d before", name, n, locks)
	}
	m = e.opsJSON(append(withOp(args, token), "--expect-effects", d["effects_digest"].(string))...)
	if m["ok"] != true {
		e.t.Fatalf("%s: the write: %v", name, m)
	}
	if !reflect.DeepEqual(d["effects"], m["effects"]) || d["effects_digest"] != m["effects_digest"] || d["changed"] != m["changed"] ||
		d["env"] != m["env"] || !reflect.DeepEqual(d["tells"], m["tells"]) {
		e.t.Fatalf("%s: the dry run and the write differ:\n%v\n%v", name, d, m)
	}
	// The command's own members: the same names, and the same values but
	// what only the write makes (a new decision's id, a report's revision,
	// which comes from a sequence, the generation).
	var dk, mk []string
	for k := range d {
		if k != "dry_run" {
			dk = append(dk, k)
		}
	}
	for k := range m {
		if k != "log_id" {
			mk = append(mk, k)
		}
	}
	sort.Strings(dk)
	sort.Strings(mk)
	if !slices.Equal(dk, mk) {
		e.t.Fatalf("%s: members %v, the write's %v", name, dk, mk)
	}
	for _, k := range []string{"comment", "result", "rule", "report", "verb", "answer", "note", "ban"} {
		dv, mv := d[k], m[k]
		if k == "report" && d["command"] == "reports close" {
			a, b := maps.Clone(dv.(map[string]any)), maps.Clone(mv.(map[string]any))
			delete(a, "rev")
			delete(b, "rev")
			dv, mv = a, b
		}
		if !reflect.DeepEqual(dv, mv) {
			e.t.Fatalf("%s: %s: %v, the write's %v", name, k, d[k], m[k])
		}
	}
	return d, m
}

// m2s is the command a write's words name.
func m2s(args []string) string {
	if args[0] == "ban" || args[0] == "unban" {
		return args[0]
	}
	return args[0] + " " + args[1]
}

// (a) Every write and its main branches: the dry run changes nothing, and
// the write that follows it has the same effects and digest.
func TestDryRunEveryBranch(t *testing.T) {
	e := newEnv(t)
	n := 0
	var made []*user
	fresh := func() *user {
		n++
		u := e.user("d" + itoa(n))
		made = append(made, u)
		return u
	}
	at := func(u *user) string { return "@" + u.handle }
	ctx := context.Background()
	// appealed is a comment decision of phase with a waiting appeal.
	appealed := func(phase string) (*user, string) {
		a := fresh()
		c := e.post(a, "appealed")
		e.report(fresh(), c)
		if phase == "hidden" {
			e.mustOps("comments", "hold", c.String(), "--account", at(a))
		} else {
			e.mustOps("comments", "remove", c.String(), "--account", at(a), "--rule", "6")
		}
		ev := e.commentEvent(c)
		e.seen(a, ev.ID, ev.Rev)
		e.want(e.appeal(a, ev.ID, phase, ev.Rev, "This is fine, really."), 200, "")
		return a, ev.ID
	}
	bannedAppealed := func() (*user, string) {
		a := fresh()
		e.mustOps("ban", at(a), "--rule", "3", "--reason", "account")
		ev := e.banEvent(a)
		e.seen(a, ev.ID, ev.Rev)
		e.want(e.appeal(a, ev.ID, "ban", ev.Rev, "Please lift my ban now."), 200, "")
		return a, ev.ID
	}
	for i, c := range []struct {
		name, want string
		setup      func() []string
	}{
		{"close no_action", "reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			r := e.report(fresh(), e.post(fresh(), "reported"))
			return []string{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))}
		}},
		{"close banned", "reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			a := fresh()
			r := e.report(fresh(), e.post(a, "reported"))
			e.mustOps("ban", at(a), "--rule", "3", "--reason", "account")
			return []string{"reports", "close", r.String(), "--outcome", "banned", "--rev", itoa(e.crev(r))}
		}},
		{"close again", "closed 0; bucket none; if ", func() []string {
			r := e.report(fresh(), e.post(fresh(), "reported"))
			e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)))
			return []string{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))}
		}},
		{"hold", "person quiet - push:none email:none; closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			return []string{"comments", "hold", c.String(), "--account", at(a)}
		}},
		{"hold again", "closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.mustOps("comments", "hold", c.String(), "--account", at(a))
			return []string{"comments", "hold", c.String(), "--account", at(a)}
		}},
		{"remove", "person entry alert push:none email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			return []string{"comments", "remove", c.String(), "--account", at(a), "--rule", "6"}
		}},
		{"remove held", "person entry alert push:none email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			e.mustOps("comments", "hold", c.String(), "--account", at(a))
			return []string{"comments", "remove", c.String(), "--account", at(a), "--rule", "6", "--rev", e.commentRev(c)}
		}},
		{"remove silent", "person none - push:none email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			return []string{"comments", "remove", c.String(), "--account", at(a), "--rule", "6", "--silent", "--reason", "bulk spam"}
		}},
		{"restore held", "person quiet - push:none email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			e.mustOps("comments", "hold", c.String(), "--account", at(a))
			return []string{"comments", "restore", c.String(), "--account", at(a), "--rev", e.commentRev(c)}
		}},
		{"restore removed", "person entry alert push:queued email:none; closed 0; bucket none; if push:delivery", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.mustOps("comments", "remove", c.String(), "--account", at(a), "--rule", "6")
			ev := e.commentEvent(c)
			e.seen(a, ev.ID, ev.Rev)
			return []string{"comments", "restore", c.String(), "--account", at(a), "--rev", itoa(ev.Rev)}
		}},
		{"restore silent", "person none - push:none email:none; closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.report(fresh(), c)
			e.mustOps("comments", "remove", c.String(), "--account", at(a), "--rule", "6", "--silent", "--reason", "bulk spam")
			return []string{"comments", "restore", c.String(), "--account", at(a), "--rev", e.commentRev(c)}
		}},
		{"restore silent, mistake", "person none - push:none email:none; closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.mustOps("comments", "remove", c.String(), "--account", at(a), "--rule", "6", "--silent", "--reason", "bulk spam")
			return []string{"comments", "restore", c.String(), "--account", at(a), "--rev", e.commentRev(c), "--mistake"}
		}},
		{"restore retracted", "person none - push:none email:none; closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.mustOps("comments", "hold", c.String(), "--account", at(a))
			return []string{"comments", "restore", c.String(), "--account", at(a), "--rev", e.commentRev(c), "--mistake"}
		}},
		{"restore no decision", "closed 0; bucket none; if ", func() []string {
			a := fresh()
			c := e.post(a, "x")
			e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
			return []string{"comments", "restore", c.String(), "--account", at(a)}
		}},
		{"ban", "person entry alert push:queued email:queued; closed 0; bucket put; if push:delivery,email:delivery", func() []string {
			return []string{"ban", at(fresh()), "--rule", "3", "--reason", "account"}
		}},
		{"ban again", "closed 0; bucket none; if ", func() []string {
			a := fresh()
			e.mustOps("ban", at(a), "--rule", "3", "--reason", "account")
			return []string{"ban", at(a), "--rule", "3", "--reason", "account"}
		}},
		{"ban again, object lost", "closed 0; bucket put; if ", func() []string {
			a := fresh()
			e.mustOps("ban", at(a), "--rule", "3", "--reason", "account")
			if err := e.bucket.Delete(ctx, "banned/"+a.id.String()+".json"); err != nil {
				t.Fatal(err)
			}
			return []string{"ban", at(a), "--rule", "3", "--reason", "account"}
		}},
		{"unban", "person entry alert push:queued email:queued; closed 0; bucket delete; if push:delivery,email:delivery", func() []string {
			a := fresh()
			e.mustOps("ban", at(a), "--rule", "3", "--reason", "account")
			return []string{"unban", at(a), "--rev", e.banRev(a)}
		}},
		{"unban not banned", "closed 0; bucket none; if ", func() []string {
			return []string{"unban", at(fresh())}
		}},
		{"unban leftover", "closed 0; bucket delete; if ", func() []string {
			a := fresh()
			if err := e.bucket.Put(ctx, "banned/"+a.id.String()+".json", []byte(`{"v":1}`)); err != nil {
				t.Fatal(err)
			}
			return []string{"unban", at(a)}
		}},
		{"uphold ban", "person entry alert push:queued email:queued; closed 0; bucket none; if push:delivery,email:delivery", func() []string {
			a, id := bannedAppealed()
			return []string{"appeals", "uphold", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id)}
		}},
		{"uphold removal", "person entry alert push:queued email:none; closed 0; bucket none; if push:delivery", func() []string {
			a, id := appealed("removed")
			return []string{"appeals", "uphold", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id)}
		}},
		{"uphold hold", "person entry alert push:queued email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if push:delivery", func() []string {
			a, id := appealed("hidden")
			return []string{"appeals", "uphold", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id), "--rule", "6"}
		}},
		{"reverse ban", "person entry alert push:queued email:queued; closed 0; bucket delete; if push:delivery,email:delivery", func() []string {
			a, id := bannedAppealed()
			return []string{"appeals", "reverse", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id)}
		}},
		{"reverse hold", "person entry alert push:queued email:none; reporter x1 quiet - push:none email:none; closed 1; bucket none; if push:delivery", func() []string {
			a, id := appealed("hidden")
			return []string{"appeals", "reverse", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id)}
		}},
		{"reverse removal", "person entry alert push:queued email:none; closed 0; bucket none; if push:delivery", func() []string {
			a, id := appealed("removed")
			return []string{"appeals", "reverse", id, "--account", at(a), "--rev", e.str(`SELECT rev::text FROM mod_events WHERE id::text = $1`, id)}
		}},
	} {
		start := len(made)
		args := c.setup()
		users := made[start:]
		before := map[*user]map[string]listedEntry{}
		for _, u := range users {
			before[u] = e.listed(u)
		}
		d, _ := e.dryThenWrite(c.name, args, e.tok("dry"+itoa(i)+"x"))
		e.matchesNotices(c.name, d["effects"], users, before)
		if got := summary(t, d["effects"]); got != c.want {
			t.Errorf("%s: effects\n got  %s\n want %s", c.name, got, c.want)
		}
	}
}

// Reporters with the same effects are one group with their count.
func TestDryRunGroupsReporters(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	for _, h := range []string{"r1", "r2", "r3"} {
		e.report(e.user(h), c)
	}
	remove := []string{"comments", "remove", c.String(), "--account", "@ana", "--rule", "6"}
	if rev := e.commentRev(c); rev != "0" {
		remove = append(remove, "--rev", rev) // the automatic hold took it
	}
	d, _ := e.dryThenWrite("remove", remove, e.tok("group"))
	if got := summary(t, d["effects"]); got != "person entry alert push:none email:none; reporter x3 quiet - push:none email:none; closed 3; bucket none; if " {
		t.Fatalf("effects: %s", got)
	}
	bo := e.user("bo")
	dd := e.post(bo, "y")
	e.report(e.user("rx"), dd)
	for i, args := range [][]string{
		{"comments", "remove", dd.String(), "--account", "@bo", "--rule", "6"},
		{"ban", "@bo", "--rule", "3", "--reason", "account"},
	} {
		m := e.dry(args)
		if m["ok"] != true {
			t.Fatalf("%v: dry run: %v", args, m)
		}
		recs := m["effects"].(map[string]any)["recipients"].([]any)
		if len(recs) == 0 {
			t.Fatalf("%v: no recipients: %v", args, m)
		}
		for _, x := range recs {
			if r := x.(map[string]any); r["shown"] != "now" {
				t.Fatalf("%v: shown %v, want now", args, r["shown"])
			}
		}
		if !reflect.DeepEqual(m["tells"], allTells) {
			t.Fatalf("%v: tells %v, want %v", args, m["tells"], allTells)
		}
		if w := e.opsJSON(append(withOp(args, e.tok("alwayson"+itoa(i))), "--expect-effects", m["effects_digest"].(string))...); w["ok"] != true {
			t.Fatalf("%v: the write: %v", args, w)
		}
	}
}

// (b) A dry run takes the write's row locks, in a short transaction, and
// holds no advisory lock: on a row a stalled write holds, it waits; once
// it returns, no lock of it is left.
func TestDryRunLocks(t *testing.T) {
	e := newEnv(t)
	e.user("ana")
	stalled, release := make(chan struct{}), make(chan struct{})
	writeDone := make(chan error, 1)
	go func() {
		_, err := e.runEnv(func(env *ops.Env) {
			env.BeforeFence = func() {
				close(stalled)
				<-release
			}
		}, withOp([]string{"ban", "@ana", "--rule", "3", "--reason", "account"}, e.tok("stall"))...)
		writeDone <- err
	}()
	<-stalled
	// The write holds the account's row and its op's advisory lock.
	locks := e.advisory()
	if locks == 0 {
		t.Fatal("the stalled write holds no op lock")
	}
	dryDone := make(chan string, 1)
	go func() {
		out, _ := e.runEnv(nil, "ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--dry-run")
		dryDone <- out
	}()
	// The dry run waits on the write's row lock.
	deadline := time.Now().Add(10 * time.Second)
	for e.waiting() == 0 {
		if time.Now().After(deadline) {
			t.Fatal("the dry run never waited on the write's lock")
		}
		select {
		case out := <-dryDone:
			t.Fatalf("the dry run passed a row the write holds: %s", out)
		case <-time.After(20 * time.Millisecond):
		}
	}
	// It takes no op lock while it waits.
	if n := e.advisory(); n != locks {
		t.Fatalf("advisory locks while the dry run waits: %d, %d before", n, locks)
	}
	close(release)
	if err := <-writeDone; err != nil {
		t.Fatalf("the write: %v", err)
	}
	m := decode(t, <-dryDone)
	if m["ok"] != true || m["result"] != "already_banned" || m["changed"] != false {
		t.Fatalf("the dry run after the write: %v", m)
	}
	if n := e.advisory(); n != 0 {
		t.Fatalf("%d advisory locks left", n)
	}
	// A write with any token runs at once after a dry run.
	c := e.post(e.user("ben"), "x")
	e.dry([]string{"comments", "hold", c.String(), "--account", "@ben"})
	if m := e.opsJSON("comments", "hold", c.String(), "--account", "@ben", "--json", "--op", e.tok("after")); m["ok"] != true {
		t.Fatalf("a write after a dry run: %v", m)
	}
}

// (c) --expect-effects: a digest that is not the write's refuses it, before
// any change, the bucket's included; the dry run's own passes.
func TestExpectEffects(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	bogus := strings.Repeat("0", 64)
	// A comment write: nothing changes, and no row takes the token.
	c := e.post(ana, "x")
	hold := []string{"comments", "hold", c.String(), "--account", "@ana"}
	before := e.world()
	m := e.opsJSON(append(withOp(hold, e.tok("bogus1")), "--expect-effects", bogus)...)
	if m["code"] != "wrong_effects" || m["changed"] != false || m["log_id"] != nil || m["message"] != "refused: the change would not do what its dry run said (run the dry run again). Nothing changed" {
		t.Fatalf("a wrong digest: %v", m)
	}
	if e.world() != before {
		t.Fatal("a refused write changed something")
	}
	e.dryThenWrite("hold", hold, e.tok("good1"))
	// What the dry run read changed since: refused.
	d := e.post(ana, "y")
	remove := []string{"comments", "remove", d.String(), "--account", "@ana", "--rule", "6"}
	dr := e.dry(remove)
	e.report(ben, d)
	before = e.world()
	if m := e.opsJSON(append(withOp(remove, e.tok("stale")), "--expect-effects", dr["effects_digest"].(string))...); m["code"] != "wrong_effects" {
		t.Fatalf("effects changed since the dry run: %v", m)
	}
	if e.world() != before {
		t.Fatal("a refused write changed something")
	}
	// A bucket write: refused before its fence; the claim is abandoned,
	// the bucket and the account untouched.
	ban := []string{"ban", "@ana", "--rule", "3", "--reason", "account"}
	m = e.opsJSON(append(withOp(ban, e.tok("bogus2")), "--expect-effects", bogus)...)
	if m["code"] != "wrong_effects" || m["changed"] != false || e.bucket.Has("banned/"+ana.id.String()+".json") ||
		e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL`, ana.id) != 1 ||
		e.str(`SELECT command || ' ' || note || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, e.tok("bogus2")) != "ops cancel abandoned: ban null" {
		t.Fatalf("a wrong digest on a ban: %v", m)
	}
	e.dryThenWrite("ban", ban, e.tok("good2"))
	// A bad digest is invalid.
	if m := e.opsJSON(append(withOp(hold, e.tok("bad")), "--expect-effects", "abc")...); m["code"] != "invalid" {
		t.Fatalf("a malformed digest: %v", m)
	}
}

// A claim keeps the effects digest it was confirmed with: a resume of a
// pending claim must send the same --expect-effects. Another one, or none,
// is refused wrong_effects under the op's lock, before anything: a marked
// claim stays pending and this attempt leaves the bucket alone. The
// resume's own effects are not compared (its bucket step may be done).
func TestResumeBoundToConfirmedEffects(t *testing.T) {
	e := newEnv(t)
	bogus := strings.Repeat("0", 64)
	for i, w := range e.bucketWrites() {
		args, _, eff := w.setup()
		d := e.dry(args)
		digest := d["effects_digest"].(string)
		token := e.tok("confirm" + itoa(i) + "x")
		lift := e.failFinal()
		if m := e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...); m["code"] != "internal" || m["changed"] != nil {
			t.Fatalf("%s: failing after the bucket: %v", w.name, m)
		}
		lift()
		state := func() string {
			return e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') || ' ' || coalesce(op_effects, 'null')
				FROM ops_log WHERE op_id = $1`, token)
		}
		if got := state(); got != "pending true "+digest {
			t.Fatalf("%s: the claim: %s", w.name, got)
		}
		for _, extra := range [][]string{{"--expect-effects", bogus}, {}} {
			world := e.world() // reads the bucket: before the count
			calls := len(e.bucket.CallLog())
			m := e.opsJSON(append(withOp(args, token), extra...)...)
			if m["code"] != "wrong_effects" || m["changed"] != nil || m["log_id"] != e.opLogID(token) {
				t.Fatalf("%s %v: a resume with other effects: %v", w.name, extra, m)
			}
			if len(e.bucket.CallLog()) != calls || state() != "pending true "+digest || e.world() != world ||
				e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 1 {
				t.Fatalf("%s %v: the refused resume changed something (%s)", w.name, extra, state())
			}
		}
		m := e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...)
		if m["ok"] != true || m["changed"] != true || m["effects_digest"] != digest || !eff.all() || state() != "true true "+digest {
			t.Fatalf("%s: the resume with the confirmed digest: %v (%s)", w.name, m, state())
		}
	}
}

// A claim made without a digest (an older client) resumes as before,
// without one.
func TestResumeWithoutConfirmedEffects(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		args, _, eff := w.setup()
		token := e.tok("legacy" + itoa(i) + "x")
		lift := e.failFinal()
		if m := e.opsJSON(withOp(args, token)...); m["code"] != "internal" || m["changed"] != nil {
			t.Fatalf("%s: failing after the bucket: %v", w.name, m)
		}
		lift()
		if e.str(`SELECT coalesce(op_effects, 'null') FROM ops_log WHERE op_id = $1`, token) != "null" {
			t.Fatalf("%s: a claim without a digest stored one", w.name)
		}
		if m := e.opsJSON(withOp(args, token)...); m["ok"] != true || m["changed"] != true || !eff.all() {
			t.Fatalf("%s: the resume: %v", w.name, m)
		}
	}
}

// byAccountID replaces the @handle in a bucket write's args with that
// account's id, returning the new args, the account id and its handle.
func (e *env) byAccountID(args []string) (out []string, id, handle string) {
	e.t.Helper()
	out = slices.Clone(args)
	for i, a := range out {
		if h, ok := strings.CutPrefix(a, "@"); ok {
			handle = h
			id = e.str(`SELECT id::text FROM accounts WHERE handle = $1`, h)
			out[i] = id
			return out, id, handle
		}
	}
	e.t.Fatalf("no @handle in %v", args)
	return nil, "", ""
}

// A marked claim's resume recomputes its own effects and compares them with
// the confirmed digest, before its fence: what changed between the attempts
// (here the affected account's handle) refuses it, the claim pending and
// marked, no bucket call, no final row. Unchanged, it finishes.
func TestResumeRecomputesEffects(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		args, _, eff := w.setup()
		args, id, handle := e.byAccountID(args)
		digest := e.dry(args)["effects_digest"].(string)
		token := e.tok("recomp" + itoa(i) + "x")
		lift := e.failFinal()
		if m := e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...); m["code"] != "internal" || m["changed"] != nil {
			t.Fatalf("%s: failing after the bucket: %v", w.name, m)
		}
		lift()
		state := func() string {
			return e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, token)
		}
		// What changed between the attempts: the affected account's handle.
		e.exec(`UPDATE accounts SET handle = $2 WHERE id::text = $1`, id, handle+"renamed")
		world := e.world() // reads the bucket: before the count
		calls := len(e.bucket.CallLog())
		m := e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...)
		if m["code"] != "wrong_effects" || m["changed"] != nil || m["log_id"] != e.opLogID(token) {
			t.Fatalf("%s: a resume whose effects changed: %v", w.name, m)
		}
		if len(e.bucket.CallLog()) != calls || state() != "pending true" || e.world() != world ||
			e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 1 {
			t.Fatalf("%s: the refused resume changed something (%s)", w.name, state())
		}
		// As it was confirmed: it finishes.
		e.exec(`UPDATE accounts SET handle = $2 WHERE id::text = $1`, id, handle)
		m = e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...)
		if m["ok"] != true || m["effects_digest"] != digest || !eff.all() || state() != "true true" {
			t.Fatalf("%s: the resume as confirmed: %v (%s)", w.name, m, state())
		}
	}
}

// An unmarked claim (no attempt reached the bucket): a resume with a digest
// that is not the claim's is the caller's mistake, refused at once with the
// claim left as it is, so a retry with the right digest finishes. A resume
// whose own effects no longer match the confirmed digest is an ordinary
// refusal: the claim is abandoned.
func TestResumeUnmarkedWrongEffects(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		args, _, eff := w.setup()
		digest := e.dry(args)["effects_digest"].(string)
		token := e.tok("unmarked" + itoa(i) + "a")
		// The first attempt dies after its claim, before the write.
		if _, err := e.runEnv(func(env *ops.Env) {
			env.AfterClaim = func() error { return errors.New("stopped") }
			env.SkipAbandon = true
		}, append(withOp(args, token), "--expect-effects", digest)...); !errors.Is(err, ops.ErrReported) {
			t.Fatalf("%s: the first attempt: %v", w.name, err)
		}
		row := func() string {
			return e.str(`SELECT command || ' ' || coalesce(note, '') || ' ' || coalesce(changed::text, 'pending') || ' ' ||
				coalesce(op_bucket::text, 'null') || ' ' || coalesce(op_effects, 'null') || ' ' || at::text FROM ops_log WHERE op_id = $1`, token)
		}
		claim := row()
		calls := len(e.bucket.CallLog())
		m := e.opsJSON(append(withOp(args, token), "--expect-effects", strings.Repeat("0", 64))...)
		if m["code"] != "wrong_effects" || m["changed"] != nil || row() != claim || len(e.bucket.CallLog()) != calls || eff.any() {
			t.Fatalf("%s: a wrong digest on an unmarked claim: %v (%s)", w.name, m, row())
		}
		if m := e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...); m["ok"] != true || m["effects_digest"] != digest || !eff.all() {
			t.Fatalf("%s: the retry with the right digest: %v", w.name, m)
		}
		// A resume whose own effects no longer match the confirmed digest
		// (here the affected account's handle changed) abandons the claim.
		args, _, eff = w.setup()
		args, id, handle := e.byAccountID(args)
		digest = e.dry(args)["effects_digest"].(string)
		token = e.tok("unmarked" + itoa(i) + "b")
		if _, err := e.runEnv(func(env *ops.Env) {
			env.AfterClaim = func() error { return errors.New("stopped") }
			env.SkipAbandon = true
		}, append(withOp(args, token), "--expect-effects", digest)...); !errors.Is(err, ops.ErrReported) {
			t.Fatalf("%s recomputed: the first attempt: %v", w.name, err)
		}
		e.exec(`UPDATE accounts SET handle = $2 WHERE id::text = $1`, id, handle+"renamed")
		calls = len(e.bucket.CallLog())
		m = e.opsJSON(append(withOp(args, token), "--expect-effects", digest)...)
		if m["code"] != "wrong_effects" || m["changed"] != false || len(e.bucket.CallLog()) != calls || eff.any() ||
			e.str(`SELECT command || ' ' || note FROM ops_log WHERE op_id = $1`, token) != "ops cancel abandoned: "+w.name {
			t.Fatalf("%s recomputed: %v", w.name, m)
		}
	}
}

// (d) The flags: --dry-run needs --json, refuses --op and --expect-effects,
// is not for ops cancel, and not with --database; the expect flags are
// checked as for the write; a refusal is the write's, marked dry.
func TestDryRunFlags(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	hold := []string{"comments", "hold", c.String(), "--account", "@ana"}
	fails := func(code string, args ...string) map[string]any {
		t.Helper()
		before := e.world()
		m := e.opsJSON(args...)
		if m["ok"] != false || m["code"] != code || m["dry_run"] != true || m["op"] != nil || m["changed"] != false || m["log_id"] != nil {
			t.Fatalf("%v: %v, want %s", args, m, code)
		}
		if e.world() != before {
			t.Fatalf("%v changed something", args)
		}
		return m
	}
	fails("invalid", append(withOp(hold, e.tok("x")), "--dry-run")...)
	fails("invalid", append(slices.Clone(hold), "--json", "--dry-run", "--expect-effects", strings.Repeat("0", 64))...)
	fails("invalid", "ops", "cancel", "--json", "--dry-run")
	// Arguments that do not parse: still the dry run's object.
	fails("invalid", "ban", "@ana", "--json", "--dry-run", "--rule")
	fails("invalid", "ban", "@ana", "--rule", "3", "--rule", "4", "--reason", "account", "--json", "--dry-run")
	fails("invalid", "ban", "@ana", "--rule", "3", "--json", "--dry-run", "--rule", "--reason", "account")
	fails("invalid", append(slices.Clone(hold), "--json", "--dry-run", "--note-b64", "!!not-base64!!")...)
	// A used op beside --dry-run: refused, its row never looked up.
	used := e.post(ana, "used")
	e.opsJSON("comments", "hold", used.String(), "--account", "@ana", "--json", "--op", e.tok("used"))
	fails("invalid", "comments", "hold", used.String(), "--account", "@ana", "--json", "--op", e.tok("used"), "--dry-run")
	fails("invalid", "comments", "hold", used.String(), "--account", "@ana", "--json", "--dry-run", "--op", e.tok("used"), "--op", e.tok("used"))
	fails("wrong_env", append(slices.Clone(hold), "--json", "--dry-run", "--expect-env", "dev")...)
	fails("wrong_tells", append(slices.Clone(hold), "--json", "--dry-run", "--expect-tells", "app")...)
	held := e.post(ana, "held")
	e.mustOps("comments", "hold", held.String(), "--account", "@ana")
	fails("stale_rev", "comments", "restore", held.String(), "--account", "@ana", "--rev", "4", "--json", "--dry-run")
	fails("not_found", "comments", "hold", c.String(), "--account", "@nobody", "--json", "--dry-run")
	fails("refused", "comments", "restore", c.String(), "--account", "@ana", "--json", "--dry-run")
	if m := e.dry(append(slices.Clone(hold), "--expect-env", "prod", "--expect-tells", "app,push,email")); m["ok"] != true {
		t.Fatalf("matching expectations: %v", m)
	}
	// Without --json: refused, nothing runs.
	e.refused("--dry-run is only with --json", append(slices.Clone(hold), "--dry-run")...)
	e.refused("--expect-effects is only with --json --op", append(slices.Clone(hold), "--expect-effects", strings.Repeat("0", 64))...)
	// With --database (another database, read only): refused.
	var out bytes.Buffer
	before := e.world()
	ro := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Warn: io.Discard, ReadOnly: true, ServerEnv: "prod"}
	err := ro.Run(t.Context(), append(slices.Clone(hold), "--json", "--dry-run"))
	m := decode(t, out.String())
	if !errors.Is(err, ops.ErrReported) || m["code"] != "invalid" || m["dry_run"] != true || e.world() != before {
		t.Fatalf("a dry run with --database: %v %v", err, m)
	}
	// A failure before the command ran (the configuration) is marked dry too.
	var pre bytes.Buffer
	ops.PrintJSONError(t.Context(), &pre, append(withOp(hold, e.tok("pre")), "--dry-run"), errors.New("PLAIN_ENV is not set"), nil)
	if m := decode(t, pre.String()); m["dry_run"] != true || m["op"] != nil || m["changed"] != false {
		t.Fatalf("a failure before the run: %v", m)
	}
	// capabilities lists dry_run.
	caps := decode(t, e.mustOps("capabilities", "--json"))
	if !slices.Contains(caps["capabilities"].([]any), any("dry_run")) {
		t.Fatalf("capabilities: %v", caps)
	}
}

// listedEntry is one entry of a person's notices list, as the app reads it.
type listedEntry struct {
	rev   float64
	kind  string
	toast bool
}

// listed is the account's notices list (GET /v1/account/notices), by id.
func (e *env) listed(u *user) map[string]listedEntry {
	e.t.Helper()
	r := e.notices(u)
	if r.Body["next"] != nil && r.Body["next"] != "" {
		e.t.Fatalf("the list of @%s has more pages", u.handle)
	}
	out := map[string]listedEntry{}
	for _, n := range r.list("notices") {
		out[n["id"].(string)] = listedEntry{rev: n["rev"].(float64), kind: n["kind"].(string), toast: n["toast"] == true}
	}
	return out
}

// matchesNotices checks the effects a write reported against what the
// notices API shows each account after it: a person reported "none" has no
// new or changed entry; "quiet" one, with no toast; "entry" one, with its
// toast. Every other account's new or changed entries are reporters'
// "Report reviewed" entries, quiet, as many as the reporter groups count.
func (e *env) matchesNotices(name string, eff any, users []*user, before map[*user]map[string]listedEntry) {
	e.t.Helper()
	people := map[string]map[string]any{}
	reporters := 0
	for _, x := range eff.(map[string]any)["recipients"].([]any) {
		r := x.(map[string]any)
		if r["role"] == "person" {
			people[r["account"].(map[string]any)["id"].(string)] = r
			continue
		}
		if r["entry"] != "quiet" || r["app_alert"] != false {
			e.t.Fatalf("%s: a reporter group: %v", name, r)
		}
		reporters += int(r["count"].(float64))
	}
	seen := 0
	for _, u := range users {
		var changed []listedEntry
		for id, x := range e.listed(u) {
			if b, ok := before[u][id]; !ok || b.rev != x.rev {
				changed = append(changed, x)
			}
		}
		p, ok := people[u.id.String()]
		if !ok {
			for _, x := range changed {
				if x.kind != "report" || x.toast {
					e.t.Fatalf("%s: @%s was told something unreported: %+v", name, u.handle, changed)
				}
			}
			seen += len(changed)
			continue
		}
		delete(people, u.id.String())
		want := 0
		if p["entry"] != "none" {
			want = 1
		}
		if len(changed) != want || (want == 1 && (changed[0].kind == "report" || changed[0].toast != (p["app_alert"] == true) || (p["entry"] == "entry") != changed[0].toast)) {
			e.t.Fatalf("%s: @%s: reported %v, the app shows %+v", name, u.handle, p, changed)
		}
	}
	if len(people) != 0 || seen != reporters {
		e.t.Fatalf("%s: persons not checked %v; reporters' entries %d, reported %d", name, people, seen, reporters)
	}
}
