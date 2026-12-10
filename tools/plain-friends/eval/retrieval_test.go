// Package eval holds Plain Team's eval cases (cases/*.jsonl) and gates
// (gates.json). This test is the retrieval gate (owner, 2026-12-10): for each
// case that names the article it needs, that article must be among the three
// the bot sends the model. Retrieval is the bot's own code (assist.Help.Retrieve
// over the committed help bundle), so the gate runs offline, with no key and
// no server, on every `go test`. A release row's `build` is a fixture build
// (assist.FixtureHelp): its retrieval runs over that build's help.
package eval

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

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
	Build   int64      `json:"build"`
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
	// helpFor is the help a row's question is answered from: its fixture
	// build's, or the dev bundle.
	helpFor := func(r caseRow) *assist.Help {
		if r.Build == 0 {
			return help
		}
		h, ok := assist.FixtureHelp(help, r.Build)
		if !ok {
			t.Fatalf("%s: build %d is not a fixture build", r.ID, r.Build)
		}
		return h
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
		h := helpFor(r)
		ids := map[string]bool{}
		for _, a := range h.Articles {
			ids[a.ID] = true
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
		for _, a := range h.Retrieve(r.Q, prev) {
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
	t.Logf("retrieval: %d/%d (%.1f %%), bar %.0f %%; %d lane cases waiting", hit, counted, 100*rate, 100*bar, waiting)
	if rate < bar {
		for _, m := range misses {
			t.Log("miss: " + m)
		}
		t.Fatalf("retrieval gate: %.1f %% of cases get their article among the 3 sent; the bar is %.0f %%", 100*rate, 100*bar)
	}
	for _, m := range misses {
		t.Log("miss (under the bar): " + m)
	}
}
