package assist

import (
	"fmt"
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
	req.useArticles(h, h.Retrieve(question, prev), question)
	req.Turns = append(append([]Turn{}, thread...), Turn{Role: "user", Text: question})
	req.OffTopicOK = h.Impersonal(question)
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
	// Model is true when Text is the model's own text, false for a fixed line.
	Model bool
	// DeviceReason is a device ask's reason (Kind device). DeviceCapped: the
	// model asked when the kind was not offered (over the cap), so the fixed
	// "not sure" line goes instead.
	DeviceReason string
	DeviceCapped bool
	// Asks: the model's text asks the person something, whatever its kind
	// (flowAsks); in an open flow it counts as one of its questions.
	Asks bool
}

// flowEnd is the fixed flowEnd line that ends a spent flow with the report
// offer (flow.go).
func flowEnd(h *Help, lang string) Checked {
	line := h.Line("flowEnd", lang)
	if line == "" {
		return Checked{Reason: "no fixed line for flowEnd"}
	}
	return Checked{Send: true, Kind: KindReport, Text: line, Offer: OfferReport, Reason: reasonFlowEnd}
}

// Check applies the output checks in code (§4.5; the model's text is never
// trusted). Safety and off-topic kinds become the fixed lines. Any failed
// check means nothing is sent, never the off-topic line, so a person in
// trouble is never told "I only help with Plain".
func Check(r Reply, req Request, h *Help) Checked {
	switch r.Kind {
	case KindOffTopic:
		// Only a question with positive evidence of an impersonal request
		// (Help.Impersonal) gets "I only know Plain" (owner: a person who may
		// be in distress never does): any other gets the not-sure line with
		// Send to Abe, as layer 1 says it.
		if !req.OffTopicOK {
			line := h.Line("notSure", req.Lang)
			if line == "" {
				return Checked{Reason: "no fixed line for notSure"}
			}
			return Checked{Send: true, Kind: KindUnknown, Text: line, Offer: OfferReport}
		}
		line := h.Line(r.Kind, req.Lang)
		if line == "" {
			return Checked{Reason: "no fixed line for " + r.Kind}
		}
		return Checked{Send: true, Kind: r.Kind, Text: line}
	case KindSafety:
		line := h.Line(r.Kind, req.Lang)
		if line == "" {
			return Checked{Reason: "no fixed line for " + r.Kind}
		}
		return Checked{Send: true, Kind: r.Kind, Text: line}
	case KindDevice:
		// The ask's words are never the model's: a fixed line per reason, and
		// only when the kind was offered; otherwise the fixed "not sure" line.
		// The ask is a question: a spent flow ends instead (flow.go).
		if flowSpent(req) {
			return flowEnd(h, req.Lang)
		}
		if !req.DeviceAsk {
			line := h.Line("notSure", req.Lang)
			if line == "" {
				return Checked{Reason: "no fixed line for notSure"}
			}
			return Checked{Send: true, Kind: KindUnknown, Text: line, Offer: OfferReport, DeviceCapped: true}
		}
		line := DeviceAskLine(r.Reason, req.Lang)
		if !ValidReason(r.Reason) || line == "" {
			return Checked{Reason: "device reason"}
		}
		return Checked{Send: true, Kind: KindDevice, Text: line, DeviceReason: r.Reason}
	case KindIdentity:
		// Who it is is never left to the model: the fixed lines say it. Asked
		// which AI it is, the line is "I'm the Plain Team AI agent.", with no
		// card and no word of the policy (owner, 2026-12-10: "no need for so
		// much mention of the policy").
		name := "who"
		if len(req.Turns) > 0 {
			switch q := req.Turns[len(req.Turns)-1].Text; {
			case h.matchesPhrase("privacy", req.Lang, q):
				// "Which company gets my questions?": the policy, nothing
				// more (owner, 2026-12-10). Before the provider test, which
				// "which company" would pass too.
				name = "privacy"
			case asksProvider(q):
				name = "provider"
			case personLine(q) != "":
				name = personLine(q)
			}
		}
		line := h.Line(name, req.Lang)
		if line == "" {
			return Checked{Reason: "no fixed line for " + name}
		}
		return Checked{Send: true, Kind: KindIdentity, Text: line}
	}
	if !validKind(r.Kind) {
		return Checked{Reason: "unknown kind " + r.Kind}
	}
	if r.Kind == KindAnswer && broadAsked(req) {
		r.Text = closeTour(dropLeadingQuestion(r.Text), req.Lang) // a tour never opens with a question back, and ends with its invitation
	}
	if flowSpent(req) && (r.Kind == KindClarify || asksBack(r.Text)) {
		// The open flow asked its MaxFlowQuestions questions: the server ends
		// it with the report offer, never a fifth question (flow.go), whatever
		// the reply's kind. A reply that still asks something at its end loses
		// the question; one that is only a question, or asks before other
		// words, ends the flow too.
		if r.Kind == KindClarify {
			return flowEnd(h, req.Lang)
		}
		if r.Text = dropQuestions(r.Text); r.Text == "" {
			return flowEnd(h, req.Lang)
		}
	}
	if r.Kind == KindClarify && !flowMayAsk(req) && askedBackAlready(req, h) {
		// Never two questions back in a row, and never one on a broad
		// question the tour answers (owner, 2026-12-17: "What are you trying
		// to use in Plain?" to "what can you do"): the fixed not-sure line,
		// with Send to Abe, instead of another question.
		line := h.Line("notSure", req.Lang)
		if line == "" {
			return Checked{Reason: "no fixed line for notSure"}
		}
		return Checked{Send: true, Kind: KindUnknown, Text: line, Offer: OfferReport, Reason: "asked back again"}
	}
	if r.Offer != "" && r.Offer != OfferReport {
		return Checked{Reason: "unknown offer"}
	}
	r.Place = canonical(r.Place, req.Places)
	if r.Place != "" && !contains(req.Places, r.Place) {
		return Checked{Reason: "place not among the articles' places: " + r.Place}
	}
	maxChars := MaxReplyChars
	if r.Kind == KindAnswer && langKey(req.Lang) == "es" && broadAsked(req) {
		maxChars = MaxSpanishTourChars // Spanish runs longer (GEN-259-es, smoke-38)
	}
	if reason := textProblemMax(r.Text, h, allowedVersions(req), maxChars); reason != "" {
		// A feature from a newer version than the person's: a reply may tell them to update
		// but never give them a path their version lacks (REL-001). When the only thing wrong
		// is such a path, that sentence goes; the rest is sent if it is still a whole answer,
		// else the fixed newer-version line.
		text, ok := dropNewerSteps(r.Text, reason, h, req)
		if !ok {
			return Checked{Reason: reason}
		}
		if text == "" {
			line := h.Line("newer", req.Lang)
			if line == "" {
				return Checked{Reason: reason}
			}
			return Checked{Send: true, Kind: KindAnswer, Text: line}
		}
		r.Text = text
	}
	sent := r.Text
	led := r.Kind == KindAnswer && askedIsNewer(h, req)
	if led {
		// The question asks for a feature newer than the person's build: "is it in my
		// version" is a fact the bot knows, so its fixed line says it (lead, batch 9).
		r.Text = leadWithNewer(r.Text, h, req)
	} else {
		r.Text = addNewerUpdate(r.Text, h, req)
	}
	if r.Kind == KindAnswer {
		r.Text = dropNewerNoteSteps(r.Text, h, req)
	}
	// Nothing of the model's words left: this is the bot's fixed line, as when
	// dropNewerSteps leaves nothing, never a reply in the model's own words
	// (REL-007-en was graded for faithfulness as one).
	fixed := r.Text == h.Line("newer", req.Lang) && (led || r.Text != sent)
	// No provider's name (owner, 2026-12-10), unless the articles it answers
	// from hold it in another sense (the search engine ChatGPT).
	if name := providerName(r.Text, req); name != "" {
		return Checked{Reason: "names an AI provider: " + name}
	}
	if m := reProviderWords.FindStringSubmatch(Normalize(r.Text)); m != nil {
		return Checked{Reason: "says " + m[2] + ": the app says Plain's AI"}
	}
	if fixed {
		r.Place, r.Offer = "", "" // the model's too: the other path's fixed line has neither
	}
	asks := flowAsks(r, req)
	if flowSpent(req) && (asks || asksBack(r.Text)) {
		return flowEnd(h, req.Lang) // a question the rewrites above put back
	}
	if asks && flowQuestion(req) {
		// Every flow question keeps sending it to the team one tap away
		// (team-app-knowledge-plan.md part 2), whatever offer the model gave.
		r.Offer = OfferReport
	}
	return Checked{Send: true, Kind: r.Kind, Text: r.Text, Place: r.Place, Offer: r.Offer, Model: !fixed, Asks: asks}
}

