// Package eval holds Plain Team's eval cases (cases/*.jsonl) and gates
// (gates.json). This test is the offline retrieval gate: for each case that
// names the article it needs, is that article among the three the bot sends
// the model? Retrieval is the bot's own BM25 (assist.Help.Retrieve over the
// committed help bundle), so the gate runs offline, with no key and no
// server, on every `go test`. It fails when BM25 falls below its recorded
// baseline (retrieval-baseline.json). The 98 % bar (gates.json) is on the
// deployed retrieval, measured on dev by plain-team-eval -retrieval -record
// (last-retrieval.json), which testflight.sh checks. After a deliberate
// change to the cases or the help, re-record the baseline:
//
//	go test ./eval/ -run TestRetrievalGate -args -record-baseline
package eval

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

type caseRow struct {
	ID      string     `json:"id"`
	Cat     string     `json:"cat"`
	Lang    string     `json:"lang"`
	Q       string     `json:"q"`
	Article any        `json:"article"` // one id, or a list of ids any of which is right
	Branch  string     `json:"branch"`
	Fault   string     `json:"fault"`
	History [][]string `json:"history"`
}

func (r caseRow) articles() []string {
	switch v := r.Article.(type) {
	case string:
		if v != "" {
			return []string{v}
		}
	case []any:
		var out []string
		for _, x := range v {
			if s, ok := x.(string); ok && s != "" {
				out = append(out, s)
			}
		}
		return out
	}
	return nil
}

var recordBaseline = flag.Bool("record-baseline", false, "write retrieval-baseline.json from this run")

// baselinePath is BM25's recorded rate.
const baselinePath = "retrieval-baseline.json"

// Baseline is retrieval-baseline.json.
type Baseline struct {
	Rate     float64 `json:"rate"`
	Hit      int     `json:"hit"`
	Rows     int     `json:"rows"`
	HelpHash string  `json:"help_hash"`
	Recorded string  `json:"recorded"`
}

type gates struct {
	Thresholds map[string]float64 `json:"thresholds"`
}

func readCases(t *testing.T) []caseRow {
	t.Helper()
	files, err := filepath.Glob("cases/*.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(files)
	var rows []caseRow
	for _, f := range files {
		fh, err := os.Open(f)
		if err != nil {
			t.Fatal(err)
		}
		sc := bufio.NewScanner(fh)
		sc.Buffer(make([]byte, 1<<20), 1<<20)
		for n := 1; sc.Scan(); n++ {
			line := strings.TrimSpace(sc.Text())
			if line == "" {
				continue
			}
			var r caseRow
			if err := json.Unmarshal([]byte(line), &r); err != nil {
				t.Fatalf("%s:%d: %v", f, n, err)
			}
			rows = append(rows, r)
		}
		fh.Close()
		if err := sc.Err(); err != nil {
			t.Fatal(err)
		}
	}
	return rows
}

func TestRetrievalGate(t *testing.T) {
	data, err := os.ReadFile("../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	help, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	ids := map[string]bool{}
	for _, a := range help.Articles {
		ids[a.ID] = true
	}
	var g gates
	raw, err := os.ReadFile("gates.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &g); err != nil {
		t.Fatal(err)
	}
	bar, ok := g.Thresholds["retrieval"]
	if !ok || bar <= 0 || bar > 1 {
		t.Fatalf("gates.json: thresholds.retrieval must be in (0, 1], is %v", bar)
	}

	counted, hit, waiting := 0, 0, 0
	byLang := map[string][2]int{}
	var misses []string
	for _, r := range readCases(t) {
		want := r.articles()
		if len(want) == 0 || r.Fault == "reply" {
			continue // no article needed, or no model call to send articles to
		}
		if r.Branch != "" && r.Branch != "dev" {
			waiting++ // a lane's case waits until its articles are in the bundle
			continue
		}
		for _, w := range want {
			if !ids[w] {
				t.Errorf("%s: article %q is not in the help bundle", r.ID, w)
			}
		}
		prev := ""
		for i := len(r.History) - 1; i >= 0; i-- {
			if len(r.History[i]) == 2 && r.History[i][0] == "user" {
				prev = r.History[i][1]
				break
			}
		}
		var got []string
		for _, a := range help.Retrieve(r.Q, prev) {
			got = append(got, a.ID)
		}
		counted++
		c := byLang[r.Lang]
		c[1]++
		found := false
		for _, w := range want {
			for _, g := range got {
				found = found || g == w
			}
		}
		if found {
			hit++
			c[0]++
		} else {
			misses = append(misses, fmt.Sprintf("%s (%s): want %s, sent %s | %s", r.ID, r.Lang,
				strings.Join(want, " or "), strings.Join(got, ", "), r.Q))
		}
		byLang[r.Lang] = c
	}
	if counted == 0 {
		t.Skip("no cases with an article yet")
	}
	rate := float64(hit) / float64(counted)
	for _, lang := range []string{"en", "es"} {
		c := byLang[lang]
		if c[1] > 0 {
			t.Logf("retrieval %s: %d/%d (%.1f %%)", lang, c[0], c[1], 100*float64(c[0])/float64(c[1]))
		}
	}
	t.Logf("retrieval (bm25): %d/%d (%.1f %%); %d lane cases waiting", hit, counted, 100*rate, waiting)
	for _, m := range misses {
		t.Log("miss: " + m)
	}
	if *recordBaseline {
		b := Baseline{Rate: rate, Hit: hit, Rows: counted, HelpHash: help.Hash, Recorded: time.Now().UTC().Format("2006-01-02")}
		out, _ := json.MarshalIndent(b, "", "  ")
		if err := os.WriteFile(baselinePath, append(out, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Logf("wrote %s", baselinePath)
		return
	}
	var base Baseline
	raw, err = os.ReadFile(baselinePath)
	if err == nil {
		err = json.Unmarshal(raw, &base)
	}
	if err != nil || base.Rate <= 0 || base.Rate > 1 {
		t.Fatalf("%s: no recorded BM25 baseline (%v): go test ./eval/ -run TestRetrievalGate -args -record-baseline", baselinePath, err)
	}
	t.Logf("baseline %.1f %% (%s); the %.0f %% bar is on the deployed retrieval (plain-team-eval -retrieval -record)", 100*base.Rate, base.Recorded, 100*bar)
	if rate < base.Rate-1e-9 {
		t.Fatalf("retrieval gate: BM25 finds the article for %.1f %% of cases, below its baseline %.1f %% (%s)", 100*rate, 100*base.Rate, baselinePath)
	}
}
