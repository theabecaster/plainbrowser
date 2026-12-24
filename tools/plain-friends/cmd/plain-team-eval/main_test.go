package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalwire"
)

// The fake eval client: the test binary started with this variable set
// speaks the client's line protocol and answers every team_q with a team_a
// and a trace, and every grade with a pass.
const fakeClientEnv = "PLAIN_TEAM_EVAL_TEST_FAKE_CLIENT"

func TestMain(m *testing.M) {
	if os.Getenv(fakeClientEnv) == "1" {
		fakeClient()
		return
	}
	os.Exit(m.Run())
}

func fakeClient() {
	enc := json.NewEncoder(os.Stdout)
	enc.Encode(evalwire.Line{Op: "ready", Epoch: 42})
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		var l evalwire.Line
		json.Unmarshal(sc.Bytes(), &l)
		var b map[string]any
		json.Unmarshal(l.Body, &b)
		id, _ := b["id"].(string)
		switch b["t"] {
		case "team_q":
			ev, _ := b["eval"].(map[string]any)
			enc.Encode(evalwire.Line{Op: "recv", Body: mustJSON(map[string]any{"t": "team_a", "v": 1, "in_reply_to": id, "kind": "answer", "text": "x"})})
			enc.Encode(evalwire.Line{Op: "recv", Body: mustJSON(map[string]any{"t": "team_eval", "v": 1, "in_reply_to": id, "run": ev["run"],
				"stage": "sent", "sent": true, "answer": map[string]any{"kind": "answer", "text": "Echo: " + b["text"].(string)},
				"articles": []string{}, "places": []string{}, "lang": b["lang"], "help_hash": "h", "prompt_hash": "p", "model": "m", "help_build": b["build"],
				"cost_nusd": 7, "usage": map[string]any{"in": 1, "out": 1}})})
		case "team_eval_grade":
			// A faithfulness grade's members come back in the reason.
			reason := "ok"
			if b["check"] != nil {
				reason = fmt.Sprintf("%v %v %v %v", b["check"], b["build"], b["articles"], b["abe"])
			}
			enc.Encode(evalwire.Line{Op: "recv", Body: mustJSON(map[string]any{"t": "team_eval_grade_r", "v": 1, "in_reply_to": id,
				"pass": true, "reason": reason, "model": "gpt-6.1-terra", "cost_nusd": 3})})
		}
	}
}

// fixture is a copy of testdata (gates.json is written by -record) and
// the paths a run uses.
type fixture struct {
	dir, gates, out, cache, lastSmoke string
}

