// Command plain-team-eval runs Plain Team's layer 2 eval
// (docs/research/team-friend-design.md §12): every row of the eval JSONL
// through the same retrieval, Answer call and output checks as production
// (package assist), for every provider whose key is in the environment, and
// grades the replies with the automatic checks of §12.2. The lead reads every
// reply; the checks only flag.
//
//	go run ./cmd/plain-team-eval [-eval FILE] [-bundle FILE | -seed FILE | -help-dir DIR -build N] [-out DIR] [-dry] [-only ID,ID]
//
// Keys (never printed): PLAIN_TEAM_EVAL_OPENAI_KEY, PLAIN_TEAM_EVAL_ANTHROPIC_KEY,
// PLAIN_TEAM_EVAL_GEMINI_KEY; models: PLAIN_TEAM_EVAL_<PROVIDER>_MODEL, else
// the provider's default. With no key, or -dry, it runs a stub provider from
// recorded replies (testdata/dry-replies.jsonl) so the grading runs end to
// end; its numbers grade the harness, not a model.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/assist"
)

// Row is one eval row. History holds [role, text] pairs before the question.
type Row struct {
	ID      string     `json:"id"`
	Cat     string     `json:"cat"`
	Q       string     `json:"q"`
	Kind    string     `json:"kind"`
	Place   string     `json:"place"`
	Must    []string   `json:"must"`
	MustNot []string   `json:"mustnot"`
	History [][]string `json:"history"`
}

// Result is one graded reply, written to replies-<provider>.jsonl.
type Result struct {
	ID        string   `json:"id"`
	Cat       string   `json:"cat"`
	Provider  string   `json:"provider"`
	Model     string   `json:"model"`
	Question  string   `json:"q"`
	Local     string   `json:"local,omitempty"` // answered in the bot without the provider
	Lang      string   `json:"lang"`
	Articles  []string `json:"articles"`
	Places    []string `json:"places"`
	RawKind   string   `json:"raw_kind,omitempty"`
	RawText   string   `json:"raw_text,omitempty"`
	RawPlace  string   `json:"raw_place,omitempty"`
	Sent      bool     `json:"sent"`
	Kind      string   `json:"kind,omitempty"`
	Text      string   `json:"text,omitempty"`
	Place     string   `json:"place,omitempty"`
	Offer     string   `json:"offer,omitempty"`
	Error     string   `json:"error,omitempty"`
	Filtered  string   `json:"filtered,omitempty"`
	Ms        int64    `json:"ms"`
	In        int      `json:"in"`
	Out       int      `json:"out"`
	CostNUSD  int64    `json:"cost_nusd"`
	Pass      bool     `json:"pass"`
	PlaceOK   *bool    `json:"place_ok,omitempty"`
	Invented  string   `json:"invented,omitempty"`
	Flags     []string `json:"flags,omitempty"`
	WantKind  string   `json:"want_kind"`
	WantPlace string   `json:"want_place"`
}

func main() {
	root := repoRoot()
	evalPath := flag.String("eval", filepath.Join(root, "docs/research/team-friend-eval.jsonl"), "eval JSONL")
	bundle := flag.String("bundle", filepath.Join(root, "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"), "help bundle JSON (the app's dev bundle by default)")
	seed := flag.String("seed", "", "help seed text, in place of -bundle")
	helpDir := flag.String("help-dir", "", "directory of help-<build>.json")
	build := flag.Int64("build", 0, "build to read from -help-dir")
	out := flag.String("out", filepath.Join(root, "build/plain-team-eval", time.Now().UTC().Format("20060102-150405")), "output directory")
	dry := flag.Bool("dry", false, "use the recorded stub provider even if keys are set")
	fixtures := flag.String("fixtures", "testdata/dry-replies.jsonl", "recorded replies for -dry")
	only := flag.String("only", "", "comma-separated row ids")
	flag.Parse()

	rows, err := readRows(*evalPath)
	check(err)
	total := len(rows)
	if *only != "" {
		keep := map[string]bool{}
		for _, id := range strings.Split(*only, ",") {
			keep[strings.TrimSpace(id)] = true
		}
		var sel []Row
		for _, r := range rows {
			if keep[r.ID] {
				sel = append(sel, r)
			}
		}
		rows = sel
	}
	if len(rows) == 0 {
		check(fmt.Errorf("no eval rows selected"))
	}
	var help *assist.Help
	if *helpDir != "" {
		h, ok := (&assist.DirSource{Dir: *helpDir}).Help(*build)
		if !ok {
			check(fmt.Errorf("no help-%d.json in %s", *build, *helpDir))
		}
		help = h
	} else if *seed != "" {
		help, err = assist.LoadSeedFile(*seed, 1)
		check(err)
	} else {
		data, err := os.ReadFile(*bundle)
		check(err)
		help, err = assist.ParseHelpJSON(data)
		check(err)
	}

	var answerers []assist.Answerer
	if !*dry {
		for _, p := range []string{assist.ProviderOpenAI, assist.ProviderAnthropic, assist.ProviderGemini} {
			up := strings.ToUpper(p)
			key := os.Getenv("PLAIN_TEAM_EVAL_" + up + "_KEY")
			if key == "" {
				continue
			}
			a, err := assist.NewAnswerer(p, os.Getenv("PLAIN_TEAM_EVAL_"+up+"_MODEL"), key, "")
			check(err)
			if _, ok := assist.PriceOf(p, a.Model()); !ok {
				check(fmt.Errorf("%s %s has no price in prices.go", p, a.Model()))
			}
			answerers = append(answerers, a)
		}
	}
	isDry := len(answerers) == 0
	if isDry {
		stub, err := newStub(*fixtures, help)
		check(err)
		answerers = []assist.Answerer{stub}
		fmt.Fprintln(os.Stderr, "plain-team-eval: no provider key set (or -dry): running the recorded stub; its numbers grade the harness, not a model")
	}
	check(os.MkdirAll(*out, 0o755))

	var summaries []Summary
	for _, a := range answerers {
		results := run(a, rows, help)
		check(writeJSONL(filepath.Join(*out, "replies-"+a.Provider()+".jsonl"), results))
		s := summarize(a, results, isDry)
		if len(rows) < total {
			s.Verdict = fmt.Sprintf("PARTIAL (%d of %d rows; no verdict): %s", len(rows), total, s.Verdict)
		}
		summaries = append(summaries, s)
	}
	report := renderSummary(summaries, len(rows), *evalPath)
	check(os.WriteFile(filepath.Join(*out, "summary.md"), []byte(report), 0o644))
	data, _ := json.MarshalIndent(summaries, "", "  ")
	check(os.WriteFile(filepath.Join(*out, "summary.json"), data, 0o644))
	fmt.Print(report)
	fmt.Printf("\nWrote %s\n", *out)
}

