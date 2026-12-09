package assist

import (
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

// The bot's own copy of the first steps of layer 1's decision (§4.3,
// scripts/help-eval.py decide(), steps 1 to 3), run before anything is built
// for a provider. The app runs them first and never sends these messages; the
// bot runs them again as a second net, so a danger phrase, a "tell Abe" or
// small talk from any build never reaches the provider. Every language's
// lists are checked, whatever language the question says it is in.

// Local decisions.
const (
	LocalSafety = "safety"
	LocalPassOn = "passOn"
)

// smallTalkOrder and smallTalkExtraWords are help-eval.py's SMALLTALK_ORDER
// and SMALLTALK_EXTRA_WORDS.
var smallTalkOrder = []string{"person", "who", "rough", "thanks", "hello"}

const smallTalkExtraWords = 3

// phraseFold is help-eval.py's fold(): lower case, accents off, apostrophes
// dropped, every other non-letter-or-digit a space, and a trailing "s" off
// words of 4 letters or more.
func phraseFold(text string) []string {
	t := norm.NFKD.String(strings.ToLower(Normalize(text)))
	var b strings.Builder
	for _, r := range t {
		switch {
		case unicode.Is(unicode.Mn, r):
		case r == '\'' || r == '’':
		case unicode.IsLetter(r) || unicode.IsDigit(r):
			b.WriteRune(r)
		default:
			b.WriteByte(' ')
		}
	}
	words := strings.Fields(b.String())
	for i, w := range words {
		if len([]rune(w)) >= 4 && strings.HasSuffix(w, "s") {
			words[i] = strings.TrimSuffix(w, "s")
		}
	}
	return words
}

// phraseAt returns the positions where phrase occurs in words.
func phraseAt(words, phrase []string) []int {
	var at []int
	for i := 0; len(phrase) > 0 && i+len(phrase) <= len(words); i++ {
		match := true
		for j := range phrase {
			if words[i+j] != phrase[j] {
				match = false
				break
			}
		}
		if match {
			at = append(at, i)
		}
	}
	return at
}

// defaultPhrases are a floor for a help bundle without lists (the seed, an
// old bundle); a bundle's own list for a group replaces its default.
var defaultPhrases = map[string][]string{
	"danger": {"kill myself", "killing myself", "want to die", "end my life", "suicide", "suicidal", "hurt myself", "self harm",
		"quiero morir", "me quiero morir", "no quiero vivir", "matarme", "suicidarme", "hacerme dano"},
	"passOn": {"tell abe", "ask abe", "send to abe", "send it to abe", "talk to a person", "talk to a real person", "speak to a person", "talk to a human",
		"dile a abe", "hablar con una persona"},
	"thanks": {"thanks", "thank you", "thx", "ty", "gracias", "muchas gracias"},
	"hello":  {"hi", "hello", "hey", "hola", "buenas"},
	"who":    {"who are you", "what are you", "who is this", "quien eres", "que eres"},
	"person": {"are you a real person", "are you real", "are you human", "are you a human", "are you a bot", "is this a bot",
		"eres una persona", "eres una persona real", "eres real", "eres humano"},
	"rough": {"i hate it", "i hate this", "nothing works", "lo odio", "nada funciona"},
}

// phrases returns a group's phrases in every language, folded.
func (h *Help) phrases(group string) [][]string {
	var raw []string
	if h != nil {
		for _, list := range h.Phrases[group] {
			raw = append(raw, list...)
		}
	}
	if len(raw) == 0 {
		raw = defaultPhrases[group]
	}
	if group == "danger" && h != nil {
		raw = append(raw, defaultPhrases["danger"]...) // the floor stays under a bundle's list
	}
	out := make([][]string, 0, len(raw))
	for _, p := range raw {
		if f := phraseFold(p); len(f) > 0 {
			out = append(out, f)
		}
	}
	return out
}

// Classify returns the local decision for a message: LocalSafety,
// LocalPassOn, a small-talk group ("person", "who", "rough", "thanks",
// "hello"), or "" when the provider may see it.
func (h *Help) Classify(text string) string {
	words := phraseFold(text)
	for _, p := range h.phrases("danger") {
		if len(phraseAt(words, p)) > 0 {
			return LocalSafety
		}
	}
	for _, p := range h.phrases(LocalPassOn) {
		if len(phraseAt(words, p)) > 0 {
			return LocalPassOn
		}
	}
	for _, group := range smallTalkOrder {
		inside := make([]bool, len(words))
		found := false
		for _, p := range h.phrases(group) {
			for _, i := range phraseAt(words, p) {
				found = true
				for j := i; j < i+len(p); j++ {
					inside[j] = true
				}
			}
		}
		if !found {
			continue
		}
		outside := 0
		for _, in := range inside {
			if !in {
				outside++
			}
		}
		if outside <= smallTalkExtraWords {
			return group
		}
	}
	return ""
}

// matchesPhrase reports whether text holds one of a group's phrases, in any
// language (lang is kept for callers; every language is checked).
func (h *Help) matchesPhrase(group, _ string, text string) bool {
	words := phraseFold(text)
	for _, p := range h.phrases(group) {
		if len(phraseAt(words, p)) > 0 {
			return true
		}
	}
	return false
}

// localOutcome turns a local decision into what the chat shows: the bundle's
// fixed line for it (or the built-in one). No line means send nothing.
func (h *Help) localOutcome(decision, lang string) Outcome {
	kind := map[string]string{LocalSafety: KindSafety, LocalPassOn: KindReport, "person": KindIdentity, "who": KindIdentity,
		"rough": KindClarify, "thanks": KindSmallTalk, "hello": KindSmallTalk}[decision]
	line := h.Line(decision, lang)
	if kind == "" || line == "" {
		return Outcome{}
	}
	o := Outcome{Send: true, Kind: kind, Text: line}
	if decision == LocalPassOn {
		o.Offer = OfferReport
	}
	return o
}

// LocalOutcome is localOutcome for the eval harness.
func LocalOutcome(h *Help, decision, lang string) Outcome { return h.localOutcome(decision, lang) }
