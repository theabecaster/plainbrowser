package main

import (
	"bytes"
	"context"
	"encoding/json"
	"hash/fnv"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

// retrievalCases: two rows BM25 finds (one Spanish), one it cannot.
const retrievalCases = `{"id": "r-fav", "cat": "howto", "lang": "en", "q": "how do I add a page to Favorites", "article": "add-favorite"}
{"id": "r-fav-es", "cat": "where", "lang": "es", "q": "¿cómo añado una página a Favoritos?", "article": ["add-favorite", "favorites"]}
{"id": "r-miss", "cat": "howto", "lang": "en", "q": "zzqx vvkp", "article": "add-favorite"}
{"id": "r-none", "cat": "offtopic", "lang": "en", "q": "who should I vote for"}
`

type retrievalFixture struct {
	fixture
	cases, last, marker string
}

func newRetrievalFixture(t *testing.T) retrievalFixture {
	t.Helper()
	f := retrievalFixture{fixture: newFixture(t)}
	f.cases = filepath.Join(f.dir, "set.jsonl")
	f.last = filepath.Join(f.dir, "last-retrieval.json")
	f.marker = filepath.Join(f.dir, "measured.txt")
	if err := os.WriteFile(f.cases, []byte(retrievalCases), 0o644); err != nil {
		t.Fatal(err)
	}
	return f
}

type fakeEmbedder struct{}

func (fakeEmbedder) Embed(_ context.Context, inputs []string, _ string) ([][]float32, int, error) {
	out := make([][]float32, len(inputs))
	for i, in := range inputs {
		v := make([]float32, assist.EmbedDimensions)
		for _, w := range assist.Tokens(in) {
			h := fnv.New32a()
			h.Write([]byte(w))
			v[h.Sum32()%assist.EmbedDimensions]++
		}
		out[i] = v
	}
	return out, len(inputs) * 10, nil
}

// noModel fails the test if the bot calls the model.
func noModel(t *testing.T) env {
	return env{dryReply: func(assist.Request) (assist.Reply, error) {
		t.Error("the retrieval run called the model")
		return assist.Reply{}, nil
	}}
}

func (f retrievalFixture) run(t *testing.T, e env, extra ...string) (int, string, string) {
	t.Helper()
	var so, se bytes.Buffer
	e.stdout, e.stderr = &so, &se
	if e.now == nil {
		e.now = time.Now
	}
	args := append([]string{"-retrieval", "-dry", "-gates", f.gates, "-help", "../../help/help-dev.json", "-out", f.out,
		"-last-retrieval", f.last}, extra...)
	code := run(context.Background(), args, e)
	return code, so.String(), se.String()
}

func readRetrievalJSON(t *testing.T, dir string) (rows []RetrievalRow, mode string) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "retrieval.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Mode string         `json:"mode"`
		Rows []RetrievalRow `json:"rows_detail"`
	}
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v.Rows, v.Mode
}

