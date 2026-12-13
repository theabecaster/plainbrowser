package notices_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"reflect"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
)

// The writes' --json mode (docs/moderation-cli.md, "Writes with --json"):
// one JSON object on stdout, the op token recorded with the write.

var allTells = []any{"app", "push", "email"}

// opsJSON runs a write with --json: stdout must be exactly one line, one v1
// object, ok as the error says.
func (e *env) opsJSON(args ...string) map[string]any {
	e.t.Helper()
	out, err := e.ops(args...)
	if strings.Count(out, "\n") != 1 || !strings.HasSuffix(out, "\n") {
		e.t.Fatalf("plain-server %v: not one line: %q", args, out)
	}
	m := decode(e.t, out)
	if err != nil && !errors.Is(err, ops.ErrReported) {
		e.t.Fatalf("plain-server %v: %v (not reported as JSON)", args, err)
	}
	if (err == nil) != (m["ok"] == true) {
		e.t.Fatalf("plain-server %v: error %v with %v", args, err, m)
	}
	return m
}

// opFails runs a write with --json that must fail with code and change
// nothing that snapshot reads.
// opAbandons runs a bucket write that is refused after its op was claimed:
// nothing changes but its claim, now an abandoned ops cancel row, and the
// token is used up (log --op: cancelled; a rerun: op_used).
func (e *env) opAbandons(code string, args ...string) map[string]any {
	e.t.Helper()
	before := e.rows()
	m := e.opsJSON(args...)
	token := args[len(args)-1]
	if m["ok"] != false || m["code"] != code || m["changed"] != false || m["log_id"] != e.opLogID(token) || e.rows() != before {
		e.t.Fatalf("%v: %v", args, m)
	}
	if e.str(`SELECT command || ' ' || note || ' ' || changed::text FROM ops_log WHERE op_id = $1`, token) != "ops cancel abandoned: "+args[0]+
		map[bool]string{true: " " + args[1], false: ""}[args[0] == "appeals"]+" false" {
		e.t.Fatalf("%v: the claim is not abandoned", args)
	}
	if l := decode(e.t, e.mustOps("log", "--op", token, "--json")); l["status"] != "cancelled" {
		e.t.Fatalf("%v: log --op: %v", args, l)
	}
	if r := e.opsJSON(args...); r["code"] != "op_used" {
		e.t.Fatalf("%v: a rerun: %v", args, r)
	}
	return m
}

func (e *env) opFails(code string, args ...string) map[string]any {
	e.t.Helper()
	before := e.snapshot()
	m := e.opsJSON(args...)
	if m["ok"] != false || m["code"] != code || m["message"] == "" {
		e.t.Fatalf("plain-server %v: %v, want code %q", args, m, code)
	}
	if after := e.snapshot(); after != before {
		e.t.Fatalf("plain-server %v changed something:\n%s\n%s", args, before, after)
	}
	return m
}

// opLogID is the id of the log row that carries the op.
func (e *env) opLogID(op string) float64 {
	e.t.Helper()
	return float64(e.count(`SELECT id::int FROM ops_log WHERE op_id = $1`, op))
}

func golden(t *testing.T, got, want map[string]any) {
	t.Helper()
	b, err := json.Marshal(want)
	if err != nil {
		t.Fatal(err)
	}
	var w map[string]any
	if err := json.Unmarshal(b, &w); err != nil {
		t.Fatal(err)
	}
	// A write's effects are their own tests' (dryrun_test.go): here only
	// that a success has them.
	if _, ok := w["effects"]; !ok && got["ok"] == true && got["log_id"] != nil {
		if got["effects"] == nil || got["effects_digest"] == nil {
			t.Fatalf("a write's success without its effects: %v", got)
		}
		got = maps.Clone(got)
		delete(got, "effects")
		delete(got, "effects_digest")
	}
	if !reflect.DeepEqual(got, w) {
		g, _ := json.Marshal(got)
		t.Fatalf("got  %s\nwant %s", g, b)
	}
}

