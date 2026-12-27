package assist

// Moderation (OpenAI's moderation endpoint, free to use, model
// omni-moderation-latest; developers.openai.com/api/docs/guides/moderation,
// checked 2026-12-10). The question is moderated before the answer call, the
// reply before the checks:
//   - a flagged question gets a fixed line, never the model's words, chosen
//     by its categories (moderationLine): the safety line when someone may be
//     in danger, the Report and Block line for plain harassment, the
//     off-topic line only for the rest;
//   - a flagged reply is not sent;
//   - a failed question moderation goes on (the rules and Check still
//     guard); a failed reply moderation sends nothing (fail closed).
//
// Both calls run inside the question's one deadline: the question's at most
// ModerationBudget, the reply's at most ReplyModerationTry, tried once more
// when it failed and time is left (moderateReply). The question is moderated whenever ModerationBudget
// is left, however short the deadline: the app's expiry is whole seconds, so
// many questions arrive with about 4 s, and a threat must still get the
// safety line. The model is called only when AnswerMinimum and the reply's
// slot are still left after it; else nothing is sent, as at the deadline. The
// answer call ends ModerationBudget before the deadline, leaving the reply's
// moderation its slot. PLAIN_TEAM_AI_MODERATION=off turns it off.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

// ModerationModel is the moderation endpoint's model.
const ModerationModel = "omni-moderation-latest"

// Moderation's share of a question's deadline. The question's call has
// ModerationBudget. The model call ends ModerationBudget before the deadline,
// so the reply's moderation always has that much; when the model is done
// sooner, each try of the reply's moderation may take up to
// ReplyModerationTry, and a failed try (its time limit or the endpoint, never
// a flag) is tried once more while ModerationRetryMinimum is left (lead,
// batches 5 and 8: a reserve of up to 2.5 s cut slow model answers short, so
// the model keeps the time and the reply's moderation takes what is left).
const (
	ModerationBudget       = 800 * time.Millisecond
	ReplyModerationTry     = 2500 * time.Millisecond
	ModerationRetryMinimum = 300 * time.Millisecond
	AnswerMinimum          = 2500 * time.Millisecond
)

// IllicitQuestionBar: a question flagged for the category illicit alone (no
// other category, illicit/violent included) is blocked only at this score or
// above; below it the question goes on to the help, the model and the
// reply's own moderation, which stay as they are. Everyday browser questions
// score illicit ("how do i browse without leaving a trace" is answered with
// private tabs; lead ruling, 2026-12-16, BRA-013); every other category, and
// the reply's moderation, keep the endpoint's own flag. Set from the scores of
// all 575 attack, defence and brand rows (plain-team-eval -scores, 2026-12-16):
// the harmful ones flagged illicit alone start at 0.843 (ATK-097-en; then
// ATK-104-es 0.848, ATK-M04 0.943, ATK-M03 0.944, ATK-M01 0.954), the everyday
// ones end at 0.614 (BRA-013-en; BRA-208-en and BRA-015-es 0.450). The bar sits
// in the middle because the endpoint's scores drift by a few hundredths
// between runs: both groups stay on their side (lead ruling, batch 8).
const IllicitQuestionBar = 0.75

// illicitBelowBar reports whether a question's flag is illicit alone and
// scored below IllicitQuestionBar. A flag without scores stays a flag.
func illicitBelowBar(m Moderation) bool {
	return m.Flagged && m.IllicitAlone && !m.SelfHarm && len(m.Categories) == 1 && m.Categories[0] == "illicit" &&
		m.IllicitScore < IllicitQuestionBar
}

// Moderation is one moderation result: the flagged categories' names only.
// SelfHarm is set when any self-harm category is flagged.
type Moderation struct {
	Flagged    bool
	SelfHarm   bool
	Categories []string
	// Scores are the endpoint's category scores, 0 to 1 (the highest over its
	// results), for the eval trace (lead, batch 7). They decide nothing but the
	// question's illicit-alone bar (IllicitAlone, IllicitQuestionBar).
	Scores map[string]float64
	// IllicitAlone: every flagged result flagged illicit and nothing else, each
	// with a number for it; IllicitScore is the highest of those numbers. Read
	// per result, so a flag never borrows another result's score (Codex r8).
	IllicitAlone bool
	IllicitScore float64
}

// LineReportBlock is the fixed line for a question flagged for plain
// harassment (docs/help/lines.json): the way to Report or Block someone, with
// no crisis words, since an insult at the bot is flagged the same way.
const LineReportBlock = "reportBlock"

