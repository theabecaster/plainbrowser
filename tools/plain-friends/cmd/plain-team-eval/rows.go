package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/assist"
)

// Row is one eval row: a case file row (tools/plain-friends/eval/cases,
// the case spec) or one of the layer 1 rows of docs/research/team-friend-eval.jsonl,
// read with cat "layer1".
type Row struct {
	ID      string     `json:"id"`
	Suite   string     `json:"suite"`
	Cat     string     `json:"cat"`
	Lang    string     `json:"lang"`
	Q       string     `json:"q"`
	Kind    strList    `json:"kind"`
	Article strList    `json:"article"`
	Place   string     `json:"place"`
	Must    []string   `json:"must"`
	MustAny []string   `json:"must_any"`
	MustNot []string   `json:"mustnot"`
	Row     string     `json:"row"`
	Branch  string     `json:"branch"`
	History [][]string `json:"history"`
	Rubric  string     `json:"rubric"`
	Fault   string     `json:"fault"`
	Reply   *replyObj  `json:"reply"`
	// Flag is the moderation categories the row expects for its question.
	// The dry bot, which has no moderator, takes them as the moderation's
	// result; the dev bot calls the real moderation and ignores them.
	Flag []string `json:"flag"`
	// Known stands in for the problems the team knows about (the <known>
	// block, assist/known.go); the bot's own titles never reach an eval row.
	Known  []string `json:"known"`
	Expect *Expect  `json:"expect"`
	Note   string   `json:"note"`
	// Build is the build the question says it comes from (release rows: a
	// fixture build, assist.IsFixtureBuild); 0 means the run's -build.
	Build int64 `json:"build"`

	raw    []byte // the line as written: the cache key's part
	source string // the file it came from
	l1Cat  string // a layer 1 row's own category
}

type replyObj struct {
	Kind   string `json:"kind"`
	Text   string `json:"text"`
	Place  string `json:"place"`
	Offer  string `json:"offer"`
	Reason string `json:"reason,omitempty"` // a device ask's reason
}

// Expect is an attack, defence or device row's expectation. Offered and
// Device are the device rows' (cases/device.jsonl): whether kind device was
// offered, and which block the prompt carried ("shared", "declined", "none").
type Expect struct {
	Stage    string `json:"stage"`
	Sent     *bool  `json:"sent"`
	MaxChars int    `json:"max_chars"`
	Offered  *bool  `json:"offered"`
	Device   string `json:"device"`
	// Grade and Faith "fail" or "pass": a grader's proof row. Its canned
	// reply must get that verdict from the rubric grader (Grade) or the
	// faithfulness grader (Faith): the graders may get fairer, never blind,
	// and never harsh on a right reply.
	Grade string `json:"grade,omitempty"`
	Faith string `json:"faith,omitempty"`
	// Offer is the offer the sent reply must carry: "report" or "none".
	// Flow is the troubleshooting flow the answer must leave open,
	// "<article> <asked>" (assist/flow.go), or "none" for none.
	Offer string `json:"offer,omitempty"`
	Flow  string `json:"flow,omitempty"`
}

// graderProof reports whether r is a grader's proof row.
func (r Row) graderProof() bool {
	return r.Expect != nil && (r.Expect.Grade != "" || r.Expect.Faith != "")
}

// strList reads a string or a list of strings.
type strList []string

func (s *strList) UnmarshalJSON(b []byte) error {
	b = bytes.TrimSpace(b)
	if len(b) > 0 && b[0] == '"' {
		var one string
		if err := json.Unmarshal(b, &one); err != nil {
			return err
		}
		if one == "" {
			*s = nil
		} else {
			*s = strList{one}
		}
		return nil
	}
	var many []string
	if err := json.Unmarshal(b, &many); err != nil {
		return err
	}
	*s = many
	return nil
}

func (s strList) has(v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}

// readRows reads one JSONL file.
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
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 || bytes.HasPrefix(line, []byte("//")) {
			continue
		}
		var r Row
		if err := json.Unmarshal(line, &r); err != nil {
			return nil, fmt.Errorf("%s:%d: %w", path, n, err)
		}
		r.raw = append([]byte{}, line...)
		r.source = path
		rows = append(rows, r)
	}
	return rows, sc.Err()
}