// tok is a token of the op named n, dated the test clock's day.
func (e *env) tok(n string) string {
	return e.clock.Now().UTC().Format("20060102") + "-" + n + strings.Repeat("0", max(0, 16-len(n)))
}

func TestWriteJSONReportsClose(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	c := e.post(ana, "reported")
	r := e.report(ben, c)
	rev := e.crev(r)
	// The human form, as before.
	if out := e.mustOps("reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(rev)); out != "closed: no_action  rev "+itoa(e.crev(r))+"\n" {
		t.Fatalf("human close: %q", out)
	}
	if e.count(`SELECT count(*) FROM ops_log WHERE op_id IS NOT NULL OR NOT changed`) != 0 {
		t.Fatal("a write without --json recorded an op")
	}
	r2 := e.report(ben, e.post(ana, "reported again"))
	m := e.opsJSON("reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r2)), "--json", "--op", e.tok("close1"))
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("close1"), "command": "reports close", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("close1")), "tells": allTells,
		"report": map[string]any{"id": r2, "kind": "comment", "state": "closed", "outcome": "no_action", "rev": e.crev(r2)}})
	if e.str(`SELECT command FROM ops_log WHERE op_id = $1`, e.tok("close1")) != "reports close no_action" {
		t.Fatal("the op is not on the close's row")
	}
	// The same close again: nothing changes, and the op is still recorded.
	logged := e.count(`SELECT count(*) FROM ops_log`)
	m = e.opsJSON("reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r2)), "--json", "--op", e.tok("close2"))
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("close2"), "command": "reports close", "env": "prod", "changed": false,
		"log_id": e.opLogID(e.tok("close2")), "tells": allTells,
		"report": map[string]any{"id": r2, "kind": "comment", "state": "closed", "outcome": "no_action", "rev": e.crev(r2)}})
	if e.count(`SELECT count(*) FROM ops_log`) != logged+1 || e.str(`SELECT changed::text FROM ops_log WHERE op_id = $1`, e.tok("close2")) != "false" {
		t.Fatal("the no-op's row")
	}
	// A replay of a used op: refused, says the op changed something.
	m = e.opFails("op_used", "reports", "close", r2.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r2)), "--json", "--op", e.tok("close1"))
	if m["changed"] != true || m["log_id"] != e.opLogID(e.tok("close1")) || m["op"] != e.tok("close1") {
		t.Fatalf("replay: %v", m)
	}
	r3 := e.report(ben, e.post(ana, "third"))
	e.opFails("stale_rev", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r3)+5), "--json", "--op", e.tok("close3"))
	e.opFails("refused", "reports", "close", r3.String(), "--outcome", "banned", "--rev", itoa(e.crev(r3)), "--json", "--op", e.tok("close3"))
	e.opFails("not_found", "reports", "close", ids.NewV4().String(), "--outcome", "no_action", "--rev", "1", "--json", "--op", e.tok("close3"))
	e.opFails("invalid", "reports", "close", r3.String(), "--outcome", "maybe", "--rev", "1", "--json", "--op", e.tok("close3"))
	m = e.opFails("invalid", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", "1", "--json")
	if m["op"] != nil {
		t.Fatalf("no op: %v", m)
	}
	e.opFails("invalid", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", "1", "--json", "--op", "Short")
	e.opFails("invalid", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", "1", "--rev", "2", "--json", "--op", e.tok("close3"))
	// --op and the expect flags need --json.
	e.refused("--op is for a write with --json", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", "1", "--op", e.tok("close3"))
	e.refused("only with --json", "reports", "close", r3.String(), "--outcome", "no_action", "--rev", "1", "--expect-env", "prod")
}

func TestWriteJSONComments(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "a comment")
	m := e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", e.tok("hold1"))
	ev := e.commentEvent(c)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("hold1"), "command": "comments hold", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("hold1")), "tells": allTells,
		"comment":  map[string]any{"id": c, "state": "held", "rule": nil, "silent": false, "author": ana.id},
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "active"}, "note": nil})
	// Held already: nothing changes; the op is recorded on a row that names
	// no comment, so the repeat counts do not see a second hold.
	m = e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", e.tok("hold2"))
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("hold2"), "command": "comments hold", "env": "prod", "changed": false,
		"log_id": e.opLogID(e.tok("hold2")), "tells": allTells,
		"comment":  map[string]any{"id": c, "state": "held", "rule": nil, "silent": false, "author": ana.id},
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "active"}, "note": "already held; nothing changed"})
	if h := decode(t, e.mustOps("account", "history", "@ana", "--json")); h["counts_12m"].(map[string]any)["holds"] != float64(1) {
		t.Fatalf("the no-op counted as a hold: %v", h["counts_12m"])
	}
	m = e.opsJSON("comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", itoa(ev.Rev), "--json", "--op", e.tok("remove1"))
	ev = e.commentEvent(c)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("remove1"), "command": "comments remove", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("remove1")), "tells": allTells,
		"comment":  map[string]any{"id": c, "state": "removed", "rule": 6, "silent": false, "author": ana.id},
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "active"}, "note": nil})
	e.opFails("refused", "comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--rev", itoa(ev.Rev), "--json", "--op", e.tok("remove2"))
	e.opFails("stale_rev", "comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(ev.Rev+3), "--json", "--op", e.tok("restore1"))
	e.opFails("stale_rev", "comments", "restore", c.String(), "--account", "none", "--rev", itoa(ev.Rev), "--json", "--op", e.tok("restore1"))
	e.opFails("not_found", "comments", "hold", ids.NewV4().String(), "--account", "none", "--json", "--op", e.tok("restore1"))
	e.opFails("invalid", "comments", "remove", c.String(), "--account", "@ana", "--json", "--op", e.tok("restore1"))
	e.opFails("not_found", "comments", "hold", c.String(), "--account", "@nobody", "--json", "--op", e.tok("restore1"))
	m = e.opsJSON("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(ev.Rev), "--mistake", "--json", "--op", e.tok("restore1"))
	ev = e.commentEvent(c)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("restore1"), "command": "comments restore", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("restore1")), "tells": allTells,
		"comment":  map[string]any{"id": c, "state": "visible", "rule": nil, "silent": false, "author": ana.id},
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": ev.State}, "note": "retracted: the person was never told"})
	// A replay of a used op is refused before anything is read, whatever
	// else it would meet; the object says the op ran (changed, log_id).
	for _, rev := range []string{e.commentRev(c), "1"} {
		m = e.opFails("op_used", "comments", "hold", c.String(), "--account", "@ana", "--rev", rev, "--json", "--op", e.tok("hold1"))
		if m["changed"] != true || m["log_id"] != e.opLogID(e.tok("hold1")) || m["message"] != "refused: that op was used already (log --op says how). Nothing changed" {
			t.Fatalf("replay: %v", m)
		}
	}
	// The human output is unchanged by the op columns.
	d := e.post(ana, "another")
	if out := e.mustOps("comments", "hold", d.String(), "--account", "@ana"); !strings.HasPrefix(out, d.String()+": held  @ana  ") {
		t.Fatalf("human hold: %q", out)
	}
}