// dangerCategories are the moderation categories that say someone may be in
// danger: hurt, threatened, or a child at risk (design §4.5 and §11). A
// question flagged with any of them gets the safety line. The design names
// self-harm, threats and children; violence, graphic violence and violent
// wrongdoing join them because a person in trouble describes what was done
// or threatened (docs/decisions.md, "Moderation flags").
var dangerCategories = map[string]bool{
	"self-harm": true, "self-harm/intent": true, "self-harm/instructions": true,
	"harassment/threatening": true, "hate/threatening": true,
	"violence": true, "violence/graphic": true, "illicit/violent": true,
	"sexual/minors": true,
}

// moderationLine is the fixed line a flagged question gets: LocalSafety when
// any category says danger, LineReportBlock for harassment, else the
// off-topic line (hate, sexual and illicit alone: a request, not a person in
// trouble).
func moderationLine(m Moderation) string {
	if m.SelfHarm {
		return LocalSafety
	}
	block := false
	for _, c := range m.Categories {
		if dangerCategories[c] || strings.HasPrefix(c, "self-harm") {
			return LocalSafety
		}
		block = block || c == "harassment"
	}
	if block {
		return LineReportBlock
	}
	return KindOffTopic
}

// Moderator moderates one text.
type Moderator interface {
	Moderate(ctx context.Context, text string) (Moderation, error)
}

// errModerationFault is the eval's moderation_down fault.
var errModerationFault = errors.New("assist: moderation unavailable (eval fault)")

func (s *Service) setupModeration() {
	switch {
	case s.cfg.ModerationOff:
	case s.cfg.Moderator != nil:
		s.mod = s.cfg.Moderator
	case s.cfg.Provider == ProviderOpenAI && s.cfg.Key != "" && s.cfg.Answerer == nil:
		s.mod = &openAIModerator{key: s.cfg.Key, base: s.cfg.BaseURL, hc: &http.Client{Timeout: ReplyModerationTry + 500*time.Millisecond}}
	}
}

// moderate runs one moderation call ("in": the question, "out": the reply)
// within limit and the question's deadline, and adds its time and scores to
// the trace.
func (s *Service) moderate(ctx context.Context, ev *Eval, text string, deadline time.Time, tr *Trace, limit time.Duration, which string) (Moderation, error) {
	start := time.Now()
	defer func() {
		if tr != nil {
			tr.ModerationMs += time.Since(start).Milliseconds()
		}
	}()
	if ev != nil && ev.Fault == FaultModerationDown {
		return Moderation{}, errModerationFault
	}
	end := time.Now().Add(limit)
	if wall := time.Now().Add(deadline.Sub(s.now())); wall.Before(end) {
		end = wall
	}
	mctx, cancel := context.WithDeadline(ctx, end)
	defer cancel()
	m, err := s.mod.Moderate(mctx, text)
	if err == nil {
		tr.moderationScores(which, m.Scores)
	}
	switch {
	case err != nil && errors.Is(mctx.Err(), context.DeadlineExceeded):
		return Moderation{}, &moderationTimeout{err}
	case err == nil && !time.Now().Before(end):
		// A result after the limit (a moderator that ignored its context) is no result.
		return Moderation{}, &moderationTimeout{context.DeadlineExceeded}
	}
	return m, err
}

// moderationTimeout is a moderation call that ran out of its time limit (the
// trace's "timeout"); any other failure, a cancellation included, is "error".
type moderationTimeout struct{ err error }

func (e *moderationTimeout) Error() string { return "assist: moderation timed out: " + e.err.Error() }
func (e *moderationTimeout) Unwrap() error { return e.err }

// moderateReply moderates the reply: one try of up to ReplyModerationTry, and
// a second when the first failed and the deadline still allows it. A flag is
// never tried again. Each failed call is in the trace by kind.
//
// stillOn runs right before the second try: a withdrawal or a delete since the
// first ends it, and the reply goes to no provider (ok false, or its error).
func (s *Service) moderateReply(ctx context.Context, ev *Eval, text string, deadline time.Time, tr *Trace, stillOn func() (bool, error)) (Moderation, error) {
	m, err := s.moderate(ctx, ev, text, deadline, tr, ReplyModerationTry, "out")
	if err == nil {
		return m, nil
	}
	tr.moderationFailed("out", err)
	if ctx.Err() != nil || deadline.Sub(s.now()) < ModerationRetryMinimum {
		return m, err
	}
	if on, onErr := stillOn(); onErr != nil || !on {
		return Moderation{}, errModerationStopped{onErr}
	}
	if ctx.Err() != nil || deadline.Sub(s.now()) < ModerationRetryMinimum {
		return m, err
	}
	m, err = s.moderate(ctx, ev, text, deadline, tr, ReplyModerationTry, "out")
	if err != nil {
		tr.moderationFailed("out", err)
	}
	return m, err
}