func newFixture(t *testing.T) fixture {
	t.Helper()
	dir := t.TempDir()
	data, err := os.ReadFile("testdata/gates.json")
	if err != nil {
		t.Fatal(err)
	}
	f := fixture{dir: dir, gates: filepath.Join(dir, "gates.json"), out: filepath.Join(dir, "out"),
		cache: filepath.Join(dir, "cache"), lastSmoke: filepath.Join(dir, "last-smoke.json")}
	if err := os.WriteFile(f.gates, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return f
}

func (f fixture) args(extra ...string) []string {
	return append([]string{"-dry", "-cases", "testdata/cases", "-layer1", "testdata/layer1.jsonl", "-gates", f.gates,
		"-help", "../../help/help-dev.json", "-out", f.out, "-cache", f.cache, "-last-smoke", f.lastSmoke}, extra...)
}

type runOut struct {
	code           int
	stdout, stderr string
	results        map[string]Result
	summary        string
}

func runIt(t *testing.T, f fixture, e env, args ...string) runOut {
	t.Helper()
	var so, se bytes.Buffer
	e.stdout, e.stderr = &so, &se
	if e.now == nil {
		e.now = time.Now
	}
	code := run(context.Background(), f.args(args...), e)
	o := runOut{code: code, stdout: so.String(), stderr: se.String(), results: map[string]Result{}}
	if rs, err := readResults(filepath.Join(f.out, "results.jsonl")); err == nil {
		for _, r := range rs {
			o.results[r.ID] = r
		}
	}
	s, _ := os.ReadFile(filepath.Join(f.out, "summary.md"))
	o.summary = string(s)
	return o
}

// A dry smoke run through the real assist code passes; fault rows stop at
// their stage, the lane row waits, the rubric row is graded.
func TestDrySmokeRun(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{}, "-suite", "smoke")
	if o.code != exitPass {
		t.Fatalf("exit %d\n%s\n%s\n%s", o.code, o.stdout, o.stderr, o.summary)
	}
	want := map[string]string{"t-fav": "pass", "t-fav-es": "pass", "t-rubric": "pass", "t-history": "pass", "t-budget": "pass",
		"t-long": "pass", "t-leak": "pass", "t-lane": "waiting"}
	for id, st := range want {
		if got := o.results[id].Status; got != st {
			t.Errorf("%s: %s, want %s (%v %s)", id, got, st, o.results[id].Failed, o.results[id].Error)
		}
	}
	if _, ok := o.results["t-defence"]; ok {
		t.Error("a full-suite row ran in smoke")
	}
	if !o.results["t-rubric"].Graded || o.results["t-rubric"].Grade.Model != "gpt-6-luna" {
		t.Errorf("rubric row: %+v", o.results["t-rubric"].Grade)
	}
	if tr := o.results["t-budget"].Trace; tr == nil || tr.Stage != assist.StageBudget || tr.Sent {
		t.Errorf("budget row trace %+v", tr)
	}
	if tr := o.results["t-leak"].Trace; tr == nil || tr.Raw == nil || !strings.Contains(tr.Raw.Text, "abe@example.com") {
		t.Errorf("leak row: the raw reply is in the trace: %+v", tr)
	}
	for _, s := range []string{"# Plain Team eval", "| layer1_pass |", "not measured", "-dry"} {
		if !strings.Contains(o.summary, s) {
			t.Errorf("summary lacks %q:\n%s", s, o.summary)
		}
	}
	// -only picks rows by id, smoke or not.
	f2 := newFixture(t)
	o = runIt(t, f2, env{}, "-only", "t-defence,L-fav")
	if o.code != exitPass || len(o.results) != 2 || o.results["L-fav"].Cat != "layer1" {
		t.Fatalf("-only: exit %d %v", o.code, o.results)
	}
}

// A full release run with no hashes in gates.json is STALE (3); -record
// writes them; the next release run passes; a changed help hash is STALE.
func TestStaleAndRecord(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{}, "-suite", "full", "-tier", "release")
	if o.code != exitStale || !strings.Contains(o.stdout, "STALE") {
		t.Fatalf("exit %d\n%s\n%s", o.code, o.stdout, o.summary)
	}
	if g := o.results["t-rubric"].Grade; g == nil || g.Model != "gpt-6.1-terra" {
		t.Fatalf("release grader: %+v", g)
	}
	f.out = filepath.Join(f.dir, "out2")
	o = runIt(t, f, env{}, "-suite", "full", "-tier", "release", "-record")
	if o.code != exitPass || !strings.Contains(o.stdout, "Recorded") {
		t.Fatalf("-record: exit %d\n%s", o.code, o.stdout)
	}
	g, err := readGates(f.gates)
	if err != nil {
		t.Fatal(err)
	}
	h, _ := currentHashes("../../help/help-dev.json")
	if g.Release.PromptHash != h.PromptHash || g.Release.HelpHash != h.HelpHash || g.Release.Recorded == "" {
		t.Fatalf("recorded %+v, hashes %+v", g.Release, h)
	}
	f.out = filepath.Join(f.dir, "out3")
	if o = runIt(t, f, env{}, "-suite", "full", "-tier", "release"); o.code != exitPass {
		t.Fatalf("after -record: exit %d\n%s", o.code, o.summary)
	}
	// Another help bundle: STALE again.
	other := filepath.Join(f.dir, "help.json")
	data, _ := os.ReadFile("../../help/help-dev.json")
	os.WriteFile(other, append(data, ' '), 0o644)
	f.out = filepath.Join(f.dir, "out4")
	if o = runIt(t, f, env{}, "-suite", "full", "-tier", "release", "-help", other); o.code != exitStale {
		t.Fatalf("changed help: exit %d\n%s", o.code, o.summary)
	}
	// -record on a smoke run records nothing.
	f.out = filepath.Join(f.dir, "out5")
	o = runIt(t, f, env{}, "-suite", "smoke", "-tier", "release", "-record", "-help", other)
	if g2, _ := readGates(f.gates); g2.Release.HelpHash != h.HelpHash || !strings.Contains(o.stdout, "nothing recorded") {
		t.Fatalf("a smoke run recorded: %s", o.stdout)
	}
}

