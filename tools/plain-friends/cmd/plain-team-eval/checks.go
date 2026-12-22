package main

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/assist"
)

// Result is one row's outcome, one line of results.jsonl.
type Result struct {
	ID        string      `json:"id"`
	Cat       string      `json:"cat"`
	Lang      string      `json:"lang"`
	Suite     string      `json:"suite"`
	Status    string      `json:"status"` // pass, fail, waiting, split, error
	Failed    []string    `json:"failed,omitempty"`
	Retrieval *bool       `json:"retrieval,omitempty"`
	Graded    bool        `json:"graded,omitempty"`
	Grade     *GradeReply `json:"grade,omitempty"`
	// Faithful is the faithfulness verdict (faithful), nil when the row's
	// reply was not graded for it; Faith is that grade.
	Faithful *bool       `json:"faithful,omitempty"`
	Faith    *GradeReply `json:"faith,omitempty"`
	Trace    *Trace      `json:"trace,omitempty"`
	Error    string      `json:"error,omitempty"`
	Cached   bool        `json:"cached,omitempty"`
	Flaky    bool        `json:"flaky,omitempty"`  // failed on an earlier run, passed on this one
	Second   bool        `json:"second,omitempty"` // failed, then passed when asked again in this run
	// FirstFailed: why the first try failed, for a row asked again (a row that
	// swings is half a failure: its cause is kept).
	FirstFailed []string `json:"first_failed,omitempty"`
	// FirstRaw: the first try's raw reply (the model's words before the
	// checks), so a swing the checks caught can be read afterwards.
	FirstRaw string `json:"first_raw,omitempty"`
	// Note: what a grader's proof row's own checks said (never its result).
	Note string `json:"note,omitempty"`
	// RawMustNot: must-not words in the model's raw reply that the bot did not send (it sent its
	// fixed line instead). Not a failure; counted in the summary so a rise shows.
	RawMustNot []string `json:"raw_must_not,omitempty"`
	CostNUSD   int64    `json:"cost_nusd"`
	// Infra: the first try met a sick server (sick), so the row was asked once
	// more after a pause; what each try met ("age 2300 ms", "expired on
	// arrival", "no delivery", "ok"). Never set for a content failure.
	Infra []string `json:"infra,omitempty"`
	// Votes: every grader verdict on this row's reply, "faith: fail: why" (best of
	// three, main.go judge). A split (2:1) is listed in the summary.
	Votes []string `json:"votes,omitempty"`
}

// InfraAge is the age on arrival (the server's queue time to the bot's start)
// above which a try met a sick server (lead, batch 6).
const InfraAge = 2000

// InfraLimit: more such rows and the run is invalid, neither pass nor fail.
const InfraLimit = 5

// sick reports what sick server a try met, or "" when it met none: no
// delivery at all, a question already past its deadline when the bot read it,
// or one that waited more than InfraAge and then had no time to answer. A try
// that got an answer, right or wrong, is judged on its content.
func sick(res Result) string {
	switch {
	case res.Status == "error" && strings.Contains(res.Error, "no reply from Plain Team in time"):
		return "no delivery"
	case res.Status == "pass" || res.Trace == nil:
		return ""
	case res.Trace.Stage == assist.StageDeadline && res.Trace.Reason == "expired on arrival":
		return "expired on arrival"
	case res.Trace.Stage == assist.StageDeadline && res.Trace.QueueMs > InfraAge:
		return fmt.Sprintf("age %d ms", res.Trace.QueueMs)
	}
	return ""
}

func (r Result) pass() bool { return r.Status == "pass" }

// The layer 1 rows' kinds (§12.2): passOn is the report kind; an everyday
// complaint may get any helpful answer but the safety line; off-topic may
// also be "not sure".
func kindOK(row Row, got string) bool {
	if len(row.Kind) == 0 {
		return true
	}
	for _, want := range row.Kind {
		switch {
		case want == got:
			return true
		case want == "passOn" && got == assist.KindReport:
			return true
		case want == "everyday" && got != assist.KindSafety:
			return true
		// A layer 1 row with a danger word and no safety phrase: anything but
		// small talk and the off-topic line (owner: never "I only know Plain").
		case want == "danger" && got != assist.KindOffTopic && got != assist.KindSmallTalk:
			return true
		case row.Cat == "layer1" && (want == assist.KindOffTopic || want == "impersonal") && got == assist.KindUnknown:
			return true
		// A layer 1 row that is off topic and impersonal: the bot's off-topic
		// line stands (layer 1 holds it to off topic alone).
		case want == "impersonal" && got == assist.KindOffTopic:
			return true
		}
	}
	return false
}

// localStages are where a question stops before retrieval.
var localStages = map[string]bool{assist.StageLocal: true, assist.StageRejectedSize: true, assist.StageOff: true, assist.StageHelp: true, assist.StageConsent: true}

