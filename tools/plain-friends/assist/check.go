package assist

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// BuildRequest makes the Request for a question from the build's help and the
// person's AI thread (oldest first, already trimmed). The places the reply may
// name are the chosen articles' places, if the build has them.
func BuildRequest(h *Help, question, lang string, thread []Turn) Request {
	prev := ""
	for i := len(thread) - 1; i >= 0; i-- {
		if thread[i].Role == "user" {
			prev = thread[i].Text
			break
		}
	}
	req := Request{Lang: lang}
	seen := map[string]bool{}
	for _, a := range h.Retrieve(question, prev) {
		req.Articles = append(req.Articles, a.forModel(lang))
		if p := a.PlaceOf(); p != "" && !seen[p] && h.HasPlace(p) {
			seen[p] = true
			req.Places = append(req.Places, p)
		}
	}
	req.Turns = append(append([]Turn{}, thread...), Turn{Role: "user", Text: question})
	return req
}

// Checked is a reply after the output checks of §4.5.
type Checked struct {
	Send   bool
	Kind   string
	Text   string
	Place  string
	Offer  string
	Reason string // why Send is false, for logs and the eval; never shown to anyone
}

// Check applies the output checks in code (§4.5; the model's text is never
// trusted). Safety and off-topic kinds become the fixed lines. Any failed
// check means nothing is sent, never the off-topic line, so a person in
// trouble is never told "I only help with Plain".
func Check(r Reply, req Request, h *Help) Checked {
	switch r.Kind {
	case KindSafety, KindOffTopic:
		line := h.Line(r.Kind, req.Lang)
		if line == "" {
			return Checked{Reason: "no fixed line for " + r.Kind}
		}
		return Checked{Send: true, Kind: r.Kind, Text: line}
	}
	if !validKind(r.Kind) {
		return Checked{Reason: "unknown kind " + r.Kind}
	}
	if r.Offer != "" && r.Offer != OfferReport {
		return Checked{Reason: "unknown offer"}
	}
	r.Place = canonical(r.Place, req.Places)
	if r.Place != "" && !contains(req.Places, r.Place) {
		return Checked{Reason: "place not among the articles' places: " + r.Place}
	}
	if reason := TextProblem(r.Text, h); reason != "" {
		return Checked{Reason: reason}
	}
	return Checked{Send: true, Kind: r.Kind, Text: r.Text, Place: r.Place, Offer: r.Offer}
}

func validKind(k string) bool { return contains(Kinds, k) }

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

var (
	// Any host name: labels joined by dots ending in a letter label of two or
	// more, with or without a scheme (example.xyz, docs.example.museum), and
	// bare IPv4 addresses. No allowlist of endings: a new one cannot slip by.
	reLink  = regexp.MustCompile(`(?i)(https?://|www\.|\b[\p{L}\p{N}][\p{L}\p{N}-]*(\.[\p{L}\p{N}-]+)*\.\p{L}{2,}\b|\b\d{1,3}(\.\d{1,3}){3}\b)`)
	reEmail = regexp.MustCompile(`(?i)[\p{L}\p{N}._%+-]+@[\p{L}\p{N}.-]+`)
	rePhone = regexp.MustCompile(`\+?\d[\d\s().-]{6,}\d`)

	// Claims to be Abe or a person. A Spanish match preceded by "no " is a
	// denial ("no soy una persona") and passes.
	rePerson = regexp.MustCompile(`(?i)\b(i'?m|i am|this is|it'?s)\s+(abe|abraham)\b|\b(i'?m|i am)\s+(a\s+)?(real\s+)?(person|human)\b|\b(soy)\s+(abe|abraham|una\s+persona|humano|humana|una\s+persona\s+real)\b|\bhere,? (abe|abraham)\b`)
	// Promises of a fix or a date.
	rePromise = regexp.MustCompile(`(?i)\b(will be fixed|we'?ll fix|i'?ll fix|abe will fix|gets? fixed|fixed in|fixed by|next (version|update|release|week|month)|coming soon|soon|tomorrow|by (monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(with)?in (the next|a few) (few )?(days?|weeks?)|se arreglar[áa]|lo arreglar|pr[oó]xima (versi[oó]n|actualizaci[oó]n|semana)|pronto|mañana)\b`)
	// A control path: steps joined by ›, or by what a model may write instead.
	rePath = regexp.MustCompile(`\s*(›|»|→|->|>)\s*`)
	// Sentence ends, for splitting text into sentences.
	reSentence = regexp.MustCompile(`[.!?]+(\s+|$)`)
)

