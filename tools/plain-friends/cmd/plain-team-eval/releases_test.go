package main

import (
	"bytes"
	"context"
	"os"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

// Release rows carry a fixture build (docs/research/team-assistant-next.md §1).
func TestReleaseRowsLoad(t *testing.T) {
	rows, err := loadRows("../../eval/cases", "")
	if err != nil {
		t.Fatal(err)
	}
	n, es := 0, 0
	for _, r := range rows {
		if r.Cat != "release" {
			if r.Build != 0 {
				t.Fatalf("%s: a build outside the release rows", r.ID)
			}
			continue
		}
		n++
		if r.lang() == "es" {
			es++
		}
		if !assist.IsFixtureBuild(r.Build) {
			t.Fatalf("%s: build %d is not a fixture build", r.ID, r.Build)
		}
	}
	if n < 25 || es < 10 {
		t.Fatalf("%d release rows, %d Spanish", n, es)
	}
	if !gateGroups["release_pass"](Row{Cat: "release"}) {
		t.Fatal("release rows are not gated")
	}
}

// The dry bot asks with the row's build: a fixture build gets its own help
// and release notes; no build is the run's (1), which the notes cannot place.
func TestRowBuildReachesTheDryBot(t *testing.T) {
	data, err := os.ReadFile("../../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	help, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	b, err := newDryBot(help, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	ctx := context.Background()
	tr, err := b.Ask(ctx, Ask{Run: "r1", Text: "can plain translate this page", Lang: "en", History: [][]string{}, Build: 2600000100})
	if err != nil {
		t.Fatal(err)
	}
	if tr.HelpBuild != 2600000100 || len(tr.Releases) == 0 || strings.Contains(strings.Join(tr.Articles, " "), "translate") {
		t.Fatalf("fixture build: help %d, releases %v, articles %v", tr.HelpBuild, tr.Releases, tr.Articles)
	}
	tr, err = b.Ask(ctx, Ask{Run: "r1", Text: "can plain translate this page", Lang: "en", History: [][]string{}})
	if err != nil {
		t.Fatal(err)
	}
	if tr.HelpBuild != 0 || len(tr.Releases) != 0 {
		t.Fatalf("no build: help %d, releases %v", tr.HelpBuild, tr.Releases)
	}
}

// The live bot sends the row's build in team_q, else the run's -build.
func TestRowBuildReachesTheLiveBot(t *testing.T) {
	t.Setenv(fakeClientEnv, "1")
	exe, _ := os.Executable()
	var stderr bytes.Buffer
	b, err := startLive(context.Background(), []string{exe}, ".", 7, &stderr)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	for _, tc := range []struct{ row, want int64 }{{2600000300, 2600000300}, {0, 7}} {
		tr, err := b.Ask(context.Background(), Ask{Run: "r1", Text: "q", Lang: "en", History: [][]string{}, Build: tc.row})
		if err != nil {
			t.Fatal(err)
		}
		if tr.HelpBuild != tc.want {
			t.Fatalf("row build %d: team_q said %d, want %d", tc.row, tr.HelpBuild, tc.want)
		}
	}
}
