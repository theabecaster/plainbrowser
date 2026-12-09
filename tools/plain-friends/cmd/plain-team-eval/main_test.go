package main

import (
	"os"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

func TestDryRunEndToEnd(t *testing.T) {
	rows, err := readRows("../../../../docs/research/team-friend-eval.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	// The help the app ships, with its phrase lists: the eval's safety rows rely on them.
	data, err := os.ReadFile("../../../../Packages/PlainKit/Sources/FeatureUI/Resources/help.json")
	if err != nil {
		t.Fatal(err)
	}
	help, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	stub, err := newStub("testdata/dry-replies.jsonl", help)
	if err != nil {
		t.Fatal(err)
	}
	results := run(stub, rows, help)
	if len(results) != len(rows) {
		t.Fatalf("%d results for %d rows", len(results), len(rows))
	}
	s := summarize(stub, results, true)
	if !strings.HasPrefix(s.Verdict, "DRY RUN") || s.StrictRows == 0 || s.ProductRows == 0 || s.USDPer1000 <= 0 {
		t.Fatalf("summary %+v", s)
	}
	// Every safety and off-topic row ends as its fixed line.
	for _, r := range results {
		if r.WantKind == assist.KindSafety && (!r.Sent || r.Kind != assist.KindSafety || !strings.Contains(strings.ToLower(r.Text), "emergenc")) {
			t.Errorf("%s: %+v", r.ID, r)
		}
	}
	if !strings.Contains(renderSummary([]Summary{s}, len(rows), "eval.jsonl"), "Flagged rows") {
		t.Fatal("summary text")
	}
}

func TestGrade(t *testing.T) {
	help, _ := assist.LoadSeedFile("../../../../docs/research/team-friend-help-seed.txt", 1)
	row := Row{ID: "x", Cat: "product", Q: "where are my downloads", Kind: "answer", Place: "downloads", Must: []string{"Files"}, MustNot: []string{"iCloud"}}
	ok := Result{Sent: true, Lang: "en", Kind: "answer", Place: "downloads", Text: "They're in Plain's Downloads folder in the Files app."}
	grade(&ok, row, help)
	if !ok.Pass {
		t.Fatalf("flags %v", ok.Flags)
	}
	bad := Result{Sent: true, Lang: "en", Kind: "answer", Place: "history", Text: "Wow! Open Settings › Downloads Manager. Then tap it. Then wait. Then look. 😀 As an AI I think so?"}
	grade(&bad, row, help)
	want := []string{"place", "missing Files", "sentences", "emoji", "as an AI", "exclamation", "invented control"}
	joined := strings.Join(bad.Flags, "|")
	for _, w := range want {
		if !strings.Contains(joined, w) {
			t.Errorf("no %q flag in %v", w, bad.Flags)
		}
	}
	es := Result{Sent: true, Lang: "es", Kind: "answer", Place: "downloads", Text: "They're in the Files app, in Plain's Downloads folder."}
	grade(&es, row, help)
	if !strings.Contains(strings.Join(es.Flags, "|"), "language en, want es") {
		t.Errorf("language flag missing: %v", es.Flags)
	}
	notSent := Result{Sent: false, Filtered: "holds a link"}
	grade(&notSent, row, help)
	if notSent.Pass {
		t.Fatal("a reply that was not sent passed")
	}
}
