package comments

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// wordFilter is §10's word filter. It matches whole words and phrases,
// never a part of a word, so an entry does not refuse an ordinary word
// that happens to contain it (the Scunthorpe problem).
//
// Body and entries are split into words the same way (filterWords). A
// one-word entry matches a body word equal to it or to its plural; a phrase
// matches the same words in a row, the last one maybe plural. A phrase also
// matches its words run together as one body word ("hand job" refuses
// "handjob").
type wordFilter struct {
	single  map[string]struct{}   // one-word forms, plurals included
	phrases map[string][][]string // phrases of 2+ words, by first word
}

func newWordFilter(entries []string) *wordFilter {
	f := &wordFilter{single: map[string]struct{}{}, phrases: map[string][][]string{}}
	for _, e := range entries {
		words := filterWords(e)
		if len(words) == 0 {
			continue
		}
		last := len(words) - 1
		for _, form := range pluralForms(strings.Join(words, "")) {
			f.single[form] = struct{}{}
		}
		if len(words) == 1 {
			continue
		}
		for _, form := range pluralForms(words[last]) {
			p := append(append([]string(nil), words[:last]...), form)
			f.phrases[p[0]] = append(f.phrases[p[0]], p)
		}
	}
	return f
}

// empty reports whether the filter has no entries.
func (f *wordFilter) empty() bool { return f == nil || len(f.single) == 0 }

// match reports whether an entry occurs in the text as whole words.
func (f *wordFilter) match(text string) bool {
	if f.empty() {
		return false
	}
	words := filterWords(text)
	for i, w := range words {
		if _, hit := f.single[w]; hit {
			return true
		}
		for _, p := range f.phrases[w] {
			if i+len(p) <= len(words) && equalWords(words[i:i+len(p)], p) {
				return true
			}
		}
	}
	return false
}

// pluralForms returns a word and its plurals: +s always, and +es after the
// endings that take it in English and Spanish (n, r, l, d, z, s, x, ch,
// sh). Not after a vowel or other consonant, so a short entry ending in c
// never refuses the ordinary word its +es spells.
func pluralForms(w string) []string {
	forms := []string{w, w + "s"}
	if strings.HasSuffix(w, "ch") || strings.HasSuffix(w, "sh") ||
		strings.ContainsAny(w[len(w)-1:], "nrldzsx") {
		forms = append(forms, w+"es")
	}
	return forms
}

func equalWords(a, b []string) bool {
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// filterWords splits text into the filter's words: compatibility
// decomposition (NFKD: full-width and styled letters become plain ones),
// lowercase, and accents dropped (é is e, ñ is n). A word is a run of
// letters and digits; every other character ends it, except marks and
// invisible format characters (a zero-width space, a soft hyphen), which
// are dropped so they cannot split a word. A run of 2 or more one-character
// words is joined into one word, so spaced or dotted letters ("f u c k",
// "f.u.c.k") read as the word they spell.
func filterWords(text string) []string {
	var words []string
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			words = append(words, cur.String())
			cur.Reset()
		}
	}
	for _, r := range norm.NFKD.String(text) {
		switch {
		case unicode.Is(unicode.M, r), unicode.Is(unicode.Cf, r):
		case unicode.IsLetter(r), unicode.IsDigit(r):
			cur.WriteRune(unicode.ToLower(r))
		default:
			flush()
		}
	}
	flush()
	return joinLetterRuns(words)
}

// joinLetterRuns joins each run of 2 or more one-character words.
func joinLetterRuns(words []string) []string {
	out := make([]string, 0, len(words))
	for i := 0; i < len(words); {
		j := i
		for j < len(words) && utf8.RuneCountInString(words[j]) == 1 {
			j++
		}
		switch {
		case j-i >= 2:
			out = append(out, strings.Join(words[i:j], ""))
			i = j
		default:
			out = append(out, words[i])
			i++
		}
	}
	return out
}
