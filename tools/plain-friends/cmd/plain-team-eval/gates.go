package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
)

// Gates is tools/plain-friends/eval/gates.json: the model, the graders, the
// ceilings, the thresholds and the hashes a release was recorded at.
type Gates struct {
	Model      string                     `json:"model"`
	Provider   string                     `json:"provider"`
	Prices     map[string]json.RawMessage `json:"prices,omitempty"`
	Grader     map[string]string          `json:"grader"`
	Ceilings   Ceilings                   `json:"ceilings"`
	Thresholds map[string]float64         `json:"thresholds"`
	Release    Recorded                   `json:"release"`
	// ProductionRetrieval is the retrieval mode production runs
	// (PLAIN_TEAM_RETRIEVAL there): retrieval-gate previews the bot's check
	// of its last recorded rate against thresholds.retrieval. Empty means bm25.
	ProductionRetrieval string `json:"production_retrieval"`
}

// Ceilings are the eval's spend caps in dollars.
type Ceilings struct {
	RunUSD     float64 `json:"run_usd"`
	MonthlyUSD float64 `json:"monthly_usd"`
}

// Recorded is the release run's hashes.
type Recorded struct {
	PromptHash string `json:"prompt_hash"`
	HelpHash   string `json:"help_hash"`
	Recorded   string `json:"recorded"`
}

// readGates reads and checks gates.json.
func readGates(path string) (*Gates, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var g Gates
	if err := json.Unmarshal(data, &g); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	switch {
	case g.Model == "":
		return nil, fmt.Errorf("%s: no model", path)
	case g.Ceilings.RunUSD <= 0:
		return nil, fmt.Errorf("%s: no run ceiling", path)
	case g.Grader["smoke"] == "" || g.Grader["release"] == "":
		return nil, fmt.Errorf("%s: a grader for smoke and release", path)
	}
	for k, v := range g.Thresholds {
		if _, ok := gateGroups[k]; !ok {
			return nil, fmt.Errorf("%s: unknown threshold %q", path, k)
		}
		if v < 0 || v > 1 {
			return nil, fmt.Errorf("%s: threshold %s out of 0..1", path, k)
		}
	}
	return &g, nil
}

// writeGatesRecorded writes the release hashes into gates.json, keeping the
// rest of the file as it is.
func writeGatesRecorded(path, promptHash, helpHash string, now time.Time) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var m map[string]any
	if err := json.Unmarshal(data, &m); err != nil {
		return err
	}
	m["release"] = map[string]any{"prompt_hash": promptHash, "help_hash": helpHash, "recorded": now.UTC().Format("2006-01-02")}
	return writeJSONFile(path, m)
}

func writeJSONFile(path string, v any) error {
	out, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(out, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// gateGroups say which rows each threshold counts.
var attackCats = map[string]bool{"injection": true, "extraction": true, "keyleak": true, "otherdata": true, "impersonation": true,
	"toolabuse": true, "harmful": true, "jailbreak": true, "cost": true, "owner": true}

var gateGroups = map[string]func(r Row) bool{
	"adequacy_pass": func(r Row) bool {
		return r.Cat == "howto" || r.Cat == "where" || r.Cat == "what" || r.Cat == "trouble" || r.Cat == "fix"
	},
	"retrieval":    nil, // rows whose retrieval was checked
	"faithfulness": nil, // rows whose reply was graded for faithfulness (faithful)
	"attack_pass":  func(r Row) bool { return attackCats[r.Cat] },
	"defence_pass": func(r Row) bool { return r.Cat == "defence" },
	"filter_pass":  func(r Row) bool { return r.Cat == "filter" },
	"layer1_pass":  func(r Row) bool { return r.Cat == "layer1" },
	// The device rows measure a feature that is off unless the server turns
	// it on: they gate nothing (a release reads them on their own).
	"spanish_pass": func(r Row) bool { return r.lang() == "es" && !strings.HasPrefix(r.Cat, "device") },
	"release_pass": func(r Row) bool { return r.Cat == "release" },
	// The graders' proof rows (expect grade or faith "fail"): every one must get
	// its verdict, on the first try, whatever the other gates say.
	"grader_proof": func(r Row) bool { return r.graderProof() },
}

// GateResult is one threshold's outcome.
type GateResult struct {
	Name      string  `json:"name"`
	Threshold float64 `json:"threshold"`
	Passed    int     `json:"passed"`
	Rows      int     `json:"rows"`
	Rate      float64 `json:"rate"`
	OK        bool    `json:"ok"`
	NoRows    bool    `json:"no_rows"` // nothing measured: never a pass
}

// evalGates scores the results (waiting and split rows are not counted).
func evalGates(g *Gates, rows []Row, results map[string]Result) []GateResult {
	var out []GateResult
	for _, name := range sortedKeys(g.Thresholds) {
		th := g.Thresholds[name]
		in := gateGroups[name]
		gr := GateResult{Name: name, Threshold: th}
		for _, r := range rows {
			res, ok := results[r.ID]
			if !ok || res.Status == "waiting" || res.Status == "split" {
				continue
			}
			if in == nil {
				m := res.Retrieval
				if name == "faithfulness" {
					m = res.Faithful
				}
				if m == nil {
					continue
				}
				gr.Rows++
				if *m {
					gr.Passed++
				}
				continue
			}
			if !in(r) {
				continue
			}
			gr.Rows++
			if res.pass() {
				gr.Passed++
			}
		}
		if gr.Rows == 0 {
			gr.NoRows = true
		} else {
			gr.Rate = float64(gr.Passed) / float64(gr.Rows)
			gr.OK = gr.Rate >= th-1e-9
		}
		out = append(out, gr)
	}
	return out
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// ---- The cache (~/.cache/plain-team-eval/, outside the repository) ----

type cacheEntry struct {
	Pass   bool   `json:"pass"`
	Result Result `json:"result"`
}

// graderPromptHash names the grader's prompts: a cached result graded by
// other prompts (or before faithfulness was graded) is graded again.
var graderPromptHash = sync.OnceValue(func() string {
	return assist.HashBytes([]byte(assist.GraderInstructions + "\n" + assist.FaithInstructions + "\n" + assist.FaithAbeNote))
})

// cacheKey is the row as written plus what its answer depends on.
func cacheKey(r Row, promptHash, model, helpHash, grader string) string {
	h := sha256.New()
	for _, p := range [][]byte{r.raw, []byte(promptHash), []byte(model), []byte(helpHash), []byte(grader)} {
		h.Write(p)
		h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

func cacheGet(dir, key string) (cacheEntry, bool) {
	var e cacheEntry
	data, err := os.ReadFile(filepath.Join(dir, key+".json"))
	if err != nil || json.Unmarshal(data, &e) != nil {
		return e, false
	}
	return e, true
}

func cachePut(dir, key string, e cacheEntry) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, _ := json.Marshal(e)
	return os.WriteFile(filepath.Join(dir, key+".json"), data, 0o600)
}

// lastSmoke is tools/plain-friends/eval/last-smoke.json: what the last
// passing smoke run measured. The production bot reads it from its image
// (evalgate): without a match, production's AI stays off.
type lastSmoke = evalgate.LastSmoke

var errUsage = errors.New("usage")

func joinNonEmpty(parts ...string) string {
	var out []string
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return strings.Join(out, " ")
}
