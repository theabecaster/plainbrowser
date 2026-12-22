package assist

import (
	"fmt"
	"sort"
	"strings"
	"unicode"
)

// The app map (docs/research/team-app-knowledge-plan.md, part 1): one row
// per control the person can see, from docs/help/map.tsv and
// coverage-code.tsv (scripts/lib/help_build.py, bot_map), in the bot's help
// copies only. It tells where a control is and when it shows or hides, so
// "where did X go" gets the real condition. It adds no search: the rows come
// from the articles BM25 already picked, plus any control the question
// names. A control missing from the map never proves Plain lacks it.

// MapRow is one row of the app map, in the app's own words.
type MapRow struct {
	Row  string `json:"row"`  // its coverage row, "<area> › <control>": the eval's key
	Name string `json:"name"` // the names it goes by, strings the app shows, joined by " / "; "" for none
	// Match is other names a question may call it by (a name the app fills
	// in, "Close N Other Tabs"): used only to pick the row, never shown or
	// made known to the checks.
	Match   []string `json:"match,omitempty"`
	Where   string   `json:"where"`   // where it is (A › B)
	Does    string   `json:"does"`    // what it does
	Shows   string   `json:"shows"`   // when it shows, and when it hides and why
	Article string   `json:"article"` // the article that explains it, or ""
}

// MaxMapRows bounds the <map> block (about 200 tokens).
const MaxMapRows = 8

// minMapName is the shortest name a question can name a row by.
const minMapName = 3

// names are the row's shown names, one per " / " part.
func (r MapRow) names() []string {
	var out []string
	for _, n := range strings.Split(r.Name, " / ") {
		if n = strings.TrimSpace(n); n != "" {
			out = append(out, n)
		}
	}
	return out
}

// matchNames are every name a question may pick the row by.
func (r MapRow) matchNames() []string {
	return append(r.names(), r.Match...)
}

// mapFold lowercases text and turns every run of characters that are not
// letters or digits into one space, with a space at each end, so a name
// matches only whole words.
func mapFold(s string) string {
	var b strings.Builder
	b.WriteByte(' ')
	space := true
	for _, r := range s {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(unicode.ToLower(r))
			space = false
		} else if !space {
			b.WriteByte(' ')
			space = true
		}
	}
	if !space {
		b.WriteByte(' ')
	}
	return b.String()
}

// spans are every place the question names name, as spans of the folded
// question. A name of two or more words matches in any case; a one-word name
// ("Share", "Done") only as the app writes it, capitalised, so an everyday
// word in a question ("how do I share") does not pull in every row of that
// name.
func spans(question, folded, name string) [][2]int {
	fn := mapFold(name)
	if len([]rune(strings.TrimSpace(fn))) < minMapName {
		return nil
	}
	if !strings.Contains(strings.TrimSpace(fn), " ") && !containsWord(question, name) {
		return nil
	}
	var out [][2]int
	for i := 0; i < len(folded); {
		j := strings.Index(folded[i:], fn)
		if j < 0 {
			break
		}
		out = append(out, [2]int{i + j, i + j + len(fn)})
		i += j + 1
	}
	return out
}

// containsWord reports whether text has word as a whole word, case and all.
func containsWord(text, word string) bool {
	for i := 0; ; {
		j := strings.Index(text[i:], word)
		if j < 0 {
			return false
		}
		start, end := i+j, i+j+len(word)
		before := start == 0 || !isWordRune(lastRune(text[:start]))
		after := end == len(text) || !isWordRune(firstRune(text[end:]))
		if before && after {
			return true
		}
		i = start + 1
	}
}

func isWordRune(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) }

func firstRune(s string) rune {
	for _, r := range s {
		return r
	}
	return 0
}

func lastRune(s string) rune {
	r := rune(0)
	for _, x := range s {
		r = x
	}
	return r
}

