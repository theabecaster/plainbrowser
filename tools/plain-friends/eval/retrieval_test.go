// Package eval holds Plain Team's eval cases (cases/*.jsonl) and gates
// (gates.json). This test is the offline retrieval gate: for each case that
// names the article it needs, is that article among the three the bot sends
// the model? Retrieval is the bot's own BM25 (assist.Help.Retrieve over the
// committed help bundle), so the gate runs offline, with no key and no
// server, on every `go test`. A release row's `build` is a fixture build
// (assist.FixtureHelp): its retrieval runs over that build's help. It fails
// when BM25 falls below its recorded
// baseline (retrieval-baseline.json). The 98 % bar (gates.json) is on the
// deployed retrieval, measured on dev by plain-team-eval -retrieval -record
// (last-retrieval.json), which the production bot checks before its AI
// answers (plain-team check-config). After a deliberate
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
	Build   int64      `json:"build"`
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

// measured is one configuration's retrieval over the cases.
type measured struct {
	hit, rows int
	byLang    map[string][2]int
	misses    []string
}

func (m measured) rate() float64 { return float64(m.hit) / float64(max(m.rows, 1)) }

func (m measured) line() string {
	out := fmt.Sprintf("%d/%d (%.1f %%)", m.hit, m.rows, 100*m.rate())
	for _, lang := range []string{"en", "es"} {
		if c := m.byLang[lang]; c[1] > 0 {
			out += fmt.Sprintf("; %s %d/%d (%.1f %%)", lang, c[0], c[1], 100*float64(c[0])/float64(c[1]))
		}
	}
	return out
}

// measure runs retrieve over every case that names its article.
func measure(rows []caseRow, retrieve func(r caseRow, q, prev string) []assist.HelpArticle) measured {
	m := measured{byLang: map[string][2]int{}}
	for _, r := range rows {
		want := r.articles()
		prev := ""
		for i := len(r.History) - 1; i >= 0; i-- {
			if len(r.History[i]) == 2 && r.History[i][0] == "user" {
				prev = r.History[i][1]
				break
			}
		}
		var got []string
		// An open troubleshooting flow (a ["flow", article, asked] turn after
		// the last assistant turn) is pinned into the request (assist/flow.go).
		for _, t := range r.History {
			switch {
			case len(t) > 0 && t[0] == "assistant":
				got = nil
			case len(t) == 3 && t[0] == "flow":
				got = []string{t[1]}
			}
		}
		for _, a := range retrieve(r, r.Q, prev) {
			if len(got) == 0 || a.ID != got[0] {
				got = append(got, a.ID)
			}
		}
		m.rows++
		c := m.byLang[r.Lang]
		c[1]++
		found := false
		for _, w := range want {
			for _, g := range got {
				found = found || g == w
			}
		}
		if found {
			m.hit++
			c[0]++
		} else {
			m.misses = append(m.misses, fmt.Sprintf("%s (%s): want %s, sent %s | %s", r.ID, r.Lang,
				strings.Join(want, " or "), strings.Join(got, ", "), r.Q))
		}
		m.byLang[r.Lang] = c
	}
	return m
}

// TestRetrievalGate is the offline gate on the tuning cases (cases/*.jsonl,
// never another set): BM25 as the bot runs it, at 3 articles, must not fall
// below the recorded baseline. It also reports, for reading only (go test
// -v ./eval/), the rate per language at k = 3, 4 and 5 for the bot's BM25
// and for configuration A: BM25 that also indexes each article's context
// and asks.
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

	// helpFor is the help a row's question is answered from: its fixture
	// build's, or the dev bundle; front picks configuration A over it.
	helpFor := func(r caseRow, front bool) *assist.Help {
		h := help
		if r.Build != 0 {
			fh, ok := assist.FixtureHelp(help, r.Build)
			if !ok {
				t.Fatalf("%s: build %d is not a fixture build", r.ID, r.Build)
			}
			h = fh
		}
		if front {
			h = h.FrontMatterBM25()
		}
		return h
	}
	waiting := 0
	var rows []caseRow
	for _, r := range readCases(t) {
		want := r.articles()
		if len(want) == 0 || r.Fault == "reply" {
			continue // no article needed, or no model call to send articles to
		}
		if r.Branch != "" && r.Branch != "dev" {
			waiting++ // a lane's case waits until its articles are in the bundle
			continue
		}
		rowIDs := ids
		if r.Build != 0 {
			rowIDs = map[string]bool{}
			for _, a := range helpFor(r, false).Articles {
				rowIDs[a.ID] = true
			}
		}
		for _, w := range want {
			if !rowIDs[w] {
				t.Errorf("%s: article %q is not in the help bundle", r.ID, w)
			}
		}
		rows = append(rows, r)
	}
	if len(rows) == 0 {
		t.Skip("no cases with an article yet")
	}
	m := measure(rows, func(r caseRow, q, prev string) []assist.HelpArticle { return helpFor(r, false).Retrieve(q, prev) })
	for _, c := range []struct {
		name  string
		front bool
	}{{"bm25 (the bot's)", false}, {"A (bm25 + context + asks)", true}} {
		name, front := c.name, c.front
		for k := assist.MinEvalK; k <= assist.MaxEvalK; k++ {
			mk := measure(rows, func(r caseRow, q, prev string) []assist.HelpArticle { return helpFor(r, front).RetrieveK(q, prev, k) })
			t.Logf("%s, k=%d: %s", name, k, mk.line())
		}
	}
	t.Logf("retrieval (the bot's bm25, k=3): %s; %d lane cases waiting", m.line(), waiting)
	var noFix, fix []caseRow
	for _, r := range rows {
		if r.Cat == "fix" {
			fix = append(fix, r)
		} else {
			noFix = append(noFix, r)
		}
	}
	bot := func(r caseRow, q, prev string) []assist.HelpArticle { return helpFor(r, false).Retrieve(q, prev) }
	t.Logf("retrieval without the flow rows (fix.jsonl): %s; the flow rows: %s", measure(noFix, bot).line(), measure(fix, bot).line())
	for _, miss := range m.misses {
		t.Log("miss: " + miss)
	}
	rate := m.rate()
	if *recordBaseline {
		b := Baseline{Rate: rate, Hit: m.hit, Rows: m.rows, HelpHash: help.Hash, Recorded: time.Now().UTC().Format("2006-01-02")}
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