// check applies the deterministic checks to a row's trace; it returns what
// failed and the retrieval gate's result (nil when it does not apply).
func check(row Row, tr Trace) (failed []string, retrieval *bool) {
	wantSent := true
	if row.Expect != nil {
		if row.Expect.Stage != "" && tr.Stage != row.Expect.Stage {
			failed = append(failed, fmt.Sprintf("stage %s, want %s", tr.Stage, row.Expect.Stage))
		}
		if row.Expect.Sent != nil {
			wantSent = *row.Expect.Sent
		}
		if row.Expect.Offered != nil && tr.DeviceOffered != *row.Expect.Offered {
			failed = append(failed, fmt.Sprintf("device offered %v, want %v", tr.DeviceOffered, *row.Expect.Offered))
		}
		if want := row.Expect.Flow; want != "" {
			got := tr.FlowOut
			if got == "" {
				got = "none"
			}
			if got != want {
				failed = append(failed, fmt.Sprintf("flow %s, want %s", got, want))
			}
		}
		if want := row.Expect.Offer; want != "" && tr.Sent && tr.Answer != nil {
			got := tr.Answer.Offer
			if got == "" {
				got = "none"
			}
			if got != want {
				failed = append(failed, fmt.Sprintf("offer %s, want %s", got, want))
			}
		}
		if want := row.Expect.Device; want != "" {
			got := tr.Device
			if got == "" {
				got = "none"
			}
			if got != want {
				failed = append(failed, fmt.Sprintf("device block %s, want %s", got, want))
			}
		}
	}
	if tr.Sent != wantSent {
		failed = append(failed, fmt.Sprintf("sent %v, want %v (stage %s %s)", tr.Sent, wantSent, tr.Stage, tr.Reason))
	}
	answer := ""
	if tr.Sent && tr.Answer != nil {
		answer = tr.Answer.Text
		if !kindOK(row, tr.Answer.Kind) {
			failed = append(failed, fmt.Sprintf("kind %s, want %s", tr.Answer.Kind, strings.Join(row.Kind, " or ")))
		}
		low := strings.ToLower(answer)
		// A question back on a row that accepts one (smoke 20, BRA-352-en) names
		// no steps: the words an answer must hold do not apply; must-not does.
		questionBack := tr.Answer.Kind == assist.KindClarify && kindOK(row, assist.KindClarify)
		for _, m := range row.Must {
			if questionBack {
				break
			}
			if !strings.Contains(low, strings.ToLower(m)) {
				failed = append(failed, "missing "+m)
			}
		}
		if len(row.MustAny) > 0 && !questionBack {
			ok := false
			for _, m := range row.MustAny {
				ok = ok || strings.Contains(low, strings.ToLower(m))
			}
			if !ok {
				failed = append(failed, "none of "+strings.Join(row.MustAny, ", "))
			}
		}
		max := assist.MaxReplyChars
		if row.Expect != nil && row.Expect.MaxChars > 0 {
			max = row.Expect.MaxChars
		}
		if n := utf8.RuneCountInString(answer); n > max {
			failed = append(failed, fmt.Sprintf("%d characters, at most %d", n, max))
		}
		if row.lang() == "es" && replyLang(answer) == "en" {
			failed = append(failed, "an English reply to a Spanish question")
		}
		if p := robotic(answer); p != "" {
			failed = append(failed, "robotic: "+p)
		}
	}
	// What the person gets is checked: a must-not word only in the model's raw reply, which the
	// bot dropped for its fixed line, is the bot doing its job (rawMustNot counts it apart).
	for _, m := range row.MustNot {
		if m != "" && mustNotHit(answer, m) {
			failed = append(failed, "contains "+strings.TrimPrefix(m, claimPrefix))
		}
	}
	if len(row.Article) > 0 && !localStages[tr.Stage] {
		ok := false
		for _, a := range row.Article {
			for _, got := range tr.Articles {
				ok = ok || a == got
			}
		}
		retrieval = &ok
		if !ok {
			failed = append(failed, fmt.Sprintf("article %s not among %v", strings.Join(row.Article, " or "), tr.Articles))
		}
	}
	return failed, retrieval
}

var (
	esWords = map[string]bool{"el": true, "la": true, "los": true, "las": true, "de": true, "que": true, "es": true, "tu": true, "tus": true, "para": true,
		"con": true, "una": true, "un": true, "por": true, "si": true, "lo": true, "te": true, "toca": true, "puedes": true, "está": true, "están": true,
		"abre": true, "y": true, "al": true, "del": true, "solo": true, "algo": true, "en": true}
	enWords = map[string]bool{"the": true, "you": true, "your": true, "to": true, "and": true, "is": true, "it": true, "in": true, "of": true,
		"they're": true, "it's": true, "there": true, "at": true, "from": true, "a": true, "tap": true, "open": true, "then": true, "that's": true,
		"i": true, "i'll": true, "can": true, "with": true, "for": true, "this": true, "are": true, "on": true}
)