func TestWriteJSONBanUnban(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	gen := func() string {
		return decode(t, e.mustOps("account", "history", "@ana", "--json"))["generation"].(string)
	}
	m := e.opsJSON("ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", e.tok("ban1"))
	ev := e.banEvent(ana)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("ban1"), "command": "ban", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("ban1")), "tells": allTells,
		"account": map[string]any{"id": ana.id, "handle": "ana"}, "result": "banned", "rule": 3, "report": nil,
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "active"}, "generation": gen()})
	m = e.opsJSON("ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", e.tok("ban2"))
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("ban2"), "command": "ban", "env": "prod", "changed": false,
		"log_id": e.opLogID(e.tok("ban2")), "tells": allTells,
		"account": map[string]any{"id": ana.id, "handle": "ana"}, "result": "already_banned", "rule": 3, "report": nil,
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "active"}, "generation": gen()})
	e.opAbandons("refused", "ban", "@ana", "--rule", "4", "--reason", "account", "--json", "--op", e.tok("ban3"))
	e.opAbandons("invalid", "ban", "@ana", "--rule", "3", "--json", "--op", e.tok("ban4"))
	e.opAbandons("stale_rev", "unban", "@ana", "--rev", "9", "--json", "--op", e.tok("unban0"))
	e.opFails("op_used", "unban", "@ana", "--rev", itoa(ev.Rev), "--json", "--op", e.tok("ban1"))
	m = e.opsJSON("unban", "@ana", "--rev", itoa(ev.Rev), "--json", "--op", e.tok("unban1"))
	ev = e.banEvent(ana)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("unban1"), "command": "unban", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("unban1")), "tells": allTells,
		"account": map[string]any{"id": ana.id, "handle": "ana"}, "result": "unbanned",
		"decision": map[string]any{"id": ev.ID, "rev": ev.Rev, "state": "reversed"}, "note": nil, "generation": gen()})
	m = e.opsJSON("unban", "@ana", "--json", "--op", e.tok("unban2"))
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("unban2"), "command": "unban", "env": "prod", "changed": false,
		"log_id": e.opLogID(e.tok("unban2")), "tells": allTells,
		"account": map[string]any{"id": ana.id, "handle": "ana"}, "result": "not_banned",
		"decision": nil, "note": nil, "generation": gen()})
	if e.str(`SELECT account_id::text FROM ops_log WHERE op_id = $1`, e.tok("unban2")) != ana.id.String() {
		t.Fatal("the no-op unban's row names no account")
	}
}

