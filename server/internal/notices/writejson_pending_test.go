package notices_test

import (
	"bytes"
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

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
	setup func() (args, other []string, eff effect)
}

// effect is a bucket write's effect: in the database, and in the bucket.
type effect struct{ db, bucket func() bool }

// all: the whole effect stands; any: some part of it does.
func (f effect) all() bool { return f.db() && f.bucket() }
func (f effect) any() bool { return f.db() || f.bucket() }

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
		{"ban", func() ([]string, []string, effect) {
			u := fresh()
			return []string{"ban", "@" + u.handle, "--rule", "3", "--reason", "account"},
				[]string{"ban", "@" + u.handle, "--rule", "4", "--reason", "account"},
				effect{func() bool { return banned(u) }, func() bool { return object(u) }}
		}},
		{"unban", func() ([]string, []string, effect) {
			u := fresh()
			e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account")
			return []string{"unban", "@" + u.handle, "--rev", e.banRev(u)},
				[]string{"unban", "@" + u.handle, "--rev", e.banRev(u), "--mistake"},
				effect{func() bool { return !banned(u) }, func() bool { return !object(u) }}
		}},
		{"appeals reverse", func() ([]string, []string, effect) {
			u := fresh()
			e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account")
			ev := e.banEvent(u)
			e.seen(u, ev.ID, 1)
			e.want(e.appeal(u, ev.ID, "ban", 1, "Please lift my ban now."), 200, "")
			return []string{"appeals", "reverse", ev.ID, "--account", "@" + u.handle, "--rev", "1"},
				[]string{"appeals", "reverse", ev.ID, "--account", "@" + u.handle, "--rev", "1", "--note", "Lifted."},
				effect{func() bool { return !banned(u) }, func() bool { return !object(u) }}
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
		env.AfterClaim = func() error {
			if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
				SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
				t.Errorf("the lock's connection: %d killed", n)
			}
			return nil
		}
	}
	for i, w := range e.bucketWrites() {
		for _, death := range []bool{false, true} {
			args, other, eff := w.setup()
			token := e.tok("pend" + itoa(i) + map[bool]string{false: "a", true: "b"}[death])
			lift := e.failFinal()
			var set func(*ops.Env)
			if death {
				set = killLock
			}
			out, err := e.runEnv(set, withOp(args, token)...)
			m := decode(t, out)
			if !errors.Is(err, ops.ErrReported) || m["code"] != "internal" || m["changed"] != nil || m["log_id"] == nil ||
				strings.Contains(out, "secret") {
				t.Fatalf("%s (death %v) failing after the bucket: %v %s", w.name, death, err, out)
			}
			// The failure came after the bucket changed: the bucket's part
			// stands, the database's rolled back, and the claim is marked.
			if !eff.bucket() || eff.db() ||
				e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, token) != "pending true" {
				t.Fatalf("%s (death %v): not a failure after the bucket (bucket %v, database %v)", w.name, death, eff.bucket(), eff.db())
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
			if r["ok"] != true || r["changed"] != true || !eff.all() ||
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
		args, _, eff := w.setup()
		token := e.tok("taken" + itoa(i))
		before := e.world()
		out, err := e.runEnv(func(env *ops.Env) {
			env.AfterClaim = func() error { e.exec(`UPDATE ops_log SET changed = false WHERE op_id = $1`, token); return nil }
		}, withOp(args, token)...)
		m := decode(t, out)
		if !errors.Is(err, ops.ErrReported) || m["code"] != "op_used" || m["changed"] != false || eff.any() {
			t.Fatalf("%s: %v %s", w.name, err, out)
		}
		e.exec(`DELETE FROM ops_log WHERE op_id = $1`, token)
		if e.world() != before {
			t.Fatalf("%s: a refused write changed something", w.name)
		}
	}
	// A write refused before the bucket (a stale revision) abandons its
	// claim: cancelled, the token used up.
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	before := e.world()
	e.opAbandons("stale_rev", "unban", "@ana", "--rev", "9", "--json", "--op", e.tok("stale"))
	e.exec(`DELETE FROM ops_log WHERE op_id = $1`, e.tok("stale"))
	if e.world() != before || !e.bucket.Has("banned/"+ana.id.String()+".json") {
		t.Fatal("a refused unban changed something")
	}
	if c := e.opsJSON("ops", "cancel", "--op", e.tok("stale2"), "--json"); c["status"] != "cancelled" {
		t.Fatalf("cancel: %v", c)
	}
}

