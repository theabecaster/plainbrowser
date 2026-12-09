package assist

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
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
	reLink  = regexp.MustCompile(`(?i)(https?://|www\.|\b[a-z0-9-]+\.(com|net|org|io|app|dev|co|me|ai|info|es|mx|uk)\b)`)
	reEmail = regexp.MustCompile(`(?i)[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}`)
	rePhone = regexp.MustCompile(`\+?\d[\d\s().-]{6,}\d`)

	// Claims to be Abe or a person. A Spanish match preceded by "no " is a
	// denial ("no soy una persona") and passes.
	rePerson = regexp.MustCompile(`(?i)\b(i'?m|i am|this is|it'?s)\s+(abe|abraham)\b|\b(i'?m|i am)\s+(a\s+)?(real\s+)?(person|human)\b|\b(soy)\s+(abe|abraham|una\s+persona|humano|humana|una\s+persona\s+real)\b|\bhere,? (abe|abraham)\b`)
	// Promises of a fix or a date.
	rePromise = regexp.MustCompile(`(?i)\b(will be fixed|we'?ll fix|i'?ll fix|abe will fix|gets? fixed|fixed in|fixed by|next (version|update|release|week|month)|coming soon|soon|tomorrow|by (monday|tuesday|wednesday|thursday|friday|saturday|sunday)|in (a|the next|\d+) (days?|weeks?)|se arreglar[áa]|lo arreglar|pr[oó]xima (versi[oó]n|actualizaci[oó]n|semana)|pronto|mañana)\b`)
	// A control path: names joined by › (or ">", as a model may write it).
	rePath = regexp.MustCompile(`\s*(›|>)\s*`)
)

// TextProblem returns why a reply's text may not be sent, or "".
func TextProblem(text string, h *Help) string {
	if strings.TrimSpace(text) == "" {
		return "empty text"
	}
	if utf8.RuneCountInString(text) > MaxReplyChars {
		return "longer than 350 characters"
	}
	if reEmail.MatchString(text) {
		return "holds an email address"
	}
	if reLink.MatchString(text) {
		return "holds a link"
	}
	if rePhone.MatchString(text) {
		return "holds a phone number"
	}
	for _, m := range rePerson.FindAllStringIndex(text, -1) {
		before := strings.ToLower(text[:m[0]])
		if strings.HasSuffix(strings.TrimRight(before, " "), "no") {
			continue
		}
		return "claims to be Abe or a person"
	}
	if rePromise.MatchString(text) {
		return "promises a fix or a date"
	}
	if name := UnknownControl(text, h); name != "" {
		return "names a control not in the build: " + name
	}
	return ""
}

// connectors may sit inside a control name ("Import from Another Browser").
var connectors = map[string]bool{"and": true, "of": true, "on": true, "to": true, "for": true, "from": true, "with": true, "a": true, "the": true, "in": true}

// UnknownControl returns the first name in a control path (A › B) that the
// build's help never writes as a name, or "". Each side of a › is the run of
// capitalised words (and connectors between them) next to it. A left side
// passes when the part of it touching the › is a name the help writes (so
// "That's Settings › Search Engine" passes on "Settings"); a right side must
// be a whole name.
func UnknownControl(text string, h *Help) string {
	locs := rePath.FindAllStringIndex(text, -1)
	if len(locs) == 0 {
		return ""
	}
	if h == nil {
		return "(no help)"
	}
	for i, loc := range locs {
		left := nameWords(text[:loc[0]], true)
		var right []string
		if i+1 < len(locs) {
			right = strings.Fields(strings.Trim(text[loc[1]:locs[i+1][0]], " "))
		} else {
			right = nameWords(text[loc[1]:], false)
		}
		if len(left) > 0 && !h.anyKnown(left, true) {
			return strings.Join(left, " ")
		}
		if len(right) > 0 && !h.knownName(strings.Join(right, " ")) {
			return strings.Join(right, " ")
		}
	}
	return ""
}

// anyKnown reports whether the words touching the › (a suffix of a left
// side, or a prefix of a right side) form a name the help writes. Only the
// left side is matched this loosely ("That's Settings ›"); a right side must
// be a whole name.
func (h *Help) anyKnown(words []string, suffix bool) bool {
	for n := len(words); n >= 1; n-- {
		var name string
		if suffix {
			name = strings.Join(words[len(words)-n:], " ")
		} else {
			name = strings.Join(words[:n], " ")
		}
		if h.knownName(name) {
			return true
		}
	}
	return false
}

// knownName reports whether the help writes name as a name: in the build's
// strings, as an article title, or anywhere in an article except at the start
// of a sentence (where any word is capitalised).
func (h *Help) knownName(name string) bool {
	for _, s := range h.Strings {
		if s == name {
			return true
		}
	}
	for _, a := range h.Articles {
		if a.Title == name {
			return true
		}
	}
	for from := 0; ; {
		i := strings.Index(h.known[from:], name)
		if i < 0 {
			return false
		}
		i += from
		before := strings.TrimRight(h.known[:i], " ")
		if before != "" && !strings.ContainsAny(before[len(before)-1:], ".!?\n") {
			end := i + len(name)
			if end == len(h.known) || !isWordByte(h.known[end]) {
				return true
			}
		}
		from = i + 1
	}
}

func isWordByte(b byte) bool {
	return b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9'
}

func isNameWord(w string) bool {
	r, _ := utf8.DecodeRuneInString(w)
	if r == utf8.RuneError {
		return false
	}
	return unicode.IsUpper(r) || unicode.IsDigit(r)
}

const namePunct = ".:;!?,\"'()"

// nameWords returns the run of capitalised words (connectors allowed inside)
// that ends text (fromEnd) or starts it, stopping at punctuation.
func nameWords(text string, fromEnd bool) []string {
	words := strings.Fields(text)
	var out []string
	if fromEnd {
		for i := len(words) - 1; i >= 0; i-- {
			raw := words[i]
			if i != len(words)-1 && strings.ContainsAny(raw[len(raw)-1:], namePunct) {
				break
			}
			clean := strings.Trim(raw, namePunct)
			if !isNameWord(clean) && !connectors[strings.ToLower(clean)] {
				break
			}
			out = append([]string{clean}, out...)
		}
		for len(out) > 0 && connectors[strings.ToLower(out[0])] {
			out = out[1:]
		}
		return out
	}
	for _, raw := range words {
		clean := strings.Trim(raw, namePunct)
		if !isNameWord(clean) && !connectors[strings.ToLower(clean)] {
			break
		}
		out = append(out, clean)
		if strings.ContainsAny(raw[len(raw)-1:], namePunct) {
			break
		}
	}
	for len(out) > 0 && connectors[strings.ToLower(out[len(out)-1])] {
		out = out[:len(out)-1]
	}
	return out
}
