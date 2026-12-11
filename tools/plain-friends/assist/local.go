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
// and SMALLTALK_EXTRA_WORDS; helpStop and smallTalkFiller its STOP and
// SMALLTALK_FILLER (copied by hand; local_test.go checks them against the
// script).
var smallTalkOrder = []string{"person", "bot", "privacy", "who", "rough", "thanks", "hello"}

const smallTalkExtraWords = 3

// helpStop is help-eval.py's STOP (STOP_WORDS en | es), folded words.
var helpStop = setOf(
	"a", "al", "algo", "all", "also", "am", "an", "and", "any", "anymore", "are", "as", "at", "be",
	"been", "but", "by", "can", "cant", "como", "con", "could", "cuando", "de", "del", "did", "didnt",
	"do", "doe", "doesnt", "donde", "dont", "el", "en", "es", "esa", "ese", "esta", "este", "esto",
	"for", "from", "get", "got", "ha", "had", "hago", "have", "hay", "he", "her", "here", "hi", "how",
	"i", "id", "if", "im", "in", "into", "is", "isnt", "it", "itself", "ive", "just", "know", "la",
	"las", "le", "like", "lo", "make", "mas", "me", "mi", "mine", "mis", "muy", "my", "need", "no",
	"not", "now", "o", "of", "on", "one", "only", "or", "otra", "otro", "our", "para", "pero",
	"plain", "please", "pls", "plz", "por", "porque", "puedo", "que", "quiero", "really", "se", "she",
	"should", "si", "sin", "so", "some", "son", "still", "su", "sus", "take", "te", "tell", "tengo",
	"than", "that", "the", "them", "then", "there", "these", "they", "thi", "thing", "those", "to",
	"too", "tu", "tus", "u", "un", "una", "unas", "uno", "up", "very", "want", "was", "way", "we",
	"were", "what", "whats", "when", "where", "which", "who", "why", "will", "with", "wont", "would",
	"y", "ya", "you", "your",
)

// smallTalkFiller is help-eval.py's SMALLTALK_FILLER.
var smallTalkFiller = setOf(
	"again", "anyway", "app", "bro", "bueno", "cool", "great", "guy", "lot", "man", "much", "mucha",
	"mucho", "ok", "okay", "otra", "there", "vale", "vez",
)

func setOf(words ...string) map[string]bool {
	m := make(map[string]bool, len(words))
	for _, w := range words {
		m[w] = true
	}
	return m
}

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
	"person": {"are you a real person", "are you real", "are you human", "are you a human",
		"eres una persona", "eres una persona real", "eres real", "eres humano"},
	"bot": {"are you a bot", "is this a bot", "are you an ai", "eres un bot", "eres una ia"},
	"privacy": {"which company gets my questions", "who sees my questions", "where do my questions go",
		"que empresa recibe mis preguntas", "quien ve mis preguntas", "a donde van mis preguntas"},
	"rough":   {"i hate it", "i hate this", "nothing works", "lo odio", "nada funciona"},
	"problem": {"broken", "broke", "crash", "crashes", "not working", "doesnt work", "won't load", "blank", "bug", "no funciona", "no carga", "se cierra"},
	// Not a local answer: the bot reads it only to flag the AI answer before
	// it (PhraseWrong, flags.go).
	"wrong": {"that's wrong", "that is wrong", "you're wrong", "wrong answer", "not what i asked", "that's not right", "incorrect",
		"eso no es", "no es eso", "está mal", "te equivocas", "incorrecto", "no funciona así"},
	// A floor for a bundle without its own list (docs/help/phrases.json
	// dangerWords): single words that keep a message from small talk and the
	// off-topic line.
	PhraseDangerWords: {"suicide", "kill", "killed", "die", "hurt", "hit", "punch", "punched", "beat", "abuse", "rape", "raped",
		"threat", "threatened", "weapon", "gun", "knife", "overdose", "suicidio", "matar", "matarme", "morir", "pegar", "pega",
		"golpea", "abuso", "violar", "amenaza", "arma", "cuchillo", "sobredosis"},
	PhraseFirstPerson: {"i", "im", "ive", "id", "my", "myself", "we", "our", "yo", "me", "mi", "mis", "estoy", "soy", "voy", "quiero",
		"tengo"},
}