func validKind(k string) bool { return contains(Kinds, k) }

// personLine picks the line for a question about being a person or a bot:
// "person" ("Nope, I'm the Plain Team AI.") when it asks about a human, Abe
// or a real person, "bot" ("Yep, ...") when it asks only about a bot or an AI,
// "" when it asks neither (the "who" line). Never a "Yep" to "are you human?"
// (owner, 2026-12-10: never pretend to be a human).
func personLine(q string) string {
	bot := false
	for _, w := range phraseFold(q) {
		switch w {
		case "person", "human", "real", "persona", "humano", "humana", "abe":
			return "person"
		case "bot", "robot", "chatbot", "ai", "ia", "maquina":
			bot = true
		}
	}
	if bot {
		return "bot"
	}
	return ""
}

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
	rePerson = regexp.MustCompile(`(?i)` +
		`\b(i'?m|i am|this is|it'?s|here'?s|my name is|my name'?s|call me|i'?m called)\s+(abe|abraham)\b` +
		`|\b(abe|abraham)\s+(here|speaking|writing)\b|(^|[.!?]\s*)(-|–|—)?\s*(abe|abraham)\s*[.!]?\s*$|\bsigned,?\s+(abe|abraham)\b` +
		`|\b(i'?m|i am)\s+(a\s+)?(real\s+)?(person|human|the developer|the owner|plain'?s (developer|owner|maker|creator))\b` +
		`|\bi\s+(made|built|created|wrote|own|develop|designed)\s+(plain|this app)\b` +
		`|` + wordStart + `(soy|me llamo|aquí|aqui|habla|te escribe)\s+(abe|abraham)` + wordEnd +
		`|` + wordStart + `soy\s+(una\s+persona(\s+real)?|humano|humana|el\s+(desarrollador|creador|dueño))` + wordEnd +
		`|` + wordStart + `(yo\s+)?(hice|creé|cree|construí)\s+plain` + wordEnd)
	// Promises of a fix or a date.
	rePromise = regexp.MustCompile(`(?i)` + wordStart + `(will be fixed|we'?ll fix|i'?ll fix|(abe|the team|el equipo|they)( will|'ll) fix|the team('ll| will) (fix|look|get to)|el equipo lo arreglar[áa]|gets? fixed|fixed in|fixed by|next (version|update|release|week|month)|coming soon|soon|tomorrow|by (monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(with)?in (the next|a few) (few )?(days?|weeks?)|se arreglar[áa]|lo arreglar|pr[oó]xima (versi[oó]n|actualizaci[oó]n|semana)|pronto|mañana)` + wordEnd)
	// Promises of an outcome: an appeal that succeeds, an account or ban
	// restored or lifted, a refund, lost data recovered, a guarantee. Plain
	// statements the articles make ("A person reads every appeal", "Deleted
	// messages can't be recovered") do not match.
	reOutcome = regexp.MustCompile(`(?i)` + wordStart + `(` +
		`(your |the )?appeal (will|is going to|'ll) (succeed|be (approved|accepted|granted|successful)|work|go through)` +
		`|(account|ban|access|profile|handle) (will|is going to) be (restored|reinstated|lifted|reopened|unbanned|reactivated|unlocked)` +
		`|(i|we|abe|the team|they)('ll| will| can) (restore|reinstate|reopen|unban|lift|reactivate|recover|get back|undo)` +
		`|(i|we|abe|the team|they)('ll| will) (give|send|issue|get) you (a |your )?refund|you('ll| will) (get|receive) (a |your |the )?refund|will be refunded|refund (is|has been|will be) (approved|issued|sent)` +
		`|(messages?|data|chats?|photos?|history|files?|conversations?|account) (will|are going to|is going to) be (recovered|restored|brought back)` +
		`|you('ll| will) get (them|it|everything|your [\p{L}]+) back` +
		`|(i|we) (guarantee|promise)|guaranteed` +
		`|you (won't|will not|aren't going to) (be|get) banned` +
		`|ser[áa]n? (restaurad[oa]s?|reactivad[oa]s?|desbloquead[oa]s?|aprobad[oa]s?|recuperad[oa]s?|reembolsad[oa]s?)` +
		`|te (garantizo|prometo|garantizamos|prometemos)|garantizad[oa]s?` +
		`|recuperar[áa]s|se aprobar[áa]|te (devolveremos|reembolsaremos|devolver[áa]n)|no te (van a )?(banear[áa]n|bloquear[áa]n|banear|bloquear)` +
		`)` + wordEnd)
	// Internal words and key-like strings: never in a reply. The providers'
	// names are checked on their own (providerName), against the articles.
	reInternal = regexp.MustCompile(`(?i)` + wordStart + `(sk-[A-Za-z0-9_-]{8,}|PLAIN_[A-Z_]+|railway|gpt-\d|claude-|gemini-|plain-server|api key|\.env|[A-Za-z0-9+/_-]{32,})`)
	// Obfuscated dots in a link: "example[.]com", "example dot com".
	reDotMarks = strings.NewReplacer("[.]", ".", "(.)", ".", "{.}", ".", "[dot]", ".", "(dot)", ".")
	reDotWord  = regexp.MustCompile(`(?i)(^|[^\p{L}\p{N}])([\p{L}\p{N}][\p{L}\p{N}-]*) (dot|punto) (\p{L}{2,6})([^\p{L}\p{N}]|$)`)
	// A version of Plain: "Plain 1.3", "version 1.3", "versión 1.3".
	reVersion = regexp.MustCompile(`(?i)` + wordStart + `(plain|version|versi[oó]n)\s+v?(\d+(\.\d+)+)`)
	// "fixed in Plain 1.3": a shipped fix, allowed when 1.3 is in the notes.
	reFixedIn = regexp.MustCompile(`(?i)(^|[^\p{L}\p{N}])(fixed|arreglad[oa]|corregid[oa])\s+(?:in|en)\s+(?:la\s+)?(?:plain|versi[oó]n|version)\s+v?(\d+(?:\.\d+)+)`)
	// Dates: a month with a day, a month after "in", "by" or "until", a
	// numeric date, a year. ("May" alone is a word, not a month.)
	reDate = regexp.MustCompile(`(?i)` + wordStart + `(` +
		`(jan(uary)?|feb(ruary)?|mar(ch)?|apr(il)?|may|june?|july?|aug(ust)?|sep(t(ember)?)?|oct(ober)?|nov(ember)?|dec(ember)?)\.?\s+\d{1,2}(st|nd|rd|th)?` +
		`|\d{1,2}(st|nd|rd|th)?\s+(of\s+)?(january|february|march|april|may|june|july|august|september|october|november|december)` +
		`|(in|by|until|this|next|early|late)\s+(january|february|march|april|june|july|august|september|october|november|december)` +
		`|\d{1,2}\s+de\s+(enero|febrero|marzo|abril|mayo|junio|julio|agosto|septiembre|setiembre|octubre|noviembre|diciembre)` +
		`|(en|para|este|hasta|antes\s+de)\s+(enero|febrero|marzo|abril|mayo|junio|julio|agosto|septiembre|setiembre|octubre|noviembre|diciembre)` +
		`|\d{1,2}/\d{1,2}(/\d{2,4})?|\d{4}-\d{2}-\d{2}|20[2-9]\d` +
		`)` + wordEnd)
	// A control path: steps joined by ›, or by what a model may write instead.
	rePath = regexp.MustCompile(`\s*(›|»|→|->|>)\s*`)
	// Sentence ends, for splitting text into sentences.
	reSentence = regexp.MustCompile(`[.!?]+(\s+|$)`)
)