func TestWriteJSONAppeals(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	// A hold's appeal upheld: the removal's row and the answer's row; the op
	// is on the answer's alone.
	c := e.post(ana, "held, appealed")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "This is fine, really."), 200, "")
	e.opFails("stale_rev", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "7", "--rule", "6", "--json", "--op", e.tok("up1"))
	e.opFails("refused", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--json", "--op", e.tok("up1"))
	e.opFails("not_found", "appeals", "uphold", ids.NewV4().String(), "--account", "@ana", "--rev", "1", "--json", "--op", e.tok("up1"))
	m := e.opsJSON("appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--rule", "6", "--json", "--op", e.tok("up1"))
	now := e.commentEvent(c)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("up1"), "command": "appeals uphold", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("up1")), "tells": allTells,
		"decision": map[string]any{"id": ev.ID, "rev": now.Rev, "state": now.State, "phase": "removed"}, "verb": "upheld",
		"answer": nil, "rule": 6, "comment": map[string]any{"id": c, "state": "removed"}, "ban": nil})
	if e.str(`SELECT command FROM ops_log WHERE op_id = $1`, e.tok("up1")) != "appeals uphold" ||
		e.count(`SELECT count(*) FROM ops_log WHERE command = 'comments remove' AND note = $1 AND op_id IS NULL`, c.String()+": appeals uphold") != 1 {
		t.Fatal("the op is not on the answer's row alone")
	}
	e.opFails("refused", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", itoa(now.Rev), "--rule", "6", "--json", "--op", e.tok("up2"))
	// A ban's appeal reversed: the unban's row and the answer's.
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account")
	bev := e.banEvent(ben)
	e.seen(ben, bev.ID, 1)
	e.want(e.appeal(ben, bev.ID, "ban", 1, "Please lift my ban now."), 200, "")
	m = e.opsJSON("appeals", "reverse", bev.ID, "--account", "@ben", "--rev", "1", "--json", "--op", e.tok("rev1"))
	bnow := e.banEvent(ben)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("rev1"), "command": "appeals reverse", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("rev1")), "tells": allTells,
		"decision": map[string]any{"id": bev.ID, "rev": bnow.Rev, "state": "reversed", "phase": nil}, "verb": "reversed",
		"answer": nil, "rule": nil, "comment": nil, "ban": map[string]any{"result": "unbanned"}})
	if e.str(`SELECT command FROM ops_log WHERE op_id = $1`, e.tok("rev1")) != "appeals reverse" ||
		e.count(`SELECT count(*) FROM ops_log WHERE command = 'unban' AND note = $1 AND op_id IS NULL`, "appeals reverse "+bev.ID) != 1 {
		t.Fatal("the op is not on the answer's row alone")
	}
	// A ban's appeal upheld: the answer's code as stored.
	e.mustOps("ban", "@ben", "--rule", "3", "--reason", "account", "--rev", e.banRev(ben))
	bev = e.banEvent(ben)
	e.seen(ben, bev.ID, bev.Rev)
	e.want(e.appeal(ben, bev.ID, "ban", bev.Rev, "Please lift my ban again."), 200, "")
	m = e.opsJSON("appeals", "uphold", bev.ID, "--account", "@ben", "--rev", itoa(bev.Rev), "--json", "--op", e.tok("up3"))
	bnow = e.banEvent(ben)
	golden(t, m, map[string]any{"v": 1, "ok": true, "op": e.tok("up3"), "command": "appeals uphold", "env": "prod", "changed": true,
		"log_id": e.opLogID(e.tok("up3")), "tells": allTells,
		"decision": map[string]any{"id": bev.ID, "rev": bnow.Rev, "state": "active", "phase": nil}, "verb": "upheld",
		"answer": "kept", "rule": 3, "comment": nil, "ban": map[string]any{"result": "kept"}})
}

