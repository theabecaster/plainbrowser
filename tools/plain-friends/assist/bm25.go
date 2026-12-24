package assist

import (
	"math"
	"sort"
	"strings"
	"unicode"

	"golang.org/x/text/runes"
	"golang.org/x/text/transform"
	"golang.org/x/text/unicode/norm"
)

// The search of §18 ("Layer 1's decision"), the same as the app's and
// scripts/help-eval.py: BM25 with k1 1.2 and b 0.75 over title ×2, keys ×3
// and body ×1; case and accents folded; a trailing "s" trimmed on words over
// 3 letters; stop words out. Keys of every language are indexed (a Spanish
// question finds an article by its Spanish keys); the body is English plus
// any other language the article has.
const (
	bm25K1      = 1.2
	bm25B       = 0.75
	titleWeight = 2
	keysWeight  = 3
	bodyWeight  = 1
)

var stopWords = func() map[string]bool {
	m := map[string]bool{}
	for _, w := range strings.Fields(`a an and are as at be but by can could do does did for from had has have how i i'm if in into is it its me my no not of on or our so that the their them then there these they this those to too up us was we were what when where which who why will with would you your yours
	el la los las un una unos unas y o de del al a en con por para que como cómo mi mis tu tus su sus se es son lo le les me te no si sí ya muy más este esta esto ese esa qué dónde donde cuando cuándo quiero puedo hay`) {
		m[fold(w)] = true
	}
	return m
}()

// fold lowercases and strips accents.
func fold(s string) string {
	t := transform.Chain(norm.NFD, runes.Remove(runes.In(unicode.Mn)), norm.NFC)
	out, _, err := transform.String(t, strings.ToLower(s))
	if err != nil {
		return strings.ToLower(s)
	}
	return out
}

// Words splits text into folded words, keeping every word.
func Words(text string) []string {
	return strings.FieldsFunc(fold(text), func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '\''
	})
}

// Tokens splits text into folded search terms.
func Tokens(text string) []string {
	words := strings.FieldsFunc(fold(text), func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '\''
	})
	out := words[:0]
	for _, w := range words {
		w = strings.Trim(w, "'")
		if strings.HasSuffix(w, "'s") {
			w = strings.TrimSuffix(w, "'s")
		}
		if w == "" || stopWords[w] {
			continue
		}
		if len([]rune(w)) > 3 && strings.HasSuffix(w, "s") {
			w = strings.TrimSuffix(w, "s")
		}
		out = append(out, w)
	}
	return out
}

type bm25Index struct {
	tf     []map[string]float64
	length []float64
	avg    float64
	df     map[string]int
	n      float64 // the articles the statistics count (all but the flows)
}

// newBM25 indexes the articles; with frontMatter, also their context (like
// the title) and asks (like the keys). The bot's index has no front matter:
// on the tuning cases it lowered BM25 from 96.6 % to 94.0 % (2026-12-10), so
// it is measured (FrontMatterBM25), not used.
func newBM25(articles []HelpArticle, frontMatter bool) *bm25Index {
	ix := &bm25Index{df: map[string]int{}}
	total := 0.0
	for _, a := range articles {
		tf := map[string]float64{}
		add := func(text string, w float64) {
			for _, t := range Tokens(text) {
				tf[t] += w
			}
		}
		add(a.Title, titleWeight)
		for _, keys := range a.Keys {
			for _, k := range keys {
				add(k, keysWeight)
			}
		}
		for _, lang := range []string{"en", "es"} {
			if !frontMatter {
				break
			}
			add(a.contextIn(lang), titleWeight)
			for _, ask := range a.asksIn(lang) {
				add(ask, keysWeight)
			}
		}
		// The English body whole; another language's first paragraph only
		// (its answer). A full Spanish body is for the model: indexed whole, its
		// everyday words pulled questions to the wrong articles (team-es-help,
		// 2026-12-17, Spanish held-out 147 to 150 of 160 against 153 this way).
		for lang, body := range a.Body {
			// A troubleshooting flow (flow.go) is found by its title, keys and
			// answer only: its steps name the controls of many features, and
			// indexed they pulled how-to questions to the flow (team-fix-flows,
			// 2026-12-18: 96.5 % against 98.2 % without the flows).
			if lang != "en" || a.Kind == KindFix {
				body = firstParagraph(body)
			}
			add(body, bodyWeight)
		}
		n := 0.0
		for _, c := range tf {
			n += c
		}
		ix.tf = append(ix.tf, tf)
		ix.length = append(ix.length, n)
		// The flows stay out of the statistics (document frequencies, the
		// average length, the count): scored against the other articles'
		// statistics, they never move a how-to's rank, only ride along
		// (searchRiding). Counted in, their words shifted the weights and two
		// how-to questions lost their article (team-fix-flows, 2026-12-18).
		if a.Kind == KindFix {
			continue
		}
		for t := range tf {
			ix.df[t]++
		}
		ix.n++
		total += n
	}
	if ix.n > 0 {
		ix.avg = total / ix.n
	}
	return ix
}