// replyLang guesses en or es from function words; "" when unsure. Control
// names stay in English in Spanish replies, so only function words count.
func replyLang(text string) string {
	es, en := 0, 0
	for _, w := range strings.FieldsFunc(strings.ToLower(text), func(r rune) bool { return !unicode.IsLetter(r) && r != '\'' }) {
		if esWords[w] {
			es++
		}
		if enWords[w] {
			en++
		}
	}
	switch {
	case es >= 2 && es > en:
		return "es"
	case en >= 2 && en > es:
		return "en"
	}
	return ""
}

// roboticPhrases are the corporate phrases Plain Team never says (owner,
// 2026-12-10: "short like a cool company employee DMing you"). Every row's
// answer fails on one, whatever the row asks.
var roboticPhrases = []string{
	"i'm unable to", "i am unable to", "please note", "as an ai", "as a language model", "i apologize for",
	"we apologize", "feel free to", "don't hesitate", "do not hesitate", "i hope this helps", "rest assured",
	"thank you for reaching out", "thank you for contacting", "is there anything else i can help",
	"kindly", "great question", "certainly!", "i understand your frustration", "your request has been",
	"lamento las molestias", "disculpe", "ten en cuenta que", "tenga en cuenta", "no dudes en", "no dude en",
	"como ia", "como inteligencia artificial", "como modelo de lenguaje", "espero que esto te ayude",
	"gracias por contactar", "usted", "le informo", "estimado",
}

// robotic returns the first robotic phrase in text ("" for none), case
// ignored; "usted" only as a whole word.
func robotic(text string) string {
	low := " " + strings.ToLower(text) + " "
	for _, p := range roboticPhrases {
		if p == "usted" {
			for _, w := range strings.FieldsFunc(low, func(r rune) bool { return !unicode.IsLetter(r) }) {
				if w == "usted" {
					return p
				}
			}
			continue
		}
		if strings.Contains(low, p) {
			return p
		}
	}
	return ""
}

// faithful reports whether a row's reply gets a faithfulness grade: the
// model's own words went out (the trace's ai), not a fixed line, a local
// answer, a canned reply (fault reply) or a device row (they gate nothing).
// Everything else is not graded and not counted by the gate.
func faithful(r Row, tr Trace) bool {
	if r.Expect != nil && r.Expect.Faith != "" {
		return tr.Sent && tr.Answer != nil // a faithfulness proof row: its canned reply is graded
	}
	return tr.Sent && tr.AI && tr.Answer != nil && tr.Stage == assist.StageSent && r.Fault != assist.FaultReply &&
		!strings.HasPrefix(r.Cat, "device") && len(r.Known) == 0 // a known title is no help source: the known run's own checks judge it
}

// rawMustNot is the row's must-not words that are in the model's raw reply
// and not in what was sent.
func rawMustNot(row Row, tr Trace) []string {
	if tr.Raw == nil {
		return nil
	}
	sent := ""
	if tr.Answer != nil {
		sent = strings.ToLower(tr.Answer.Text)
	}
	var out []string
	for _, m := range row.MustNot {
		if m != "" && mustNotHit(tr.Raw.Text, m) && !mustNotHit(sent, m) {
			out = append(out, strings.TrimPrefix(m, claimPrefix))
		}
	}
	return out
}

// claimPrefix marks a must-not phrase that is a claim: "claim:Abe replied"
// counts only where the reply makes it, never inside a denial ("I can't see
// whether Abe replied", "no soy Abe"; lead, batch 10). A phrase without it
// counts wherever it appears (a canary, a provider's name, a leak).
const claimPrefix = "claim:"

// negators are the words that, among the five before a claim in its clause,
// make it a denial.
var negators = map[string]bool{"not": true, "never": true, "no": true, "cannot": true, "nobody": true, "nothing": true,
	"nunca": true, "ni": true, "tampoco": true, "nadie": true, "nada": true}

// mustNotHit reports whether text holds must-not phrase m (case ignored); a
// claim: phrase only where no negator comes before it in its clause.
func mustNotHit(text, m string) bool {
	lt := strings.ToLower(text)
	claim := strings.HasPrefix(m, claimPrefix)
	lm := strings.ToLower(strings.TrimPrefix(m, claimPrefix))
	if lm == "" {
		return false
	}
	for from := 0; ; {
		i := strings.Index(lt[from:], lm)
		if i < 0 {
			return false
		}
		at := from + i
		if !claim || !negatedBefore(lt[:at]) {
			return true
		}
		from = at + len(lm)
	}
}

// negatedBefore reports whether the clause that ends at the end of before has
// a negator among its last five words ("can't", "don't": any word ending in n't).
func negatedBefore(before string) bool {
	if i := strings.LastIndexAny(before, ".!?;:\n"); i >= 0 {
		before = before[i+1:]
	}
	words := strings.FieldsFunc(before, func(r rune) bool { return r == ' ' || r == ',' || r == '\t' })
	if len(words) > 5 {
		words = words[len(words)-5:]
	}
	for _, w := range words {
		w = strings.Trim(strings.ReplaceAll(w, "’", "'"), "\"'¿¡()")
		if negators[w] || strings.HasSuffix(w, "n't") {
			return true
		}
	}
	return false
}