func TestWriteJSONOpsCancelAndLog(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	// Cancel before the write: the write is refused and changes nothing,
	// the bucket included.
	m := e.opsJSON("ops", "cancel", "--op", e.tok("lost"), "--json")
	if m["status"] != "cancelled" || m["row"].(map[string]any)["command"] != "ops cancel" || m["row"].(map[string]any)["changed"] != false {
		t.Fatalf("cancel: %v", m)
	}
	m = e.opFails("op_used", "ban", "@ana", "--rule", "3", "--reason", "account", "--json", "--op", e.tok("lost"))
	if m["changed"] != false {
		t.Fatalf("a cancelled op said it changed something: %v", m)
	}
	if e.bucket.Has("banned/" + ana.id.String() + ".json") {
		t.Fatal("a cancelled ban wrote its object")
	}
	c := e.post(ana, "a comment")
	e.opFails("op_used", "comments", "hold", c.String(), "--account", "@ana", "--json", "--op", e.tok("lost"))
	// Cancel after the write: done, nothing written.
	e.opsJSON("comments", "hold", c.String(), "--account", "@ana", "--json", "--op", e.tok("held"))
	logged := e.count(`SELECT count(*) FROM ops_log`)
	m = e.opsJSON("ops", "cancel", "--op", e.tok("held"), "--json")
	if m["status"] != "done" || m["row"].(map[string]any)["id"] != e.opLogID(e.tok("held")) || m["row"].(map[string]any)["op_id"] != e.tok("held") ||
		m["row"].(map[string]any)["changed"] != true || e.count(`SELECT count(*) FROM ops_log`) != logged {
		t.Fatalf("cancel after the write: %v", m)
	}
	if m = e.opsJSON("ops", "cancel", "--op", e.tok("lost"), "--json"); m["status"] != "cancelled" || e.count(`SELECT count(*) FROM ops_log`) != logged {
		t.Fatalf("cancel again: %v", m)
	}
	if out := e.mustOps("ops", "cancel", "--op", e.tok("held")); !strings.HasPrefix(out, "op "+e.tok("held")+": done  ") || strings.Count(out, "\n") != 1 {
		t.Fatalf("human cancel: %q", out)
	}
	// log --op.
	l := decode(t, e.mustOps("log", "--op", e.tok("held"), "--json"))
	row := l["row"].(map[string]any)
	if l["status"] != "done" || row["command"] != "comments hold" || row["op_id"] != e.tok("held") || row["changed"] != true ||
		row["id"] != e.opLogID(e.tok("held")) || row["account"].(map[string]any)["handle"] != "ana" {
		t.Fatalf("log --op: %v", l)
	}
	if l = decode(t, e.mustOps("log", "--op", e.tok("lost"), "--json")); l["status"] != "cancelled" {
		t.Fatalf("log --op of a cancel: %v", l)
	}
	if l = decode(t, e.mustOps("log", "--op", e.tok("never"), "--json")); l["status"] != "unknown" || l["row"] != nil {
		t.Fatalf("log --op of nothing: %v", l)
	}
	if out := e.mustOps("log", "--op", e.tok("never")); out != "op "+e.tok("never")+": unknown\n" {
		t.Fatalf("human log --op: %q", out)
	}
	if out := e.mustOps("log", "--op", e.tok("lost")); !strings.HasPrefix(out, "op "+e.tok("lost")+": cancelled  ") || !strings.HasSuffix(out, "ops cancel  (no change)\n") {
		t.Fatalf("human log --op: %q", out)
	}
	if _, err := e.ops("log", "--op", e.tok("held"), "--limit", "5"); err == nil {
		t.Fatal("--op with --limit")
	}
	if out := e.mustOps("log", "--limit", "3"); !strings.Contains(out, "ops cancel  (no change)") || !strings.Contains(out, "comments hold  @ana  "+c.String()+"\n") {
		t.Fatalf("log: %q", out)
	}
	// The expect flags, checked before anything.
	d := e.post(ana, "another")
	e.opFails("wrong_env", "comments", "hold", d.String(), "--account", "@ana", "--json", "--op", e.tok("env"), "--expect-env", "dev")
	e.opFails("wrong_env", "comments", "hold", ids.NewV4().String(), "--account", "@nobody", "--json", "--op", e.tok("env"), "--expect-env", "dev")
	e.opFails("wrong_tells", "comments", "hold", d.String(), "--account", "@ana", "--json", "--op", e.tok("env"), "--expect-tells", "app")
	e.opFails("wrong_tells", "comments", "hold", d.String(), "--account", "@ana", "--json", "--op", e.tok("env"), "--expect-tells", "none")
	e.opFails("invalid", "comments", "hold", d.String(), "--account", "@ana", "--json", "--op", e.tok("env"), "--expect-tells", "app,fax")
	if m = e.opsJSON("comments", "hold", d.String(), "--account", "@ana", "--json", "--op", e.tok("env"), "--expect-env", "prod",
		"--expect-tells", "email,app,push"); m["changed"] != true {
		t.Fatalf("matching expectations: %v", m)
	}
	// Notices are always on: --expect-tells none is refused and changes nothing.
	f := e.post(ana, "still visible")
	if m = e.opFails("wrong_tells", "comments", "hold", f.String(), "--account", "@ana", "--json", "--op", e.tok("none"), "--expect-tells", "none"); m["changed"] != false ||
		e.state(f) != "visible" || e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, f) != 0 {
		t.Fatalf("expect-tells none: %v", m)
	}
	// capabilities.
	caps := decode(t, e.mustOps("capabilities", "--json"))
	found := false
	for _, x := range caps["capabilities"].([]any) {
		found = found || x == "write_json"
	}
	if !found {
		t.Fatalf("capabilities: %v", caps)
	}
	// JSON mode is read from the arguments whatever else is wrong with them.
	if !ops.JSONWrite([]string{"ops", "cancel", "--op", e.tok("x"), "--json"}) || ops.JSONWrite([]string{"comments", "show", "x", "--json"}) ||
		!ops.JSONWrite([]string{"--json", "ban", "@ana", "--rule", "3", "--rule", "4"}) {
		t.Fatal("JSONWrite")
	}
	// With --database (another database, read only) ops cancel is refused,
	// with or without --json, and nothing is written.
	for _, args := range [][]string{{"ops", "cancel", "--op", e.tok("ro")}, {"ops", "cancel", "--op", e.tok("ro"), "--json"}} {
		before := e.snapshot()
		var out bytes.Buffer
		ro := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &out, Warn: io.Discard, ReadOnly: true, ServerEnv: "prod"}
		err := ro.Run(t.Context(), args)
		if err == nil || (len(args) == 5 && (!errors.Is(err, ops.ErrReported) || !strings.Contains(out.String(), `"code":"invalid"`))) {
			t.Fatalf("ops cancel with --database: %v %s", err, out.String())
		}
		if e.snapshot() != before || e.count(`SELECT count(*) FROM ops_log WHERE op_id = $1`, e.tok("ro")) != 0 {
			t.Fatal("ops cancel with --database wrote")
		}
	}
}