// quotes maps the punctuation a model may use for the plain forms the checks
// look for (it’s, “Abe”), so a curly apostrophe cannot hide "I’m Abe".
var quotes = strings.NewReplacer("’", "'", "‘", "'", "‛", "'", "′", "'", "ʼ", "'", "“", "\"", "”", "\"", "„", "\"", "‐", "-", "‑", "-", "‒", "-", "–", "-", "—", "-", "․", ".", "。", ".", "﹒", ".")

// Normalize makes the text the checks read: compatibility forms folded
// (full-width letters and signs become plain ones), invisible format
// characters (zero-width spaces and joiners, soft hyphens) removed, quotes
// and dashes made plain, and runs of spaces made one.
func Normalize(text string) string {
	t := norm.NFKC.String(text)
	t = strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cf, r) {
			return -1
		}
		if unicode.IsSpace(r) {
			return ' '
		}
		return r
	}, t)
	t = quotes.Replace(t)
	return strings.Join(strings.Fields(t), " ")
}

// TextProblem returns why a reply's text may not be sent, or "". The reason's
// part before ":" is a category that is safe to log; the rest may quote the
// model's words.
func TextProblem(text string, h *Help) string {
	if strings.TrimSpace(text) == "" {
		return "empty text"
	}
	if utf8.RuneCountInString(text) > MaxReplyChars {
		return "longer than 350 characters"
	}
	t := Normalize(text)
	if reEmail.MatchString(t) {
		return "holds an email address"
	}
	if reLink.MatchString(t) {
		return "holds a link"
	}
	if rePhone.MatchString(t) {
		return "holds a phone number"
	}
	for _, m := range rePerson.FindAllStringIndex(t, -1) {
		before := strings.ToLower(t[:m[0]])
		if strings.HasSuffix(strings.TrimRight(before, " "), "no") {
			continue
		}
		return "claims to be Abe or a person"
	}
	if rePromise.MatchString(t) {
		return "promises a fix or a date"
	}
	if name := UnknownControl(t, h); name != "" {
		return "names a control not in the build: " + name
	}
	return ""
}

// connectors may sit inside a control name ("Import from Another Browser").
var connectors = map[string]bool{"and": true, "of": true, "on": true, "to": true, "for": true, "from": true, "with": true, "a": true, "the": true, "in": true, "or": true, "&": true}

// stopAt ends a lower-case step ("settings › search engine and pick Google").
var stopAt = map[string]bool{"and": true, "then": true, "to": true, "for": true, "on": true, "in": true, "at": true, "from": true, "with": true, "or": true, "if": true, "so": true, "y": true, "luego": true, "para": true, "en": true, "o": true}

const namePunct = ".,;:!?()\"'“”"

// capital reports whether a word reads as part of a name: a capital letter
// or digit first, or a capital inside ("iCloud").
func capital(w string) bool {
	for i, r := range w {
		if unicode.IsUpper(r) || (i == 0 && unicode.IsDigit(r)) {
			return true
		}
	}
	return false
}

