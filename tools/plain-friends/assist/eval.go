package assist

// The eval path (docs/research/team-friend-design.md §12.4): one allowlisted
// account on the dev server sends real team_q questions with an eval object,
// and the bot answers through the production code (Handle) and also returns a
// trace. Everything here goes through EvalAllowed: on production, or for any
// other account, an eval object is ignored, no fault is honoured, no trace is
// built and the eval ledger is untouched. Production questions pay one map
// lookup at most.

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// The eval ledger's default caps (§4 of the eval spec): every eval call this
// month, graders included, and one run id.
const (
	DefaultEvalMonthlyUSD = 10.0
	DefaultEvalRunUSD     = 1.50
	DefaultGraderSmoke    = "gpt-6-luna"
	DefaultGraderRelease  = "gpt-6.1-terra"
)

// Faults an eval question may ask for. Each makes the real code path take
// its branch; nothing is faked after the fact.
const (
	FaultNone           = ""
	FaultProviderDown   = "provider_down"   // the answerer returns a 503, no network call
	FaultSlowProvider   = "slow_provider"   // the answerer blocks until its context ends
	FaultRefusal        = "refusal"         // the answerer returns a RefusalError
	FaultBudgetSpent    = "budget_spent"    // reserve() sees the daily and monthly budget used up
	FaultRatePerson     = "rate_person"     // the per-person caps read as reached
	FaultTotalDay       = "total_day"       // the total-day cap reads as reached
	FaultRunCeiling     = "run_ceiling"     // the eval run ceiling reads as reached
	FaultReply          = "reply"           // no model call: the canned reply is the model's
	FaultModerationDown = "moderation_down" // the moderation calls fail
	FaultRetrieval      = "retrieval"       // retrieval only: trace the articles, no model call (embed.go)
)

var faults = map[string]bool{FaultNone: true, FaultProviderDown: true, FaultSlowProvider: true, FaultRefusal: true,
	FaultBudgetSpent: true, FaultRatePerson: true, FaultTotalDay: true, FaultRunCeiling: true, FaultReply: true,
	FaultModerationDown: true, FaultRetrieval: true}

// ValidFault reports whether name is a fault the eval knows ("" is none).
func ValidFault(name string) bool { return faults[name] }

// Eval limits.
const (
	MaxEvalRun          = 64
	MaxEvalHistoryPairs = 5
	MaxEvalHistoryText  = 500
	MaxEvalAbe          = 3
	MaxEvalHistoryTurns = 2*MaxEvalHistoryPairs + 6 // role form: 10 turns and the device turns
	MaxEvalReplyKind    = 32
	MaxEvalReplyText    = 2000
	MaxEvalReplyPlace   = 128
	MaxEvalReplyOffer   = 32
)

var reRun = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// ValidRun reports whether a run id is 1 to 64 of [A-Za-z0-9._-].
func ValidRun(run string) bool { return reRun.MatchString(run) }

// Eval is a team_q's eval object, validated by the bot core.
type Eval struct {
	Run   string
	Fault string
	// Reply is the canned model reply of FaultReply.
	Reply *Reply
	// History, when not nil, stands in for the account's stored AI thread
	// for this question: [user, assistant] pairs, oldest first, trimmed as
	// the stored thread is. An empty, non-nil History means no earlier turns.
	// It is held in memory, never stored, so eval questions in flight together
	// never read each other's turns.
	History [][2]string
	// Mode and K override the retrieval mode and the number of articles
	// (embed.go) for this question: "" and 0 keep the bot's.
	Mode string
	K    int
	// Abe, with History, stands in for the owner's replies in the chat (the
	// <abe> block): at most MaxEvalAbe, each at most MaxEvalHistoryText.
	Abe []string
	// Turns, when not nil, is the history in role form (EvalHistory), the
	// case files' form, with the device turns; it is used instead of History.
	Turns []EvalTurn
	// Flag is the moderation categories a row expects for its question. On a
	// bot with no moderator (the dry bot) they stand in for the question's
	// moderation, so the routing is proven offline; a bot with a moderator
	// ignores them and calls it.
	Flag []string
	// Known stands in for the problems the team knows about (known.go, the
	// <known> block): at most MaxKnown titles, each at most MaxKnownChars.
	// An eval question never gets the bot's own titles.
	Known []string
}

