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
}

// newBM25 indexes the articles; with frontMatter, also their context (like
// the title) and asks (like the keys). The bot's index has no front matter:
// on the tuning cases it lowered BM25 from 96.6 % to 94.0 % (2026-12-10), so
// it is measured (FrontMatterBM25), not used.
func newBM25(articles []HelpArticle, frontMatter bool) *bm25Index {
	return newBM25Lang(articles, frontMatter, "")
}

// newBM25Lang is newBM25 with only one language's body ("" for every one): a
// question in that language is matched against its own words, and a long
// body in the other language does not dilute it.
func newBM25Lang(articles []HelpArticle, frontMatter bool, lang string) *bm25Index {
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
		for l, body := range a.Body {
			if lang == "" || l == lang {
				add(body, bodyWeight)
			}
		}
		n := 0.0
		for t, c := range tf {
			n += c
			ix.df[t]++
		}
		ix.tf = append(ix.tf, tf)
		ix.length = append(ix.length, n)
		total += n
	}
	if len(articles) > 0 {
		ix.avg = total / float64(len(articles))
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
	n := float64(len(ix.tf))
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
	return h.SearchLang(query, "", k)
}

// SearchLang is Search against the bodies of lang only (and every title and
// key); "" or a language with no index searches every body.
func (h *Help) SearchLang(query, lang string, k int) []HelpArticle {
	ix := h.index
	if l := h.langIndex[langKey(lang)]; l != nil {
		ix = l
	}
	var out []HelpArticle
	for _, hit := range ix.search(query) {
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
// one site?") still sees the article it follows up on.
func (h *Help) Retrieve(question, previousQuestion string) []HelpArticle {
	return h.RetrieveLang(question, previousQuestion, "")
}

// RetrieveLang is Retrieve searching the question's language's bodies
// (SearchLang); "" searches every body.
func (h *Help) RetrieveLang(question, previousQuestion, lang string) []HelpArticle {
	arts := h.withTour(h.SearchLang(question, lang, TopArticles), question, previousQuestion)
	if previousQuestion == "" {
		return arts
	}
	prev := h.SearchLang(previousQuestion, lang, 1)
	if len(prev) == 0 {
		return arts
	}
	for _, a := range arts {
		if a.ID == prev[0].ID {
			return arts
		}
	}
	if len(arts) == TopArticles {
		arts = arts[:TopArticles-1]
	}
	return append(arts, prev[0])
}

// langKey is "es" for a Spanish question, "en" for any other, "" for none.
func langKey(lang string) string {
	l := strings.ToLower(strings.TrimSpace(lang))
	switch {
	case l == "":
		return ""
	case strings.HasPrefix(l, "es"):
		return "es"
	}
	return "en"
}
