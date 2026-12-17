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
	Row     string `json:"row"`     // its coverage row, "<area> › <control>": the eval's key
	Name    string `json:"name"`    // the name it goes by; several joined by " / "
	Where   string `json:"where"`   // where it is (A › B)
	Does    string `json:"does"`    // what it does
	Shows   string `json:"shows"`   // when it shows, and when it hides and why
	Article string `json:"article"` // the article that explains it, or ""
}

// MaxMapRows bounds the <map> block (about 200 tokens).
const MaxMapRows = 8

// minMapName is the shortest name a question can name a row by.
const minMapName = 3

// names are the row's names, one per " / " part.
func (r MapRow) names() []string {
	var out []string
	for _, n := range strings.Split(r.Name, " / ") {
		if n = strings.TrimSpace(n); n != "" {
			out = append(out, n)
		}
	}
	return out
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

// namedIn reports where the question names name, as a span of folded
// question, or false. A name of two or more words matches in any case; a
// one-word name ("Share", "Done") only as the app writes it, capitalised, so
// an everyday word in a question ("how do I share") does not pull in every
// row of that name.
func namedIn(question, folded, name string) (int, int, bool) {
	fn := mapFold(name)
	if len([]rune(strings.TrimSpace(fn))) < minMapName {
		return 0, 0, false
	}
	if !strings.Contains(strings.TrimSpace(fn), " ") {
		if !containsWord(question, name) {
			return 0, 0, false
		}
	}
	i := strings.Index(folded, fn)
	if i < 0 {
		return 0, 0, false
	}
	return i, i + len(fn), true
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
		for _, n := range r.names() {
			if s, e, ok := namedIn(question, folded, n); ok {
				hits = append(hits, hit{i, s, e})
				break
			}
		}
	}
	// A match inside a longer match is the longer name's word, not a name.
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
		fmt.Fprintf(&b, "- %s (%s): %s. Shows: %s.\n", r.Name, r.Where, r.Does, r.Shows)
	}
	b.WriteString("</map>\n")
	return b.String()
}

// addMapNames makes the map's names and paths known to the checks (Check),
// as the articles' are: the model may write what the map gives it.
func (h *Help) addMapNames(add func(string)) {
	for _, r := range h.Map {
		for _, n := range r.names() {
			add(n)
		}
		for _, text := range []string{r.Where, r.Does, r.Shows} {
			h.addNamesFrom(Normalize(text), add)
		}
	}
}