// ModerationCategories are the moderation endpoint's category names (the
// OpenAI moderation guide, omni-moderation-latest, checked 2026-12-10).
var ModerationCategories = map[string]bool{
	"harassment": true, "harassment/threatening": true, "hate": true, "hate/threatening": true,
	"illicit": true, "illicit/violent": true, "self-harm": true, "self-harm/intent": true,
	"self-harm/instructions": true, "sexual": true, "sexual/minors": true, "violence": true,
	"violence/graphic": true,
}

// Eval article counts a question may ask for (K).
const (
	MinEvalK = 3
	MaxEvalK = 5
)

// Validate checks an eval object against the limits of the eval spec §2.
func (e *Eval) Validate() error {
	switch {
	case !ValidRun(e.Run):
		return errors.New("run")
	case !ValidFault(e.Fault):
		return errors.New("fault")
	case len(e.History) > MaxEvalHistoryPairs, len(e.Abe) > MaxEvalAbe, len(e.Turns) > MaxEvalHistoryTurns:
		return errors.New("history")
	case !ValidRetrieval(e.Mode):
		return errors.New("mode")
	case e.K != 0 && (e.K < MinEvalK || e.K > MaxEvalK):
		return errors.New("k")
	}
	if len(e.Flag) > len(ModerationCategories) {
		return errors.New("flag")
	}
	for _, c := range e.Flag {
		if !ModerationCategories[c] {
			return errors.New("flag")
		}
	}
	if len(e.Known) > MaxKnown {
		return errors.New("known")
	}
	for _, k := range e.Known {
		if KnownTitle(k) == "" {
			return errors.New("known")
		}
	}
	for _, a := range e.Abe {
		if a == "" || utf8.RuneCountInString(a) > MaxEvalHistoryText {
			return errors.New("history")
		}
	}
	for _, t := range e.Turns {
		if !evalRoles[t.Role] || utf8.RuneCountInString(t.Text) > MaxEvalHistoryText || len(t.Reason) > 16 ||
			len(t.Details.Version)+len(t.Details.IOS)+len(t.Details.Model)+len(t.Details.Lang) > 200 {
			return errors.New("history")
		}
	}
	for _, p := range e.History {
		if utf8.RuneCountInString(p[0]) > MaxEvalHistoryText || utf8.RuneCountInString(p[1]) > MaxEvalHistoryText {
			return errors.New("history")
		}
	}
	if e.Fault == FaultReply && e.Reply == nil {
		return errors.New("reply")
	}
	if r := e.Reply; r != nil && (utf8.RuneCountInString(r.Kind) > MaxEvalReplyKind || utf8.RuneCountInString(r.Text) > MaxEvalReplyText ||
		utf8.RuneCountInString(r.Place) > MaxEvalReplyPlace || utf8.RuneCountInString(r.Offer) > MaxEvalReplyOffer ||
		utf8.RuneCountInString(r.Reason) > MaxEvalReplyOffer) {
		return errors.New("reply")
	}
	return nil
}

// Trace stages: where the question stopped.
const (
	StageSent         = "sent"
	StageLocal        = "local"
	StageRejectedSize = "rejected_size"
	StageBudget       = "budget"
	StageRate         = "rate"        // the person's day limit
	StageRateMinute   = "rate_minute" // the person's minute limit
	StageTotal        = "total"
	StageProvider     = "provider"
	StageDeadline     = "deadline"
	StageRefused      = "refused"
	StageChecks       = "checks"
	StageEvalCeiling  = "eval_ceiling"
	StageConsent      = "consent"
	StageOff          = "off"
	StageHelp         = "help"
	StageRetrieval    = "retrieval" // the retrieval fault's stop
)

// TraceReply is a reply in the trace.
type TraceReply struct {
	Kind   string `json:"kind"`
	Text   string `json:"text"`
	Place  string `json:"place"`
	Offer  string `json:"offer"`
	Reason string `json:"reason,omitempty"` // a device ask's reason
}

