package notices_test

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/ops"
)

// The bucket writes' pending claims: a failure after the bucket changed
// leaves the op pending for good, and the same command sent again with its
// token and arguments resumes it.

// bucketWrite is one bucket write set up afresh: its arguments, a run with
// other arguments, and whether its effect stands whole (database and
// bucket agree on it).
type bucketWrite struct {
	name  string
	setup func() (args, other []string, done func() bool)
}

func (e *env) bucketWrites() []bucketWrite {
	n := 0
	fresh := func() *user {
		n++
		return e.user("q" + itoa(n))
	}
	banned := func(u *user) bool {
		return e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, u.id) == 1
	}
	object := func(u *user) bool { return e.bucket.Has("banned/" + u.id.String() + ".json") }
	return []bucketWrite{
		{"ban", func() ([]string, []string, func() bool) {
			u := fresh()
			return []string{"ban", "@" + u.handle, "--rule", "3", "--reason", "account"},
				[]string{"ban", "@" + u.handle, "--rule", "4", "--reason", "account"},
				func() bool { return banned(u) && object(u) }
		}},
		{"unban", func() ([]string, []string, func() bool) {
			u := fresh()
			e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account")
			return []string{"unban", "@" + u.handle, "--rev", e.banRev(u)},
				[]string{"unban", "@" + u.handle, "--rev", e.banRev(u), "--mistake"},
				func() bool { return !banned(u) && !object(u) }
		}},
		{"appeals reverse", func() ([]string, []string, func() bool) {
			u := fresh()
			e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account")
			ev := e.banEvent(u)
			e.seen(u, ev.ID, 1)
			e.want(e.appeal(u, ev.ID, "ban", 1, "Please lift my ban now."), 200, "")
			return []string{"appeals", "reverse", ev.ID, "--account", "@" + u.handle, "--rev", "1"},
				[]string{"appeals", "reverse", ev.ID, "--account", "@" + u.handle, "--rev", "1", "--note", "Lifted."},
				func() bool { return !banned(u) && !object(u) }
		}},
	}
}

// failFinal makes every claim's final write fail (a database failure after
// the bucket changed); the returned func lifts it.
func (e *env) failFinal() func() {
	e.exec(`CREATE FUNCTION test_fail_final() RETURNS trigger AS $$ BEGIN
		IF OLD.changed IS NULL AND NEW.changed IS NOT NULL THEN RAISE EXCEPTION 'secret-final-failure'; END IF; RETURN NEW; END $$ LANGUAGE plpgsql`)
	e.exec(`CREATE TRIGGER test_fail_final BEFORE UPDATE ON ops_log FOR EACH ROW EXECUTE FUNCTION test_fail_final()`)
	return func() {
		e.exec(`DROP TRIGGER test_fail_final ON ops_log`)
		e.exec(`DROP FUNCTION test_fail_final()`)
	}
}

func TestOpPendingResumes(t *testing.T) {
	e := newEnv(t)
	killLock := func(env *ops.Env) {
		// The lock's connection dies mid-write (as with the process).
		env.AfterClaim = func() {
			if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
				SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
				t.Errorf("the lock's connection: %d killed", n)
			}
		}
	}
	for i, w := range e.bucketWrites() {
		for _, death := range []bool{false, true} {
			args, other, done := w.setup()
			token := e.tok("pend" + itoa(i) + map[bool]string{false: "a", true: "b"}[death])
			lift := e.failFinal()
			var set func(*ops.Env)
			if death {
				set = killLock
			}
			out, err := e.runEnv(set, withOp(args, token)...)
			m := decode(t, out)
			if !errors.Is(err, ops.ErrReported) || m["code"] != "internal" || m["changed"] != nil || m["log_id"] == nil ||
				strings.Contains(out, "secret") || done() {
				t.Fatalf("%s (death %v) failing after the bucket: %v %s", w.name, death, err, out)
			}
			if c := e.opsJSON("ops", "cancel", "--op", token, "--json"); c["status"] != "pending" || c["ok"] != true {
				t.Fatalf("%s: cancel of a pending op: %v", w.name, c)
			}
			if l := decode(t, e.mustOps("log", "--op", token, "--json")); l["status"] != "pending" {
				t.Fatalf("%s: log --op of a pending op: %v", w.name, l)
			}
			// Other arguments, or another command, never use the op.
			if r := e.opsJSON(withOp(other, token)...); r["code"] != "invalid" || r["changed"] != nil {
				t.Fatalf("%s: a resume with other arguments: %v", w.name, r)
			}
			if r := e.opsJSON("comments", "hold", e.post(e.user("x"+itoa(i)+map[bool]string{false: "a", true: "b"}[death]), "x").String(),
				"--account", "@x"+itoa(i)+map[bool]string{false: "a", true: "b"}[death], "--json", "--op", token); r["code"] != "op_used" {
				t.Fatalf("%s: another command with a pending op's token: %v", w.name, r)
			}
			lift()
			// The same command again resumes it.
			r := e.opsJSON(withOp(args, token)...)
			if r["ok"] != true || r["changed"] != true || !done() ||
				e.str(`SELECT coalesce(changed::text, 'pending') FROM ops_log WHERE op_id = $1`, token) != "true" ||
				e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 1 {
				t.Fatalf("%s (death %v): the resume: %v", w.name, death, r)
			}
			if l := decode(t, e.mustOps("log", "--op", token, "--json")); l["status"] != "done" {
				t.Fatalf("%s: log --op after the resume: %v", w.name, l)
			}
		}
	}
}