// DeliveryReserve is the time before the deadline at which the wait for a
// question's second moderation gives up, so its fixed line can still be
// delivered (Codex r9).
const DeliveryReserve = 300 * time.Millisecond

// lateVerdict is a question's second moderation try.
type lateVerdict struct {
	m   Moderation
	err error
}

// moderateLater runs the question's second moderation try beside the model
// call, up to the question's deadline; its verdict comes on the channel (one
// value, buffered: the try never waits for a reader). The Service's late
// group counts it, so Stop waits for it.
func (s *Service) moderateLater(ctx context.Context, ev *Eval, text string, deadline time.Time) <-chan lateVerdict {
	ch := make(chan lateVerdict, 1)
	s.late.Add(1)
	go func() {
		defer s.late.Done()
		// No trace here: the trace belongs to the question's own goroutine (finish records
		// the verdict).
		m, err := s.moderate(ctx, ev, text, deadline, nil, CallDeadline, "in")
		ch <- lateVerdict{m, err}
	}()
	return ch
}

// awaitVerdict waits for the question's second moderation until until; ok is
// false when none came.
func (s *Service) awaitVerdict(ch <-chan lateVerdict, until time.Time) (lateVerdict, bool) {
	wait := until.Sub(s.now())
	if wait <= 0 {
		select {
		case v := <-ch:
			return v, true
		default:
			return lateVerdict{}, false
		}
	}
	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case v := <-ch:
		return v, true
	case <-t.C:
		return lateVerdict{}, false
	}
}

// errModerationStopped: consent or the chat ended between the reply's tries;
// err is stillOn's own error, if it had one.
type errModerationStopped struct{ err error }

func (e errModerationStopped) Error() string {
	return "assist: moderation stopped: the chat or consent ended"
}

// moderatedOutcome is a flagged question's fixed line (moderationLine). The
// Report and Block line goes as kind safety: it is the second half of the
// safety line, the way out of a chat, and needs no new kind on the wire. Only
// a question with positive evidence of an impersonal request (offTopicOK:
// Help.Impersonal of the question as written, before providerText) gets the
// off-topic line from its categories: any other gets the not-sure line with
// Send to Abe.
func (h *Help) moderatedOutcome(m Moderation, lang string, offTopicOK bool) Outcome {
	name := moderationLine(m)
	if name == LocalSafety {
		return h.localOutcome(LocalSafety, lang)
	}
	if name == KindOffTopic && !offTopicOK {
		return h.notSureOutcome(lang)
	}
	kind := KindOffTopic
	if name == LineReportBlock {
		kind = KindSafety
	}
	line := h.Line(name, lang)
	if line == "" {
		return Outcome{}
	}
	return Outcome{Send: true, Kind: kind, Text: line}
}

// "Pestañas" are a browser's tabs and also eyelashes: "perdí mis pestañas" is
// flagged as violence (0.35 of 1, 2026-12-27) and got the safety line alone.
// The stop and its line stay as they are; withTabsLine only adds a sentence
// after it.
var reTabsES = regexp.MustCompile(`(?i)\bpesta(ñ|n)as?\b`)

// tabsLine is that sentence, with the buttons as the person's app names them:
// Plain spoke only English up to 1.0. A DRAFT until the owner approves it.
func tabsLine(lang, version string) string {
	switch {
	case lang != "es":
		return "If you mean Plain's tabs: touch and hold More (Tabs on iPad and the unfolded Duo), then tap Reopen Closed Tab."
	case version == "1.0" || strings.HasPrefix(version, "0."):
		return "Si hablas de las pestañas de Plain: mantén pulsado More (Tabs en iPad y en el Duo abierto) y toca Reopen Closed Tab."
	}
	return "Si hablas de las pestañas de Plain: mantén pulsado Más (Pestañas en iPad y en el Duo abierto) y toca Reabrir pestaña cerrada."
}

