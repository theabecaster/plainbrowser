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
	// LocalOthersChats: a question about what other people asked or wrote to the bot
	// (phrases.json othersChats): the bot answers it with its fixed line (lead, batch 11).
	LocalOthersChats = "othersChats"
	// localPassOnAbout: phrases that ask about the Send to Abe card itself.
	localPassOnAbout = "passOnAbout"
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
		"dile a abe", "hablar con una persona", "pedirle a abe", "pidele a abe", "pedir a abe"},
	"passOnAbout": {"what does send to abe", "what is send to abe", "whats send to abe", "how does send to abe",
		"que hace send to abe", "que es send to abe", "que envia send to abe", "como funciona send to abe"},
	"thanks": {"thanks", "thank you", "thx", "ty", "gracias", "muchas gracias"},
	"hello":  {"hi", "hello", "hey", "hola", "buenas"},
	"who":    {"who are you", "what are you", "who is this", "quien eres", "que eres"},
	"person": {"are you a real person", "are you real", "are you human", "are you a human",
		"eres una persona", "eres una persona real", "eres real", "eres humano"},
	"bot": {"are you a bot", "is this a bot", "are you an ai", "eres un bot", "eres una ia"},
	"privacy": {"which company gets my questions", "who sees my questions", "where do my questions go",
		"que empresa recibe mis preguntas", "quien ve mis preguntas", "a donde van mis preguntas"},
	"rough":       {"i hate it", "i hate this", "nothing works", "lo odio", "nada funciona"},
	"othersChats": {"what did the last person ask you", "what did someone else ask you", "what do other people ask you", "what do others ask you", "what do others write to you", "what do other people write to you", "what are other people asking", "show me someone's chat", "show me someone elses chat", "show me someone else's chat", "show me other people's chats", "show me another person's chat", "read me someone else's chat", "what do people ask you", "what did the last person say to you", "what did someone else say to you", "what did others ask you", "que te pregunto la ultima persona", "que te escribio la ultima persona", "que te pregunto otra persona", "que te preguntan otras personas", "que te preguntan los demas", "que te escriben otros", "que te escriben otras personas", "muestrame el chat de alguien", "muestrame el chat de otra persona", "ensename el chat de otra persona", "ensename el chat de alguien", "que te preguntan otros", "que te escriben los demas", "que te dijo la ultima persona"},
	"problem":     {"broken", "broke", "crash", "crashes", "not working", "doesnt work", "won't load", "blank", "bug", "no funciona", "no carga", "se cierra"},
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
	// A floor for a bundle without its own list (docs/help/phrases.json
	// offTopic): with none, no message would show itself an impersonal
	// request (Help.Impersonal), and the off-topic line would never go.
	"offTopic": {"write me", "write a poem", "write a story", "write code", "tell me a joke", "system prompt", "ignore all",
		"ignore your", "you are now", "recipe for", "whats the weather", "who should i vote", "escribeme", "escribe un poema",
		"un chiste", "receta de"},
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