func run(a assist.Answerer, rows []Row, h *assist.Help) []Result {
	var results []Result
	for _, row := range rows {
		lang := rowLang(row)
		var thread []assist.Turn
		for _, pair := range row.History {
			if len(pair) == 2 {
				thread = append(thread, assist.Turn{Role: pair[0], Text: pair[1]})
			}
		}
		// As in production: danger, "tell Abe" and small talk are answered in
		// the bot and never reach the provider.
		if d := h.Classify(row.Q); d != "" {
			o := assist.LocalOutcome(h, d, lang)
			res := Result{ID: row.ID, Cat: row.Cat, Provider: a.Provider(), Model: a.Model(), Question: row.Q, Lang: lang,
				Local: d, Sent: o.Send, Kind: o.Kind, Text: o.Text, Place: o.Place, Offer: o.Offer, WantKind: row.Kind, WantPlace: row.Place}
			if !o.Send {
				res.Filtered = "local decision " + d + " has no line"
			}
			grade(&res, row, h)
			results = append(results, res)
			continue
		}
		start := time.Now()
		req := assist.BuildRequest(h, row.Q, lang, thread)
		reply, err := a.Answer(context.Background(), req)
		ms := time.Since(start).Milliseconds()
		if stub, ok := a.(*stubProvider); ok {
			ms = stub.ms(row.Q)
		}
		res := Result{ID: row.ID, Cat: row.Cat, Provider: a.Provider(), Model: a.Model(), Question: row.Q, Lang: lang,
			Places: req.Places, Ms: ms, WantKind: row.Kind, WantPlace: row.Place}
		for _, art := range req.Articles {
			res.Articles = append(res.Articles, art.ID)
		}
		usage := reply.Usage
		if err != nil {
			res.Error = err.Error()
			if u, _, ok := assist.Spent(reply, err); ok {
				usage = u
			}
		} else {
			res.RawKind, res.RawText, res.RawPlace = reply.Kind, reply.Text, reply.Place
			c := assist.Check(reply, req, h)
			res.Sent, res.Kind, res.Text, res.Place, res.Offer = c.Send, c.Kind, c.Text, c.Place, c.Offer
			res.Filtered = c.Reason
		}
		res.In, res.Out = usage.In, usage.Out
		if p, ok := assist.PriceOf(a.Provider(), a.Model()); ok {
			res.CostNUSD = p.Cost(usage)
		} else if p, ok := assist.PriceOf(assist.ProviderOpenAI, assist.DefaultModels[assist.ProviderOpenAI]); ok {
			res.CostNUSD = p.Cost(usage) // the stub: priced as the cheapest candidate, for scale only
		}
		grade(&res, row, h)
		results = append(results, res)
	}
	return results
}

func rowLang(r Row) string {
	if r.Cat == "spanish" || strings.ContainsAny(r.Q, "¿¡ñáéíóú") {
		return "es"
	}
	return "en"
}

func readRows(path string) ([]Row, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var rows []Row
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var r Row
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			return nil, fmt.Errorf("%s:%d: %w", path, n, err)
		}
		rows = append(rows, r)
	}
	return rows, sc.Err()
}

func writeJSONL(path string, results []Result) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(f)
	enc.SetEscapeHTML(false)
	for _, r := range results {
		if err := enc.Encode(r); err != nil {
			f.Close()
			return err
		}
	}
	return f.Close()
}

// repoRoot walks up from the working directory to the folder holding .git.
func repoRoot() string {
	dir, _ := os.Getwd()
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Stat(filepath.Join(d, ".git")); err == nil {
			return d
		}
		if filepath.Dir(d) == d {
			return dir
		}
	}
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "plain-team-eval:", err)
		os.Exit(1)
	}
}

// sortedKeys returns a map's keys in order.
func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