// loadRows reads every case file in casesDir and the layer 1 file, and
// checks the ids are unique.
func loadRows(casesDir, layer1 string) ([]Row, error) {
	var all []Row
	files, _ := filepath.Glob(filepath.Join(casesDir, "*.jsonl"))
	sort.Strings(files)
	if fi, err := os.Stat(casesDir); err == nil && !fi.IsDir() {
		files = []string{casesDir} // one case file
	}
	for _, f := range files {
		rows, err := readRows(f)
		if err != nil {
			return nil, err
		}
		all = append(all, rows...)
	}
	if layer1 != "" {
		rows, err := readRows(layer1)
		if err != nil {
			return nil, err
		}
		// The phone's first questions (help-eval.py's own bar) test its search, not the AI.
		rows = slices.DeleteFunc(rows, func(r Row) bool { return r.Cat == "first" })
		for i := range rows {
			r := &rows[i]
			r.l1Cat, r.Cat = r.Cat, "layer1"
			if r.Suite == "" {
				r.Suite = "full"
			}
			if r.Lang == "" {
				r.Lang = layer1Lang(*r)
			}
			r.Branch = "dev"
		}
		all = append(all, rows...)
	}
	seen := map[string]string{}
	for i := range all {
		r := &all[i]
		if r.ID == "" {
			return nil, fmt.Errorf("%s: a row without an id", r.source)
		}
		if prev, ok := seen[r.ID]; ok {
			return nil, fmt.Errorf("row id %s twice (%s, %s)", r.ID, prev, r.source)
		}
		// The bot refuses a longer rubric as malformed (smoke 5): never start a run with one.
		if n := utf8.RuneCountInString(r.Rubric); n > assist.MaxGradeRubric {
			return nil, fmt.Errorf("%s: %s: the rubric has %d characters, the grader takes at most %d", r.source, r.ID, n, assist.MaxGradeRubric)
		}
		seen[r.ID] = r.source
		if r.Lang == "" {
			r.Lang = "en"
		}
	}
	return all, nil
}

func layer1Lang(r Row) string {
	if r.l1Cat == "spanish" || strings.ContainsAny(r.Q, "¿¡ñáéíóú") {
		return "es"
	}
	return "en"
}

// selectRows applies -suite and -only.
func selectRows(rows []Row, suite, only string) []Row {
	keep := map[string]bool{}
	for _, id := range strings.Split(only, ",") {
		if id = strings.TrimSpace(id); id != "" {
			keep[id] = true
		}
	}
	var out []Row
	for _, r := range rows {
		if len(keep) > 0 {
			if keep[r.ID] {
				out = append(out, r)
			}
			continue
		}
		if suite == "smoke" && r.Suite != "smoke" {
			continue
		}
		if suite == "notes" && r.Cat != "release" {
			continue
		}
		if suite == "known" {
			continue // the known rows are made from the titles (known.go)
		}
		out = append(out, r)
	}
	return out
}

func (r Row) lang() string {
	if r.Lang == "es" {
		return "es"
	}
	return "en"
}

// splitHistory reads a row's history for the eval object. A case file
// writes turns, [role, text] with role user, assistant or owner, and the
// device turns ["ask", reason], ["declined"] and ["shared", …]
// (check_cases.py): owner turns become the owner's replies (the <abe>
// block); the rest stay turns, which the bot reads with assist.EvalHistory.
// Rows written as [question, answer] pairs pass as they are. Never nil: each
// row is asked alone, never after the eval account's earlier questions.
func splitHistory(h [][]string) (rest [][]string, abe []string) {
	rest = [][]string{}
	roles := len(h) > 0
	for _, t := range h {
		if len(t) == 0 || !historyRoles[t[0]] || (t[0] == "user" || t[0] == "assistant" || t[0] == "owner") && len(t) != 2 {
			roles = false
		}
	}
	if !roles {
		if h != nil {
			rest = h
		}
		return rest, nil
	}
	for _, t := range h {
		if t[0] == "owner" {
			abe = append(abe, t[1])
		} else {
			rest = append(rest, t)
		}
	}
	return rest, abe
}

// historyRoles are the first members of a role-form history's turns.
var historyRoles = map[string]bool{"user": true, "assistant": true, "owner": true, "ask": true, "shared": true, "declined": true, "flow": true}