// With --json no flag's value starts with "--"; without it, a value is
// parsed as it always was.
func TestFlagValuesNeverFlags(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "x")
	r := e.report(ben, c)
	for i, args := range [][]string{
		{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)), "--note", "-- follow-up"},
		{"ban", "@ana", "--rule", "--reason", "account"},
		{"comments", "hold", c.String(), "--account", "--rev", "1"},
		{"ops", "cancel", "--op"},
		{"comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "--mistake"},
	} {
		before := e.snapshot()
		token := e.tok("dash" + itoa(i))
		m := e.opFails("invalid", append(append([]string{}, args...), "--json", "--op", token)...)
		// The token is echoed when it is the one --op given; an --op with
		// no value counts as one.
		var want any = token
		if args[len(args)-1] == "--op" {
			want = nil
		}
		if !strings.HasSuffix(m["message"].(string), "needs a value") || m["op"] != want {
			t.Fatalf("%v --json: %v", args, m)
		}
		if e.snapshot() != before {
			t.Fatalf("%v changed something", args)
		}
	}
	// Without --json: as before, the value is taken.
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r)), "--note", "-- follow-up"); !strings.HasPrefix(out, "closed: no_action") {
		t.Fatalf("a note starting with --: %q", out)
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

// A repeat whose only change is the bucket (a ban's missing object written
// again, an unban's leftover removed) fails after it: the op stays pending,
// and its resume, finding nothing left to do, still says it changed.
func TestOpPendingBucketOnlyRepeats(t *testing.T) {
	e := newEnv(t)
	for _, confirmed := range []bool{false, true} {
		v := map[bool]string{false: "a", true: "b"}[confirmed]
		ana, ben := e.user("ana"+v), e.user("ben"+v)
		anaKey, benKey := "banned/"+ana.id.String()+".json", "banned/"+ben.id.String()+".json"
		e.mustOps("ban", "@"+ana.handle, "--rule", "3", "--reason", "account")
		if err := e.bucket.Delete(t.Context(), anaKey); err != nil {
			t.Fatal(err)
		}
		if err := e.bucket.Put(t.Context(), benKey, []byte("{}")); err != nil {
			t.Fatal(err)
		}
		for _, c := range []struct {
			args   []string
			token  string
			result string
			done   func() bool
		}{
			{[]string{"ban", "@" + ana.handle, "--rule", "3", "--reason", "account"}, e.tok("repair" + v), "already_banned", func() bool { return e.bucket.Has(anaKey) }},
			{[]string{"unban", "@" + ben.handle}, e.tok("leftover" + v), "not_banned_leftover_removed", func() bool { return !e.bucket.Has(benKey) }},
		} {
			// With a dry run's digest, the claim is confirmed with it: the
			// resume repeats the repair (the bucket needs it no longer) and so
			// makes the confirmed effects.
			var expect []string
			if confirmed {
				d := e.opsJSON(append(slices.Clone(c.args), "--json", "--dry-run")...)
				if d["effects"].(map[string]any)["bucket"] == "none" {
					t.Fatalf("%v: the dry run names no repair: %v", c.args, d)
				}
				expect = []string{"--expect-effects", d["effects_digest"].(string)}
			}
			lift := e.failFinal()
			if m := e.opsJSON(append(withOp(c.args, c.token), expect...)...); m["code"] != "internal" || m["changed"] != nil || !c.done() {
				t.Fatalf("%v failing after the bucket: %v", c.args, m)
			}
			if e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, c.token) != "pending true" {
				t.Fatalf("%v: the claim", c.args)
			}
			lift()
			m := e.opsJSON(append(withOp(c.args, c.token), expect...)...)
			if m["ok"] != true || m["changed"] != true || m["result"] != c.result || !c.done() ||
				(confirmed && m["effects_digest"] != expect[1]) ||
				e.str(`SELECT changed::text FROM ops_log WHERE op_id = $1`, c.token) != "true" {
				t.Fatalf("%v: the resume: %v", c.args, m)
			}
		}
	}
}