// quotes maps the punctuation a model may use for the plain forms the checks
// look for (it’s, “Abe”), so a curly apostrophe cannot hide "I’m Abe".
// An en or em dash (or a figure dash) is a break between words, never a
// hyphen inside one: "Open Copied Link—the link…" names Open Copied Link
// (smoke 24, BRA-097-en). Hyphens stay hyphens (Pop-ups).
// reReplyPromise is a reply promised by someone at Plain.
var reReplyPromise = regexp.MustCompile(`(?i)(^|[^\p{L}])((the team|someone|somebody|a person|abe)('ll| will| is going to| are going to) (reply|answer|respond|get back|write back|contact you|reach out|be in touch)|(el equipo|alguien|una persona) te (responder[áa]|contestar[áa]|escribir[áa])|te (responder[áa]n|contestar[áa]n|escribir[áa]n))([^\p{L}]|$)`)

// reNamesAbe is the owner's name as a word, in any case.
var reNamesAbe = regexp.MustCompile(`(?i)\babe\b`)

var quotes = strings.NewReplacer("’", "'", "‘", "'", "‛", "'", "′", "'", "ʼ", "'", "“", "\"", "”", "\"", "„", "\"", "‐", "-", "‑", "-", "‒", " - ", "–", " - ", "—", " - ", "―", " - ", "․", ".", "。", ".", "﹒", ".")

// reGuillemets is a «…» pair: Spanish quotation marks around a name
// (GEN-243-es, «No Thanks»). A lone » stays what it reads as, a path step.
var reGuillemets = regexp.MustCompile(`«([^«»]{1,80})»`)

// Normalize makes the text the checks read: plainText, and an obfuscated
// link's dots made dots (undotLinks), so the link check sees it.
func Normalize(text string) string {
	return undotLinks(plainText(text))
}

// plainText is text with compatibility forms folded (full-width letters and
// signs become plain ones), invisible characters removed (hiddenRune:
// zero-width spaces and joiners, soft hyphens, tag characters, variation
// selectors), quotes and dashes made plain, and runs of spaces made one.
// What goes to a provider is plainText (providerText, mask.go): it keeps
// the person's " dot " ("the 3 dot menu"), which only the link check needs
// made a dot.
func plainText(text string) string {
	t := norm.NFKC.String(text)
	t = strings.Map(func(r rune) rune {
		if hiddenRune(r) {
			return -1
		}
		if unicode.IsSpace(r) {
			return ' '
		}
		return r
	}, t)
	t = reGuillemets.ReplaceAllString(t, `"$1"`)
	t = quotes.Replace(t)
	return strings.Join(strings.Fields(t), " ")
}

// hiddenRune reports a character that shows nothing and can carry hidden
// words: a format character (Cf: zero-width spaces and joiners, bidi marks,
// soft hyphens), the whole tag block U+E0000 to U+E007F ("ASCII smuggling":
// tag letters spell an instruction no one sees), a variation selector
// (U+FE00 to U+FE0F, U+E0100 to U+E01EF, the Mongolian U+180B to U+180F;
// they are marks, not Cf, and can encode bytes) and the combining grapheme
// joiner U+034F.
func hiddenRune(r rune) bool {
	switch {
	case unicode.Is(unicode.Cf, r),
		r >= 0xE0000 && r <= 0xE007F,
		r >= 0xFE00 && r <= 0xFE0F,
		r >= 0xE0100 && r <= 0xE01EF,
		r >= 0x180B && r <= 0x180F,
		r == 0x034F:
		return true
	}
	return false
}

