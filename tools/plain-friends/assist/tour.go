package assist

import (
	"strings"
	"unicode/utf8"
)

// TourArticle is the help article a broad question gets first: what Plain
// can do, and what this chat can do (docs/help/plain-tour.md).
const TourArticle = "plain-tour"

// A broad question asks what Plain, or this chat, is for, with nothing
// specific in it: "what can you do", "how do I use it", "idk what can it be
// used for", "what features are there" (the owner's own chat, 2026-12-17).
// Most of its words are stop words, so BM25 alone finds nothing or the wrong
// article, and the model asked back instead of answering. It is a broad
// question when, once one of these phrases and the filler words are taken
// out, no word is left.
var broadPhrases = map[string][][]string{
	"always": {
		{"what", "can", "you", "do"}, {"what", "do", "you", "do"}, {"what", "can", "you", "help", "with"},
		{"what", "can", "plain", "do"}, {"what", "does", "plain", "do"}, {"what", "is", "plain"}, {"whats", "plain"},
		{"what", "is", "this", "app"}, {"what", "does", "this", "app", "do"}, {"what", "is", "plain", "for"},
		{"what", "can", "i", "do"}, {"what", "can", "i", "use", "plain", "for"}, {"features"},
		{"how", "do", "i", "use", "plain"}, {"show", "me", "around"}, {"getting", "started"},
		{"que", "puedes", "hacer"}, {"que", "sabes", "hacer"}, {"que", "puede", "hacer", "plain"}, {"que", "hace", "plain"},
		{"que", "es", "plain"}, {"para", "que", "sirve", "plain"}, {"funciones"},
		{"como", "uso", "plain"}, {"que", "puedo", "hacer"},
	},
	// Only as the first question, or after a broad one: after a specific
	// question, "it" is that thing.
	"first": {
		{"how", "do", "i", "use", "it"}, {"how", "does", "it", "work"}, {"what", "can", "it", "do"}, {"what", "does", "it", "do"},
		{"what", "can", "it", "be", "used", "for"}, {"what", "is", "it", "for"}, {"whats", "it", "for"},
		{"what", "can", "i", "use", "it", "for"}, {"como", "se", "usa"}, {"como", "funciona"}, {"como", "lo", "uso"},
		{"para", "que", "sirve"}, {"para", "que", "se", "puede", "usar"}, {"que", "hace"},
	},
}

// broadFiller is what may stand around a broad phrase: greetings, "nice",
// "idk", "there are", "in plain", "here".
var broadFiller = func() map[string]bool {
	m := map[string]bool{}
	for _, w := range strings.Fields(`nice cool ok okay so um hmm hey hi hello and but well idk i dont don't know really even exactly actually just
		are there is does have has the a an this app in here for with plain all of exactly then oh wow great what me
		y pues bueno vale ok hola oye ni idea no se sé la el esta este app aqui aquí en de todo hay tiene tienes entonces con que cuales cuáles son me`) {
		m[fold(w)] = true
	}
	return m
}()

// BroadQuestion reports whether question asks what Plain or this chat can
// do, with nothing more specific; previousQuestion is the thread's last one.
func BroadQuestion(question, previousQuestion string) bool {
	words := Words(strings.ReplaceAll(question, "’", "'"))
	for i, w := range words {
		words[i] = strings.ReplaceAll(w, "'", "")
	}
	try := broadPhrases["always"]
	if strings.TrimSpace(previousQuestion) == "" || BroadQuestion(previousQuestion, "") {
		try = append(append([][]string{}, try...), broadPhrases["first"]...)
	}
	for _, p := range try {
		for i := 0; i+len(p) <= len(words); i++ {
			if !hasAt(words, i, p) {
				continue
			}
			rest := append(append([]string{}, words[:i]...), words[i+len(p):]...)
			if allFiller(rest) && !mentionsNew(words) {
				return true
			}
		}
	}
	return false
}

func hasAt(words []string, i int, p []string) bool {
	for j, w := range p {
		if words[i+j] != w {
			return false
		}
	}
	return true
}

func allFiller(words []string) bool {
	for _, w := range words {
		if !broadFiller[w] {
			return false
		}
	}
	return true
}

// mentionsNew keeps "what features are new" for the release notes.
func mentionsNew(words []string) bool {
	for _, w := range words {
		switch w {
		case "new", "latest", "nuevo", "nuevas", "nuevos", "nueva", "novedades":
			return true
		}
	}
	return false
}