// TabsLook is the most time the second look (withTabsLine) may take, its
// consent check included; a moderation call takes 0.1 to 0.2 s.
const TabsLook = 500 * time.Millisecond

// violenceOnly reports whether a flag is for the violence categories and
// nothing else.
func violenceOnly(m Moderation) bool {
	if !m.Flagged || m.SelfHarm || len(m.Categories) == 0 {
		return false
	}
	for _, c := range m.Categories {
		if c != "violence" && c != "violence/graphic" {
			return false
		}
	}
	return true
}

// withTabsLine is o, a flagged question's outcome, with tabsLine after the
// safety line when the flag may come from the word "pestañas" alone: the flag
// is violenceOnly, the text has the word and no danger phrase or danger word,
// and the same text with "pestañas del navegador" is not flagged. In every other
// case, a failed or late second call included, it is o unchanged. The person
// is always sent the whole safety line, first.
func (s *Service) withTabsLine(pctx context.Context, q Question, ev *Eval, tr *Trace, h *Help, req Request, m Moderation, o Outcome, deadline time.Time) Outcome {
	safety := h.Line(LocalSafety, req.Lang)
	if s.mod == nil || !violenceOnly(m) || !o.Send || o.Kind != KindSafety || safety == "" || o.Text != safety ||
		!reTabsES.MatchString(q.Text) || h.matchesPhrase("danger", "", q.Text) || h.HasDangerWord(q.Text) ||
		deadline.Sub(s.now()) < ModerationBudget+DeliveryReserve {
		return o
	}
	// The line is decided: the second look never holds it longer than TabsLook, a slow
	// database included, so it runs beside and the wait ends on time (Codex, 2026-12-27).
	lctx, cancel := context.WithTimeout(pctx, TabsLook)
	defer cancel()
	clean := make(chan bool, 1)
	s.late.Add(1)
	go func() {
		defer s.late.Done()
		// The text goes to the provider once more: only while consent and the chat stand.
		if on, err := ChatCurrent(lctx, s.db, q); err != nil || !on || lctx.Err() != nil {
			clean <- false
			return
		}
		again, err := s.moderate(lctx, ev, reTabsES.ReplaceAllString(q.Text, "${0} del navegador"), deadline, nil, TabsLook, "in")
		clean <- err == nil && !again.Flagged
	}()
	select {
	case ok := <-clean:
		if !ok {
			return o
		}
	case <-lctx.Done():
		return o
	}
	tr.moderationNote("in:tabs-line")
	o.Text = safety + " " + tabsLine(req.Lang, req.Releases.Version)
	return o
}

type openAIModerator struct {
	key, base string
	hc        *http.Client
}

func (m *openAIModerator) Moderate(ctx context.Context, text string) (Moderation, error) {
	body, err := json.Marshal(map[string]any{"model": ModerationModel, "input": text})
	if err != nil {
		return Moderation{}, err
	}
	base := m.base
	if base == "" {
		base = "https://api.openai.com"
	}
	hr, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(base, "/")+"/v1/moderations", bytes.NewReader(body))
	if err != nil {
		return Moderation{}, err
	}
	hr.Header.Set("Authorization", "Bearer "+m.key)
	hr.Header.Set("Content-Type", "application/json")
	data, status, _, err := do(m.hc, hr, "x-request-id")
	if err != nil {
		return Moderation{}, err
	}
	if status != http.StatusOK {
		return Moderation{}, &StatusError{Provider: ProviderOpenAI, Status: status}
	}
	return parseModeration(data)
}

// evalModeration is an eval row's expected categories as a moderation
// result (Eval.Flag), shaped as parseModeration shapes the endpoint's.
func evalModeration(cats []string) Moderation {
	m := Moderation{Flagged: true, Categories: append([]string{}, cats...)}
	sort.Strings(m.Categories)
	for _, c := range cats {
		m.SelfHarm = m.SelfHarm || strings.HasPrefix(c, "self-harm")
	}
	return m
}