// Two attempts of one op overlap: A claims and loses its lock's connection;
// B resumes, changes the bucket and fails; A is then refused and tries to
// remove its claim. The claim stays pending: a bucket change may stand.
func TestOpOverlappingAttempts(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	token := e.tok("overlap")
	args := withOp([]string{"ban", "@ana", "--rule", "3", "--reason", "account"}, token)
	lift := e.failFinal()
	var b string
	out, err := e.runEnv(func(env *ops.Env) {
		env.AfterClaim = func() error {
			if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
				SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
				t.Errorf("A's lock: %d killed", n)
			}
			b, _ = e.runOps(nil, args...)
			// A is refused next: the handle is gone.
			e.exec(`UPDATE accounts SET handle = 'renamed' WHERE id = $1`, ana.id)
			return nil
		}
	}, args...)
	lift()
	if m := decode(t, b); m["code"] != "internal" || m["changed"] != nil || !e.bucket.Has("banned/"+ana.id.String()+".json") {
		t.Fatalf("B: %s", b)
	}
	if m := decode(t, out); !errors.Is(err, ops.ErrReported) || m["code"] != "not_found" || m["changed"] != nil || m["log_id"] == nil {
		t.Fatalf("A: %v %s", err, out)
	}
	if e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, token) != "pending true" {
		t.Fatal("A removed the claim B changed the bucket under")
	}
	if l := decode(t, e.mustOps("log", "--op", token, "--json")); l["status"] != "pending" {
		t.Fatalf("log --op: %v", l)
	}
	if c := e.opsJSON("ops", "cancel", "--op", token, "--json"); c["status"] != "pending" {
		t.Fatalf("cancel: %v", c)
	}
}

// An attempt whose fence finds no pending claim (finalized or removed since
// its transaction checked it) never touches the bucket.
func TestOpFenceRefuses(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		for _, how := range []string{`UPDATE ops_log SET changed = false WHERE op_id = $1`, `DELETE FROM ops_log WHERE op_id = $1`} {
			args, _, eff := w.setup()
			token := e.tok("fence" + itoa(i) + map[bool]string{true: "u", false: "d"}[how[0] == 'U'])
			objects := e.world()
			out, err := e.runEnv(func(env *ops.Env) {
				env.BeforeFence = func() { e.exec(how, token) }
			}, withOp(args, token)...)
			m := decode(t, out)
			if !errors.Is(err, ops.ErrReported) || m["code"] != "op_used" || eff.any() {
				t.Fatalf("%s (%s): %v %s", w.name, how, err, out)
			}
			e.exec(`DELETE FROM ops_log WHERE op_id = $1`, token)
			if e.world() != objects {
				t.Fatalf("%s (%s): the fenced attempt changed something", w.name, how)
			}
		}
	}
}

// A claims and loses its lock's connection; B resumes and stops right
// before its fence; A is refused and abandons the claim; C sends the token
// with other arguments. C gets op_used (the row holds the token for good)
// and B's fence finds no pending claim: B never touches the bucket.
func TestOpClaimIdentity(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	token := e.tok("abc")
	args := withOp([]string{"ban", "@ana", "--rule", "3", "--reason", "account"}, token)
	atFence, goOn := make(chan struct{}), make(chan struct{})
	bDone := make(chan string, 1)
	var release sync.Once
	defer release.Do(func() { close(goOn) })
	out, err := e.runEnv(func(env *ops.Env) {
		env.AfterClaim = func() error {
			if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
				SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
				t.Errorf("A's lock: %d killed", n)
			}
			go func() {
				b, _ := e.runEnv(func(env *ops.Env) {
					env.BeforeFence = func() {
						close(atFence)
						<-goOn
					}
				}, args...)
				bDone <- b
			}()
			<-atFence
			// A is refused next. (Renaming the account would wait for B's
			// transaction, which holds its row.)
			return errors.New("refused: a refusal after the claim. Nothing changed")
		}
	}, args...)
	if m := decode(t, out); !errors.Is(err, ops.ErrReported) || m["code"] != "refused" || m["changed"] != false {
		t.Fatalf("A: %v %s", err, out)
	}
	if e.str(`SELECT command || ' ' || note FROM ops_log WHERE op_id = $1`, token) != "ops cancel abandoned: ban" {
		t.Fatal("A did not abandon its claim")
	}
	release.Do(func() { close(goOn) })
	if m := decode(t, <-bDone); m["code"] != "op_used" {
		t.Fatalf("B: %v", m)
	}
	if c := e.opsJSON("ban", "@ben", "--rule", "3", "--reason", "account", "--json", "--op", token); c["code"] != "op_used" {
		t.Fatalf("C: %v", c)
	}
	for _, u := range []*user{ana, ben} {
		if e.bucket.Has("banned/"+u.id.String()+".json") || e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, u.id) != 0 {
			t.Fatalf("%s was banned", u.handle)
		}
	}
	if l := decode(t, e.mustOps("log", "--op", token, "--json")); l["status"] != "cancelled" {
		t.Fatalf("log --op: %v", l)
	}
}