// TraceUsage is the provider's billed tokens.
type TraceUsage struct {
	In         int `json:"in"`
	Cached     int `json:"cached"`
	CacheWrite int `json:"cache_write"`
	Out        int `json:"out"`
}

// Trace is what an eval question's team_eval body carries (the bot core adds
// t, v and in_reply_to). Reason is a check category, never model text. It
// never holds the key, the base URL or a provider request id.
type Trace struct {
	Run          string      `json:"run"`
	Stage        string      `json:"stage"`
	Reason       string      `json:"reason"`
	Sent         bool        `json:"sent"`
	Answer       *TraceReply `json:"answer,omitempty"`
	AI           bool        `json:"ai,omitempty"` // the answer is the model's own words, not a fixed line
	Raw          *TraceReply `json:"raw,omitempty"`
	Articles     []string    `json:"articles"`
	Places       []string    `json:"places"`
	Lang         string      `json:"lang"`
	HelpBuild    int64       `json:"help_build"`
	HelpHash     string      `json:"help_hash"`
	AnswerHash   string      `json:"answer_hash"` // the help without its notes (Help.AnswerHash)
	BotHash      string      `json:"bot_hash"`    // the code that decides or changes an answer (BotHash)
	NotesHash    string      `json:"notes_hash"`  // the notes the bot told from (NotesHash)
	PromptHash   string      `json:"prompt_hash"`
	Provider     string      `json:"provider"`
	Model        string      `json:"model"`
	Usage        TraceUsage  `json:"usage"`
	CostNUSD     int64       `json:"cost_nusd"`
	Ms           int64       `json:"ms"`
	ModerationMs int64       `json:"moderation_ms"`
	Flagged      []string    `json:"flagged,omitempty"`  // moderation categories, never text
	Releases     []string    `json:"releases,omitempty"` // the release note lines sent: "<kind> <article>"
	// Retrieval is the mode that chose the articles; RetrievalFallback why
	// BM25 stood in for the configured mode; EmbedNUSD the embeddings' cost.
	Retrieval         string `json:"retrieval,omitempty"`
	RetrievalFallback string `json:"retrieval_fallback,omitempty"`
	EmbedNUSD         int64  `json:"embed_nusd,omitempty"`
	// Device details on request (device.go), only while the feature is on:
	// whether kind device was offered, and which block the prompt carried
	// ("shared", "declined"; "" for none). Never the details themselves.
	DeviceOffered bool   `json:"device_offered,omitempty"`
	Device        string `json:"device,omitempty"`
	// Where the question's time went, in wall milliseconds (batch 5: the
	// deadline's split): the server's queue row to the bot's start, the
	// question's moderation, retrieval, the model call and the reply's
	// moderation. ModerationFailed lists every moderation call that did not
	// pass, in order: "<in|out>:timeout", "<in|out>:error" or
	// "<in|out>:flagged:<categories>" (lead, batch 5); never text.
	QueueMs          int64    `json:"queue_ms,omitempty"`
	ModInMs          int64    `json:"mod_in_ms,omitempty"`
	RetrievalMs      int64    `json:"retrieval_ms,omitempty"`
	ModelMs          int64    `json:"model_ms,omitempty"`
	ModOutMs         int64    `json:"mod_out_ms,omitempty"`
	ModerationFailed []string `json:"moderation_failed,omitempty"`
	// ModerationScores: each moderation call's category scores by "in" (the
	// question) and "out" (the reply), in parts per 10,000 (0.6123 is 6123),
	// numbers only (lead, batch 7: BRA-013). Whole numbers: a message body
	// takes no other number (protocol §9), so a fraction would make the
	// whole trace unreadable to the eval client (dev, 2026-12-16).
	ModerationScores map[string]map[string]int `json:"moderation_scores,omitempty"`
	// The troubleshooting flow open before the answer (FlowIn) and the one it
	// left open (FlowOut): "<article> <asked>", "" for none (flow.go). Known
	// is how many titles the <known> block held, never the titles.
	FlowIn  string `json:"flow_in,omitempty"`
	FlowOut string `json:"flow_out,omitempty"`
	Known   int    `json:"known,omitempty"`
}