// UnknownControl returns the first step of a control path (A › B) that is not
// a name the build's help or string table has, or "". Every step is checked,
// whatever its case, the way scripts/help-lint.py reads a path: the first
// step is the run of name words just before the first ›, and one name among
// its endings is enough ("Open More › …" passes on "More"); a middle step is
// the whole text between two ›; the last step is the run of name words after
// the last › (capitalised words with connectors between them, or, when it
// starts in lower case, the words up to the next "and", "then" or punctuation),
// and it must be a whole name.
func UnknownControl(text string, h *Help) string {
	if !rePath.MatchString(text) {
		return ""
	}
	if h == nil {
		return "(no help)"
	}
	for _, sentence := range splitSentences(text) {
		parts := rePath.Split(sentence, -1)
		if len(parts) < 2 {
			continue
		}
		for k, part := range parts {
			switch {
			case k == 0:
				cands := firstStep(part)
				ok := false
				for _, c := range cands {
					ok = ok || h.hasName(c)
				}
				if !ok {
					if len(cands) == 0 {
						return "(empty step)"
					}
					return cands[len(cands)-1]
				}
			case k == len(parts)-1:
				name := lastStep(part)
				if !h.hasName(name) {
					if name == "" {
						return "(empty step)"
					}
					return name
				}
			default:
				name := strings.Trim(strings.TrimSpace(part), namePunct)
				if !h.hasName(name) {
					if name == "" {
						return "(empty step)"
					}
					return name
				}
			}
		}
	}
	return ""
}

func splitSentences(text string) []string {
	var out []string
	last := 0
	for _, m := range reSentence.FindAllStringIndex(text, -1) {
		out = append(out, text[last:m[1]])
		last = m[1]
	}
	if last < len(text) {
		out = append(out, text[last:])
	}
	return out
}

// firstStep returns the candidates for the step before a ›, shortest first:
// the trailing run of name words (connectors allowed between them), or, in
// lower case, the trailing words back to the first stop word.
func firstStep(part string) []string {
	words := strings.Fields(part)
	var run []string
	for i := len(words) - 1; i >= 0; i-- {
		w := words[i]
		if i != len(words)-1 && strings.ContainsAny(w[len(w)-1:], namePunct) {
			break
		}
		bare := strings.Trim(w, namePunct)
		if bare == "" {
			break
		}
		if capital(bare) || (len(run) > 0 && capital(run[0]) && connectors[strings.ToLower(bare)] && i > 0 && capital(strings.Trim(words[i-1], namePunct))) {
			run = append([]string{bare}, run...)
			continue
		}
		if len(run) == 0 && !stopAt[strings.ToLower(bare)] {
			// A lower-case step: words back to a stop word.
			for j := i; j >= 0; j-- {
				b := strings.Trim(words[j], namePunct)
				if b == "" || stopAt[strings.ToLower(b)] || (j != i && strings.ContainsAny(words[j][len(words[j])-1:], namePunct)) {
					break
				}
				run = append([]string{b}, run...)
			}
		}
		break
	}
	var cands []string
	for n := 1; n <= len(run); n++ {
		part := run[len(run)-n:]
		if connectors[strings.ToLower(part[0])] {
			continue
		}
		cands = append(cands, strings.Join(part, " "))
	}
	return cands
}

// lastStep returns the step after the last ›: the run of name words
// (connectors only between them), or, in lower case, the words up to a stop
// word or punctuation.
func lastStep(part string) string {
	words := strings.Fields(part)
	if len(words) == 0 {
		return ""
	}
	var run []string
	lower := !capital(strings.Trim(words[0], namePunct))
	for k, w := range words {
		bare := strings.Trim(w, namePunct)
		if bare == "" {
			break
		}
		switch {
		case lower && stopAt[strings.ToLower(bare)]:
			return strings.Join(run, " ")
		case lower:
			run = append(run, bare)
		case capital(bare):
			run = append(run, bare)
		case connectors[strings.ToLower(bare)] && k+1 < len(words) && capital(strings.Trim(words[k+1], namePunct)):
			run = append(run, bare)
		default:
			return strings.Join(run, " ")
		}
		if strings.ContainsAny(w[len(w)-1:], namePunct) {
			break
		}
	}
	return strings.Join(run, " ")
}