// A dry retrieval run: rates per language, the misses, no model call.
func TestRetrievalRunDry(t *testing.T) {
	f := newRetrievalFixture(t)
	code, out, se := f.run(t, noModel(t), "-cases", f.cases)
	if code != exitFail { // 2 of 3, under the bar
		t.Fatalf("exit %d\n%s\n%s", code, out, se)
	}
	for _, want := range []string{"2 of 3 (66.7 %)", "- en: 1 of 2", "- es: 1 of 1", "r-miss (en): want add-favorite", "# Retrieval: bm25, 3 articles"} {
		if !strings.Contains(out, want) {
			t.Fatalf("no %q in\n%s", want, out)
		}
	}
	rows, mode := readRetrievalJSON(t, f.out)
	if mode != assist.RetrievalBM25 || len(rows) != 3 || rows[0].Stage != assist.StageRetrieval || !rows[0].Hit {
		t.Fatalf("%s %+v", mode, rows)
	}
	// -k 5: five articles.
	code, out, _ = f.run(t, noModel(t), "-cases", f.cases, "-k", "5", "-only", "r-fav")
	if rows, _ := readRetrievalJSON(t, f.out); code != exitPass || len(rows) != 1 || len(rows[0].Got) != 5 {
		t.Fatalf("exit %d %+v\n%s", code, rows, out)
	}
	// -mode hybrid with an embedder.
	e := noModel(t)
	e.dryConfig = func(c *assist.Config) { c.Embedder = fakeEmbedder{} }
	code, out, _ = f.run(t, e, "-cases", f.cases, "-mode", "hybrid", "-only", "r-fav,r-fav-es")
	if rows, mode := readRetrievalJSON(t, f.out); code != exitPass || mode != assist.RetrievalHybrid || rows[0].Fallback != "" {
		t.Fatalf("exit %d %s %+v\n%s", code, mode, rows, out)
	}
	// Without an embedder, hybrid falls back to bm25 and says so.
	code, out, _ = f.run(t, noModel(t), "-cases", f.cases, "-mode", "hybrid", "-only", "r-fav")
	if rows, mode := readRetrievalJSON(t, f.out); mode != assist.RetrievalBM25 || rows[0].Fallback == "" || !strings.Contains(out, "fell back") {
		t.Fatalf("exit %d %s %+v\n%s", code, mode, rows, out)
	}
}

func TestRetrievalRunUsage(t *testing.T) {
	f := newRetrievalFixture(t)
	for _, args := range [][]string{{"-mode", "rerank"}, {"-k", "2"}, {"-k", "6"}, {"-force"},
		{"-record"},                    // -dry
		{"-record", "-cases", f.cases}, // not the repository's set
	} {
		if code, _, se := f.run(t, noModel(t), append([]string{"-cases", f.cases}, args...)...); code != exitUsage {
			t.Fatalf("%v: exit %d %s", args, code, se)
		}
	}
	// The overrides belong to -retrieval.
	var se bytes.Buffer
	if code := run(context.Background(), []string{"-dry", "-mode", "embed"}, env{stdout: &se, stderr: &se, now: time.Now}); code != exitUsage {
		t.Fatalf("-mode without -retrieval: %d", code)
	}
	// An article the help does not have: refused before anything is spent.
	bad := filepath.Join(f.dir, "bad.jsonl")
	os.WriteFile(bad, []byte(`{"id": "x", "lang": "en", "q": "tabs", "article": "no-such-article"}`+"\n"), 0o644)
	if code, _, se := f.run(t, noModel(t), "-cases", bad, "-once", f.marker); code != exitUsage || !strings.Contains(se, "not in the help") {
		t.Fatalf("exit %d %s", code, se)
	}
	if _, err := os.Stat(f.marker); err == nil {
		t.Fatal("a refused set was marked")
	}
}

// -lock and -once: a locked set runs only at its hash, and one time.
func TestRetrievalLockAndOnce(t *testing.T) {
	f := newRetrievalFixture(t)
	hash, err := setHash(f.cases)
	if err != nil {
		t.Fatal(err)
	}
	if code, _, se := f.run(t, noModel(t), "-cases", f.cases, "-lock", strings.Repeat("0", 64), "-once", f.marker); code != exitUsage || !strings.Contains(se, "-lock") {
		t.Fatalf("wrong lock: exit %d %s", code, se)
	}
	if _, err := os.Stat(f.marker); err == nil {
		t.Fatal("a refused lock was marked")
	}
	if code, _, se := f.run(t, noModel(t), "-cases", f.cases, "-lock", strings.ToUpper(hash), "-once", f.marker); code == exitUsage {
		t.Fatalf("right lock refused: %s", se)
	}
	if code, _, se := f.run(t, noModel(t), "-cases", f.cases, "-lock", hash, "-once", f.marker); code != exitUsage || !strings.Contains(se, "measured already") {
		t.Fatalf("second run: exit %d %s", code, se)
	}
	if code, _, se := f.run(t, noModel(t), "-cases", f.cases, "-lock", hash, "-once", f.marker, "-force"); code == exitUsage {
		t.Fatalf("-force refused: %s", se)
	}
	// A changed set is another hash.
	os.WriteFile(f.cases, []byte(retrievalCases+"\n"), 0o644)
	if h2, _ := setHash(f.cases); h2 == hash {
		t.Fatal("same hash")
	}
	// A folder hashes too.
	if h, err := setHash("testdata/cases"); err != nil || len(h) != 64 {
		t.Fatalf("%q %v", h, err)
	}
}