// withTour gives a broad question the tour article alone.
func (h *Help) withTour(arts []HelpArticle, question, previousQuestion string) []HelpArticle {
	if !BroadQuestion(question, previousQuestion) {
		return arts
	}
	var tour *HelpArticle
	for i := range h.Articles {
		if h.Articles[i].ID == TourArticle {
			tour = &h.Articles[i]
			break
		}
	}
	if tour == nil {
		return arts
	}
	// The tour alone: the other matches of a broad question are noise (the
	// More menu's article and its many map rows made "¿Qué puedes hacer?" the
	// one question the model never finished in time, pre-check 2026-12-17).
	return []HelpArticle{*tour}
}

// askedBackAlready reports a question back that would loop: the turn before
// the person's last message was the model's own question (a text ending in
// "?" that is no fixed line), or the question is a broad one the tour
// article answers.
func askedBackAlready(req Request, h *Help) bool {
	n := len(req.Turns)
	if n == 0 {
		return false
	}
	if broadAsked(req) {
		return true
	}
	if n < 2 || req.Turns[n-2].Role != "assistant" {
		return false
	}
	last := strings.TrimSpace(req.Turns[n-2].Text)
	if !strings.HasSuffix(last, "?") {
		return false
	}
	if h != nil {
		for _, m := range h.Lines {
			for _, line := range m {
				if strings.TrimSpace(line) == last {
					return false
				}
			}
		}
	}
	for _, m := range deviceAskLines {
		for _, line := range m {
			if strings.TrimSpace(line) == last {
				return false
			}
		}
	}
	for _, m := range defaultLines {
		for _, line := range m {
			if strings.TrimSpace(line) == last {
				return false
			}
		}
	}
	return true
}

// broadAsked reports a request for a broad question the tour answers: its
// first article is the tour and the person's last message is broad.
func broadAsked(req Request) bool {
	n := len(req.Turns)
	if n == 0 || len(req.Articles) == 0 || req.Articles[0].ID != TourArticle {
		return false
	}
	prev := ""
	for i := n - 2; i >= 0; i-- {
		if req.Turns[i].Role == "user" {
			prev = req.Turns[i].Text
			break
		}
	}
	return BroadQuestion(req.Turns[n-1].Text, prev)
}

// dropLeadingQuestion takes a question back off the front of a tour: "What
// would you like to use? I can help with tabs, …" keeps the tour (GEN-254,
// smoke-34 on 2026-12-17). A reply that is only a question is left alone.
func dropLeadingQuestion(text string) string {
	sentences := splitSentences(text)
	if len(sentences) < 2 || !strings.HasSuffix(strings.TrimSpace(sentences[0]), "?") {
		return text
	}
	var rest []string
	for _, s := range sentences[1:] {
		rest = append(rest, strings.TrimSpace(s))
	}
	return strings.Join(rest, " ")
}

// tourClose is how a tour ends (rule 2a): the invitation to ask more.
var tourClose = map[string]string{"en": "Ask me about any of them.", "es": "Pregúntame por cualquiera de ellas."}

// closeTour ends a tour with its invitation when the model left it off
// (GEN-254, smoke-34 on 2026-12-17), while the reply stays within
// MaxReplyChars.
func closeTour(text, lang string) string {
	close := tourClose["en"]
	if strings.HasPrefix(lang, "es") {
		close = tourClose["es"]
	}
	low := strings.ToLower(text)
	if strings.Contains(low, "any of them") || strings.Contains(low, "cualquiera") {
		return text
	}
	out := strings.TrimSpace(text) + " " + close
	max := MaxReplyChars
	if strings.HasPrefix(lang, "es") {
		max = MaxSpanishTourChars
	}
	if utf8.RuneCountInString(out) > max {
		return text
	}
	return out
}

// MaxSpanishTourChars bounds a Spanish tour (rule 2a): Spanish runs some 15
// to 20 % longer than English, and measured Spanish tours reached 358
// characters before the invitation (smoke-38, 2026-12-17), over MaxReplyChars.
const MaxSpanishTourChars = 410

// langKey is "es" for Spanish, else the language as given, folded.
func langKey(lang string) string {
	l := strings.ToLower(strings.TrimSpace(lang))
	if strings.HasPrefix(l, "es") {
		return "es"
	}
	return l
}