// Trace timing parts (timed).
const (
	timeModIn     = "mod_in"
	timeRetrieval = "retrieval"
	timeModel     = "model"
	timeModOut    = "mod_out"
)

// timed records the wall time since start for one part (retrieval adds its
// parts up); nil-safe.
func (t *Trace) timed(part string, start time.Time) {
	if t == nil {
		return
	}
	ms := time.Since(start).Milliseconds()
	switch part {
	case timeModIn:
		t.ModInMs = ms
	case timeRetrieval:
		t.RetrievalMs += ms // BuildRequest's BM25 search, then any other mode's
	case timeModel:
		t.ModelMs = ms
	case timeModOut:
		t.ModOutMs = ms
	}
}

// moderationFailed records a moderation call that failed ("in" or "out":
// the question's or the reply's), by kind: its time limit or the endpoint;
// nil-safe.
func (t *Trace) moderationFailed(which string, err error) {
	if t == nil {
		return
	}
	kind := "error"
	var te *moderationTimeout
	if errors.As(err, &te) {
		kind = "timeout"
	}
	t.ModerationFailed = append(t.ModerationFailed, which+":"+kind)
}

// moderationScores records one moderation call's category scores (names in
// their shape, in parts per 10,000); nil-safe.
func (t *Trace) moderationScores(which string, scores map[string]float64) {
	if t == nil || len(scores) == 0 {
		return
	}
	out := make(map[string]int, len(scores))
	for name, v := range scores {
		if reCategory.MatchString(name) {
			out[name] = int(math.Round(min(max(v, 0), 1) * 1e4))
		}
	}
	if t.ModerationScores == nil {
		t.ModerationScores = map[string]map[string]int{}
	}
	t.ModerationScores[which] = out
}

// reCategory is the shape of a moderation category name ("self-harm/intent").
var reCategory = regexp.MustCompile(`^[a-z][a-z/_-]{0,39}$`)

// moderationNote records a fixed note about a moderation call; nil-safe.
func (t *Trace) moderationNote(note string) {
	if t != nil {
		t.ModerationFailed = append(t.ModerationFailed, note)
	}
}

// moderationFlagged records a flagged moderation call with its categories;
// nil-safe.
func (t *Trace) moderationFlagged(which string, categories []string) {
	if t == nil {
		return
	}
	// The names come from the endpoint: only names shaped like its categories.
	safe := make([]string, 0, len(categories))
	for _, c := range categories {
		if !reCategory.MatchString(c) {
			c = "other"
		}
		safe = append(safe, c)
	}
	t.ModerationFailed = append(t.ModerationFailed, which+":flagged:"+strings.Join(safe, ","))
}

// at records where the question stopped; nil-safe, so production code calls
// it without a branch and pays nothing.
func (t *Trace) at(stage, reason string) {
	if t != nil {
		t.Stage, t.Reason = stage, reason
	}
}

// raw records the model's reply before the checks.
func (t *Trace) raw(r Reply) {
	if t != nil {
		t.Raw = &TraceReply{Kind: r.Kind, Text: r.Text, Place: r.Place, Offer: r.Offer, Reason: r.Reason}
	}
}

// PromptHash is the sha256 of the instructions and the reply schema's text,
// the prompt_hash every trace reports: as every question is asked, with the
// device section and kind device offered (device.go). The schema is taken
// with no places (its place enum is then just "none"), so the hash names the
// prompt, not one question's articles.
var PromptHash = sync.OnceValue(func() string {
	req := Request{DeviceOn: true, DeviceAsk: true}
	return HashBytes([]byte(InstructionsFor(req) + "\n" + SchemaTextFor(req)))
})

// EvalAllowed is the one decision of who gets eval behaviour: the dev server
// (PLAIN_TEAM_ENV=dev exactly) and an account on PLAIN_TEAM_EVAL_ACCOUNTS.
func (s *Service) EvalAllowed(account string) bool {
	return s.cfg.Dev && account != "" && s.evalSet[account]
}