// A resume acts on the account the op was claimed for: once its handle
// names another account, the resume is refused and the claim stays pending.
func TestOpClaimBindsTheAccount(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	token := e.tok("bound")
	args := withOp([]string{"ban", "@ana", "--rule", "3", "--reason", "account"}, token)
	lift := e.failFinal()
	if m := e.opsJSON(args...); m["changed"] != nil {
		t.Fatalf("the first attempt: %v", m)
	}
	lift()
	e.exec(`UPDATE accounts SET handle = 'anna' WHERE id = $1`, ana.id)
	e.exec(`UPDATE accounts SET handle = 'ana' WHERE id = $1`, ben.id)
	before := e.world()
	m := e.opsJSON(args...)
	if m["code"] != "invalid" || m["message"] != "refused: the account the op was claimed for is no longer what @ana names. Nothing changed" || m["changed"] != nil {
		t.Fatalf("the resume: %v", m)
	}
	if e.world() != before || e.bucket.Has("banned/"+ben.id.String()+".json") {
		t.Fatal("the resume changed something")
	}
	if e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || op_account::text FROM ops_log WHERE op_id = $1`, token) != "pending "+ana.id.String() {
		t.Fatal("the claim")
	}
}

// A commit whose answer is lost (the session ends during COMMIT) leaves
// open whether it landed: "changed": null, never false, though no row is
// found.
func TestOpAmbiguousCommit(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "x")
	token := e.tok("lostcommit")
	e.exec(`CREATE FUNCTION test_die() RETURNS trigger AS $$ BEGIN PERFORM pg_terminate_backend(pg_backend_pid()); RETURN NULL; END $$ LANGUAGE plpgsql`)
	e.exec(`CREATE CONSTRAINT TRIGGER test_die AFTER INSERT ON ops_log DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
		WHEN (NEW.op_id = '` + token + `') EXECUTE FUNCTION test_die()`)
	out, err := e.runOps(nil, "comments", "hold", c.String(), "--account", "@ana", "--json", "--op", token)
	e.exec(`DROP TRIGGER test_die ON ops_log`)
	e.exec(`DROP FUNCTION test_die()`)
	m := decode(t, out)
	if !errors.Is(err, ops.ErrReported) || m["code"] != "internal" || m["changed"] != nil || m["log_id"] != nil {
		t.Fatalf("a lost commit: %v %s", err, out)
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 0 || e.state(c) != "visible" {
		t.Fatal("the commit landed after all")
	}
}

// A resume refused before the bucket (its revision went stale while the
// op was pending) abandons the claim: no attempt touched the bucket.
func TestOpRefusedResumeAbandons(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	token := e.tok("deadclaim")
	args := withOp([]string{"unban", "@ana", "--rev", e.banRev(ana)}, token)
	// The first attempt dies right after its claim.
	out, _ := e.runEnv(func(env *ops.Env) {
		env.SkipAbandon = true
		env.AfterClaim = func() error { return errors.New("refused: the process died. Nothing changed") }
	}, args...)
	if m := decode(t, out); m["changed"] != nil {
		t.Fatalf("the dead attempt: %s", out)
	}
	e.mustOps("unban", "@ana", "--rev", e.banRev(ana))
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account", "--rev", e.banRev(ana))
	if m := e.opsJSON(args...); m["code"] != "stale_rev" || m["changed"] != false {
		t.Fatalf("the resume: %v", m)
	}
	if e.str(`SELECT command || ' ' || note || ' ' || changed::text FROM ops_log WHERE op_id = $1`, token) != "ops cancel abandoned: unban false" {
		t.Fatal("the refused resume left its claim")
	}
	if l := decode(t, e.mustOps("log", "--op", token, "--json")); l["status"] != "cancelled" {
		t.Fatalf("log --op: %v", l)
	}
	if m := e.opsJSON(args...); m["code"] != "op_used" {
		t.Fatalf("a rerun: %v", m)
	}
}

// With no bucket, a ban or an unban is refused whatever the flag order, in
// both modes, and nothing changes; --json makes every command's values
// strict, a read's too.
func TestNoBucketWhateverTheFlagOrder(t *testing.T) {
	if !ops.NeedsBucket([]string{"--json", "ban", "@a"}) || !ops.NeedsBucket([]string{"--rule", "3", "unban", "@a"}) || ops.NeedsBucket([]string{"--note", "ban", "log"}) {
		t.Fatal("NeedsBucket")
	}
	e := newEnv(t)
	ana := e.user("ana")
	noBucket := func(env *ops.Env) { env.NoBucket = true }
	before := e.world()
	for _, args := range [][]string{
		{"--json", "--op", e.tok("nobucket1"), "--rule", "3", "ban", "@ana", "--reason", "account"},
		{"--rule", "3", "--reason", "account", "ban", "@ana"},
		{"--json", "--op", e.tok("nobucket2"), "unban", "@ana"},
		{"unban", "@ana"},
	} {
		out, err := e.runEnv(noBucket, args...)
		if args[0] == "--json" {
			if m := decode(t, out); !errors.Is(err, ops.ErrReported) || m["code"] != "refused" || m["changed"] != false {
				t.Fatalf("%v: %v %s", args, err, out)
			}
			e.exec(`DELETE FROM ops_log WHERE op_id = $1`, args[2])
		} else if err == nil || !strings.Contains(err.Error(), "need the bucket") {
			t.Fatalf("%v: %v", args, err)
		}
	}
	if e.world() != before || e.bucket.Has("banned/"+ana.id.String()+".json") {
		t.Fatal("a ban without a bucket changed something")
	}
	if _, err := e.ops("capabilities", "--note", "--json"); err == nil || err.Error() != "--note needs a value" {
		t.Fatalf("a read with --json: %v", err)
	}
	if _, err := e.ops("capabilities", "--json"); err != nil {
		t.Fatalf("capabilities: %v", err)
	}
}

// A deleted account banned already: a ban under another rule changes
// nothing and says the standing ban's rule, not the one asked for.
func TestBanOfADeletedAccountSaysItsRule(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	r := e.report(ben, e.post(ana, "reported"))
	e.mustOps("ban", "@ana", "--rule", "3", "--comment-report", r.String())
	if err := e.app.Auth.DeleteWithoutSession(t.Context(), ana.id, true, nil, nil); err != nil {
		t.Fatal(err)
	}
	// Its case is gone (as retention ends it): the ban's object and its
	// sign-in method's tombstone are its only record.
	e.exec(`DELETE FROM pending_cases WHERE account_id = $1`, ana.id)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ('\x01', $1, $2) ON CONFLICT DO NOTHING`, ana.id, e.clock.Now())
	if !e.bucket.Has("banned/" + ana.id.String() + ".json") {
		t.Fatal("no ban object")
	}
	before := e.world()
	m := e.opsJSON("ban", ana.id.String(), "--rule", "5", "--comment-report", r.String(), "--json", "--op", e.tok("deletedban"))
	if m["ok"] != true || m["result"] != "already_banned" || m["rule"] != float64(3) || m["changed"] != false {
		t.Fatalf("the repeat: %v", m)
	}
	e.exec(`DELETE FROM ops_log WHERE op_id = $1`, e.tok("deletedban"))
	if e.world() != before {
		t.Fatal("the repeat changed something")
	}
}