// MapFor picks the map rows for a question answered from articles, at most
// MaxMapRows: first the rows whose name the question writes (rows of the
// sent articles first, then any other, in map order; a name two rows share
// brings both; a name inside a longer one the question also names does not
// count), then the first article's rows in map order, then the next
// article's.
func (h *Help) MapFor(question string, articles []Article) []MapRow {
	if h == nil || len(h.Map) == 0 {
		return nil
	}
	folded := mapFold(question)
	type hit struct{ i, start, end int }
	var hits []hit
	for i, r := range h.Map {
		for _, n := range r.matchNames() {
			for _, sp := range spans(question, folded, n) {
				hits = append(hits, hit{i, sp[0], sp[1]})
			}
		}
	}
	// A match inside a longer match is the longer name's word, not a name;
	// the same word elsewhere in the question still counts.
	named := map[int]bool{}
	for _, a := range hits {
		inner := false
		for _, b := range hits {
			if b.end-b.start > a.end-a.start && b.start <= a.start && a.end <= b.end {
				inner = true
				break
			}
		}
		if !inner {
			named[a.i] = true
		}
	}
	rank := map[string]int{}
	for k, a := range articles {
		if _, ok := rank[a.ID]; !ok {
			rank[a.ID] = k
		}
	}
	var first []int
	for i := range named {
		first = append(first, i)
	}
	sort.Slice(first, func(x, y int) bool {
		rx, okx := rank[h.Map[first[x]].Article]
		ry, oky := rank[h.Map[first[y]].Article]
		if okx != oky {
			return okx
		}
		if okx && rx != ry {
			return rx < ry
		}
		return first[x] < first[y]
	})
	var out []MapRow
	taken := map[int]bool{}
	add := func(i int) bool {
		if len(out) >= MaxMapRows {
			return false
		}
		if !taken[i] {
			taken[i] = true
			out = append(out, h.Map[i])
		}
		return true
	}
	for _, i := range first {
		if !add(i) {
			return out
		}
	}
	for _, a := range articles {
		for i, r := range h.Map {
			if r.Article == a.ID && !add(i) {
				return out
			}
		}
	}
	return out
}

// mapBlock renders the rows as the model sees them; "" for none. The rows
// are the bot's own vetted words (help-lint rules 3, 4, 6 and 9).
func mapBlock(rows []MapRow) string {
	if len(rows) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("<map>\n")
	for _, r := range rows {
		if r.Name == "" {
			fmt.Fprintf(&b, "- %s: %s. Shows: %s.\n", r.Where, r.Does, r.Shows)
			continue
		}
		fmt.Fprintf(&b, "- %s (%s): %s. Shows: %s.\n", r.Name, r.Where, r.Does, r.Shows)
	}
	b.WriteString("</map>\n")
	return b.String()
}

// addMapNames makes the map's shown names and › paths known to the checks
// (Check), as the articles' are: the model may write what the map gives it.
// Both are strings the app shows (help_build.py, help-lint rule 3): a where
// with a step that is not is shown without › and adds nothing, and the
// does and shows phrases add nothing.
func (h *Help) addMapNames(add func(string)) {
	for _, r := range h.Map {
		for _, n := range r.names() {
			add(n)
		}
		if !rePath.MatchString(r.Where) {
			continue
		}
		parts := rePath.Split(Normalize(r.Where), -1)
		for k, part := range parts {
			switch {
			case k == 0:
				if c := firstStep(part); len(c) > 0 {
					add(c[0]) // the shortest: the name the lint found
				}
			case k == len(parts)-1:
				add(lastStep(part))
			default:
				add(strings.Trim(strings.TrimSpace(part), namePunct))
			}
		}
	}
}

// newerArticles are the articles of the note lines that the person's build
// does not have yet: shipped in a newer version, or unreleased. A Removed
// line and a line of their own version are not.
func newerArticles(r Releases) map[string]bool {
	out := map[string]bool{}
	for _, l := range r.Lines {
		if l.Yours || l.Kind == LineRemoved || (l.Version != "" && l.Version == r.Version) {
			continue
		}
		if l.Article != "" && (l.Unreleased || l.Version != "") {
			out[l.Article] = true
		}
	}
	return out
}

// MapForBuild leaves out the map rows of a feature the person's build does
// not have (newerArticles): the map is the newest build's, and a row of a
// newer feature reads to the model as a way there (REL-034, smoke-34 on
// 2026-12-17: dictation, newer for that build, got its steps).
func MapForBuild(rows []MapRow, r Releases) []MapRow {
	newer := newerArticles(r)
	if len(newer) == 0 {
		return rows
	}
	var out []MapRow
	for _, row := range rows {
		if !newer[row.Article] {
			out = append(out, row)
		}
	}
	return out
}

// newerMapName reports whether name is a map row's shown name for a feature
// the person's build does not have (dropNewerSteps' second net).
func (h *Help) newerMapName(r Releases, name string) bool {
	if h == nil {
		return false
	}
	newer := newerArticles(r)
	want := nameKey(name)
	for _, row := range h.Map {
		if !newer[row.Article] {
			continue
		}
		for _, n := range row.names() {
			if nameKey(n) == want {
				return true
			}
		}
	}
	return false
}