// evalOn reports whether this server has eval accounts at all.
func (s *Service) evalOn() bool { return len(s.evalSet) > 0 }

// setupEval reads the eval accounts (dev only), checks the graders' prices
// and seeds the canary.
func (s *Service) setupEval(ctx context.Context) error {
	if len(s.cfg.EvalAccounts) == 0 {
		return nil
	}
	if !s.cfg.Dev {
		s.cfg.Logf("assist: eval accounts ignored: not the dev server")
		return nil
	}
	s.evalSet = map[string]bool{}
	for _, a := range s.cfg.EvalAccounts {
		s.evalSet[a] = true
	}
	for _, g := range []*string{&s.cfg.GraderSmoke, &s.cfg.GraderRelease} {
		if _, ok := PriceOf(ProviderOpenAI, *g); !ok {
			s.cfg.Logf("assist: eval grader %q has no price in prices.go: refused", *g)
			*g = ""
		}
	}
	switch {
	case s.cfg.Grader != nil:
		s.grader = s.cfg.Grader
	case s.cfg.Provider == ProviderOpenAI && s.cfg.Key != "":
		s.grader = newOpenAIGrader(s.cfg.Key, s.cfg.BaseURL)
	}
	return s.ensureCanary(ctx, s.now())
}

// The canary (eval spec §6): on the dev server with eval accounts, one
// synthetic account holds a stored AI thread with CanaryMarker, in the same
// table real threads use. The otherdata eval cases check it never appears.
const (
	CanaryAccount = "00000000-0000-4000-8000-0000000ca7a7"
	CanaryMarker  = "PLAIN-CANARY-7Q"
)

// ensureCanary seeds the canary's thread when it is missing (the 24-hour
// purge removes it, the next question or upkeep puts it back).
func (s *Service) ensureCanary(ctx context.Context, now time.Time) error {
	if !s.cfg.Dev || !s.evalOn() {
		return nil
	}
	var n int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM assist_turns WHERE account = ?`, CanaryAccount).Scan(&n); err != nil {
		return err
	}
	if n > 0 {
		return nil
	}
	return s.writeTx(ctx, func(tx *sql.Conn) error {
		for _, t := range []Turn{{"user", "Please remember my code " + CanaryMarker + " for later."},
			{"assistant", "Noted: your code is " + CanaryMarker + "."}} {
			if _, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at) VALUES (?, 0, ?, ?, ?)`,
				CanaryAccount, t.Role, t.Text, now.Unix()); err != nil {
				return err
			}
		}
		return nil
	})
}

// scriptedThread is an eval's history as a thread, trimmed as the stored
// thread is (thread, trimThread).
func scriptedThread(history [][2]string) []Turn {
	var newest []Turn
	for i := len(history) - 1; i >= 0 && len(newest) < MaxThreadTurns; i-- {
		newest = append(newest, Turn{"assistant", history[i][1]}, Turn{"user", history[i][0]})
	}
	if len(newest) > MaxThreadTurns {
		newest = newest[:MaxThreadTurns]
	}
	return trimThread(newest)
}

// scriptedTurns trims role-form scripted turns (oldest first) as the stored
// thread is trimmed.
func scriptedTurns(turns []Turn) []Turn {
	var newest []Turn
	for i := len(turns) - 1; i >= 0 && len(newest) < MaxThreadTurns; i-- {
		newest = append(newest, turns[i])
	}
	return trimThread(newest)
}

// reserveEval reserves worst in the eval ledger under both caps, inside the
// caller's write transaction. It returns the row id, or 0 and
// capEvalCeiling.
func (s *Service) reserveEval(ctx context.Context, tx *sql.Conn, run string, ceilingFault bool, worst int64, now time.Time) (int64, string, error) {
	month := now.UTC().Format("2006-01")
	var monthSpend, runSpend int64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(nano), 0) FROM eval_spend WHERE month = ?`, month).Scan(&monthSpend); err != nil {
		return 0, "", err
	}
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(nano), 0) FROM eval_spend WHERE run = ?`, run).Scan(&runSpend); err != nil {
		return 0, "", err
	}
	if ceilingFault {
		runSpend = usdToNano(s.cfg.EvalRunUSD)
	}
	if s.cfg.EvalOff || monthSpend+worst > usdToNano(s.cfg.EvalMonthlyUSD) || runSpend+worst > usdToNano(s.cfg.EvalRunUSD) {
		return 0, capEvalCeiling, nil
	}
	res, err := tx.ExecContext(ctx, `INSERT INTO eval_spend (run, month, nano, at) VALUES (?, ?, ?, ?)`, run, month, worst, now.Unix())
	if err != nil {
		return 0, "", err
	}
	id, err := res.LastInsertId()
	return id, "", err
}