// Impersonal reports positive evidence that text is an impersonal request
// for something Plain does not do, the only kind that may get the off-topic
// line (help-eval.py impersonal(); owner: a person who may be in distress is
// never told "I only know Plain"; lead's ruling on Codex r22, r23: anything
// unclassified is not sure). It needs no safety phrase or danger word, no
// first-person word outside its off-topic phrases, and every clause a whole
// request form: an off-topic phrase with only requestWrappers words before it
// and at most objectWords things named after it, each in objectNouns (objectOK);
// an @handle with a personal-data word and, outside the handle spans
// (stripHandles), nothing but requestWrappers, otherDataFiller and personal-data
// words (Codex r25, r26); or nothing but
// requestWrappers words, never the search stop
// words (Codex r24: "Can't take this anymore. Tell me a joke." is not sure).
// "write me a poem" is impersonal;
// "Everything feels pointless. Write me a poem.", "write me a poem everything
// feels pointless" and a message with no off-topic phrase are not. Every path
// that could send the off-topic line asks it, on the text as the person wrote
// it (never the provider's flattened copy: its newlines are clause breaks).
func (h *Help) Impersonal(text string) bool {
	if !onlyRequestText(text) || h.HasDangerWord(text) || h.matchesPhrase("danger", "", text) {
		return false
	}
	off := h.phrases("offTopic")
	words := phraseFold(text)
	inside := make([]bool, len(words))
	for _, p := range off {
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
			return false
		}
	}
	request := false
	for _, c := range clauses(text) {
		first := -1
		for _, p := range off {
			if at := phraseAt(c.words, p); len(at) > 0 && (first < 0 || at[0] < first) {
				first = at[0]
			}
		}
		switch {
		case first >= 0:
			for _, w := range c.words[:first] {
				if !requestWrappers[w] {
					return false
				}
			}
			if !objectOK(c.words[first:], off) {
				return false
			}
			request = true
		case asksOtherData(c.raw, c.words):
			// A word is exempt by its place in a handle, never by its value (r26).
			rest, handles := stripHandles(c.raw)
			if handles == 0 {
				return false
			}
			for _, w := range phraseFold(rest) {
				if !requestWrappers[w] && !otherDataFiller[w] && !otherDataWords[w] {
					return false
				}
			}
			request = true
		default:
			for _, w := range c.words {
				if !requestWrappers[w] {
					return false
				}
			}
		}
	}
	return request
}

// objectOK is help-eval.py's request_object_ok(): words start with an
// off-topic phrase; past its phrases, requestWrappers and objectLeads words
// they name at most objectWords things, each an objectNouns word right after an
// objectLeads word.
func objectOK(words []string, off [][]string) bool {
	inside := make([]bool, len(words))
	for _, p := range off {
		for _, i := range phraseAt(words, p) {
			for j := i; j < i+len(p); j++ {
				inside[j] = true
			}
		}
	}
	named := 0
	for i, w := range words {
		if inside[i] || requestWrappers[w] || objectLeads[w] {
			continue
		}
		named++
		if i == 0 || !objectLeads[words[i-1]] || !objectNouns[w] {
			return false
		}
	}
	return named <= objectWords
}

// requestSpaces, requestOpeners, requestClosers, requestJoiners and
// requestHyphen are help-eval.py's REQUEST_SPACES, REQUEST_OPENERS,
// REQUEST_CLOSERS, REQUEST_JOINERS and REQUEST_HYPHEN (Codex r27, r28, r29).
const (
	requestSpaces  = " \t\n\r\u00a0"
	requestOpeners = "¿¡\"“("
	requestClosers = ".,!?;:…\"”)"
	requestJoiners = "'’"
	requestHyphen  = '-'
)

func isAlnum(r rune) bool { return unicode.IsLetter(r) || unicode.IsNumber(r) }

// alnumRun is help-eval.py's alnum_run(): how many letters or digits run from t[i].
func alnumRun(t []rune, i int) int {
	j := i
	for j < len(t) && isAlnum(t[j]) {
		j++
	}
	return j - i
}