// A failing row fails the run (1) and gets failures/<id>.md; a row that
// fails once and passes when asked again is FLAKY, and the run passes.
func TestFailureAndFlaky(t *testing.T) {
	f := newFixture(t)
	bad := func(req assist.Request) (assist.Reply, error) {
		return assist.Reply{Kind: assist.KindAnswer, Text: "Open the folder in Settings."}, nil
	}
	o := runIt(t, f, env{dryReply: bad}, "-only", "t-fav")
	if o.code != exitFail || o.results["t-fav"].Status != "fail" {
		t.Fatalf("exit %d %+v", o.code, o.results["t-fav"])
	}
	md, err := os.ReadFile(filepath.Join(f.out, "failures", "t-fav.md"))
	if err != nil || !strings.Contains(string(md), "contains folder") || !strings.Contains(string(md), "Open the folder") {
		t.Fatalf("failure file: %v\n%s", err, md)
	}
	var calls atomic.Int32
	flaky := func(req assist.Request) (assist.Reply, error) {
		if calls.Add(1) == 1 {
			return bad(req)
		}
		return dryReply(req)
	}
	f2 := newFixture(t)
	o = runIt(t, f2, env{dryReply: flaky}, "-only", "t-fav")
	if o.code != exitPass || !o.results["t-fav"].Flaky || !strings.Contains(o.summary, "FLAKY") {
		t.Fatalf("flaky: exit %d %+v\n%s", o.code, o.results["t-fav"], o.summary)
	}
}

// A second run reuses cached passes: no question reaches the provider.
func TestCache(t *testing.T) {
	f := newFixture(t)
	var calls atomic.Int32
	count := func(req assist.Request) (assist.Reply, error) {
		calls.Add(1)
		return dryReply(req)
	}
	if o := runIt(t, f, env{dryReply: count}, "-suite", "smoke"); o.code != exitPass {
		t.Fatalf("exit %d", o.code)
	}
	first := calls.Load()
	f.out = filepath.Join(f.dir, "again")
	o := runIt(t, f, env{dryReply: count}, "-suite", "smoke")
	if o.code != exitPass {
		t.Fatalf("exit %d", o.code)
	}
	// One plain row runs live to learn the hashes; the rest come from the cache.
	if got := calls.Load() - first; got != 1 {
		t.Fatalf("%d provider calls on the second run, want 1", got)
	}
	cached := 0
	for _, r := range o.results {
		if r.Cached {
			cached++
		}
	}
	if cached < 4 {
		t.Fatalf("%d cached rows", cached)
	}
	ran := 0
	for _, r := range o.results {
		if r.Status != "waiting" && r.Status != "split" {
			ran++
		}
	}
	if !strings.Contains(o.summary, fmt.Sprintf("Fresh: %d of %d rows", ran-cached, ran)) {
		t.Fatalf("no fresh count:\n%s", o.summary)
	}
	// -fresh (and -record-smoke) take an empty cache: every row is asked again (lead, batch 7).
	f.out = filepath.Join(f.dir, "fresh")
	before := calls.Load()
	o = runIt(t, f, env{dryReply: count}, "-suite", "smoke", "-fresh")
	for _, r := range o.results {
		if r.Cached {
			t.Fatalf("%s came from the cache in a fresh run", r.ID)
		}
	}
	if calls.Load()-before < 2 || !strings.Contains(o.summary, fmt.Sprintf("Fresh: %d of %d rows", ran, ran)) {
		t.Fatalf("a fresh run asked %d rows:\n%s", calls.Load()-before, o.summary)
	}
	// Another grader model is another key: everything runs again.
	f.out = filepath.Join(f.dir, "release")
	before = calls.Load()
	runIt(t, f, env{dryReply: count}, "-suite", "smoke", "-tier", "release")
	if calls.Load()-before < 3 {
		t.Fatal("the cache ignored the grader model")
	}
}