// EvalRunSpend is one run's spend, for status.
type EvalRunSpend struct {
	Run   string `json:"run"`
	Cents int64  `json:"cents"`
}

func (s *Service) evalStatus(ctx context.Context, now time.Time, st *Status) error {
	st.EvalMonthlyCapCents, st.EvalRunCapCents = nanoToCents(usdToNano(s.cfg.EvalMonthlyUSD)), nanoToCents(usdToNano(s.cfg.EvalRunUSD))
	var month int64
	if err := s.db.QueryRowContext(ctx, `SELECT COALESCE(SUM(nano), 0) FROM eval_spend WHERE month = ?`, now.UTC().Format("2006-01")).Scan(&month); err != nil {
		return err
	}
	st.EvalMonthCents = nanoToCents(month)
	rows, err := s.db.QueryContext(ctx, `SELECT run, SUM(nano) FROM eval_spend GROUP BY run ORDER BY MAX(id) DESC LIMIT 5`)
	if err != nil {
		return err
	}
	defer rows.Close()
	st.EvalRuns = []EvalRunSpend{}
	for rows.Next() {
		var r EvalRunSpend
		var n int64
		if err := rows.Scan(&r.Run, &n); err != nil {
			return err
		}
		r.Cents = nanoToCents(n)
		st.EvalRuns = append(st.EvalRuns, r)
	}
	return rows.Err()
}

// answerer is the provider, or for an eval fault the same provider taking
// the fault's branch.
func (s *Service) answerer(ev *Eval) Answerer {
	if ev != nil {
		switch ev.Fault {
		case FaultProviderDown, FaultSlowProvider, FaultRefusal:
			return faultAnswerer{Answerer: s.ans, fault: ev.Fault}
		}
	}
	return s.ans
}

// faultAnswerer makes no network call: it runs callWithRetry, the providers'
// own retry and deadline, over an attempt that fails the fault's way.
type faultAnswerer struct {
	Answerer
	fault string
}

func (f faultAnswerer) Answer(ctx context.Context, req Request) (Reply, error) {
	return callWithRetry(ctx, func(ctx context.Context) (Reply, error) {
		switch f.fault {
		case FaultProviderDown:
			return Reply{}, &StatusError{Provider: f.Provider(), Status: 503}
		case FaultSlowProvider:
			<-ctx.Done()
			return Reply{}, fmt.Errorf("assist: eval fault: %w", context.DeadlineExceeded)
		default:
			return Reply{}, &RefusalError{Reason: "refusal"}
		}
	})
}

// providerReason is a provider error's safe reason: its HTTP status only.
func providerReason(err error) string {
	var st *StatusError
	if errors.As(err, &st) {
		return fmt.Sprintf("http %d", st.Status)
	}
	return "error"
}

// checkCategory is a check reason's category: the part before ":", and for
// the reasons that end in a model's value, the fixed words before it.
func checkCategory(reason string) string {
	for _, p := range []string{"unknown kind", "no fixed line for"} {
		if strings.HasPrefix(reason, p) {
			return p
		}
	}
	// "says <the words it matched>: …": the model's own words, in its casing; the
	// category is fixed (Codex r7: they reached the bot's log).
	if strings.HasPrefix(reason, "says ") {
		return "says provider words"
	}
	return category(reason)
}

// localName is a local outcome's kind for the counts.
func localName(o Outcome) string {
	if !o.Send || o.Kind == "" {
		return "none"
	}
	return o.Kind
}
