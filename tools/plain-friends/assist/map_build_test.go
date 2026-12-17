package assist

import (
	"strings"
	"testing"
)

// REL-034 (smoke-34, 2026-12-17): on a build where dictation is newer, the
// map's dictation row never reaches the model; the rest of the map does.
func TestMapLeavesOutANewerFeature(t *testing.T) {
	h, ok := FixtureHelp(devHelp(t), 2600000100)
	if !ok {
		t.Fatal("no fixture help")
	}
	q := "can i search by talking instead of typing"
	req := BuildRequest(h, q, "en", nil)
	req.Releases = SelectReleasesAsked(h.Releases, 2600000100, nil, "dictate", true)
	if !newerArticles(req.Releases)["dictate"] {
		t.Fatalf("dictate is not newer for the fixture build: %+v", req.Releases)
	}
	var dictation MapRow
	for _, r := range devHelp(t).Map { // the map is the newest build's (a fixture help has none)
		if r.Article == "dictate" {
			dictation = r
			break
		}
	}
	if dictation.Article == "" {
		t.Fatal("the map has no dictation row")
	}
	rows := MapForBuild(append([]MapRow{dictation}, req.Map...), req.Releases)
	for _, r := range rows {
		if r.Article == "dictate" {
			t.Fatalf("a newer feature's row stayed: %+v", r)
		}
	}
	if strings.Contains(Prompt(Request{Lang: "en", Map: []MapRow{dictation}, Releases: req.Releases}), dictation.Does) {
		t.Fatal("the prompt shows the newer feature's map row")
	}
	// The person's own build keeps its rows.
	if got := MapForBuild([]MapRow{dictation}, Releases{}); len(got) != 1 {
		t.Fatalf("no notes: %v", got)
	}
}