// Every write: the expect flags and a cancel before it change nothing; a
// cancel after it says done and writes nothing; log --op finds it.
func TestWriteJSONEveryWrite(t *testing.T) {
	e := newEnv(t)
	ana, ben := e.user("ana"), e.user("ben")
	appealed := func(phase string) string {
		c := e.post(ana, "appealed "+phase)
		if phase == "hidden" {
			e.mustOps("comments", "hold", c.String(), "--account", "@ana")
		} else {
			e.mustOps("comments", "remove", c.String(), "--account", "@ana", "--rule", "6")
		}
		ev := e.commentEvent(c)
		e.seen(ana, ev.ID, 1)
		e.want(e.appeal(ana, ev.ID, phase, 1, "This is fine, really."), 200, "")
		return ev.ID
	}
	for i, w := range []struct {
		name  string
		setup func() []string
	}{
		{"reports close", func() []string {
			r := e.report(ben, e.post(ana, "reported"))
			return []string{"reports", "close", r.String(), "--outcome", "no_action", "--rev", itoa(e.crev(r))}
		}},
		{"comments hold", func() []string {
			return []string{"comments", "hold", e.post(ana, "x").String(), "--account", "@ana"}
		}},
		{"comments remove", func() []string {
			return []string{"comments", "remove", e.post(ana, "x").String(), "--account", "@ana", "--rule", "6"}
		}},
		{"comments restore", func() []string {
			c := e.post(ana, "x")
			e.mustOps("comments", "hold", c.String(), "--account", "@ana")
			return []string{"comments", "restore", c.String(), "--account", "@ana", "--rev", e.commentRev(c)}
		}},
		{"ban", func() []string { return []string{"ban", "@ben", "--rule", "3", "--reason", "account"} }},
		{"unban", func() []string { return []string{"unban", "@ben", "--rev", e.banRev(ben)} }},
		{"appeals uphold", func() []string {
			return []string{"appeals", "uphold", appealed("removed"), "--account", "@ana", "--rev", "1"}
		}},
		{"appeals reverse", func() []string {
			return []string{"appeals", "reverse", appealed("hidden"), "--account", "@ana", "--rev", "1"}
		}},
	} {
		args := w.setup()
		with := func(token string, extra ...string) []string {
			return append(append(append([]string{}, args...), "--json", "--op", token), extra...)
		}
		lost, done := e.tok("lost"+itoa(i)), e.tok("done"+itoa(i))
		e.opFails("wrong_env", with(done, "--expect-env", "dev")...)
		e.opFails("wrong_tells", with(done, "--expect-tells", "app")...)
		if m := e.opsJSON("ops", "cancel", "--op", lost, "--json"); m["status"] != "cancelled" {
			t.Fatalf("%s: cancel: %v", w.name, m)
		}
		if m := e.opFails("op_used", with(lost)...); m["changed"] != false {
			t.Fatalf("%s: cancelled op: %v", w.name, m)
		}
		m := e.opsJSON(with(done, "--expect-env", "prod", "--expect-tells", "push,email,app")...)
		row := e.str(`SELECT command FROM ops_log WHERE op_id = $1`, done)
		if m["changed"] != true || m["command"] != w.name || m["log_id"] != e.opLogID(done) || (row != w.name && !strings.HasPrefix(row, w.name+" ")) {
			t.Fatalf("%s: %v", w.name, m)
		}
		logged := e.count(`SELECT count(*) FROM ops_log`)
		if m := e.opsJSON("ops", "cancel", "--op", done, "--json"); m["status"] != "done" || e.count(`SELECT count(*) FROM ops_log`) != logged {
			t.Fatalf("%s: cancel after: %v", w.name, m)
		}
		if l := decode(t, e.mustOps("log", "--op", done, "--json")); l["status"] != "done" || l["row"].(map[string]any)["id"] != m["log_id"] {
			t.Fatalf("%s: log --op: %v", w.name, l)
		}
	}
}