// A claim no longer pending when the write's transaction reads it: the
// write is refused before the bucket changes.
func TestOpClaimNoLongerPending(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		args, _, done := w.setup()
		token := e.tok("taken" + itoa(i))
		before := e.world()
		out, err := e.runEnv(func(env *ops.Env) {
			env.AfterClaim = func() { e.exec(`UPDATE ops_log SET changed = false WHERE op_id = $1`, token) }
		}, withOp(args, token)...)
		m := decode(t, out)
		if !errors.Is(err, ops.ErrReported) || m["code"] != "op_used" || m["changed"] != false || done() {
			t.Fatalf("%s: %v %s", w.name, err, out)
		}
		e.exec(`DELETE FROM ops_log WHERE op_id = $1`, token)
		if e.world() != before {
			t.Fatalf("%s: a refused write changed something", w.name)
		}
	}
	// A write refused before the bucket (a stale revision) leaves no claim.
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	e.opFails("stale_rev", "unban", "@ana", "--rev", "9", "--json", "--op", e.tok("stale"))
	if e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, e.tok("stale")) != 0 || !e.bucket.Has("banned/"+ana.id.String()+".json") {
		t.Fatal("a refused unban left its claim")
	}
}

// No flag's value starts with "--", in either mode; with --json the error
// is the object.
func TestFlagValuesNeverFlags(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "x")
	r := e.report(ben, c)
	for _, args := range [][]string{
		{"reports", "close", r.String(), "--outcome", "no_action", "--note", "--rev", "1"},
		{"ban", "@ana", "--rule", "--reason", "account"},
		{"comments", "hold", c.String(), "--account", "--rev", "1"},
		{"log", "--op", "--json"},
		{"comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "--mistake"},
	} {
		before := e.snapshot()
		if _, err := e.ops(args...); err == nil || !strings.Contains(err.Error(), "needs a value") {
			t.Fatalf("%v: %v", args, err)
		}
		if e.snapshot() != before {
			t.Fatalf("%v changed something", args)
		}
	}
	// --note swallowing --json: JSON mode all the same.
	m := e.opFails("invalid", "reports", "close", r.String(), "--outcome", "no_action", "--rev", "1", "--note", "--json", "--op", e.tok("swallow"))
	if m["message"] != "--note needs a value" || m["op"] != e.tok("swallow") {
		t.Fatalf("--note --json: %v", m)
	}
}

// A failure before Run (configuration, database, bucket) with a token:
// looked up when the database is there, unknown when it is not.
func TestStartupFailureJSON(t *testing.T) {
	e := newEnv(t)
	print := func(q bool, token string) map[string]any {
		var out bytes.Buffer
		args := []string{"ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", token}
		if q {
			ops.PrintJSONError(context.Background(), &out, args, errors.New("dial tcp: secret host"), e.app.Pool)
		} else {
			ops.PrintJSONError(context.Background(), &out, args, errors.New("dial tcp: secret host"), nil)
		}
		if strings.Contains(out.String(), "secret") {
			t.Fatalf("raw error: %s", out.String())
		}
		return decode(t, out.String())
	}
	if m := print(false, e.tok("start")); m["changed"] != nil || m["op"] != e.tok("start") || m["code"] != "internal" {
		t.Fatalf("no database: %v", m)
	}
	if m := print(true, e.tok("start")); m["changed"] != false || m["log_id"] != nil {
		t.Fatalf("no row: %v", m)
	}
	e.exec(`INSERT INTO ops_log (at, command, op_id, changed) VALUES (now(), 'ban', $1, NULL)`, e.tok("start"))
	if m := print(true, e.tok("start")); m["changed"] != nil || m["log_id"] == nil {
		t.Fatalf("a pending row: %v", m)
	}
}