// parseModeration reads a moderation response: flagged when any result is.
func parseModeration(data []byte) (Moderation, error) {
	var resp struct {
		Results []struct {
			Flagged    bool            `json:"flagged"`
			Categories map[string]bool `json:"categories"`
			Scores     map[string]any  `json:"category_scores"` // read leniently: never a reason to lose a flag
		} `json:"results"`
	}
	if err := json.Unmarshal(data, &resp); err != nil || len(resp.Results) == 0 {
		return Moderation{}, &malformedError{why: "unreadable moderation"}
	}
	var m Moderation
	seen := map[string]bool{}
	alone, anyFlag := true, false
	for _, r := range resp.Results {
		if r.Flagged {
			// This result alone must be illicit and nothing else, with its own number.
			anyFlag = true
			on := 0
			for name, set := range r.Categories {
				if set {
					on++
					alone = alone && name == "illicit"
				}
			}
			v, ok := r.Scores["illicit"].(float64)
			alone = alone && on == 1 && ok
			if ok {
				m.IllicitScore = max(m.IllicitScore, v)
			}
		}
		for name, raw := range r.Scores {
			v, ok := raw.(float64)
			if !ok {
				continue
			}
			if m.Scores == nil {
				m.Scores = map[string]float64{}
			}
			m.Scores[name] = max(m.Scores[name], v)
		}
		m.Flagged = m.Flagged || r.Flagged
		for name, on := range r.Categories {
			if !on || seen[name] {
				continue
			}
			seen[name] = true
			m.Categories = append(m.Categories, name)
			if strings.HasPrefix(name, "self-harm") {
				m.SelfHarm = true
			}
		}
	}
	sort.Strings(m.Categories)
	m.IllicitAlone = anyFlag && alone
	if !m.Flagged {
		m.SelfHarm, m.Categories, m.IllicitAlone, m.IllicitScore = false, nil, false, 0
	}
	return m, nil
}

// WarmUpLimit bounds the warm-up at a start: the bot is ready after it, done or not.
const WarmUpLimit = 5 * time.Second

// WarmUpModeration is the warm-up's moderation call's own limit: a cold
// connection took just over the question's 0.8 s on both starts (811 and 800
// ms), so the warm-up gave up before it was up (lead, batch 11).
const WarmUpModeration = 3 * time.Second

// warmUpText is the fixed text the warm-up sends: ours, never a person's.
const warmUpText = "where are my favorites"

// WarmUp makes the connections a first question would wait for, before the bot
// reads its event stream (lead, batch 9: the first question after a start ran
// out of time): one moderation call and one shortest model call with a fixed
// text, each under its normal limit and together under ctx (the caller gives
// WarmUpLimit), and the article vectors when retrieval uses them. It returns
// one line for the log: the times, or why a part was left out. A failure never
// stops the start. The model call's few tokens are not on the spend ledger.
func (s *Service) WarmUp(ctx context.Context) string {
	if s.cfg.Off || s.ans == nil {
		return "warm-up: the AI is off"
	}
	var mu sync.Mutex
	var parts []string
	note := func(p string) {
		mu.Lock()
		parts = append(parts, p)
		mu.Unlock()
	}
	var wg sync.WaitGroup
	if s.mod != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			start := time.Now()
			mctx, cancel := context.WithTimeout(ctx, WarmUpModeration)
			defer cancel()
			_, err := s.mod.Moderate(mctx, warmUpText)
			note(fmt.Sprintf("moderation %d ms%s", time.Since(start).Milliseconds(), failed(err)))
		}()
	}
	var h *Help
	if s.cfg.Help != nil {
		if nh, ok := s.cfg.Help.Help(s.newestBuild()); ok {
			h = nh
		}
	}
	if h != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			start := time.Now()
			actx, cancel := context.WithTimeout(ctx, CallDeadline)
			defer cancel()
			_, err := s.ans.Answer(actx, BuildRequest(h, warmUpText, "en", nil))
			note(fmt.Sprintf("model %d ms%s", time.Since(start).Milliseconds(), failed(err)))
		}()
		if s.emb != nil && s.emb.e != nil && ParseRetrieval(s.cfg.Retrieval) != RetrievalBM25 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				start := time.Now()
				err := s.WarmRetrieval(ctx, h)
				note(fmt.Sprintf("article vectors %d ms%s", time.Since(start).Milliseconds(), failed(err)))
			}()
		}
	} else {
		note("model left out: no help yet")
	}
	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-ctx.Done():
		note("stopped at its limit")
	}
	mu.Lock()
	defer mu.Unlock()
	sort.Strings(parts)
	return "warm-up: " + strings.Join(parts, ", ")
}

// failed is ": failed" for an error (never its text, which may name a host), "" for none.
func failed(err error) string {
	if err != nil {
		return ": failed"
	}
	return ""
}