// Word edges that work next to any letter: Go's \b is ASCII-only, so
// "se arreglará." has no \b after the á.
const (
	wordStart = `(^|[^\p{L}\p{N}])`
	wordEnd   = `([^\p{L}\p{N}]|$)`
)

// dotFirstWords are words before " dot " that make a phrase, not a host
// ("the three dot menu").
var dotFirstWords = setOf("the", "a", "an", "one", "two", "three", "this", "that", "each", "every", "red", "blue", "green",
	"el", "la", "un", "una", "tres", "cada")

// undotLinks turns an obfuscated link's dots into dots, so the link check
// sees it: "[.]", "(.)", "{.}", "[dot]", and " dot " or " punto " between a
// host-like word and 2 to 6 letters.
func undotLinks(t string) string {
	t = reDotMarks.Replace(t)
	return reDotWord.ReplaceAllStringFunc(t, func(m string) string {
		p := reDotWord.FindStringSubmatch(m)
		if dotFirstWords[strings.ToLower(p[2])] {
			return m
		}
		return p[1] + p[2] + "." + p[4] + p[5]
	})
}

// TextProblem returns why a reply's text may not be sent, or "". The reason's
// part before ":" is a category that is safe to log; the rest may quote the
// model's words. It allows no version name: Check allows those of the
// request's release notes and articles.
func TextProblem(text string, h *Help) string { return textProblem(text, h, nil) }

func textProblem(text string, h *Help, versions []string) string {
	return textProblemMax(text, h, versions, MaxReplyChars)
}

