package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// The notes record: -suite notes asks the release rows only, and
// -record-notes writes last-notes.json (each build's note hash at the answer
// hash) only after a passing run and the notes' place test.
func TestRecordNotes(t *testing.T) {
	f := newFixture(t)
	cases := filepath.Join(f.dir, "cases")
	os.MkdirAll(cases, 0o755)
	os.WriteFile(filepath.Join(cases, "notes.jsonl"), []byte(
		`{"id": "r-fav", "suite": "full", "cat": "release", "lang": "en", "q": "how do I add a page to Favorites", "kind": ["answer"], "article": "add-favorite", "must_any": ["Favorite"]}`+"\n"+
			`{"id": "h-fav", "suite": "smoke", "cat": "howto", "lang": "en", "q": "how do I add a page to Favorites", "kind": ["answer"], "article": "add-favorite", "must_any": ["Favorite"]}`+"\n"), 0o644)
	notes := filepath.Join(f.dir, "last-notes.json")
	args := func(extra ...string) []string {
		a := f.args(extra...)
		for i := range a {
			if a[i] == "testdata/cases" {
				a[i] = cases
			}
		}
		return append(a, "-last-notes", notes)
	}
	if o := runIt(t, f, env{}, args("-suite", "smoke", "-record-notes")...); o.code != exitUsage {
		t.Fatalf("-record-notes without -suite notes: %d", o.code)
	}
	o := runIt(t, f, env{}, args("-suite", "notes", "-record-notes")...)
	if o.code != exitPass || len(o.results) != 1 || o.results["r-fav"].ID == "" {
		t.Fatalf("exit %d, %d rows: %s", o.code, len(o.results), o.stdout)
	}
	data, _ := os.ReadFile("../../help/help-dev.json")
	h, err := assist.ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	if p := notesPlaceProblems(h, "../../help"); len(p) > 0 {
		// The shipped notes must pass, or no record can be made after a cut.
		t.Fatalf("help-dev.json's notes fail the place test:\n%s", strings.Join(p, "\n"))
	}
	if !strings.Contains(o.stdout, "Wrote last-notes.json") {
		t.Fatalf("not written: %s", o.stdout)
	}
	var n evalgate.LastNotes
	b, _ := os.ReadFile(notes)
	if err := json.Unmarshal(b, &n); err != nil {
		t.Fatal(err)
	}
	allow := evalgate.NoteAllowed(&n, h.AnswerHash, assist.BotHash())
	shipped := 0
	for _, r := range h.Releases {
		if r.Build > 0 {
			shipped++
			if !allow(r.Build, r.Hash()) {
				t.Fatalf("note %d not in the record", r.Build)
			}
		}
	}
	if n.AnswerHash != h.AnswerHash || n.BotHash != assist.BotHash() || len(n.Notes) != shipped || n.Rows != 1 || n.Passed != 1 {
		t.Fatalf("record %+v", n)
	}
}

// The place test: a line whose article is gone, or that names a place or
// control the help lacks, fails it.
func TestNotesPlaceTest(t *testing.T) {
	data, _ := os.ReadFile("../../help/help-dev.json")
	var raw map[string]any
	json.Unmarshal(data, &raw)
	raw["releases"] = []any{map[string]any{"build": 2612161200, "version": "0.1.0", "lines": []any{
		map[string]any{"kind": "New", "article": "no-such-article", "text": "Something."},
		map[string]any{"kind": "New", "article": "", "text": "Open Settings › Zebra Mode › Stripes to turn it on."},
	}}}
	b, _ := json.Marshal(raw)
	h, err := assist.ParseHelpJSON(b)
	if err != nil {
		t.Fatal(err)
	}
	p := notesPlaceProblems(h, "")
	if len(p) != 2 || !strings.Contains(p[0], "article is not in the help") || !strings.Contains(p[1], "not in the help") {
		t.Fatalf("problems %q", p)
	}
}