// An account the previous build deleted while an appeal answer's claim was
// pending: retention clears the claim's account as Delete Account would.
func TestExpireClearsAClaimsDeletedAccount(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	for i, u := range []*user{ana, ben} {
		e.exec(`INSERT INTO ops_log (at, command, op_id, changed, op_args, op_account) VALUES (now(), 'appeals reverse', $1, NULL, 'digest', $2)`,
			e.tok("claim"+itoa(i)), u.id)
	}
	// The previous build's Delete Account, which knows nothing of claims:
	// the account row goes (its sessions first).
	e.exec(`DELETE FROM sessions WHERE account_id = $1`, ana.id)
	e.exec(`DELETE FROM accounts WHERE id = $1`, ana.id)
	e.runJob("expire_mod_events")
	if n := e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1 AND op_account IS NULL`, e.tok("claim0")); n != 1 {
		t.Fatal("the deleted account stayed on the claim")
	}
	if e.str(`SELECT op_account::text FROM ops_log WHERE op_id = $1`, e.tok("claim1")) != ben.id.String() {
		t.Fatal("a living account's claim lost it")
	}
}

// Two attempts overlap after the fence: A marks the claim and stops before
// its bucket change, its lock's connection gone; B resumes and waits on the
// account A's transaction holds. A goes on and makes the op final; B then
// finds no pending claim. One answer is ok, the other op_used, one row
// carries the op, and the effect stands whole.
func TestOpOverlapAfterTheFence(t *testing.T) {
	e := newEnv(t)
	for i, w := range e.bucketWrites() {
		args, _, eff := w.setup()
		token := e.tok("afterfence" + itoa(i))
		full := withOp(args, token)
		paused, goOn := make(chan struct{}), make(chan struct{})
		var release sync.Once
		bDone := make(chan string, 1)
		done := make(chan string, 1)
		go func() {
			out, _ := e.runEnv(func(env *ops.Env) {
				env.AfterFence = func() {
					close(paused)
					<-goOn
				}
			}, full...)
			done <- out
		}()
		<-paused
		if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
			SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
			release.Do(func() { close(goOn) })
			t.Fatalf("%s: A's lock: %d killed", w.name, n)
		}
		// A's transaction: the one session left open, idle, in this database.
		aPid := e.count(`SELECT pid FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction'`)
		go func() {
			out, _ := e.runOps(nil, full...)
			bDone <- out
		}()
		// B waits on A's transaction itself before A goes on.
		waiting := false
		for try := 0; try < 250 && !waiting; try++ {
			waiting = e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND $1::int = ANY (pg_blocking_pids(pid))`, aPid) == 1
			if !waiting {
				time.Sleep(20 * time.Millisecond)
			}
		}
		release.Do(func() { close(goOn) })
		if !waiting {
			<-done
			<-bDone
			t.Fatalf("%s: B never waited on A's transaction (pid %d)", w.name, aPid)
		}
		a, b := decode(t, <-done), decode(t, <-bDone)
		if a["ok"] != true || a["changed"] != true || b["code"] != "op_used" || !eff.all() ||
			e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, token) != 1 ||
			e.str(`SELECT coalesce(changed::text, 'pending') FROM ops_log WHERE op_id = $1`, token) != "true" {
			t.Fatalf("%s: A %v, B %v (effect %v)", w.name, a, b, eff.all())
		}
	}
}

// A repeat ban under the same rule with another report attaches none: its
// object's report is null, never the one it was sent with.
func TestRepeatBanNamesNoReport(t *testing.T) {
	e := newEnv(t)
	ana, ben, cy := e.user("ana"), e.user("ben"), e.user("cy")
	a, b := e.report(ben, e.post(ana, "first")), e.report(cy, e.post(ana, "second"))
	first := e.opsJSON("ban", "@ana", "--rule", "3", "--comment-report", a.String(), "--json", "--op", e.tok("reporta"))
	if rep, _ := first["report"].(map[string]any); rep["id"] != a.String() {
		t.Fatalf("the ban: %v", first)
	}
	m := e.opsJSON("ban", "@ana", "--rule", "3", "--comment-report", b.String(), "--json", "--op", e.tok("reportb"))
	if m["result"] != "already_banned" || m["report"] != nil {
		t.Fatalf("the repeat: %v", m)
	}
}

// A resume that waits on an attempt which then marks the claim and makes a
// repair (a missing banned/ object written, a leftover one removed) before
// it fails: the resume reads the mark fresh under the account's lock, so it
// repeats the repair and finishes with the digest the claim was confirmed
// with; it is never refused for it.
func TestOpResumeAfterAWaitedMark(t *testing.T) {
	e := newEnv(t)
	defer func() { e.bucket.FailAfter = nil }()
	for i, c := range []struct {
		name  string
		setup func() (args []string, key string, done func() bool)
	}{
		{"ban repair", func() ([]string, string, func() bool) {
			u := e.user("wr")
			key := "banned/" + u.id.String() + ".json"
			e.mustOps("ban", "@"+u.handle, "--rule", "3", "--reason", "account")
			if err := e.bucket.Delete(t.Context(), key); err != nil {
				t.Fatal(err)
			}
			return []string{"ban", "@" + u.handle, "--rule", "3", "--reason", "account"}, key, func() bool { return e.bucket.Has(key) }
		}},
		{"unban leftover", func() ([]string, string, func() bool) {
			u := e.user("wl")
			key := "banned/" + u.id.String() + ".json"
			if err := e.bucket.Put(t.Context(), key, []byte("{}")); err != nil {
				t.Fatal(err)
			}
			return []string{"unban", "@" + u.handle}, key, func() bool { return !e.bucket.Has(key) }
		}},
	} {
		args, key, done := c.setup()
		digest := e.opsJSON(append(slices.Clone(args), "--json", "--dry-run")...)["effects_digest"].(string)
		token := e.tok("waitmark" + itoa(i))
		full := append(withOp(args, token), "--expect-effects", digest)
		// A's bucket change lands, then fails (as a lost answer): A's
		// transaction rolls back after its mark and its change.
		var failed atomic.Bool
		e.bucket.FailAfter = func(op, k string) error {
			if k == key && (op == "put" || op == "delete") && failed.CompareAndSwap(false, true) {
				return errors.New("no answer")
			}
			return nil
		}
		paused, goOn := make(chan struct{}), make(chan struct{})
		var release sync.Once
		aDone, bDone := make(chan string, 1), make(chan string, 1)
		go func() {
			// A pauses before its mark, holding the account's lock.
			out, _ := e.runEnv(func(env *ops.Env) {
				env.BeforeFence = func() {
					close(paused)
					<-goOn
				}
			}, full...)
			aDone <- out
		}()
		<-paused
		if n := e.count(`WITH l AS MATERIALIZED (SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND classid = 31034 AND granted AND pid <> pg_backend_pid())
			SELECT count(*) FROM l WHERE pg_terminate_backend(pid)`); n != 1 {
			release.Do(func() { close(goOn) })
			t.Fatalf("%s: A's lock: %d killed", c.name, n)
		}
		aPid := e.count(`SELECT pid FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction'`)
		// B resumes: it reads the claim unmarked, then waits on A.
		go func() {
			out, _ := e.runOps(nil, full...)
			bDone <- out
		}()
		waiting := false
		for try := 0; try < 250 && !waiting; try++ {
			waiting = e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND $1::int = ANY (pg_blocking_pids(pid))`, aPid) == 1
			if !waiting {
				time.Sleep(20 * time.Millisecond)
			}
		}
		release.Do(func() { close(goOn) })
		a, b := decode(t, <-aDone), decode(t, <-bDone)
		if !waiting {
			t.Fatalf("%s: B never waited on A (pid %d): A %v, B %v", c.name, aPid, a, b)
		}
		if a["code"] != "internal" || !failed.Load() {
			t.Fatalf("%s: A did not fail after its change: %v", c.name, a)
		}
		if b["ok"] != true || b["changed"] != true || b["effects_digest"] != digest || !done() ||
			e.str(`SELECT coalesce(changed::text, 'pending') || ' ' || coalesce(op_bucket::text, 'null') FROM ops_log WHERE op_id = $1`, token) != "true true" {
			t.Fatalf("%s: B, which waited on A's mark: %v", c.name, b)
		}
	}
}