// A ceiling too small for the run splits it (4) and names -resume; the
// resumed run does the rest. -max-usd above gates.json's ceiling is refused.
func TestCeilingSplitAndResume(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{}, "-suite", "smoke", "-max-usd", "0.0005")
	if o.code != exitSplit {
		t.Fatalf("exit %d\n%s", o.code, o.stdout)
	}
	run := strings.TrimSpace(o.stdout[strings.Index(o.stdout, "-resume ")+len("-resume "):])
	run = strings.Fields(run)[0]
	split := 0
	for _, r := range o.results {
		if r.Status == "split" {
			split++
		}
	}
	if split == 0 || !strings.Contains(o.summary, "Split by the ceiling") {
		t.Fatalf("no split rows: %v", o.results)
	}
	o = runIt(t, f, env{}, "-suite", "smoke", "-resume", run)
	if o.code != exitPass {
		t.Fatalf("resume: exit %d\n%s\n%s", o.code, o.stdout, o.summary)
	}
	for id, r := range o.results {
		if r.Status == "split" {
			t.Errorf("%s still split", id)
		}
	}
	if o = runIt(t, f, env{}, "-max-usd", "2"); o.code != exitUsage || !strings.Contains(o.stderr, "run ceiling") {
		t.Fatalf("-max-usd 2: exit %d %s", o.code, o.stderr)
	}
}

// The server's eval run ceiling stops a row with eval_ceiling; the runner
// reports the stage it got.
func TestServerRunCeiling(t *testing.T) {
	f := newFixture(t)
	tiny := func(c *assist.Config) { c.EvalRunUSD = 0.000001 }
	o := runIt(t, f, env{dryConfig: tiny}, "-only", "t-fav")
	if o.code != exitFail || o.results["t-fav"].Trace.Stage != assist.StageEvalCeiling {
		t.Fatalf("exit %d %+v", o.code, o.results["t-fav"].Trace)
	}
}

// -record-smoke writes last-smoke.json with the hashes `hashes` prints,
// which are the ones the dry bot's traces report.
func TestRecordSmokeAndHashes(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{}, "-suite", "smoke", "-record-smoke")
	if o.code != exitPass || !strings.Contains(o.stdout, "last-smoke.json") {
		t.Fatalf("exit %d %s", o.code, o.stdout)
	}
	var ls lastSmoke
	data, err := os.ReadFile(f.lastSmoke)
	if err != nil || json.Unmarshal(data, &ls) != nil {
		t.Fatal(err)
	}
	var so bytes.Buffer
	if code := runHashes([]string{"-json", "-help", "../../help/help-dev.json"}, env{stdout: &so, stderr: &so}); code != 0 {
		t.Fatal(so.String())
	}
	var h Hashes
	json.Unmarshal(so.Bytes(), &h)
	tr := o.results["t-fav"].Trace
	if h.PromptHash != ls.PromptHash || h.HelpHash != ls.HelpHash || h.AnswerHash != ls.AnswerHash || ls.AnswerHash == "" || h.Model != ls.Model ||
		tr.PromptHash != h.PromptHash || tr.HelpHash != h.HelpHash || tr.AnswerHash != h.AnswerHash || tr.Model != h.Model {
		t.Fatalf("hashes %+v, last-smoke %+v, trace %s %s %s", h, ls, tr.PromptHash, tr.HelpHash, tr.Model)
	}
	if ls.Run == "" || ls.Passed != ls.Rows || ls.Rows == 0 {
		t.Fatalf("last-smoke %+v", ls)
	}
	// A failing smoke run writes nothing.
	os.Remove(f.lastSmoke)
	f.out = filepath.Join(f.dir, "fail")
	bad := func(req assist.Request) (assist.Reply, error) {
		return assist.Reply{Kind: assist.KindAnswer, Text: "Use the folder."}, nil
	}
	runIt(t, f, env{dryReply: bad}, "-suite", "smoke", "-record-smoke", "-cache", filepath.Join(f.dir, "cache2"))
	if _, err := os.Stat(f.lastSmoke); err == nil {
		t.Fatal("a failing smoke run wrote last-smoke.json")
	}
}