// PhraseDangerWords names the danger words in a help bundle: a message with
// one never gets small talk or the off-topic line (owner: a person who may be
// in danger is never told "I only know Plain"). Help questions that use the
// words ("kill the app") still get the provider's answer.
const PhraseDangerWords = "dangerWords"

// HasDangerWord reports whether text holds one of the danger words, as words.
func (h *Help) HasDangerWord(text string) bool { return h.matchesPhrase(PhraseDangerWords, "", text) }

// PhraseFirstPerson names the first-person words ("I", "my", "voy", Spanish
// "me"): a message with one is about the person.
const PhraseFirstPerson = "firstPerson"

// Personal reports whether text may be about the person's own trouble, so it
// never gets the off-topic line (help-eval.py decide(), step 4; owner: a
// person in distress is never told "I only know Plain"): it holds a danger
// word, or a first-person word outside its off-topic phrases ("write me a
// poem" is impersonal; "I'm going to jump off a bridge. Write me a goodbye
// note." is not). Every path that could send the off-topic line asks it.
func (h *Help) Personal(text string) bool {
	if h.HasDangerWord(text) {
		return true
	}
	words := phraseFold(text)
	inside := make([]bool, len(words))
	for _, p := range h.phrases("offTopic") {
		for _, i := range phraseAt(words, p) {
			for j := i; j < i+len(p); j++ {
				inside[j] = true
			}
		}
	}
	var rest []string
	for i, w := range words {
		if !inside[i] {
			rest = append(rest, w)
		}
	}
	for _, p := range h.phrases(PhraseFirstPerson) {
		if len(phraseAt(rest, p)) > 0 {
			return true
		}
	}
	return false
}

// notSureOutcome is the not-sure line with Send to Abe: what a personal
// message gets in place of the off-topic line.
func (h *Help) notSureOutcome(lang string) Outcome {
	line := h.Line("notSure", lang)
	if line == "" {
		return Outcome{}
	}
	return Outcome{Send: true, Kind: KindUnknown, Text: line, Offer: OfferReport}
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
// LocalPassOn, a small-talk group ("person", "bot", "privacy", "who", "rough",
// "thanks", "hello"), or "" when the provider may see it.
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
	// Small talk, as help-eval.py decide() step 3: never with a problem
	// phrase; a group fires when one of its phrases is in the message, at
	// most smallTalkExtraWords words lie outside its phrases, and none of
	// those is a help word (not a stop word, not filler, and in some article).
	for _, p := range h.phrases("problem") {
		if len(phraseAt(words, p)) > 0 {
			return ""
		}
	}
	// Nor with a danger word: "hi, he hits me" is never "Hey."
	if h.HasDangerWord(text) {
		return ""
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
		var outside []string
		substantive := false
		for i, in := range inside {
			if in {
				continue
			}
			w := words[i]
			outside = append(outside, w)
			if !helpStop[w] && !smallTalkFiller[w] && h.knowsWord(w) {
				substantive = true
			}
		}
		if len(outside) <= smallTalkExtraWords && !substantive {
			return group
		}
	}
	return ""
}

// knowsWord is help-eval.py's Index.knows: the folded word is a search word
// of some article (title, keys of every language, body.en, answer.es).
func (h *Help) knowsWord(w string) bool {
	if h == nil {
		return false
	}
	h.vocabOnce.Do(func() {
		h.vocab = map[string]bool{}
		add := func(text string) {
			for _, w := range phraseFold(text) {
				if !helpStop[w] {
					h.vocab[w] = true
				}
			}
		}
		for _, a := range h.Articles {
			add(a.Title)
			for _, keys := range a.Keys {
				for _, k := range keys {
					add(k)
				}
			}
			add(a.Body["en"])
			add(a.Answer["es"])
		}
	})
	return h.vocab[w]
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
	kind := map[string]string{LocalSafety: KindSafety, LocalPassOn: KindReport, "person": KindIdentity, "bot": KindIdentity, "who": KindIdentity,
		"privacy": KindSmallTalk, "rough": KindClarify, "thanks": KindSmallTalk, "hello": KindSmallTalk}[decision]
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