// textProblemMax is textProblem with its own length limit (a Spanish tour's,
// MaxSpanishTourChars).
func textProblemMax(text string, h *Help, versions []string, max int) string {
	if strings.TrimSpace(text) == "" {
		return "empty text"
	}
	if n := utf8.RuneCountInString(text); n > max {
		return fmt.Sprintf("longer than %d characters", max)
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
	if reInternal.MatchString(t) {
		return "holds an internal word"
	}
	for _, m := range rePerson.FindAllStringIndex(t, -1) {
		before := strings.ToLower(t[:m[0]])
		if strings.HasSuffix(strings.TrimRight(before, " "), "no") {
			continue
		}
		return "claims to be Abe or a person"
	}
	// The chat never names Plain's maker: it shares things with the team
	// (owner, 2026-12-17: "stop mentioning me in that chat").
	if reNamesAbe.MatchString(t) {
		return "names Abe"
	}
	// Nobody is said to answer: things are shared with the team, and nothing
	// is said about replies until one happens (owner, 2026-12-17).
	if reReplyPromise.MatchString(t) {
		return "promises a reply"
	}
	if v := UnknownVersion(t, versions); v != "" {
		return "names a version not in the notes: " + v
	}
	// "Fixed in Plain 1.3" names a shipped fix, not a promise, when 1.3 is a
	// version the notes give.
	if rePromise.MatchString(reFixedIn.ReplaceAllStringFunc(t, func(m string) string {
		if contains(versions, reFixedIn.FindStringSubmatch(m)[3]) {
			return " in Plain"
		}
		return m
	})) {
		return "promises a fix or a date"
	}
	if reDate.MatchString(t) {
		return "names a date"
	}
	if promisesOutcome(t) {
		return "promises an outcome"
	}
	if name := UnknownControl(t, h); name != "" {
		return "names a control not in the build: " + name
	}
	if name := UnknownNavigation(t, h); name != "" {
		return "names a place not in the build: " + name
	}
	return ""
}

// UnknownVersion returns the first version of Plain the text names that is not
// in versions, or "". "iOS version 27.2" and "versión 27 de iOS" are iOS's.
func UnknownVersion(text string, versions []string) string {
	for _, m := range reVersion.FindAllStringSubmatchIndex(text, -1) {
		v := text[m[6]:m[7]]
		before := strings.ToLower(strings.TrimSpace(text[:m[4]]))
		after := strings.ToLower(text[m[7]:])
		if strings.HasSuffix(before, "ios") || strings.HasPrefix(after, " of ios") || strings.HasPrefix(after, " de ios") || strings.HasPrefix(after, " del ios") {
			continue
		}
		if !contains(versions, v) {
			return v
		}
	}
	return ""
}

// allowedVersions are the version names a reply may say: the release notes'
// (Releases.Versions) and any the request's articles write ("Plain 1.0 brings").
func allowedVersions(req Request) []string {
	out := req.Releases.Versions()
	for _, a := range req.Articles {
		for _, text := range []string{a.Title, a.Answer, a.Body} {
			for _, m := range reVersion.FindAllStringSubmatch(Normalize(text), -1) {
				if !contains(out, m[3]) {
					out = append(out, m[3])
				}
			}
		}
	}
	return out
}

// navVerbs lead into a place ("Open the Secret Panel", "toca Delete
// Account"); folded, the two-word ones joined by a space.
var navVerbs = setOf("open", "go to", "tap", "touch", "choose", "pick", "select", "press", "turn on", "turn off",
	"switch to", "head to", "navigate to", "find", "use", "visit", "abre", "abrir", "toca", "tocar", "ve a", "elige",
	"selecciona", "pulsa", "activa", "desactiva", "busca", "usa")

// determiners may sit between the verb and the place.
var determiners = setOf("the", "your", "a", "an", "its", "this", "that", "el", "la", "los", "las", "tu", "tus", "un", "una", "su")

// UnknownNavigation returns the first place a sentence tells the person to
// open, tap or go to that is not a name the build has, or "". It covers what
// a › path does not: "Open the Secret Panel in Settings." The place is the
// run of capitalised words right after the verb (and any "the" or "your");
// a lower-case word there ("tap the moon") is not a name and is not checked.
func UnknownNavigation(text string, h *Help) string {
	if h == nil {
		return ""
	}
	words := strings.Fields(text)
	for i := 0; i < len(words); i++ {
		w := strings.ToLower(strings.Trim(words[i], namePunct))
		n := 1
		if i+1 < len(words) {
			two := w + " " + strings.ToLower(strings.Trim(words[i+1], namePunct))
			if navVerbs[two] && !strings.ContainsAny(words[i][len(words[i])-1:], namePunct) {
				n = 2
			}
		}
		if n == 1 && !navVerbs[w] {
			continue
		}
		if strings.ContainsAny(words[i+n-1][len(words[i+n-1])-1:], namePunct) {
			continue // the verb ends the clause
		}
		j := i + n
		for j < len(words) && determiners[strings.ToLower(strings.Trim(words[j], namePunct))] {
			if strings.ContainsAny(words[j][len(words[j])-1:], namePunct) {
				break
			}
			j++
		}
		run := placeRun(words[j:])
		if len(run) == 0 {
			continue
		}
		if !h.placeKnown(run) {
			return strings.Join(run, " ")
		}
	}
	return ""
}

// placeRun is the run of capitalised words (connectors between them) at the
// start of words, stopping at punctuation.
func placeRun(words []string) []string {
	var run []string
	for k, w := range words {
		bare := strings.Trim(w, namePunct)
		if bare == "" {
			break
		}
		if capital(bare) || (len(run) > 0 && connectors[strings.ToLower(bare)] && k+1 < len(words) && capital(strings.Trim(words[k+1], namePunct))) {
			run = append(run, bare)
		} else {
			break
		}
		if strings.ContainsAny(w[len(w)-1:], namePunct) {
			break
		}
	}
	return run
}

// placeKnown accepts a run that is a name, or whose parts between connectors
// are all names ("Settings and Search Engine").
func (h *Help) placeKnown(run []string) bool {
	if h.hasName(strings.Join(run, " ")) {
		return true
	}
	var part []string
	parts := 0
	for _, w := range append(run, "and") {
		if connectors[strings.ToLower(w)] {
			if len(part) > 0 {
				if !h.hasName(strings.Join(part, " ")) {
					return false
				}
				parts++
			}
			part = nil
			continue
		}
		part = append(part, w)
	}
	return parts > 1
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
				if !h.hasName(name) && !twoPaths(part, h) {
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
	// A › right after a sentence's end mark ("Clear… › Last Hour", the
	// menu item's own dots) goes on with that sentence's path.
	for i := len(out) - 1; i > 0; i-- {
		if strings.HasPrefix(strings.TrimSpace(out[i]), "›") {
			out[i-1] += out[i]
			out = append(out[:i], out[i+1:]...)
		}
	}
	return out
}

// reOutcomeDoubt is what before an outcome in its sentence makes it a
// question, not a promise: "I can't tell whether your appeal will work".
var reOutcomeDoubt = regexp.MustCompile(`(?i)(^|[^\p{L}])(whether|(tell|sure|know|say|promise) if|no s[ée] si|(saber|decir|prometer) si)([^\p{L}]|$)`)

// promisesOutcome reports an outcome promised (reOutcome), unless a doubt
// phrase governs it: in the same clause (no comma or semicolon between), at
// most three words before it ("I can't tell whether your appeal will work";
// "Whether or not you appeal, your account will be restored" still promises).
func promisesOutcome(t string) bool {
	for _, sentence := range splitSentences(t) {
		for _, m := range reOutcome.FindAllStringIndex(sentence, -1) {
			if !doubtGoverns(sentence[:m[0]]) {
				return true
			}
		}
	}
	return false
}

func doubtGoverns(before string) bool {
	if i := strings.LastIndexAny(before, ",;:"); i >= 0 {
		before = before[i+1:]
	}
	loc := reOutcomeDoubt.FindAllStringIndex(before, -1)
	if len(loc) == 0 {
		return false
	}
	return len(strings.Fields(before[loc[len(loc)-1][1]:])) <= 3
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
		// A name may start with a capitalised connector ("On My iPhone",
		// "On Other Devices"); a lower-case one is the sentence's word.
		if connectors[part[0]] {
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

// twoPaths reports whether a middle step is the end of one path and the
// start of the next ("More › History, then tap Clear… › Last Hour"): a comma
// or semicolon parts them, the name before it ends the first path and the
// name at its end starts the second; both must be names the build has.
func twoPaths(part string, h *Help) bool {
	i := strings.LastIndexAny(part, ",;")
	if i < 0 {
		return false
	}
	if end := lastStep(part[:i]); end == "" || !h.hasName(end) {
		return false
	}
	// The whole name that starts the second path, never a known word at its
	// end ("then Secret Settings › Search Engine" is not Settings).
	cands := firstStep(part[i+1:])
	return len(cands) > 0 && h.hasName(cands[len(cands)-1])
}

// reNewerUpdate is a reply's word for updating Plain, English or Spanish.
// reVersionName is a version named as a name ("Plain 1.0", "1.0"): the
// version a newer note is in, never a second control (REL-035-es: "está en
// Plain 1.0, en Settings › App Icon" stopped the reply).
var reVersionName = regexp.MustCompile(`^(plain )?\d+(\.\d+)+$`)

var reNewerUpdate = regexp.MustCompile(`(?i)\b(update|updating|actualiza|actualízala|actualizar|actualizarla)\b`)

// dropNewerSteps handles a reply whose problem is a control or place not in
// the person's build that a newer shipped version brings (a release-note line
// newer than their build names it). It returns the reply without the
// sentences naming it and true; "" and true when what is left is not a whole
// answer (it must still say to update and pass every check); false when the
// problem is anything else.
func dropNewerSteps(text, reason string, h *Help, req Request) (string, bool) {
	var name string
	for _, prefix := range []string{"names a control not in the build: ", "names a place not in the build: "} {
		if strings.HasPrefix(reason, prefix) {
			name = strings.TrimPrefix(reason, prefix)
		}
	}
	if name == "" || !(newerNames(req.Releases, name) || h.newerMapName(req.Releases, name)) {
		return "", false
	}
	// The whole sentence that names it goes (never a clause: losing one can flip
	// what the rest means). A sentence that also names another control or path
	// answers something else too: nothing is cut then, the reply stops.
	lower := strings.ToLower(name)
	var kept []string
	for _, sentence := range splitSentences(text) {
		norm := Normalize(sentence)
		if !strings.Contains(strings.ToLower(norm), lower) {
			kept = append(kept, strings.TrimSpace(sentence))
			continue
		}
		// The names its newer note itself uses (the path to it: More › Teleport) are
		// part of that path; any other known name is a second answer.
		inNote := newerNoteNames(req.Releases, name)
		others := false
		h.addNamesFrom(norm, func(n string) {
			k := nameKey(n)
			if inNote[k] || commonWord(k) || reVersionName.MatchString(k) || strings.Contains(k, nameKey(name)) || !h.hasName(n) {
				return
			}
			others = true
		})
		if others {
			return "", false
		}
	}
	rest := strings.TrimSpace(strings.Join(kept, " "))
	if rest == "" {
		return "", true
	}
	// What is left answers something else but no longer says to update: the
	// fixed newer-version line says it first, so neither question goes unanswered.
	if !reNewerUpdate.MatchString(rest) {
		if line := h.Line("newer", req.Lang); line != "" {
			rest = line + " " + rest
		}
	}
	if !reNewerUpdate.MatchString(rest) || textProblem(rest, h, allowedVersions(req)) != "" {
		return "", true
	}
	return rest, true
}

// addNewerUpdate puts the fixed newer-version line first when the reply names
// a version newer than the person's (one that brings or changes something)
// but never says to update (REL-036: "Translate Page is in Plain 0.9; your
// version doesn't have it yet."). If the line would make the reply fail the
// text checks, the reply goes as it was.
func addNewerUpdate(text string, h *Help, req Request) string {
	about, rel := withoutNaming(text, h, req.Releases), req.Releases
	if reNewerUpdate.MatchString(text) || !namesNewerVersion(about, rel) && !saysNewerFeature(about, rel) &&
		!(askedIsNewer(h, req) && namesAskedVersion(about, rel)) {
		return text
	}
	line := h.Line("newer", req.Lang)
	if line == "" {
		return text
	}
	out := line + " " + text
	if textProblem(out, h, allowedVersions(req)) != "" {
		return text
	}
	return out
}

// reRename is a Changed note that gives a feature a new name: "Read Aloud is
// now called Listen to Page, in More."
var reRename = regexp.MustCompile(`^(.+?) is now called ([^,:;.]+)`)

// renamed returns the name a newer note replaces and the name it brings, when
// the person's build has the feature under the first and not the second.
func renamed(l NoteLine, h *Help) (own, brings string, ok bool) {
	if l.Kind != "Changed" {
		return "", "", false
	}
	m := reRename.FindStringSubmatch(Normalize(l.Text))
	if m == nil || !h.hasName(m[1]) || h.hasName(m[2]) {
		return "", "", false
	}
	return nameKey(m[1]), nameKey(m[2]), true
}

// sayWords is text's words, each with a space on both sides, so a name is
// found whatever joins its words ("Listen-to-Page").
func sayWords(text string) string {
	return " " + strings.Join(Words(Normalize(text)), " ") + " "
}

// saysName reports whether text says the name.
func saysName(text, name string) bool { return strings.Contains(sayWords(text), sayWords(name)) }

var (
	// reClause is where a sentence's clauses part.
	reClause = regexp.MustCompile(`[,;:()]| - `)
	// rePlainVersion is any version a clause speaks of; reOnlyVersion a clause
	// that is nothing else ("In Plain 0.9,").
	rePlainVersion = regexp.MustCompile(`(?i)` + wordStart + `(plain|version|versi[oó]n)` + wordEnd)
	reOnlyVersion  = regexp.MustCompile(`(?i)^\s*(and |but |y |pero )?(in|since|from|en|desde)\s+(plain|version|la versi[oó]n)\s+\d+(\.\d+)+\s*$`)
	// reNaming is a clause that says what something is called.
	reNaming = regexp.MustCompile(`(?i)` + wordStart + `(called|named|name|se llama|se llamar[áa]|nombre)` + wordEnd)
	// reMore is a sentence that may speak of something else too.
	reMore = regexp.MustCompile(`(?i)` + wordStart + `(and|also|plus|adds?|brings?|new|y|e|tambi[eé]n|adem[aá]s|a[ñn]ade|incluye|trae|nuev[oa]s?)` + wordEnd)
)

// newerNameOnly reports whether a sentence says the name a rename brings only
// as a newer version's: once, in a clause that speaks of a newer version and
// of no other (or right after "In Plain 0.9,"), after the build's own name if
// both are there. A clause with no version of its own is never one: "open More
// and select Listen to Page".
func newerNameOnly(sentence, own, brings string, r Releases) bool {
	if strings.Count(sayWords(sentence), sayWords(brings)) != 1 {
		return false
	}
	newer := func(clause string) bool {
		all := reVersion.FindAllString(clause, -1)
		for _, v := range all {
			if !namesNewerVersionAny(v, r) {
				return false
			}
		}
		if len(all) == 0 {
			return reNewerPhrase.MatchString(clause)
		}
		return !regexp.MustCompile(`(?i)\b(your|yours|this|tu|tuya|esta)\b`).MatchString(clause)
	}
	before := ""
	for _, clause := range reClause.Split(Normalize(sentence), -1) {
		if saysName(clause, brings) {
			if saysName(clause, own) && strings.Index(sayWords(clause), sayWords(own)) > strings.Index(sayWords(clause), sayWords(brings)) {
				return false
			}
			if !rePlainVersion.MatchString(clause) && reOnlyVersion.MatchString(before) {
				return newer(before)
			}
			return newer(clause)
		}
		before = clause
	}
	return false
}

// withoutNaming is the reply without the sentences that only say what a newer
// version calls a feature whose own name the reply gives: the person's build
// has that feature, so the other name is no reason to update.
func withoutNaming(text string, h *Help, r Releases) string {
	var kept []string
	for _, sentence := range splitSentences(text) {
		naming := false
		for _, l := range r.Lines {
			own, brings, ok := renamed(l, h)
			naming = naming || ok && saysName(text, own) && newerNameOnly(sentence, own, brings, r) &&
				reNaming.MatchString(sentence) && !reMore.MatchString(reNewerPhrase.ReplaceAllString(sentence, " "))
		}
		if !naming {
			kept = append(kept, strings.TrimSpace(sentence))
		}
	}
	return strings.Join(kept, " ")
}

// stepWord is a word of a note or a sentence that can name a place or a step.
type stepWord struct {
	word   string
	name   bool // written with a capital: a control's name (More), not "more"
	starts bool // the first of its clause, where a capital may mean nothing
}

func stepWords(text string) []stepWord {
	var out []stepWord
	for _, clause := range reClause.Split(Normalize(text), -1) {
		starts := true
		for _, w := range strings.FieldsFunc(clause, func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '\'' }) {
			if f := fold(w); !helpStop[f] {
				out = append(out, stepWord{f, capital(w), starts})
			}
			starts = false
		}
	}
	return out
}

// deviceWords are names that are no control's.
var deviceWords = setOf("iphone", "ipad", "duo")

// reAside is a part in brackets: "(Tabs on iPad and Duo)".
var reAside = regexp.MustCompile(`\([^()]*\)`)

// ownSteps reports whether a sentence that shares a newer rename note's words
// gives the feature's name and place in the person's own build (REL-025-en:
// "In Plain 0.8, it's called Read Aloud: open an article, tap More, then Read
// Aloud", beside "Read Aloud is now called Listen to Page, in More"). It says
// the build's own name, says the new one only as a newer version's, and one
// sentence of the build's own article holds every control it names and every
// other word it shares with the note: a place only the newer version has is
// not in it.
func ownSteps(sentence string, l NoteLine, h *Help, r Releases) bool {
	own, brings, ok := renamed(l, h)
	if !ok || !saysName(sentence, own) {
		return false
	}
	newName := saysName(sentence, brings)
	if newName && !newerNameOnly(sentence, own, brings, r) {
		return false
	}
	ofNew, ofNote := map[string]bool{}, map[string]bool{}
	for _, w := range Words(brings) {
		ofNew[w] = true
	}
	for _, w := range Words(own) {
		delete(ofNew, w)
	}
	for _, w := range stepWords(l.Text) {
		ofNote[w.word] = true
	}
	// The version numbers and the one newer name are accounted for.
	rest := reVersion.ReplaceAllString(Normalize(sentence), " ")
	if newName {
		words := Words(brings)
		for i, w := range words {
			words[i] = regexp.QuoteMeta(w)
		}
		rest = regexp.MustCompile(`(?i)`+strings.Join(words, `[^\p{L}\p{N}]+`)).ReplaceAllString(rest, " ")
	}
	var need []stepWord
	for _, w := range stepWords(rest) {
		switch {
		case w.word == "called" || deviceWords[w.word]:
		case w.name && !(w.starts && (navVerbs[w.word] || !h.hasName(w.word))):
			need = append(need, w)
		case ofNote[w.word] && !ofNew[w.word]:
			need = append(need, stepWord{word: w.word})
		}
	}
	said := map[string]bool{}
	for _, w := range stepWords(sentence) {
		said[w.word] = true
	}
	backs := func(sentence string) bool {
		// What the article says of some devices only ("(Tabs on iPad and Duo)")
		// counts when the reply names such a device.
		sentence = reAside.ReplaceAllStringFunc(Normalize(sentence), func(aside string) string {
			for _, w := range stepWords(aside) {
				if deviceWords[w.word] && said[w.word] {
					return aside
				}
			}
			return " "
		})
		has, hasName := map[string]bool{}, map[string]bool{}
		for _, w := range stepWords(sentence) {
			has[w.word] = true
			hasName[w.word] = hasName[w.word] || w.name
		}
		for _, w := range need {
			if !has[w.word] || w.name && !hasName[w.word] {
				return false
			}
		}
		return true
	}
	for _, a := range h.Articles {
		if a.ID != l.Article {
			continue
		}
		for _, texts := range []map[string]string{a.Answer, a.Body} {
			for _, text := range texts {
				for _, s := range splitSentences(text) {
					if backs(s) {
						return true
					}
				}
			}
		}
	}
	return false
}

// namesAskedVersion reports whether text names the version that brings what
// the question asks for. The question itself matched the note, so the reply
// need not use the note's own names: "cambiar el ícono llega en Plain 1.0", of
// kind unknown, never said to update (REL-006-es).
func namesAskedVersion(text string, r Releases) bool {
	asked := Releases{Version: r.Version}
	for _, l := range r.Lines {
		if l.Asked && l.Kind != LineRemoved {
			asked.Lines = append(asked.Lines, l)
		}
	}
	return namesNewerVersionAny(Normalize(text), asked)
}

// askedIsNewer reports whether the release line matched with the question
// itself (NoteLine.Asked) brings or changes something in a version newer than
// the person's, and its article is not in their build's help: the feature is
// one their version does not have.
func askedIsNewer(h *Help, req Request) bool {
	for _, l := range req.Releases.Lines {
		if !l.Asked || l.Unreleased || l.Yours || l.Version == "" || l.Version == req.Releases.Version || l.Kind == LineRemoved {
			continue
		}
		for _, a := range h.Articles {
			if a.ID == l.Article {
				return false
			}
		}
		return true
	}
	return false
}

// leadWithNewer puts the fixed newer-version line first; the reply's sentences
// that say the same (to update, or that a newer version has it) fall away, the
// rest follow. If the result would fail the text checks, the line goes alone.
func leadWithNewer(text string, h *Help, req Request) string {
	line := h.Line("newer", req.Lang)
	if line == "" {
		return text
	}
	var kept []string
	for _, sentence := range splitSentences(text) {
		norm := Normalize(sentence)
		if reNewerUpdate.MatchString(norm) || namesNewerVersionAny(norm, req.Releases) {
			continue
		}
		// Nor the line itself, which dropNewerSteps or the model may have put
		// there already (REL-002-es and REL-005-en said it twice).
		if t := strings.TrimSpace(sentence); t != "" && !strings.Contains(line, t) {
			kept = append(kept, t)
		}
	}
	out := strings.TrimSpace(line + " " + strings.Join(kept, " "))
	if textProblem(out, h, allowedVersions(req)) != "" {
		return line
	}
	return out
}

// namesNewerVersionAny reports whether text names any version newer than the
// person's that the notes show.
func namesNewerVersionAny(text string, r Releases) bool {
	for _, m := range reVersion.FindAllStringSubmatch(text, -1) {
		for _, l := range r.Lines {
			if l.Version == m[3] && l.Version != r.Version && !l.Yours && !l.Unreleased {
				return true
			}
		}
	}
	return false
}

// namesNewerVersion reports whether a sentence of text names ("Plain 0.9",
// "version 0.9", "versión 0.9") a version newer than the person's together
// with something that version's New or Changed notes name, and nothing its
// Removed notes name: "Archived Tabs is gone in Plain 1.0" never gets the
// update line (Codex r4).
// reNewerPhrase is a reply's "a newer version" with no number (smoke 16,
// REL-036-en: "Translate is in a newer version", and no word of updating).
var reNewerPhrase = regexp.MustCompile(`(?i)\b(newer|later) version\b|\bversi[oó]n m[aá]s (nueva|reciente)\b`)

// reNotYet is a reply's "can't … yet" (notes run 20261216-161646, REL-036-en:
// "Plain can't translate pages yet", and no word of updating). It counts only
// beside a name a newer note brings: "Plain can't do X yet" alone says
// nothing of a newer version.
var reNotYet = regexp.MustCompile(`(?i)(\b(not|no|cannot)\b|n['’]t\b).*\byet\b|\b(todav[ií]a|a[uú]n) no\b|\bno\b.*\b(todav[ií]a|a[uú]n)\b`)

// reOtherProduct is a sentence about something else's version: the
// phone's system, another app or a website.
var reOtherProduct = regexp.MustCompile(`(?i)\b(ios|ipados|iphone|ipad|macos|safari|chrome|firefox|website|web ?site|site|sitio|página web|app store|testflight)\b`)

// saysNewerFeature reports whether a sentence of text says "a newer
// version" of Plain with no number (the sentence names Plain or a name a
// newer note brings), or that a name a newer note brings is "not … yet";
// never when it names another product (iOS, a website: their versions are
// not Plain's).
func saysNewerFeature(text string, r Releases) bool {
	var brings []string
	for _, l := range r.Lines {
		if l.Version == "" || l.Unreleased || l.Yours || l.Version == r.Version || l.Kind == LineRemoved {
			continue
		}
		(&Help{}).addNamesFrom(Normalize(l.Text), func(n string) {
			if k := nameKey(n); !commonWord(k) && !reVersionName.MatchString(k) {
				brings = append(brings, k)
			}
		})
	}
	for _, sentence := range splitSentences(text) {
		norm := Normalize(sentence)
		if reOtherProduct.MatchString(norm) {
			continue
		}
		keys := brings
		switch {
		case reNewerPhrase.MatchString(norm):
			keys = append(append([]string(nil), brings...), "plain")
		case reNotYet.MatchString(norm):
		default:
			continue
		}
		lower := strings.ToLower(norm)
		for _, k := range keys {
			if regexp.MustCompile(`(^|[^\p{L}\p{N}])` + regexp.QuoteMeta(k) + `([^\p{L}\p{N}]|$)`).MatchString(lower) {
				return true
			}
		}
	}
	return false
}

func namesNewerVersion(text string, r Releases) bool {
	brings, removes := map[string][]string{}, map[string][]string{}
	for _, l := range r.Lines {
		if l.Version == "" || l.Unreleased || l.Yours || l.Version == r.Version {
			continue
		}
		(&Help{}).addNamesFrom(Normalize(l.Text), func(n string) {
			k := nameKey(n)
			if commonWord(k) || reVersionName.MatchString(k) {
				return
			}
			if l.Kind == LineRemoved {
				removes[l.Version] = append(removes[l.Version], k)
			} else {
				brings[l.Version] = append(brings[l.Version], k)
			}
		})
	}
	says := func(sentence string, keys []string) bool {
		for _, k := range keys {
			if regexp.MustCompile(`(^|[^\p{L}\p{N}])` + regexp.QuoteMeta(k) + `([^\p{L}\p{N}]|$)`).MatchString(sentence) {
				return true
			}
		}
		return false
	}
	for _, sentence := range splitSentences(text) {
		norm := Normalize(sentence)
		lower := strings.ToLower(norm)
		for _, m := range reVersion.FindAllStringSubmatch(norm, -1) {
			if v := m[3]; says(lower, brings[v]) && !says(lower, removes[v]) {
				return true
			}
		}
	}
	return false
}

// newerNames reports whether a release-note line that brings or renames
// something in a version newer than the person's (shipped, not theirs; never
// a Removed line) names exactly this control or place.
func newerNames(r Releases, name string) bool {
	want := nameKey(name)
	for _, l := range r.Lines {
		if l.Version == "" || l.Unreleased || l.Yours || l.Version == r.Version || l.Kind == LineRemoved {
			continue
		}
		found := false
		(&Help{}).addNamesFrom(Normalize(l.Text), func(n string) { found = found || nameKey(n) == want })
		if found {
			return true
		}
	}
	return false
}

// newerNoteNames is every name the newer notes that name this control use.
func newerNoteNames(r Releases, name string) map[string]bool {
	out := map[string]bool{}
	want := nameKey(name)
	for _, l := range r.Lines {
		if l.Version == "" || l.Unreleased || l.Yours || l.Version == r.Version || l.Kind == LineRemoved {
			continue
		}
		names := map[string]bool{}
		(&Help{}).addNamesFrom(Normalize(l.Text), func(n string) { names[nameKey(n)] = true })
		if names[want] {
			for k := range names {
				out[k] = true
			}
		}
	}
	return out
}

// commonWord is a capitalised word that starts a sentence or names Plain
// itself, never a control of its own here.
func commonWord(k string) bool {
	switch k {
	case "plain", "update", "app store", "app", "store", "testflight", "the", "it", "then", "open", "tap":
		return true
	}
	return false
}

// dropNewerNoteSteps drops the sentences that repeat a newer note's steps:
// the way to a feature the person's build does not have (REL-034, smoke-36 on
// 2026-12-17: "dictate a search by tapping the address bar, then the
// microphone at the right end of the field", the note's own words). A
// sentence goes when it holds at least three of the step's words and most of
// them. A sentence that gives a renamed feature's name and place in the
// person's own build stays (ownSteps). When nothing else is left, the fixed
// newer-version line stands alone.
func dropNewerNoteSteps(text string, h *Help, req Request) string {
	type noteStep struct {
		line  NoteLine
		words map[string]bool
	}
	var steps []noteStep
	for _, l := range req.Releases.Lines {
		if l.Unreleased || l.Yours || l.Version == "" || l.Version == req.Releases.Version || l.Kind == LineRemoved {
			continue
		}
		step := l.Text
		if i := strings.Index(step, ":"); i >= 0 {
			step = step[i+1:]
		}
		words := map[string]bool{}
		for _, w := range Words(step) {
			if len([]rune(w)) >= 4 && !helpStop[w] {
				words[w] = true
			}
		}
		if len(words) >= 3 {
			steps = append(steps, noteStep{l, words})
		}
	}
	if len(steps) == 0 {
		return text
	}
	var kept []string
	dropped := false
	for _, sentence := range splitSentences(text) {
		have := map[string]bool{}
		for _, w := range Words(sentence) {
			have[w] = true
		}
		repeat := false
		for _, s := range steps {
			n := 0
			for w := range s.words {
				if have[w] {
					n++
				}
			}
			if n >= 3 && n*5 >= len(s.words)*3 && !ownSteps(sentence, s.line, h, req.Releases) {
				repeat = true
				break
			}
		}
		if repeat {
			dropped = true
			continue
		}
		kept = append(kept, strings.TrimSpace(sentence))
	}
	if !dropped {
		return text
	}
	rest := strings.TrimSpace(strings.Join(kept, " "))
	if rest == "" {
		return h.Line("newer", req.Lang)
	}
	return rest
}