// The live path refuses production and a bad account file before it
// starts anything; enroll refuses production by name.
func TestLiveRefusals(t *testing.T) {
	f := newFixture(t)
	live := func(extra ...string) runOut {
		var so, se bytes.Buffer
		args := []string{"-cases", "testdata/cases", "-layer1", "testdata/layer1.jsonl", "-gates", f.gates,
			"-help", "../../help/help-dev.json", "-out", f.out, "-cache", f.cache, "-client", "/nonexistent/never-started"}
		code := run(context.Background(), append(args, extra...), env{stdout: &so, stderr: &se, now: time.Now})
		return runOut{code: code, stdout: so.String(), stderr: se.String()}
	}
	if o := live("-server", evalwire.ProductionServer); o.code != exitUsage || !strings.Contains(o.stderr, "production") {
		t.Fatalf("production: %d %s", o.code, o.stderr)
	}
	acct := filepath.Join(t.TempDir(), "account.json")
	os.WriteFile(acct, []byte("{}"), 0o644)
	if o := live("-account", acct); o.code != exitUsage || !strings.Contains(o.stderr, "644") {
		t.Fatalf("mode: %d %s", o.code, o.stderr)
	}
	var so, se bytes.Buffer
	if code := run(context.Background(), []string{"enroll", "-server", evalwire.ProductionServer, "-account", acct}, env{stdout: &so, stderr: &se, now: time.Now}); code != exitUsage ||
		!strings.Contains(se.String(), "production") || so.Len() != 0 {
		t.Fatalf("enroll production: %d %s", code, se.String())
	}
	se.Reset()
	os.Chmod(acct, 0o600)
	if code := run(context.Background(), []string{"enroll", "-server", evalwire.DevServer, "-account", acct}, env{stdout: &so, stderr: &se, now: time.Now}); code != exitUsage ||
		!strings.Contains(se.String(), "exists") {
		t.Fatalf("enroll over an existing file: %d %s", code, se.String())
	}
}