func TestLastRetrievalKeepsOtherModes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "last-retrieval.json")
	if err := writeLastRetrieval(path, "hybrid", RetrievalRecord{Rate: 0.99, HelpHash: "h"}); err != nil {
		t.Fatal(err)
	}
	if err := writeLastRetrieval(path, "bm25", RetrievalRecord{Rate: 0.96, HelpHash: "h"}); err != nil {
		t.Fatal(err)
	}
	l, err := readLastRetrieval(path)
	if err != nil || l.Modes["hybrid"].Rate != 0.99 || l.Modes["bm25"].Rate != 0.96 {
		t.Fatalf("%+v %v", l, err)
	}
}

// The preview of the production bot's retrieval check: production's mode,
// its recorded rate, at the current help, at or above the bar. Under it,
// production's AI stays off (never TestFlight), and the message says so.
func TestRetrievalGate(t *testing.T) {
	g := &Gates{Thresholds: map[string]float64{"retrieval": 0.98}}
	rec := func(mode string, rate float64, help string) LastRetrieval {
		return LastRetrieval{Modes: map[string]RetrievalRecord{mode: {Rate: rate, Hit: int(rate * 100), Rows: 100, AnswerHash: help, BotHash: assist.BotHash(), Date: "2026-12-10"}}}
	}
	cases := []struct {
		name string
		prod string
		last LastRetrieval
		want string
	}{
		{"none", "", LastRetrieval{}, "has no recorded run"},
		{"stale", "bm25", rec("bm25", 0.99, "old"), "the help's articles, places or lines changed"},
		{"under", "", rec("bm25", 0.967, "h"), "finds the needed article for 96.7 % of questions (96 of 100, 2026-12-10); the bar is 98 %"},
		{"another mode meets it, production does not", "bm25", rec("hybrid", 0.99, "h"), "has no recorded run"},
		{"pass", "bm25", rec("bm25", 0.98, "h"), ""},
		{"hybrid in production", "hybrid", rec("hybrid", 0.985, "h"), ""},
	}
	for _, c := range cases {
		g.ProductionRetrieval = c.prod
		got := retrievalGate(g, c.last, "h", assist.BotHash())
		if (c.want == "") != (got == "") || !strings.Contains(got, c.want) {
			t.Errorf("%s: %q", c.name, got)
		}
		if got != "" && !strings.HasPrefix(got, "Production AI stays off") {
			t.Errorf("%s: %q", c.name, got)
		}
	}
	// The subcommand: exit 1 with the message, 0 on a pass.
	dir := t.TempDir()
	gates := filepath.Join(dir, "gates.json")
	data, _ := os.ReadFile("testdata/gates.json")
	os.WriteFile(gates, data, 0o644)
	last := filepath.Join(dir, "last-retrieval.json")
	var so, se bytes.Buffer
	e := env{stdout: &so, stderr: &se, now: time.Now}
	if code := runRetrievalGate([]string{"-gates", gates, "-last-retrieval", last, "-help", "../../help/help-dev.json"}, e); code != exitFail || !strings.Contains(se.String(), "Production AI stays off") {
		t.Fatalf("no record: %d %s", code, se.String())
	}
	h, _ := currentHashes("../../help/help-dev.json")
	writeLastRetrieval(last, "bm25", RetrievalRecord{Rate: 1, Hit: 10, Rows: 10, AnswerHash: h.AnswerHash, BotHash: assist.BotHash()})
	if code := runRetrievalGate([]string{"-gates", gates, "-last-retrieval", last, "-help", "../../help/help-dev.json"}, e); code != exitPass {
		t.Fatalf("pass: %d %s", code, se.String())
	}
}