// FrontMatterBM25 is a copy of h whose BM25 also indexes each article's
// context and asks: configuration A, for the offline measurements.
func (h *Help) FrontMatterBM25() *Help {
	return &Help{Build: h.Build, Articles: h.Articles, Places: h.Places, Phrases: h.Phrases, Lines: h.Lines,
		Strings: h.Strings, Hash: h.Hash, names: h.names, index: newBM25(h.Articles, true)}
}

// Hit is one search result.
type Hit struct {
	Index int
	Score float64
}

func (ix *bm25Index) search(query string) []Hit {
	n := ix.n
	terms := map[string]bool{}
	// A mask is not the person's word: "[phone]" must not pull the phone
	// articles (mask.go).
	for _, t := range Tokens(unmasked(query)) {
		terms[t] = true
	}
	var hits []Hit
	for i, tf := range ix.tf {
		score := 0.0
		for t := range terms {
			f := tf[t]
			if f == 0 {
				continue
			}
			df := float64(ix.df[t])
			idf := math.Log(1 + (n-df+0.5)/(df+0.5))
			score += idf * f * (bm25K1 + 1) / (f + bm25K1*(1-bm25B+bm25B*ix.length[i]/ix.avg))
		}
		if score > 0 {
			hits = append(hits, Hit{Index: i, Score: score})
		}
	}
	sort.SliceStable(hits, func(a, b int) bool { return hits[a].Score > hits[b].Score })
	return hits
}

// Search returns the build's articles for a question, best first, at most k.
func (h *Help) Search(query string, k int) []HelpArticle {
	var out []HelpArticle
	for _, hit := range h.index.search(query) {
		if len(out) == k {
			break
		}
		out = append(out, h.Articles[hit.Index])
	}
	return out
}

// Retrieve picks the articles for a question: the top three for the question
// itself (a broad question gets the tour first, tour.go); when the thread has an earlier question, its best article takes the
// third slot if it is not already there, so a follow-up ("and just for this
// one site?") still sees the article it follows up on. A troubleshooting flow
// that ranks among the top three rides along as one more article
// (searchRiding), so a flow never pushes a how-to out.
func (h *Help) Retrieve(question, previousQuestion string) []HelpArticle {
	arts := h.withTour(h.searchRiding(question, TopArticles), question, previousQuestion)
	if previousQuestion == "" {
		return arts
	}
	// The earlier question's best article that is not a flow: an open flow
	// is kept with the thread and pinned (flow.go), not found again here.
	var prev *HelpArticle
	for _, hit := range h.index.search(previousQuestion) {
		if h.Articles[hit.Index].Kind != KindFix {
			prev = &h.Articles[hit.Index]
			break
		}
	}
	if prev == nil {
		return arts
	}
	plain := 0
	for _, a := range arts {
		if a.ID == prev.ID {
			return arts
		}
		if a.Kind != KindFix {
			plain++
		}
	}
	if plain == TopArticles {
		// The last article that is not a flow makes room.
		for i := len(arts) - 1; i >= 0; i-- {
			if arts[i].Kind != KindFix {
				arts = append(arts[:i:i], arts[i+1:]...)
				break
			}
		}
	}
	return append(arts, *prev)
}

// searchRiding is Search for k articles that are not flows, best first, with
// the best flow (flow.go) in its place when it ranks among the top k of all.
func (h *Help) searchRiding(query string, k int) []HelpArticle {
	var out []HelpArticle
	plain, flow := 0, false
	for pos, hit := range h.index.search(query) {
		a := h.Articles[hit.Index]
		if a.Kind == KindFix {
			if !flow && pos < k {
				out = append(out, a)
				flow = true
			}
			continue
		}
		if plain == k {
			if flow || pos >= k {
				break
			}
			continue
		}
		out = append(out, a)
		plain++
	}
	return out
}

// firstParagraph is text up to its first blank line.
func firstParagraph(text string) string {
	text = strings.TrimSpace(text)
	if i := strings.Index(text, "\n\n"); i >= 0 {
		return text[:i]
	}
	return text
}