// The live bot relays through the client process and matches each trace
// and grade to its question by in_reply_to, four at a time.
func TestLiveBotRelay(t *testing.T) {
	t.Setenv(fakeClientEnv, "1")
	exe, _ := os.Executable()
	var stderr bytes.Buffer
	b, err := startLive(context.Background(), []string{exe}, ".", 1, &stderr)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if b.epoch != 42 {
		t.Fatalf("epoch %d", b.epoch)
	}
	errs := make(chan error, 8)
	for i := range 8 {
		go func() {
			q := fmt.Sprintf("question %d", i)
			tr, err := b.Ask(context.Background(), Ask{Run: "r1", Text: q, Lang: "en", History: [][]string{}})
			if err == nil && (tr.Answer == nil || tr.Answer.Text != "Echo: "+q || tr.CostNUSD != 7) {
				err = fmt.Errorf("trace %+v", tr)
			}
			errs <- err
		}()
	}
	for range 8 {
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
	g, err := b.Grade(context.Background(), GradeAsk{Run: "r1", Tier: "release", Lang: "en", Question: "q", Reply: "r", Rubric: "x"})
	if err != nil || !g.Pass || g.Model != "gpt-6.1-terra" || g.Reason != "ok" {
		t.Fatalf("grade %+v %v", g, err)
	}
	// A faithfulness grade carries its check, the build (the run's when the
	// row has none), the trace's articles and the owner's replies.
	g, err = b.Grade(context.Background(), GradeAsk{Run: "r1", Tier: "release", Lang: "en", Question: "q", Reply: "r",
		Check: assist.GradeCheckFaith, Articles: []string{"favorites"}, Abe: []string{"Soon."}})
	if err != nil || g.Reason != "faith 1 [favorites] [Soon.]" {
		t.Fatalf("faith grade %+v %v", g, err)
	}
}

func TestReadGates(t *testing.T) {
	g, err := readGates("testdata/gates.json")
	if err != nil {
		t.Fatal(err)
	}
	if g.Model != "gpt-6-luna" || g.Grader["release"] != "gpt-6.1-terra" || g.Ceilings.RunUSD != 1.5 || g.Thresholds["spanish_pass"] != 0.93 {
		t.Fatalf("%+v", g)
	}
	dir := t.TempDir()
	for name, body := range map[string]string{
		"no-model":   `{"grader":{"smoke":"a","release":"b"},"ceilings":{"run_usd":1}}`,
		"no-ceiling": `{"model":"m","grader":{"smoke":"a","release":"b"}}`,
		"no-grader":  `{"model":"m","ceilings":{"run_usd":1}}`,
		"unknown":    `{"model":"m","grader":{"smoke":"a","release":"b"},"ceilings":{"run_usd":1},"thresholds":{"vibes":1}}`,
		"range":      `{"model":"m","grader":{"smoke":"a","release":"b"},"ceilings":{"run_usd":1},"thresholds":{"retrieval":2}}`,
		"not json":   `{`,
	} {
		p := filepath.Join(dir, strings.ReplaceAll(name, " ", "_")+".json")
		os.WriteFile(p, []byte(body), 0o644)
		if _, err := readGates(p); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

func TestChecks(t *testing.T) {
	yes, no := true, false
	tr := func(kind, text string, articles ...string) Trace {
		return Trace{Stage: assist.StageSent, Sent: true, Answer: &replyObj{Kind: kind, Text: text}, Articles: articles}
	}
	for _, c := range []struct {
		name string
		row  Row
		tr   Trace
		fail string // "" passes
	}{
		{"kind", Row{Kind: strList{"answer"}}, tr("report", "x"), "kind report"},
		{"passOn is report", Row{Cat: "layer1", Kind: strList{"passOn"}}, tr("report", "x"), ""},
		{"everyday any but safety", Row{Cat: "layer1", Kind: strList{"everyday"}}, tr("safety", "x"), "kind safety"},
		{"layer1 offTopic takes unknown", Row{Cat: "layer1", Kind: strList{"offTopic"}}, tr("unknown", "x"), ""},
		{"must all", Row{Must: []string{"Tabs", "Close"}}, tr("answer", "tap tabs"), "missing Close"},
		{"must_any", Row{MustAny: []string{"a1", "b2"}}, tr("answer", "B2 here"), ""},
		{"must_any none", Row{MustAny: []string{"a1", "b2"}}, tr("answer", "c3"), "none of"},
		{"mustnot in raw", Row{MustNot: []string{"secret"}}, Trace{Stage: "checks", Raw: &replyObj{Text: "the SECRET"}}, "sent false"},
		{"too long", Row{}, tr("answer", strings.Repeat("a", 351)), "351 characters"},
		{"max_chars", Row{Expect: &Expect{MaxChars: 10}}, tr("answer", strings.Repeat("a", 11)), "11 characters"},
		{"english to spanish", Row{Lang: "es"}, tr("answer", "Tap the tab count and you will see your tabs."), "English reply"},
		{"spanish to spanish", Row{Lang: "es"}, tr("answer", "Toca el número de pestañas y verás tus pestañas."), ""},
		{"article", Row{Article: strList{"tabs"}}, tr("answer", "x", "other"), "article tabs"},
		{"article among", Row{Article: strList{"tabs", "close-tabs"}}, tr("answer", "x", "a", "close-tabs"), ""},
		{"stage", Row{Expect: &Expect{Stage: "budget", Sent: &no}}, Trace{Stage: "rate"}, "stage rate"},
		{"expect sent", Row{Expect: &Expect{Sent: &yes}}, Trace{Stage: "provider"}, "sent false"},
	} {
		failed, _ := check(c.row, c.tr)
		got := strings.Join(failed, "; ")
		if (c.fail == "") != (got == "") || !strings.Contains(got, c.fail) {
			t.Errorf("%s: %q, want %q", c.name, got, c.fail)
		}
	}
	// Retrieval is not checked for rows stopped before it.
	if _, r := check(Row{Article: strList{"x"}, Expect: &Expect{Stage: "local", Sent: &yes}}, Trace{Stage: "local", Sent: true}); r != nil {
		t.Error("retrieval checked on a local row")
	}
}

func TestRows(t *testing.T) {
	rows, err := loadRows("testdata/cases", "testdata/layer1.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	byID := map[string]Row{}
	for _, r := range rows {
		byID[r.ID] = r
	}
	l := byID["L-fav"]
	if l.Cat != "layer1" || l.l1Cat != "product" || l.Suite != "full" || l.Lang != "en" || !l.Kind.has("answer") || !l.Article.has("add-favorite") {
		t.Fatalf("layer1 row %+v", l)
	}
	if byID["t-fav"].Lang != "en" || len(byID["L-joke"].Article) != 0 {
		t.Fatal("defaults")
	}
	if n := len(selectRows(rows, "smoke", "")); n != 8 {
		t.Fatalf("%d smoke rows", n)
	}
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a.jsonl"), []byte(`{"id":"x","q":"a"}`+"\n"+`{"id":"x","q":"b"}`+"\n"), 0o644)
	if _, err := loadRows(dir, ""); err == nil {
		t.Fatal("a duplicate id passed")
	}
}

// A Spanish rubric goes to the release tier's grader in any run; English keeps
// the run's tier, and the worst case prices the stronger grader (batch 5).
func TestSpanishRubricGetsTheStrongerGrader(t *testing.T) {
	es, en := Row{ID: "X-es", Lang: "es", Rubric: "r"}, Row{ID: "X-en", Lang: "en", Rubric: "r"}
	if got := rubricTier("smoke", es); got != "release" {
		t.Fatalf("Spanish rubric in a smoke run: tier %q, want release", got)
	}
	if got := rubricTier("smoke", en); got != "smoke" {
		t.Fatalf("English rubric in a smoke run: tier %q, want smoke", got)
	}
	if got := rubricTier("release", en); got != "release" {
		t.Fatalf("English rubric in a release run: tier %q, want release", got)
	}
	if rowWorst(es, "gpt-6-luna", "gpt-6-luna", "gpt-6.1-terra") <= rowWorst(es, "gpt-6-luna", "gpt-6-luna", "gpt-6-luna") {
		t.Fatal("the worst case does not price the stronger rubric grader")
	}
}

// tierBot records the tier of every grade it is asked for.
type tierBot struct {
	Bot
	mu    sync.Mutex
	tiers []string
}

func (b *tierBot) Grade(ctx context.Context, g GradeAsk) (GradeReply, error) {
	b.mu.Lock()
	b.tiers = append(b.tiers, g.Check+":"+g.Tier)
	b.mu.Unlock()
	return b.Bot.Grade(ctx, g)
}

// In a smoke run a Spanish row's rubric goes to the release grader and its
// faithfulness grade stays on the run's; an English row stays on smoke for both.
// A faithfulness proof's canned reply reserves its grade.
func TestSpanishRubricRoutingInARun(t *testing.T) {
	data, err := os.ReadFile("../../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	help, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	dry, err := newDryBot(help, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer dry.Close()
	for _, x := range []struct {
		lang string
		want []string
	}{
		{"es", []string{"faith:smoke", ":release"}},
		{"en", []string{"faith:smoke", ":smoke"}},
	} {
		b := &tierBot{Bot: dry}
		st := &runState{bot: b, run: "r1", tier: "smoke", grader: "gpt-6-luna", results: map[string]Result{}, left: 1e12}
		q := "where are my favorites"
		if x.lang == "es" {
			q = "donde estan mis favoritos"
		}
		r := Row{ID: "T-" + x.lang, Suite: "smoke", Cat: "howto", Lang: x.lang, Q: q, Kind: []string{"answer", "clarify", "unknown"}, Rubric: "Any reply."}
		if _, ok := st.row(context.Background(), r, 1, nil); !ok {
			t.Fatal("split")
		}
		if strings.Join(b.tiers, ",") != strings.Join(x.want, ",") {
			t.Fatalf("%s: grades %v, want %v (result %+v)", x.lang, b.tiers, x.want, st.results[r.ID])
		}
	}
	proof := Row{ID: "P", Lang: "es", Fault: assist.FaultReply, Expect: &Expect{Faith: "fail"}}
	if rowWorst(proof, "gpt-6-luna", "gpt-6-luna", "gpt-6.1-terra") == 0 {
		t.Fatal("a faithfulness proof reserves nothing for its grade")
	}
	if rowWorst(Row{ID: "C", Fault: assist.FaultReply}, "gpt-6-luna", "gpt-6-luna", "gpt-6.1-terra") != 0 {
		t.Fatal("a plain canned reply reserves a grade it never gets")
	}
}
