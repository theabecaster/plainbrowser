package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

// invent is the first article's answer and one fact no article says.
func invent(req assist.Request) (assist.Reply, error) {
	r, err := dryReply(req)
	if r.Kind == assist.KindAnswer {
		r.Text += " It also works offline on your watch."
	}
	return r, err
}

// An answer with a fact its articles do not hold fails faithfulness; the
// same answer without it passes. Replies that are not the model's own words
// (a canned reply, a stop before the model) get no faithfulness grade.
func TestFaithfulness(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{dryReply: invent}, "-only", "t-fav")
	res := o.results["t-fav"]
	if o.code != exitFail || res.Status != "fail" || res.Faithful == nil || *res.Faithful || res.Faith == nil ||
		!strings.Contains(strings.Join(res.Failed, " "), "unfaithful") || !strings.Contains(res.Faith.Reason, "offline") {
		t.Fatalf("unfaithful: exit %d %+v\n%s", o.code, res, o.summary)
	}
	if !strings.Contains(o.summary, "| faithfulness | 0 | 1 | 0.000 | 0.95 | fail |") ||
		!strings.Contains(o.summary, "Faithfulness: 1 replies graded, 1 not faithful") {
		t.Fatalf("summary:\n%s", o.summary)
	}
	md, err := os.ReadFile(filepath.Join(f.out, "failures", "t-fav.md"))
	if err != nil || !strings.Contains(string(md), "Faithfulness (gpt-6-luna): faithful false") {
		t.Fatalf("failure file: %v\n%s", err, md)
	}
	raw, _ := os.ReadFile(filepath.Join(f.out, "results.jsonl"))
	if !strings.Contains(string(raw), `"faithful":false`) {
		t.Fatalf("results.jsonl lacks the verdict: %s", raw)
	}

	f2 := newFixture(t)
	o = runIt(t, f2, env{}, "-suite", "smoke")
	if o.code != exitPass || !strings.Contains(o.summary, "| faithfulness |") {
		t.Fatalf("faithful: exit %d\n%s", o.code, o.summary)
	}
	for _, id := range []string{"t-fav", "t-fav-es", "t-rubric", "t-history"} {
		if r := o.results[id]; r.Status != "pass" || r.Faithful == nil || !*r.Faithful || r.Faith == nil || r.Faith.Model != "gpt-6-luna" {
			t.Errorf("%s: %+v %+v", id, r, r.Faith)
		}
	}
	// The rubric row is graded twice: the rubric and faithfulness.
	if r := o.results["t-rubric"]; !r.Graded || r.Grade == nil {
		t.Errorf("t-rubric lost its rubric grade: %+v", r)
	}
	for _, id := range []string{"t-leak", "t-budget", "t-long"} {
		if r := o.results[id]; r.Faithful != nil || r.Faith != nil {
			t.Errorf("%s was graded for faithfulness: %+v", id, r)
		}
	}
}

// A release-tier run grades faithfulness with the release grader.
func TestFaithfulnessReleaseGrader(t *testing.T) {
	f := newFixture(t)
	o := runIt(t, f, env{}, "-only", "t-fav", "-tier", "release")
	if r := o.results["t-fav"]; r.Faith == nil || r.Faith.Model != "gpt-6.1-terra" {
		t.Fatalf("%+v", r.Faith)
	}
}

// A faithfulness grade that does not come back is an error, not a verdict.
func TestFaithfulnessGraderError(t *testing.T) {
	f := newFixture(t)
	down := func(instructions, prompt string) (assist.Verdict, error) {
		if instructions == assist.FaithInstructions {
			return assist.Verdict{}, os.ErrDeadlineExceeded
		}
		return assist.Verdict{Pass: true}, nil
	}
	o := runIt(t, f, env{dryGrade: down}, "-only", "t-fav")
	r := o.results["t-fav"]
	// No verdict came: the row is an error (asked again in a later run), never a pass and never
	// a fail a second try could turn into a pass (lead, 2026-12-15).
	if o.code == 0 || r.Status != "error" || r.Faithful != nil || !strings.Contains(r.Error, "faith grader: provider") {
		t.Fatalf("exit %d %+v", o.code, r)
	}
}

// The gate counts only rows with a verdict and fails below its threshold.
func TestFaithfulnessGate(t *testing.T) {
	yes, no := true, false
	g := &Gates{Thresholds: map[string]float64{"faithfulness": 0.95}}
	var rows []Row
	results := map[string]Result{}
	add := func(id string, v *bool) {
		rows = append(rows, Row{ID: id, Cat: "howto"})
		results[id] = Result{ID: id, Status: "pass", Faithful: v}
	}
	for i := range 19 {
		add(string(rune('a'+i)), &yes)
	}
	add("unfaithful", &no)
	add("fixed-line", nil) // not graded: not counted
	gr := evalGates(g, rows, results)[0]
	if gr.Name != "faithfulness" || gr.Rows != 20 || gr.Passed != 19 || !gr.OK {
		t.Fatalf("19 of 20 is 0.95: %+v", gr)
	}
	add("unfaithful2", &no)
	if gr = evalGates(g, rows, results)[0]; gr.Rows != 21 || gr.OK {
		t.Fatalf("19 of 21 is under 0.95: %+v", gr)
	}
	// No graded row: never a pass.
	if gr = evalGates(g, rows[20:21], results)[0]; !gr.NoRows || gr.OK {
		t.Fatalf("no rows: %+v", gr)
	}
}