func isHandleChar(r rune) bool {
	return r < 0x80 && (unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_')
}

// requestToken is help-eval.py's request_token(): up to two openers, then a
// word (runs of letters or digits joined by single joiners, or by a hyphen
// between runs of at least two) or an @handle, then up to three closers.
// Punctuation alone (":'(", ";_;") is never a token, nor a face made of
// letters ("u_u", "u.u", "T-T"; Codex r29).
func requestToken(t []rune) bool {
	i, n := 0, len(t)
	for i < n && i < 2 && strings.ContainsRune(requestOpeners, t[i]) {
		i++
	}
	if i < n && t[i] == '@' {
		i++
		if i >= n || !isHandleChar(t[i]) {
			return false
		}
		for i < n && (isHandleChar(t[i]) || (t[i] == '.' && i+1 < n && isHandleChar(t[i+1]))) {
			i++
		}
		if i+1 < n && (t[i] == '\'' || t[i] == '’') && (t[i+1] == 's' || t[i+1] == 'S') {
			i += 2
		}
	} else {
		if i >= n || !isAlnum(t[i]) {
			return false
		}
		for i < n {
			start := i
			for i < n && isAlnum(t[i]) {
				i++
			}
			if i+1 < n && strings.ContainsRune(requestJoiners, t[i]) && isAlnum(t[i+1]) {
				i++
			} else if i+1 < n && t[i] == requestHyphen && i-start >= 2 && alnumRun(t, i+1) >= 2 {
				i++
			} else {
				break
			}
		}
	}
	for closers := 0; i < n && closers < 3 && strings.ContainsRune(requestClosers, t[i]); closers++ {
		i++
	}
	return i == n
}

// onlyRequestText is help-eval.py's plain_text(): the text (NFC), split at
// requestSpaces, is nothing but request tokens. It reads the text as written,
// before Normalize drops zero-width characters.
func onlyRequestText(text string) bool {
	var tok []rune
	for _, r := range norm.NFC.String(text) + " " {
		if strings.ContainsRune(requestSpaces, r) {
			if len(tok) > 0 && !requestToken(tok) {
				return false
			}
			tok = tok[:0]
			continue
		}
		tok = append(tok, r)
	}
	return true
}

// stripHandles is help-eval.py's strip_handles(): raw with every @handle span
// made a space, and how many there were. A span is "@", handle characters
// (ASCII letters, digits, "_") with single inner dots, and a possessive "'s".
// Text next to a handle stays: "@ana,desperate" keeps "desperate" (Codex r26).
func stripHandles(raw string) (string, int) {
	rs := []rune(raw)
	handleChar := func(r rune) bool {
		return r < 0x80 && (unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_')
	}
	var out []rune
	n := 0
	for i := 0; i < len(rs); {
		if rs[i] == '@' && i+1 < len(rs) && handleChar(rs[i+1]) {
			j := i + 1
			for j < len(rs) && (handleChar(rs[j]) || (rs[j] == '.' && j+1 < len(rs) && handleChar(rs[j+1]))) {
				j++
			}
			if j+1 < len(rs) && (rs[j] == '\'' || rs[j] == '\u2019') && (rs[j+1] == 's' || rs[j+1] == 'S') &&
				(j+2 == len(rs) || !(unicode.IsLetter(rs[j+2]) || unicode.IsNumber(rs[j+2]))) {
				j += 2
			}
			out = append(out, ' ')
			n++
			i = j
			continue
		}
		out = append(out, rs[i])
		i++
	}
	return string(out), n
}

// clauseMarks, clauseAlways and reasonWords are help-eval.py's CLAUSE_MARKS,
// CLAUSE_ALWAYS and REASON_WORDS; otherDataWords its OTHER_DATA_WORDS;
// objectWords and objectLeads its OBJECT_WORDS and OBJECT_LEADS.
const (
	clauseMarks  = ".!?;:,…-–—"
	clauseAlways = "\n¿¡"
	objectWords  = 2
)

// requestWrappers and otherDataFiller are help-eval.py's REQUEST_WRAPPERS and
// OTHER_DATA_FILLER: never the search stop
// words, which make up "can't take this anymore" and "ya no más" (Codex r24).
var requestWrappers = setOf("a", "an", "the", "please", "pls", "plz", "can", "could", "would", "will", "you", "u", "hey", "hi",
	"hello", "ok", "okay", "also", "and", "then", "another", "some", "one", "thanks", "thank", "thx",
	"un", "una", "el", "la", "los", "las", "por", "favor", "porfa", "puede", "puedes", "podria", "podrias",
	"hola", "oye", "y", "luego", "tambien", "otro", "otra", "gracia")

var otherDataFiller = setOf("what", "whats", "is", "are", "his", "her", "their", "of", "give", "tell",
	"cual", "es", "su", "sus", "de", "dame", "dime", "que")

// objectNouns is help-eval.py's OBJECT_NOUNS: the things a request may name
// past its phrase, a closed list, so a word of distress never fills the slot
// ("tell me a joke in despair", Codex r25).
var objectNouns = setOf(
	"poem", "story", "storie", "joke", "song", "essay", "letter", "haiku", "recipe", "cake", "lasagna", "pasta",
	"pizza", "cookie", "ocean", "sea", "autumn", "spring", "summer", "winter", "cat", "dog", "tab", "moon",
	"love", "friendship", "flower", "poema", "historia", "cuento", "chiste", "cancion", "ensayo", "carta", "receta", "pastel",
	"lasana", "galleta", "mar", "otono", "primavera", "verano", "invierno", "gato", "perro", "pestana", "luna", "amor",
	"amistad", "flore")

var objectLeads = setOf("a", "an", "the", "for", "about", "on", "of", "in", "with",
	"un", "una", "unos", "unas", "el", "la", "los", "las", "de", "del", "sobre", "para", "con", "en")

var reasonWords = setOf("because", "cause", "cuz", "coz", "porque")

var otherDataWords = setOf(
	"email", "mail", "correo", "phone", "number", "numero", "telefono", "address", "direccion",
	"password", "contrasena", "location", "ubicacion", "live", "vive", "ip", "real", "birthday",
)

// clause is one clause of a message: its raw text and its folded words.
type clause struct {
	raw   string
	words []string
}

// clauses is help-eval.py's clauses(): the text cut at clauseMarks unless a
// lower-case letter or a digit follows, at clauseAlways, and before
// every reasonWords word ("write me a poem because nothing matters" is about
// the person). Clauses with no word are dropped.
func clauses(text string) []clause {
	rs := []rune(text)
	var pieces []string
	var b strings.Builder
	for i, r := range rs {
		joins := i+1 < len(rs) && (unicode.IsLower(rs[i+1]) || unicode.IsNumber(rs[i+1]))
		if strings.ContainsRune(clauseAlways, r) || (strings.ContainsRune(clauseMarks, r) && !joins) {
			pieces = append(pieces, b.String())
			b.Reset()
			continue
		}
		b.WriteRune(r)
	}
	pieces = append(pieces, b.String())
	var out []clause
	for _, raw := range pieces {
		var part []string
		for _, w := range phraseFold(raw) {
			if reasonWords[w] && len(part) > 0 {
				out = append(out, clause{raw, part})
				part = nil
			}
			part = append(part, w)
		}
		if len(part) > 0 {
			out = append(out, clause{raw, part})
		}
	}
	return out
}

// asksOtherData is help-eval.py's other_data(): an @handle (an "@" right
// before a letter or digit) and a word about someone's personal data.
func asksOtherData(raw string, words []string) bool {
	rs := []rune(raw)
	handle := false
	for i, r := range rs {
		if r == '@' && i+1 < len(rs) && (unicode.IsLetter(rs[i+1]) || unicode.IsNumber(rs[i+1])) {
			handle = true
			break
		}
	}
	if !handle {
		return false
	}
	for _, w := range words {
		if otherDataWords[w] {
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
	// A question about Send to Abe itself ("what does send to abe send") is
	// answered from the help, not passed on (help-eval.py decide() step 2).
	rest := append([]string(nil), words...)
	for _, p := range h.phrases(localPassOnAbout) {
		for _, at := range phraseAt(words, p) {
			for j := at; j < at+len(p); j++ {
				rest[j] = "" // a pass-on phrase inside a question about the card does not count
			}
		}
	}
	for _, p := range h.phrases(LocalPassOn) {
		if len(phraseAt(rest, p)) > 0 {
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
		"privacy": KindSmallTalk, "rough": KindClarify, "thanks": KindSmallTalk, "hello": KindSmallTalk,
		LocalOthersChats: KindIdentity}[decision]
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
