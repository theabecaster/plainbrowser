package assist

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"math/rand/v2"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Config is layer 2's configuration. Zero values mean the documented
// defaults. Key is never logged (String redacts it).
type Config struct {
	Provider string // PLAIN_TEAM_AI_PROVIDER: openai, anthropic, gemini; "" means layer 2 is off
	Model    string // PLAIN_TEAM_AI_MODEL; "" means the provider's default model (prices.go)
	Key      string // PLAIN_TEAM_AI_KEY
	Off      bool   // the bot's production AI gate is shut (team_aigate.go), or a zero daily budget: no calls
	HelpDir  string // PLAIN_TEAM_HELP_DIR: help-<build>.json per shipped build
	// NoteAllowed: the production AI gate's notes records (DirSource.NoteAllowed).
	NoteAllowed func(build int64, hash string) bool
	// Known lists the titles of the open, confirmed, titled report groups
	// (known.go; the bot's store); KnownAllowed, when set, keeps only the
	// titles the production gate's known record checked. Nil Known: none.
	Known        func(ctx context.Context) []string
	KnownAllowed func(title string) bool
	// Dev is PLAIN_TEAM_ENV=dev, exactly: the dev server's bot. Only then does a
	// build with no help of its own (a Plain Dev build) get help-dev.json, the
	// committed bundle. Unset or anything else is production.
	Dev bool

	DailyUSD   float64 // PLAIN_TEAM_AI_DAILY_USD, default 0.50
	MonthlyUSD float64 // PLAIN_TEAM_AI_MONTHLY_USD, default 10

	// Caps from §4.5 and §8.5 (volume); zero means the default.
	MaxConcurrent   int // PLAIN_TEAM_AI_CONCURRENCY, 4 (1 to MaxConcurrency)
	PerPersonDay    int // 10
	PerPersonMinute int // 3
	// FlowPerPersonMinute is the person's minute cap while a troubleshooting
	// flow is open in the thread (flow.go): 6. Never below PerPersonMinute.
	FlowPerPersonMinute int
	TotalDay            int // PLAIN_TEAM_AI_TOTAL_DAY, 1,000 (1 to MaxTotalDay)

	// The eval path (eval.go), the dev server only. EvalAccounts is
	// PLAIN_TEAM_EVAL_ACCOUNTS (account ids, comma-separated); production
	// ignores it whatever it holds. The eval ledger's caps: EvalMonthlyUSD
	// (PLAIN_TEAM_EVAL_MONTHLY_USD, default 10) and EvalRunUSD
	// (PLAIN_TEAM_EVAL_RUN_USD, default 1.50); EvalOff when either is 0. The
	// graders: PLAIN_TEAM_EVAL_GRADER_SMOKE and _RELEASE.
	EvalAccounts   []string
	EvalMonthlyUSD float64
	EvalRunUSD     float64
	EvalOff        bool
	GraderSmoke    string
	GraderRelease  string

	// ModerationOff is PLAIN_TEAM_AI_MODERATION=off (moderation.go).
	ModerationOff bool
	// SafetyKey derives each account's safety identifier (openai.go): the
	// bot derives it from its own secret (team_assist_real.go); nil sends none.
	SafetyKey []byte
	// Retrieval is PLAIN_TEAM_RETRIEVAL (embed.go): bm25 (default and
	// production), embed or hybrid. EmbedDir is PLAIN_TEAM_EMBED_DIR, where
	// article vectors are cached; the bot defaults it to the database's folder.
	Retrieval string
	EmbedDir  string

	// For tests, dry runs and the eval: a help source in place of HelpDir,
	// an answerer, grader and moderator in place of the provider's, and the
	// provider's base URL.
	Help      HelpSource
	Answerer  Answerer
	Grader    Grader
	Moderator Moderator
	Embedder  Embedder
	BaseURL   string
	Logf      func(format string, args ...any)
}

// SlotWait is how long a question waits for one of the MaxConcurrent call
// slots before falling back to layer 1.
const SlotWait = time.Second

// Defaults (§4.5).
const (
	DefaultDailyUSD        = 0.50
	DefaultMonthlyUSD      = 10.0
	DefaultMaxConcurrent   = 4
	DefaultPerPersonDay    = 10
	DefaultPerPersonMinute = 3
	// A troubleshooting flow is short replies in quick turns ("no", "yes"),
	// so while one is open the minute cap doubles (owner, 2026-12-18): up to
	// MaxFlowQuestions questions and their answers fit in one minute.
	DefaultFlowPerPersonMinute = 6
	DefaultTotalDay            = 1000
	// The host variables' ceilings: 16 calls at once carry the 10x launch
	// burst (§8.5: 200 questions a minute at about 3 s each is 10 in flight);
	// 20,000 answers a day is 10x the launch week's peak day, twice over.
	MaxConcurrency = 16
	MaxTotalDay    = 20000
)

// ConfigFromEnv reads the host variables. A bad number is ignored (the
// default holds), so a typo can only make the caps tighter, never looser.
func ConfigFromEnv() Config {
	c := Config{
		Provider: strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_PROVIDER")),
		Model:    strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_MODEL")),
		Key:      strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_KEY")),
		HelpDir:  strings.TrimSpace(os.Getenv("PLAIN_TEAM_HELP_DIR")),
		Dev:      IsDevEnv(os.Getenv("PLAIN_TEAM_ENV")),
	}
	if v, err := strconv.ParseFloat(os.Getenv("PLAIN_TEAM_AI_DAILY_USD"), 64); err == nil && v >= 0 {
		c.DailyUSD = v
		if v == 0 {
			c.Off = true // a zero budget means no calls, not the default
		}
	}
	// Throughput for the volume (§8.5): raised without a release; out of
	// range or not a number keeps the default.
	if v, err := strconv.Atoi(strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_CONCURRENCY"))); err == nil && v >= 1 && v <= MaxConcurrency {
		c.MaxConcurrent = v
	}
	if v, err := strconv.Atoi(strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_TOTAL_DAY"))); err == nil && v >= 1 && v <= MaxTotalDay {
		c.TotalDay = v
	}
	if v, err := strconv.ParseFloat(os.Getenv("PLAIN_TEAM_AI_MONTHLY_USD"), 64); err == nil && v >= 0 {
		c.MonthlyUSD = v
		if v == 0 {
			c.Off = true
		}
	}
	c.ModerationOff = strings.EqualFold(strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_MODERATION")), "off")
	for _, a := range strings.Split(os.Getenv("PLAIN_TEAM_EVAL_ACCOUNTS"), ",") {
		if a = strings.TrimSpace(a); a != "" {
			c.EvalAccounts = append(c.EvalAccounts, a)
		}
	}
	// The eval caps can only be lowered: a value above the default, or not a
	// number, keeps the default; zero turns eval calls off.
	for _, v := range []struct {
		name string
		def  float64
		dst  *float64
	}{{"PLAIN_TEAM_EVAL_MONTHLY_USD", DefaultEvalMonthlyUSD, &c.EvalMonthlyUSD}, {"PLAIN_TEAM_EVAL_RUN_USD", DefaultEvalRunUSD, &c.EvalRunUSD}} {
		if f, err := strconv.ParseFloat(strings.TrimSpace(os.Getenv(v.name)), 64); err == nil && f >= 0 && f <= v.def {
			*v.dst = f
			if f == 0 {
				c.EvalOff = true
			}
		}
	}
	c.GraderSmoke = strings.TrimSpace(os.Getenv("PLAIN_TEAM_EVAL_GRADER_SMOKE"))
	c.GraderRelease = strings.TrimSpace(os.Getenv("PLAIN_TEAM_EVAL_GRADER_RELEASE"))
	c.readEmbedEnv()
	return c
}

// IsDevEnv reports whether PLAIN_TEAM_ENV names the dev server. Only the
// exact word "dev" does: a typo, an empty value or "production" is production,
// so a mistake can only switch dev-only behaviour off.
func IsDevEnv(v string) bool { return v == "dev" }

// Workers is how many questions the bot hands the assistant at once: the
// call cap, defaults filled.
func (c Config) Workers() int {
	c.fill()
	return c.MaxConcurrent
}

// String describes the configuration without the key.
func (c Config) String() string {
	key := "unset"
	if c.Key != "" {
		key = "set"
	}
	return fmt.Sprintf("provider=%q model=%q key=%s off=%v help=%q daily=$%.2f monthly=$%.2f",
		c.Provider, c.Model, key, c.Off, c.HelpDir, c.DailyUSD, c.MonthlyUSD)
}

func (c *Config) fill() {
	if c.DailyUSD == 0 {
		c.DailyUSD = DefaultDailyUSD
	}
	if c.MonthlyUSD == 0 {
		c.MonthlyUSD = DefaultMonthlyUSD
	}
	if c.MaxConcurrent <= 0 {
		c.MaxConcurrent = DefaultMaxConcurrent
	}
	if c.PerPersonDay <= 0 {
		c.PerPersonDay = DefaultPerPersonDay
	}
	if c.PerPersonMinute <= 0 {
		c.PerPersonMinute = DefaultPerPersonMinute
	}
	if c.FlowPerPersonMinute <= 0 {
		c.FlowPerPersonMinute = DefaultFlowPerPersonMinute
	}
	c.FlowPerPersonMinute = max(c.FlowPerPersonMinute, c.PerPersonMinute)
	if c.TotalDay <= 0 {
		c.TotalDay = DefaultTotalDay
	}
	if c.EvalMonthlyUSD <= 0 || c.EvalMonthlyUSD > DefaultEvalMonthlyUSD {
		c.EvalMonthlyUSD = DefaultEvalMonthlyUSD
	}
	if c.EvalRunUSD <= 0 || c.EvalRunUSD > DefaultEvalRunUSD {
		c.EvalRunUSD = DefaultEvalRunUSD
	}
	if c.GraderSmoke == "" {
		c.GraderSmoke = DefaultGraderSmoke
	}
	if c.GraderRelease == "" {
		c.GraderRelease = DefaultGraderRelease
	}
	if c.Help == nil && c.HelpDir != "" {
		c.Help = &DirSource{Dir: c.HelpDir, DevFallback: c.Dev, NoteAllowed: c.NoteAllowed}
	}
	if c.Logf == nil {
		c.Logf = log.Printf
	}
}

// Question is a team_q body after the bot core has decrypted and validated
// its envelope (§18). Expires is the question's expiry (sent + 5 s), checked
// against the server's time on the queue row by the bot core.
type Question struct {
	Account, Device, ID, Text, Lang, Provider string
	Build, Epoch                              int64
	Expires                                   time.Time // the app's expiry: sent + 5 s
	Received                                  time.Time // the server's time on the queue row; zero if unknown
	// Eval is the question's eval object (eval.go); nil for every question
	// that is not from an eval account on the dev server.
	Eval *Eval
	// Abe is what the owner wrote in this chat himself since the person's
	// consent, from the last day, oldest first (the bot core reads it). It
	// reaches the model only past the consent check, in the <abe> block.
	Abe []string
	// CanDevice: the asking build can show the device card (team_q "can").
	CanDevice bool
	// FollowUp is the id of the device ask this question follows (device.go):
	// the person chose Share or Not Now, and the question the ask was for gets
	// its one more call. Text is then the stored question's.
	FollowUp string
	// Gen is the account's chat generation when the bot core took the
	// question (ChatGen, read in the transaction that claimed it). A delete of
	// the chat since (ForgetChatTx) makes it stale: nothing of the question is
	// kept, sent or given to the provider after that (ChatCurrent).
	Gen int64
}

// QuestionLifetime is how long a question lives after the server queued it
// (§18: expires is sent time + 8 s from build b91, + 5 s before; an older
// app's own expiry still bounds its questions).
const QuestionLifetime = 8 * time.Second

// Outcome is what the bot core sends. Send false means send nothing: the app
// shows layer 1 after its own 6 s wait.
type Outcome struct {
	Send                     bool
	Kind, Text, Place, Offer string
	// Reason is a device ask's reason (Kind device; device.go).
	Reason   string
	Deadline time.Time // deliver only before this
	// AI is true only when Text is the model's own words (Check passed the
	// model's text); every fixed line (local answers, the safety, off-topic
	// and identity lines) is false. The app shows the "AI" byline on it.
	AI bool
	// Trace is the eval trace, only for a question with an allowed eval object.
	Trace *Trace
	// Flag is why the model's reply was refused (FlagRefusal, FlagMalformed,
	// FlagModerationReply, FlagChecks+category) or the line a flagged
	// question got (FlagModerationQuestion+line); "" for none. Never words:
	// the bot's flag log keeps it (flags.go).
	Flag string
	// Stop is where the question stopped ("deadline", "checks moderation"):
	// the stage and the safe part of its reason, never words; for the bot's
	// line when nothing is sent.
	Stop string
	// Meta is the answer's metadata for the flag log, set once the request
	// is built (articles, build, language, prompt hash): with Flag, or on
	// the model's own answer, which a later "that's wrong" or Send to Abe
	// may flag.
	Meta *FlagMeta
}

// Consent is a team_consent body (§18).
type Consent struct {
	Provider, State string
	CardV, Epoch    int64
}

// MinConsentCardV is the oldest consent card whose yes lets a question reach
// the provider (lead's ruling on Codex r22). Version 2 is the first card that
// names who processes the questions; a yes given on an older card never saw
// that, so the bot refuses it even when an old build sends it. The phone shows
// FixedChoices.teamConsentCardVersion; docs/research/team-consent-card.json
// holds both, and a test on each side checks its constant against it. Raise it
// with every card change that a yes must have seen.
//
// The phone's card is version 3 since 2026-12-20 (team-ai-consent); the
// minimum stays 2 (owner, 2026-12-20: "users that already spoke to plain team
// ai should be auto allowed and not asked again"): the old card's yeses and
// the yeses implied from 2026-12-17 to 12-20 still count.
const MinConsentCardV = 2

// ErrNoConsent: the account has no current yes for this service's provider
// (ImplyConsent), so its question does not reach the provider.
var ErrNoConsent = errors.New("assist: no consent")

// Consent states.
const (
	ConsentYes = "yes"
	ConsentNo  = "no"
	ConsentOff = "off"
)

// Status is for `plain-team status --json` (§8.4).
type Status struct {
	State           string `json:"state"` // "on", "off" (the production AI gate shut, or a zero budget), "unset" (no provider)
	Provider        string `json:"provider"`
	Model           string `json:"model"`
	SpendTodayCents int64  `json:"spend_today_cents"` // settled plus reserved, rounded up
	SpendMonthCents int64  `json:"spend_month_cents"`
	DailyCapCents   int64  `json:"daily_cap_cents"`
	MonthlyCapCents int64  `json:"monthly_cap_cents"`
	CallsToday      int    `json:"calls_today"`
	// The day's answer calls' time (provider latency spikes, 2026-12-17).
	ModelMsP50Today int64 `json:"model_ms_p50_today"`
	ModelMsP95Today int64 `json:"model_ms_p95_today"`
	InFlight        int   `json:"in_flight"`
	DroppedToday    int   `json:"dropped_today"` // over a cap, for the digest
	ThreadsHeld     int   `json:"threads_held"`
	ConsentsYes     int   `json:"consents_yes"`
	// The outcome counts (counts.go): today and the last 7 days, by name.
	CountsToday map[string]int `json:"counts_today"`
	CountsWeek  map[string]int `json:"counts_7d"`
	// The eval ledger (eval.go): this month and the 5 most recent runs.
	EvalMonthCents      int64          `json:"eval_month_cents"`
	EvalMonthlyCapCents int64          `json:"eval_monthly_cap_cents"`
	EvalRunCapCents     int64          `json:"eval_run_cap_cents"`
	EvalRuns            []EvalRunSpend `json:"eval_runs"`
}

// Service is layer 2 in the bot: consent, the AI thread, caps and the call.
type Service struct {
	db    *sql.DB
	cfg   Config
	now   func() time.Time
	ans   Answerer
	price Price

	grader Grader
	mod    Moderator
	emb    *embedState // embed.go
	// late counts the questions' second moderation tries still running (moderateLater);
	// Stop waits for them.
	late sync.WaitGroup
	// evalSet is the allowed eval accounts; empty unless the dev server.
	evalSet map[string]bool

	mu    sync.Mutex // serialises reservations and settles (one process, §8.1)
	slots chan struct{}

	calls    sync.Mutex
	running  map[string]map[int]context.CancelFunc // account → in-flight provider calls
	nextRun  int
	dropped  map[string]int // day → over-cap drops, in memory, for Status
	droppedM sync.Mutex

	// fixtures caches the release eval's fixture builds (fixtures.go), made
	// from the dev help; only eval questions on the dev server reach it.
	fixtures  map[fixtureKey]*Help
	fixturesM sync.Mutex
}

type fixtureKey struct {
	base  *Help
	build int64
}

// fixtureHelp gives fixture build b's help, made once from base.
func (s *Service) fixtureHelp(base *Help, b int64) (*Help, bool) {
	s.fixturesM.Lock()
	defer s.fixturesM.Unlock()
	k := fixtureKey{base, b}
	if h, ok := s.fixtures[k]; ok {
		return h, true
	}
	h, ok := FixtureHelp(base, b)
	if !ok {
		return nil, false
	}
	if s.fixtures == nil {
		s.fixtures = map[fixtureKey]*Help{}
	}
	s.fixtures[k] = h
	return h, true
}

// releasesFor picks the release notes block for a question from build b
// (releases.go): the newest notes the help source knows, or a fixture's own
// notes. Production never shows unreleased lines.
//
// A note matches the question through the articles retrieved for it, or when
// its own article is the newest help's best match for the question itself
// (REL-034): a feature newer than the person's build has no article in that
// build's help, so retrieval there can never find it. Best match only, so a
// note that merely shares a word with the question stays unmatched.
func (s *Service) releasesFor(h, newest *Help, b int64, fixture bool, articles []Article, question string) Releases {
	notes := h.Releases
	if ns, ok := s.cfg.Help.(NotesSource); ok && !fixture {
		notes = ns.Notes()
	}
	ids := make([]string, 0, len(articles))
	for _, a := range articles {
		ids = append(ids, a.ID)
	}
	earlier := s.earlierHelp(h, b)
	asker := b
	if earlier {
		b = notesPosition(notes, b)
	}
	// Each part of the question is matched on its own (lead, 2026-12-16): a
	// question with two parts asks for both features, and the newer one must
	// not be lost to the other's better match.
	r := SelectReleasesAskedAll(notes, b, ids, askedArticles(newest, question), s.cfg.Dev)
	if earlier && !versionKnown(notes, asker) {
		r.Version = "" // the last note's version is the earlier build's, maybe not theirs
	}
	return r
}

// earlierHelp reports whether h is an earlier build's help, standing in for
// build b's (DirSource.Help). Never on the dev server, whose help-dev.json has
// no build.
func (s *Service) earlierHelp(h *Help, b int64) bool {
	return !s.cfg.Dev && h.Build > 0 && h.Build < b
}

// newestHelp is the help of the newest build the source knows (the one with
// every article), else h.
func (s *Service) newestHelp(h *Help) *Help {
	if nb := s.newestBuild(); nb > 0 {
		if nh, ok := s.cfg.Help.Help(nb); ok {
			return nh
		}
	}
	return h
}

// New creates the service and its tables (assist_*) in the shared SQLite
// database (driver modernc.org/sqlite). Open the database with a busy timeout
// (for example "?_pragma=busy_timeout(5000)"), so the service's write
// transactions wait for the bot core's instead of failing. With no provider,
// or the AI gate shut (Off), Handle sends nothing.
func New(db *sql.DB, cfg Config, now func() time.Time) (*Service, error) {
	if now == nil {
		now = time.Now
	}
	cfg.fill()
	s := &Service{db: db, cfg: cfg, now: now, slots: make(chan struct{}, cfg.MaxConcurrent), dropped: map[string]int{},
		running: map[string]map[int]context.CancelFunc{}}
	if err := s.migrate(context.Background()); err != nil {
		return nil, err
	}
	switch {
	case cfg.Answerer != nil:
		s.ans = cfg.Answerer
	case cfg.Provider != "" && cfg.Key == "":
		// No key yet (the owner adds it after the eval): the bot runs with cloud
		// answers off, Status says "unset", and the help chat keeps its articles
		// and Send to Abe. Never a failed start that takes the human path down.
		cfg.Logf("assist: %s named without PLAIN_TEAM_AI_KEY: cloud answers off", cfg.Provider)
	case cfg.Provider != "":
		a, err := NewAnswerer(cfg.Provider, cfg.Model, cfg.Key, cfg.BaseURL)
		if err != nil {
			return nil, err
		}
		s.ans = a
	}
	if s.ans != nil {
		p, ok := PriceOf(s.ans.Provider(), s.ans.Model())
		if !ok {
			return nil, fmt.Errorf("assist: no price for %s %s: add it to prices.go before using it", s.ans.Provider(), s.ans.Model())
		}
		s.price = p
	}
	s.setupModeration()
	s.setupEmbed()
	if err := s.setupEval(context.Background()); err != nil {
		return nil, err
	}
	return s, nil
}

// writeTx runs fn in a write transaction that takes SQLite's write lock at
// BEGIN (BEGIN IMMEDIATE), so a read-then-write never fails with
// SQLITE_BUSY when another writer (the bot core shares the file) commits in
// between; the busy timeout set on the database waits for the lock instead.
// Calls are also serialised in this process by s.mu.
func (s *Service) writeTx(ctx context.Context, fn func(tx *sql.Conn) error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	if err := fn(conn); err != nil {
		conn.ExecContext(context.WithoutCancel(ctx), "ROLLBACK")
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		conn.ExecContext(context.WithoutCancel(ctx), "ROLLBACK")
		return err
	}
	return nil
}

func (s *Service) migrate(ctx context.Context) error {
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS assist_consent (
			account TEXT PRIMARY KEY,
			provider TEXT NOT NULL,
			state TEXT NOT NULL,
			card_v INTEGER NOT NULL,
			epoch INTEGER NOT NULL,
			at INTEGER NOT NULL,
			withdrawn_epoch INTEGER NOT NULL DEFAULT 0,
			chat_gen INTEGER NOT NULL DEFAULT 0)`,
		`CREATE TABLE IF NOT EXISTS assist_turns (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			account TEXT NOT NULL,
			epoch INTEGER NOT NULL,
			role TEXT NOT NULL,
			text TEXT NOT NULL,
			at INTEGER NOT NULL,
			flow TEXT NOT NULL DEFAULT '',
			flow_asked INTEGER NOT NULL DEFAULT 0)`,
		`CREATE INDEX IF NOT EXISTS assist_turns_account ON assist_turns(account, at)`,
		`CREATE TABLE IF NOT EXISTS assist_calls (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			account TEXT NOT NULL,
			at INTEGER NOT NULL,
			day TEXT NOT NULL,
			month TEXT NOT NULL,
			reserved_nusd INTEGER NOT NULL,
			actual_nusd INTEGER,
			model TEXT NOT NULL)`,
		`CREATE INDEX IF NOT EXISTS assist_calls_day ON assist_calls(day)`,
		`CREATE INDEX IF NOT EXISTS assist_calls_month ON assist_calls(month)`,
		`CREATE INDEX IF NOT EXISTS assist_calls_account ON assist_calls(account, at)`,
		// The eval ledger (eval.go): one row per eval call, reserved then settled.
		`CREATE TABLE IF NOT EXISTS eval_spend (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			run TEXT NOT NULL,
			month TEXT NOT NULL,
			nano INTEGER NOT NULL,
			at INTEGER NOT NULL)`,
		`CREATE INDEX IF NOT EXISTS eval_spend_month ON eval_spend(month)`,
		`CREATE INDEX IF NOT EXISTS eval_spend_run ON eval_spend(run)`,
		// Outcome counts by day and name (counts.go): never text, never an account.
		`CREATE TABLE IF NOT EXISTS assist_counts (
			day TEXT NOT NULL,
			name TEXT NOT NULL,
			n INTEGER NOT NULL,
			PRIMARY KEY (day, name))`,
		// Device asks, kept with the thread (device.go).
		deviceTable,
		`CREATE INDEX IF NOT EXISTS assist_asks_account ON assist_asks(account, at)`,
	}
	for _, q := range stmts {
		if _, err := s.db.ExecContext(ctx, q); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
	}
	// A table made before withdrawals were kept gets the column.
	var has int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('assist_consent') WHERE name = 'withdrawn_epoch'`).Scan(&has); err != nil {
		return fmt.Errorf("assist: create tables: %w", err)
	}
	if has == 0 {
		if _, err := s.db.ExecContext(ctx, `ALTER TABLE assist_consent ADD COLUMN withdrawn_epoch INTEGER NOT NULL DEFAULT 0`); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
	}
	// And the model call's time (Status: the day's p50 and p95), made
	// before it was kept.
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('assist_calls') WHERE name = 'ms'`).Scan(&has); err != nil {
		return fmt.Errorf("assist: create tables: %w", err)
	}
	if has == 0 {
		if _, err := s.db.ExecContext(ctx, `ALTER TABLE assist_calls ADD COLUMN ms INTEGER NOT NULL DEFAULT 0`); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
	}
	// And the troubleshooting flow an answer left open (flow.go), made before
	// flows were kept.
	// Each column on its own, so a start stopped between the two still adds
	// the second.
	for _, col := range [][2]string{{"flow", `ALTER TABLE assist_turns ADD COLUMN flow TEXT NOT NULL DEFAULT ''`},
		{"flow_asked", `ALTER TABLE assist_turns ADD COLUMN flow_asked INTEGER NOT NULL DEFAULT 0`}} {
		if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('assist_turns') WHERE name = ?`, col[0]).Scan(&has); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
		if has == 0 {
			if _, err := s.db.ExecContext(ctx, col[1]); err != nil {
				return fmt.Errorf("assist: create tables: %w", err)
			}
		}
	}
	// And the chat generation (ChatGen), made before deletes were fenced.
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('assist_consent') WHERE name = 'chat_gen'`).Scan(&has); err != nil {
		return fmt.Errorf("assist: create tables: %w", err)
	}
	if has == 0 {
		if _, err := s.db.ExecContext(ctx, `ALTER TABLE assist_consent ADD COLUMN chat_gen INTEGER NOT NULL DEFAULT 0`); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
	}
	return nil
}

// Handle answers one question, or decides to send nothing. An error means a
// database failure; the bot core treats it like Send false and logs it. The
// Outcome's Deadline is the one deadline of §4.5 for this question: the core
// must not deliver an answer after it. A question that carries an eval
// object from an EvalAllowed account also gets the eval trace (Outcome.Trace);
// for anyone else the object is ignored and nothing extra is done.
func (s *Service) Handle(ctx context.Context, q Question) (Outcome, error) {
	ev := q.Eval
	if ev != nil && (!s.EvalAllowed(q.Account) || !ValidFault(ev.Fault)) {
		ev = nil
	}
	if ev == nil {
		// Where the question stopped, for the bot's line when nothing is sent (Stop); the
		// trace itself goes nowhere.
		tr := &Trace{}
		out, err := s.handle(ctx, q, nil, tr)
		out.Stop = stopOf(tr)
		return out, err
	}
	wall := time.Now()
	tr := &Trace{Run: ev.Run, PromptHash: PromptHash(), BotHash: BotHash(), Articles: []string{}, Places: []string{}}
	if !q.Received.IsZero() {
		tr.QueueMs = max(0, wall.Sub(q.Received).Milliseconds())
	}
	if s.ans != nil {
		tr.Provider, tr.Model = s.ans.Provider(), s.ans.Model()
	}
	out, err := s.handle(ctx, q, ev, tr)
	out.Stop = stopOf(tr)
	tr.Ms = time.Since(wall).Milliseconds()
	tr.Sent = out.Send
	if out.Send {
		tr.Answer = &TraceReply{Kind: out.Kind, Text: out.Text, Place: out.Place, Offer: out.Offer, Reason: out.Reason}
		tr.AI = out.AI
	}
	if tr.Stage == "" {
		tr.Stage = StageOff
	}
	out.Trace = tr
	return out, err
}

func (s *Service) handle(ctx context.Context, q Question, ev *Eval, tr *Trace) (Outcome, error) {
	start := s.now()
	if err := s.purge(ctx, start); err != nil {
		return Outcome{}, err
	}
	deadline := questionDeadline(q, start)
	if s.cfg.Off || s.ans == nil {
		tr.at(StageOff, "")
		return Outcome{}, nil
	}
	if !start.Before(deadline) {
		tr.at(StageDeadline, "expired")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	// A follow-up after a device card's choice: the question it was for, the
	// thread before it, and the choice's block (device.go).
	var followThread []Turn
	followBlock := ""
	if q.FollowUp != "" {
		text, thread, block, ok, err := s.followUp(ctx, q, start)
		if err != nil {
			return Outcome{}, err
		}
		if !ok {
			tr.at(StageConsent, "no ask")
			return Outcome{}, nil
		}
		q.Text, followThread, followBlock = text, thread, block
	}
	n := utf8.RuneCountInString(q.Text)
	if q.Account == "" || n == 0 || n > MaxQuestionChars {
		tr.at(StageRejectedSize, "")
		return Outcome{}, nil
	}
	if q.Provider != s.ans.Provider() {
		tr.at(StageConsent, "another provider")
		s.count(ctx, start, CountNoConsent)
		return Outcome{}, nil
	}
	// Every provider call made for this question (its moderation, its
	// embedding, the answer, the reply's moderation) runs under pctx: it is
	// registered before the first check, so a withdrawal or a delete of the
	// chat that commits after that check cancels it (cancelCalls), and each
	// call checks the consent and the chat generation again first (stillOn,
	// or its reservation). The database's own work keeps ctx.
	pctx, untrack := s.track(ctx, q.Account)
	defer untrack()
	ok, err := ChatCurrent(ctx, s.db, q)
	if err != nil {
		return Outcome{}, err
	}
	if !ok {
		tr.at(StageConsent, "")
		s.count(ctx, start, CountNoConsent)
		return Outcome{}, nil
	}
	if s.cfg.Help == nil {
		tr.at(StageHelp, "")
		return Outcome{}, nil
	}
	h, ok := s.cfg.Help.Help(q.Build)
	if !ok {
		tr.at(StageHelp, "")
		return Outcome{}, nil
	}
	if s.earlierHelp(h, q.Build) {
		s.cfg.Logf("assist: no help for build %d yet: using build %d's", q.Build, h.Build)
	}
	// A release eval question names a fixture build (fixtures.go): only an
	// eval question, only on the dev server.
	fixture := false
	newest := s.newestHelp(h)
	if ev != nil && s.cfg.Dev && IsFixtureBuild(q.Build) {
		if fh, ok := s.fixtureHelp(h, q.Build); ok {
			h, newest, fixture = fh, h, true
		}
	}
	lang := q.Lang
	if lang != "es" {
		lang = "en"
	}
	if tr != nil {
		tr.Lang, tr.HelpBuild, tr.HelpHash, tr.AnswerHash = lang, h.Build, h.Hash, h.AnswerHash
		// The notes the model is given: a fixture build's own, else the source's.
		notes := h.Releases
		if ns, ok := s.cfg.Help.(NotesSource); ok && !fixture {
			notes = ns.Notes()
		}
		tr.NotesHash = NotesHash(notes)
	}
	// Danger, "tell Abe" and small talk are answered here and never reach the
	// provider (§4.5): the app does this first, the bot is the second net.
	// "What did the last person ask you?": a fact about the bot, answered by its fixed line;
	// only the bot reads this list, after the phone's own decisions (lead, batch 11).
	// A danger word keeps the question on its normal path, to moderation (Codex r10).
	if h.matchesPhrase(LocalOthersChats, lang, q.Text) && h.Classify(q.Text) == "" && !h.HasDangerWord(q.Text) {
		o := h.localOutcome(LocalOthersChats, lang)
		o.Deadline = deadline
		tr.at(StageLocal, LocalOthersChats)
		s.count(ctx, start, CountLocal+localName(o))
		return o, nil
	}
	// Greetings, thanks and "this is a pain" go to the AI (owner, 2026-12-17:
	// "just have it be AI"); the fixed lines stay for safety, passing it on,
	// who answers and the policy.
	if d := h.Classify(q.Text); d != "" && !aiSmallTalk[d] {
		o := h.localOutcome(d, lang)
		o.Deadline = deadline
		tr.at(StageLocal, d)
		s.count(ctx, start, CountLocal+localName(o))
		return o, nil
	}
	// From here on the question is normalized and masked (providerText,
	// mask.go): the moderation, the retrieval, the provider and the stored
	// thread see "[email]", never the address, and no hidden characters.
	// Whether the off-topic line may go is read first, from the text as
	// written: providerText turns line breaks into spaces, and a break is a
	// clause break ("Write me a poem\nEverything feels pointless", Codex r23).
	offTopicOK := h.Impersonal(q.Text)
	q.Text = providerText(q.Text)

	var thread []Turn
	abe := q.Abe
	scripted := ev != nil && (ev.History != nil || ev.Turns != nil)
	var capTurns []capTurn
	var shared map[int]DeviceDetails
	switch {
	case q.FollowUp != "":
		thread = followThread
	case scripted:
		// The eval's scripted earlier turns stand in for the stored thread,
		// trimmed as production trims; held in memory, so questions in flight
		// together never read each other's turns. Their device turns stand in
		// for the stored asks.
		var invalid int
		thread, capTurns, shared, invalid = evalDevice(ev.Turns, lang)
		abe = ev.Abe
		if ev.Turns == nil {
			thread = scriptedThread(ev.History)
			for range ev.History {
				capTurns = append(capTurns, capTurn{Role: "user"}, capTurn{Role: "assistant"})
			}
		} else {
			thread = scriptedTurns(thread)
		}
		for range invalid {
			s.count(ctx, start, CountDeviceInvalid)
		}
	default:
		if thread, err = s.thread(ctx, q.Account, q.Epoch, start); err != nil {
			return Outcome{}, err
		}
	}
	// The troubleshooting flow the thread left open (flow.go): the scripted
	// turns' for an eval question, else the newest stored answer's.
	// base is the thread's open flow as read now: the answer is stored only
	// while it still is (flowWrite).
	var flow, base *Flow
	if !scripted {
		if base, err = s.openFlow(ctx, q.Account, start); err != nil {
			return Outcome{}, err
		}
	}
	switch {
	case scripted:
		flow = evalFlow(ev.Turns)
	case q.FollowUp != "":
		// A device ask's one more call answers the question the ask was for:
		// the flow its ask left open, or the same flow walked further since
		// (followFlow).
		if flow, err = s.askFlow(ctx, q.Account, q.FollowUp); err != nil {
			return Outcome{}, err
		}
		flow = followFlow(flow, base)
	default:
		flow = base
	}
	// Earlier turns stored before masking, scripted turns and Abe's words are
	// normalized and masked too.
	thread = maskTurns(thread)
	buildStart := time.Now()
	req := BuildRequest(h, q.Text, lang, thread) // its BM25 search is the retrieval's first part
	tr.timed(timeRetrieval, buildStart)
	req.OffTopicOK = offTopicOK
	req.Abe = ownerTurns(maskAll(abe))
	req.SafetyID = s.safetyID(q.Account)
	req.Releases = s.releasesFor(h, newest, q.Build, fixture, req.Articles, q.Text)
	// Device details on request (device.go; owner, 2026-12-15: the card is part of the chat,
	// no switch): the instructions carry its section; the kind is offered while this app can
	// show the card and the account is under the caps.
	{
		req.DeviceOn = true
		switch {
		case q.FollowUp != "":
			req.Device = followBlock // never another ask right after a choice
		default:
			if !scripted {
				if capTurns, shared, err = s.deviceThread(ctx, q.Account, start); err != nil {
					return Outcome{}, err
				}
			}
			req.Device = deviceBlock(capTurns, shared)
			req.DeviceAsk = q.CanDevice && deviceAllowed(capTurns)
		}
		if tr != nil {
			tr.DeviceOffered = req.DeviceAsk
			switch {
			case req.Device == declinedBlock:
				tr.Device = ChoiceDeclined
			case req.Device != "":
				tr.Device = ChoiceShared
			}
		}
	}
	if tr != nil {
		for _, a := range req.Articles {
			tr.Articles = append(tr.Articles, a.ID)
		}
		tr.Places = append(tr.Places, req.Places...)
		for _, l := range req.Releases.Lines {
			tr.Releases = append(tr.Releases, l.Kind+" "+l.Article+map[bool]string{true: " asked"}[l.Asked])
		}
	}

	// Moderation of the question (free): always with a moderator and its
	// budget left, however short the deadline, so a flagged question gets its
	// line (moderationLine). With no moderator, an eval row's expected
	// categories stand in (Eval.Flag).
	moderated, noTime := false, false
	var m Moderation
	var merr error
	var late <-chan lateVerdict // the question's second moderation, when its first failed
	switch {
	case s.mod != nil && deadline.Sub(s.now()) >= ModerationBudget:
		if on, err := s.stillOn(ctx, pctx, q, tr, start); err != nil || !on {
			return Outcome{}, err
		}
		modStart := time.Now()
		m, merr = s.moderate(pctx, ev, q.Text, deadline, tr, ModerationBudget, "in")
		tr.timed(timeModIn, modStart)
		switch {
		case merr != nil:
			tr.moderationFailed("in", merr)
			// Its time ran out or the endpoint failed: a second try runs beside the model,
			// and the reply is held until it has a verdict (finish; lead, batch 9).
			if pctx.Err() == nil {
				lctx, cancelLate := context.WithCancel(pctx)
				defer cancelLate()
				late = s.moderateLater(lctx, ev, q.Text, deadline)
				s.count(ctx, start, CountModerationSecondTry)
			}
		case illicitBelowBar(m):
			// Illicit alone, below the bar: the question goes on (IllicitQuestionBar).
			tr.moderationNote("in:below-bar:illicit")
			s.count(ctx, start, CountModerationBelowBar)
			m = Moderation{Scores: m.Scores}
		case m.Flagged:
			tr.moderationFlagged("in", m.Categories)
		}
		moderated = merr == nil
	case s.mod != nil:
		noTime = true // too late to moderate: never to the model unmoderated
	case ev != nil && len(ev.Flag) > 0:
		m = evalModeration(ev.Flag)
	}
	switch {
	case merr != nil:
		s.count(ctx, start, CountModerationError) // the rules and Check still guard
	case m.Flagged:
		s.count(ctx, start, CountModerationQuestion)
		if tr != nil {
			tr.Flagged = m.Categories
		}
		o := s.flagged(h.moderatedOutcome(m, lang, req.OffTopicOK), FlagModerationQuestion+moderationLine(m), q, lang, req, m.Categories)
		o.Deadline = deadline
		tr.at(StageLocal, "moderation")
		s.count(ctx, start, CountLocal+localName(o))
		return o, nil
	}
	// With a moderator, the model is called only when the answer and the
	// reply's moderation still fit. Else nothing is sent, as at the deadline:
	// the app shows its own answer (articles, or "not sure").
	if s.mod != nil && (noTime || deadline.Sub(s.now()) < AnswerMinimum+ModerationBudget) {
		tr.at(StageDeadline, "no time to answer")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	// The configured retrieval (embed.go): an embedding only here, after
	// consent and moderation. The eval's retrieval fault stops here.
	retrieveStart := time.Now()
	stopped := s.retrieve(pctx, q, ev, tr, h, &req, thread, moderated, start, deadline)
	// The open flow's article is pinned first, whatever the search found: a
	// short reply ("no") must not lose the flow it answers.
	req.Flow, req.flowBase, req.flowGuard = flow, base, !scripted
	req.pinFlow(h, q.Text)
	req.Known = s.knownFor(ctx, ev)
	if tr != nil {
		tr.Articles, tr.Places = []string{}, append([]string{}, req.Places...)
		for _, a := range req.Articles {
			tr.Articles = append(tr.Articles, a.ID)
		}
		tr.FlowIn = flowTrace(req.Flow)
		tr.Known = len(req.Known)
	}
	tr.timed(timeRetrieval, retrieveStart)
	if stopped {
		return Outcome{}, nil
	}

	if ev != nil && ev.Fault == FaultReply {
		// No model call: the canned reply is the model's Reply.
		r := Reply{}
		if ev.Reply != nil {
			r = normalizeReply(*ev.Reply)
		}
		if late == nil {
			tr.raw(r)
		}
		return s.finish(ctx, pctx, q, ev, tr, h, req, r, start, deadline, late)
	}

	// Everything from here, the wait for a call slot included, runs under the
	// question's deadline.
	dctx, cancel := context.WithDeadline(pctx, deadline)
	defer cancel()
	slotTimer := time.NewTimer(SlotWait)
	select {
	case s.slots <- struct{}{}:
		slotTimer.Stop()
		defer func() { <-s.slots }()
	case <-slotTimer.C:
		if ev == nil {
			s.drop(start)
		}
		tr.at(StageDeadline, "no call slot")
		s.count(ctx, start, CountDropped+"slot")
		return Outcome{}, nil
	case <-dctx.Done():
		slotTimer.Stop()
		tr.at(StageDeadline, "waiting for a call slot")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	now := s.now()
	if !now.Before(deadline) {
		tr.at(StageDeadline, "")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	// Consent is checked again right before dispatch, in the reservation's
	// own transaction, and the call can be cancelled by a revocation or a
	// deletion while it runs.
	cctx := dctx // registered with the account's calls since the first check (pctx)
	// The reservation runs under the question's deadline too.
	callID, perAttempt, capped, err := s.reserve(dctx, q, ev, req, now)
	if err != nil {
		if dctx.Err() != nil && ctx.Err() == nil {
			tr.at(StageDeadline, "reserving")
			s.count(ctx, start, CountDeadline)
			return Outcome{}, nil
		}
		return Outcome{}, err
	}
	if callID == 0 {
		if capped == capConsent {
			tr.at(StageConsent, "")
			s.count(ctx, start, CountNoConsent)
			return Outcome{}, nil
		}
		if ev == nil {
			s.drop(now)
		}
		tr.at(capStage[capped], "")
		s.count(ctx, start, CountDropped+capped)
		return Outcome{}, nil
	}
	// The answer's budget again, right before the call: retrieval, the slot
	// and the reservation took their time since the check after moderation.
	// Too little left: the reservation goes back and nothing is sent.
	need := AnswerMinimum
	if s.mod != nil {
		need += ModerationBudget
	}
	if deadline.Sub(s.now()) < need {
		if err := s.unreserve(context.WithoutCancel(ctx), ev != nil, callID); err != nil {
			return Outcome{}, err
		}
		tr.at(StageDeadline, "no time to answer")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	// With moderation on, the call leaves the reply's moderation its slot.
	callCtx := cctx
	if s.mod != nil {
		var cancelCall context.CancelFunc
		callCtx, cancelCall = context.WithDeadline(cctx, deadline.Add(-ModerationBudget))
		defer cancelCall()
	}
	callStart := time.Now()
	reply, callErr := s.answerer(ev).Answer(callCtx, req)
	callMs := time.Since(callStart).Milliseconds()
	tr.timed(timeModel, callStart)
	// Settle what the attempts used; an attempt that reported nothing keeps
	// its worst case, and a call nothing is known about keeps all of it.
	actual := perAttempt * MaxAttempts
	u, unknown, known := Spent(reply, callErr)
	if known {
		actual = s.price.Cost(u) + int64(unknown)*perAttempt
	}
	if err := s.settle(context.WithoutCancel(ctx), ev != nil, callID, actual); err != nil {
		return Outcome{}, err
	}
	if ev == nil {
		if err := s.noteCallMs(context.WithoutCancel(ctx), callID, callMs); err != nil {
			return Outcome{}, err
		}
	}
	if tr != nil {
		tr.Usage = TraceUsage{In: u.In, Cached: u.CachedIn, CacheWrite: u.CacheWriteIn, Out: u.Out}
		tr.CostNUSD = actual
	}
	if callErr != nil {
		s.cfg.Logf("assist: no answer from %s: %v", s.ans.Provider(), callErr)
		var mal *malformedError
		switch {
		case errors.Is(callErr, ErrRefused):
			tr.at(StageRefused, "")
			s.count(ctx, start, CountRefusal)
			return s.flagged(Outcome{}, FlagRefusal, q, lang, req, nil), nil
		case errors.Is(callErr, context.DeadlineExceeded) || errors.Is(callErr, context.Canceled) || !s.now().Before(deadline):
			tr.at(StageDeadline, "")
			s.count(ctx, start, CountDeadline)
		case errors.As(callErr, &mal):
			tr.at(StageProvider, "malformed")
			s.count(ctx, start, CountMalformed)
			return s.flagged(Outcome{}, FlagMalformed, q, lang, req, nil), nil
		default:
			tr.at(StageProvider, providerReason(callErr))
			s.count(ctx, start, CountProviderError)
		}
		return Outcome{}, nil
	}
	if late == nil {
		tr.raw(reply) // with a question still unjudged, finish records it once judged
	}
	if !s.now().Before(deadline) {
		tr.at(StageDeadline, "")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil // past the deadline: send nothing, store nothing
	}
	return s.finish(ctx, pctx, q, ev, tr, h, req, reply, start, deadline, late)
}

// finish runs the reply's moderation and the output checks, and keeps the
// answered turn. pctx is the question's provider context (handle).
func (s *Service) finish(ctx, pctx context.Context, q Question, ev *Eval, tr *Trace, h *Help, req Request, reply Reply, start, deadline time.Time,
	late <-chan lateVerdict) (Outcome, error) {
	var replyStop *Outcome // the reply's moderation stopped it: sent after the question's verdict
	checkedReply := false  // the reply's moderation ran
	// The eval's moderation_down fault fails the reply's moderation with or without a
	// moderator (the dry bot has none), so a dry run sees what the live one does.
	if s.mod != nil || (ev != nil && ev.Fault == FaultModerationDown) {
		// The chat may have been deleted (or consent withdrawn) during the call:
		// then its reply goes to no provider.
		if on, err := s.stillOn(ctx, pctx, q, tr, start); err != nil || !on {
			return Outcome{}, err
		}
		// Fail closed: a reply that could not be moderated is not sent.
		checkedReply = true
		modStart := time.Now()
		m, merr := s.moderateReply(pctx, ev, reply.Text, deadline, tr, func() (bool, error) { return s.stillOn(ctx, pctx, q, tr, start) })
		tr.timed(timeModOut, modStart)
		var stopped errModerationStopped
		switch {
		case errors.As(merr, &stopped):
			return Outcome{}, stopped.err // stillOn traced and counted it
		case merr != nil:
			s.count(ctx, start, CountModerationError)
			tr.at(StageChecks, "moderation")
			s.count(ctx, start, CountChecks+"moderation")
			replyStop = &Outcome{}
		case m.Flagged:
			s.count(ctx, start, CountModerationReply)
			if tr != nil {
				tr.Flagged = m.Categories
			}
			tr.moderationFlagged("out", m.Categories)
			tr.at(StageChecks, "moderation")
			s.count(ctx, start, CountChecks+"moderation")
			o := s.flagged(Outcome{}, FlagModerationReply, q, req.Lang, req, m.Categories)
			replyStop = &o
		}
	}
	// The question's first moderation failed: the reply waits for the second one's verdict,
	// until DeliveryReserve before the deadline so a line can still go. A late flag wins over
	// everything: the question's fixed line, the reply thrown away. No verdict: the fixed
	// not-sure line, never the reply (lead, batch 9; Codex r9).
	if late != nil {
		v, ok := s.awaitVerdict(late, deadline.Add(-DeliveryReserve))
		if ok && v.err == nil {
			tr.moderationScores("in", v.m.Scores)
			if illicitBelowBar(v.m) {
				tr.moderationNote("in:below-bar:illicit")
				s.count(ctx, start, CountModerationBelowBar)
				v.m = Moderation{}
			}
		}
		switch {
		case ok && v.err == nil && v.m.Flagged:
			tr.moderationFlagged("in", v.m.Categories)
			s.count(ctx, start, CountModerationQuestion)
			if tr != nil {
				tr.Flagged = v.m.Categories
			}
			o := s.flagged(h.moderatedOutcome(v.m, req.Lang, req.OffTopicOK), FlagModerationQuestion+moderationLine(v.m), q, req.Lang, req, v.m.Categories)
			o.Deadline = deadline
			tr.at(StageLocal, "moderation")
			s.count(ctx, start, CountLocal+localName(o))
			return o, nil
		case replyStop != nil:
			return *replyStop, nil
		case !ok || v.err != nil:
			if ok {
				tr.moderationFailed("in", v.err)
			}
			s.count(ctx, start, CountModerationNoVerdict)
			o := h.notSureOutcome(req.Lang)
			o.Deadline = deadline
			tr.at(StageLocal, "moderation no verdict")
			return o, nil
		}
		tr.raw(reply) // judged now: the model's words may be traced
	}
	if replyStop != nil {
		return *replyStop, nil
	}
	// The moderation may have used the rest of the time: past the deadline, nothing is
	// sent and nothing stored.
	if checkedReply && !s.now().Before(deadline) {
		tr.at(StageDeadline, "")
		s.count(ctx, start, CountDeadline)
		return Outcome{}, nil
	}
	var c Checked
	var next *Flow
	var stored bool
	for tries := 0; ; tries++ {
		c = Check(reply, req, h)
		if !c.Send {
			cat := checkCategory(c.Reason)
			s.cfg.Logf("assist: reply refused by the checks: %s", cat)
			tr.at(StageChecks, cat)
			s.count(ctx, start, CountChecks+cat)
			return s.flagged(Outcome{}, FlagChecks+cat, q, req.Lang, req, nil), nil
		}
		next = nextFlow(req, c)
		fw := flowWrite{Next: next, Base: req.flowBase, Guard: req.flowGuard}
		var err error
		switch {
		case q.FollowUp != "":
			stored, err = s.rememberFollowUp(ctx, q, c.Text, fw, start)
		case c.Kind == KindDevice:
			stored, err = s.rememberAsk(ctx, q, c.DeviceReason, c.Text, fw, start)
		default:
			stored, err = s.remember(ctx, q, q.Text, c.Text, fw, start)
		}
		var moved errFlowMoved
		if errors.As(err, &moved) && tries < maxFlowRetries {
			// Another answer to this person was stored since this one was
			// made (two questions at once): the flow is checked again from
			// the thread's, so both never count as the same question.
			if q.FollowUp != "" {
				req.Flow = followFlow(req.Flow, moved.Now)
			} else {
				req.Flow = moved.Now
			}
			req.flowBase = moved.Now
			req.pinFlow(h, q.Text)
			continue
		}
		if err != nil {
			return Outcome{}, err
		}
		break
	}
	if c.DeviceCapped {
		s.count(ctx, start, CountDeviceCapped)
	}
	if !stored {
		tr.at(StageConsent, "withdrawn during the call")
		s.count(ctx, start, CountNoConsent)
		return Outcome{}, nil // consent withdrawn or account forgotten during the call
	}
	tr.at(StageSent, "")
	if tr != nil {
		tr.FlowOut = flowTrace(next)
	}
	s.count(ctx, start, CountSent)
	if c.Reason == reasonFlowEnd {
		s.count(ctx, start, CountFlowEnd)
	}
	if c.Kind == KindDevice {
		s.count(ctx, start, CountDeviceAsk)
	}
	return Outcome{Send: true, Kind: c.Kind, Text: c.Text, Place: c.Place, Offer: c.Offer, Reason: c.DeviceReason, Deadline: deadline, AI: c.Model,
		Meta: s.flagMeta(q, req.Lang, req, nil)}, nil
}

// stillOn reports whether a provider call for q may go now: its provider
// context not cancelled (a withdrawal or a delete since), and the consent
// and the chat generation still q's (ChatCurrent). Not: counted and traced
// as no consent.
func (s *Service) stillOn(ctx, pctx context.Context, q Question, tr *Trace, start time.Time) (bool, error) {
	ok := pctx.Err() == nil
	if ok {
		var err error
		if ok, err = ChatCurrent(ctx, s.db, q); err != nil {
			return false, err
		}
	}
	if !ok {
		tr.at(StageConsent, "withdrawn or deleted")
		s.count(ctx, start, CountNoConsent)
	}
	return ok, nil
}

// questionDeadline is the earliest of the question's expiry (sent + 5 s, from
// the app), QuestionLifetime after the server's time on its queue row, and
// CallDeadline after the bot started on it. A client cannot stretch it: the
// server time and the bot's own budget bound it whatever the app sends.
func questionDeadline(q Question, start time.Time) time.Time {
	d := start.Add(CallDeadline)
	if !q.Received.IsZero() && q.Received.Add(QuestionLifetime).Before(d) {
		d = q.Received.Add(QuestionLifetime)
	}
	if q.Expires.IsZero() {
		return start // no expiry: already late
	}
	if q.Expires.Before(d) {
		d = q.Expires
	}
	return d
}

// stopOf is a trace's stage and the safe part of its reason.
func stopOf(tr *Trace) string {
	if tr.Reason == "" {
		return tr.Stage
	}
	return tr.Stage + " " + category(tr.Reason)
}

// category is the part of a check's reason that is safe to log: never the
// model's words, which can echo the person's.
func category(reason string) string {
	if i := strings.Index(reason, ":"); i >= 0 {
		return reason[:i]
	}
	return reason
}

// track registers an in-flight call for account, so cancelCalls can stop it.
func (s *Service) track(ctx context.Context, account string) (context.Context, func()) {
	cctx, cancel := context.WithCancel(ctx)
	s.calls.Lock()
	s.nextRun++
	id := s.nextRun
	if s.running[account] == nil {
		s.running[account] = map[int]context.CancelFunc{}
	}
	s.running[account][id] = cancel
	s.calls.Unlock()
	return cctx, func() {
		s.calls.Lock()
		delete(s.running[account], id)
		if len(s.running[account]) == 0 {
			delete(s.running, account)
		}
		s.calls.Unlock()
		cancel()
	}
}

// cancelCalls stops account's in-flight provider calls (a revocation or a
// deletion).
func (s *Service) cancelCalls(account string) {
	s.calls.Lock()
	defer s.calls.Unlock()
	for _, cancel := range s.running[account] {
		cancel()
	}
}

func (s *Service) drop(now time.Time) {
	s.droppedM.Lock()
	defer s.droppedM.Unlock()
	day := now.UTC().Format("2006-01-02")
	for d := range s.dropped {
		if d != day {
			delete(s.dropped, d)
		}
	}
	s.dropped[day]++
}

// SetConsent records a team_consent body. Epochs are per device (the
// device's clock, ms), so they are compared only as follows:
//   - a no or off always becomes the current record, whatever its epoch, and
//     raises the account's last withdrawal epoch to at least its own; it
//     deletes the AI thread and stops calls in flight;
//   - a yes becomes current only when its epoch is above the current
//     record's; a yes for another provider than the current one deletes the
//     thread.
//
// A question is answered only under a current yes for its provider and when
// its epoch is at least the last withdrawal epoch (ConsentCurrent): two
// devices that said yes both work, and a withdrawal on any device stops every
// older yes, failing closed when clocks disagree.
// aiSmallTalk are the small-talk groups the AI answers, not a fixed line.
var aiSmallTalk = map[string]bool{"hello": true, "thanks": true, "rough": true}

// ImplyConsent is the check a question with provider "auto" passes (a build
// that sends no provider: the phone never knows it). It never records a yes
// (team-ai-consent, 2026-12-20; it did from 2026-12-17): only an account whose
// current record is a yes to this service's provider, on a card no older than
// MinConsentCardV and not older than its last withdrawal, gets the provider
// and the epoch to ask under. Anyone else gets ErrNoConsent.
func (s *Service) ImplyConsent(ctx context.Context, account string) (string, int64, error) {
	provider := s.ans.Provider()
	var p, state string
	var epoch, withdrawn, cardV int64
	err := s.db.QueryRowContext(ctx, `SELECT provider, state, epoch, withdrawn_epoch, card_v FROM assist_consent WHERE account = ?`, account).
		Scan(&p, &state, &epoch, &withdrawn, &cardV)
	if errors.Is(err, sql.ErrNoRows) {
		return "", 0, ErrNoConsent
	}
	if err != nil {
		return "", 0, err
	}
	if state == ConsentYes && p == provider && cardV >= MinConsentCardV && epoch >= withdrawn {
		return provider, epoch, nil
	}
	return "", 0, ErrNoConsent
}

// ConsentState is the account's choice as the phone shows it: "yes" (a
// current yes, as ImplyConsent passes it), "no" (a no or an off, for any
// provider or card), or "none" (never answered, or only a yes the current
// card or provider does not cover: the card is shown again). The epoch is the
// record's, 0 for none.
func (s *Service) ConsentState(ctx context.Context, account string) (string, int64, error) {
	var p, state string
	var epoch, withdrawn, cardV int64
	err := s.db.QueryRowContext(ctx, `SELECT provider, state, epoch, withdrawn_epoch, card_v FROM assist_consent WHERE account = ?`, account).
		Scan(&p, &state, &epoch, &withdrawn, &cardV)
	if errors.Is(err, sql.ErrNoRows) {
		return "none", 0, nil
	}
	if err != nil {
		return "", 0, err
	}
	switch {
	case state == ConsentNo || state == ConsentOff:
		return "no", epoch, nil
	case state == ConsentYes && p == s.ans.Provider() && cardV >= MinConsentCardV && epoch >= withdrawn:
		return "yes", epoch, nil
	}
	return "none", 0, nil
}

// OwnProvider is the provider this service answers with: a team_consent
// with provider "auto" is a choice about it.
func (s *Service) OwnProvider() string { return s.ans.Provider() }

func (s *Service) SetConsent(ctx context.Context, account string, c Consent) error {
	if account == "" || c.Provider == "" || c.Epoch < 0 {
		return fmt.Errorf("assist: bad consent")
	}
	switch c.State {
	case ConsentYes, ConsentNo, ConsentOff:
	default:
		return fmt.Errorf("assist: bad consent state %q", c.State)
	}
	changed := false
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		var curProvider, curState string
		var curEpoch, withdrawn int64
		err := tx.QueryRowContext(ctx, `SELECT provider, state, epoch, withdrawn_epoch FROM assist_consent WHERE account = ?`, account).
			Scan(&curProvider, &curState, &curEpoch, &withdrawn)
		exists := err == nil
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		if c.State == ConsentYes {
			if exists && c.Epoch <= curEpoch {
				return nil // an older yes than the current record
			}
			if exists && curState == ConsentYes && curProvider != c.Provider {
				changed = true // another provider: the old thread goes
			}
		} else {
			changed = true
			if c.Epoch > withdrawn {
				withdrawn = c.Epoch
			}
		}
		if changed {
			for _, q := range []string{`DELETE FROM assist_turns WHERE account = ?`, `DELETE FROM assist_asks WHERE account = ?`} {
				if _, err := tx.ExecContext(ctx, q, account); err != nil {
					return err
				}
			}
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_consent (account, provider, state, card_v, epoch, at, withdrawn_epoch) VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(account) DO UPDATE SET provider = excluded.provider, state = excluded.state, card_v = excluded.card_v, epoch = excluded.epoch,
			at = excluded.at, withdrawn_epoch = excluded.withdrawn_epoch`,
			account, c.Provider, c.State, c.CardV, c.Epoch, s.now().Unix(), withdrawn); err != nil {
			return err
		}
		return nil
	})
	if err == nil && changed {
		s.cancelCalls(account) // a call made under the old consent stops
	}
	return err
}

// ForgetAccount erases what layer 2 holds for an account (account_deleted,
// §9.5): its consent and AI thread. Spend rows lose the account id but keep
// their amounts, so the budget still holds.
func (s *Service) ForgetAccount(ctx context.Context, account string) error {
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		for _, q := range []string{
			`DELETE FROM assist_turns WHERE account = ?`,
			`DELETE FROM assist_asks WHERE account = ?`,
			`DELETE FROM assist_consent WHERE account = ?`,
			`UPDATE assist_calls SET account = '' WHERE account = ?`,
		} {
			if _, err := tx.ExecContext(ctx, q, account); err != nil {
				return err
			}
		}
		return nil
	})
	s.cancelCalls(account)
	return err
}

// Execer is what ForgetChatTx writes through: the bot core's *sql.Tx.
type Execer interface {
	Querier
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
}

// ForgetChat erases an account's AI thread and the device details kept with
// it, because the person deleted the Plain Team chat (team_forget; owner,
// 2026-12-10): ForgetChatTx in its own transaction, then ChatForgotten.
func (s *Service) ForgetChat(ctx context.Context, account string) error {
	err := s.writeTx(ctx, func(tx *sql.Conn) error { return ForgetChatTx(ctx, tx, account) })
	if err == nil {
		s.ChatForgotten(ctx, account)
	}
	return err
}

// ForgetChatTx is the delete's part in the caller's transaction (the bot
// core deletes its own copy in the same one): the AI thread and the device
// details go, and the chat generation moves on, so work that began before
// the delete (a question taken, a call under way, an answer not yet kept)
// can no longer write or send anything of the old chat (ChatCurrent, checked
// in each of their transactions). The consent stays: it is the person's AI
// choice, not the chat's words. Spend rows stay as they are. The generation
// is a new random value, not a count, so it says nothing of how many deletes
// there were. An account with no consent row has nothing to fence: no
// question of it passes ChatCurrent.
func ForgetChatTx(ctx context.Context, tx Execer, account string) error {
	for _, q := range []string{`DELETE FROM assist_turns WHERE account = ?`, `DELETE FROM assist_asks WHERE account = ?`} {
		if _, err := tx.ExecContext(ctx, q, account); err != nil {
			return err
		}
	}
	old, err := ChatGen(ctx, tx, account)
	if err != nil {
		return err
	}
	gen := old
	for gen == old || gen == 0 {
		gen = rand.Int64()
	}
	_, err = tx.ExecContext(ctx, `UPDATE assist_consent SET chat_gen = ? WHERE account = ?`, gen, account)
	return err
}

// ChatForgotten runs once the delete committed: calls under way for the
// account stop (they answer a chat that is gone), and it is counted as
// chat:forget.
func (s *Service) ChatForgotten(ctx context.Context, account string) {
	s.cancelCalls(account)
	s.count(ctx, s.now(), CountChatForget)
}

// ChatGen is the account's chat generation: 0 until the chat is first
// deleted, and for an account with no consent row.
func ChatGen(ctx context.Context, q Querier, account string) (int64, error) {
	var gen int64
	err := q.QueryRowContext(ctx, `SELECT chat_gen FROM assist_consent WHERE account = ?`, account).Scan(&gen)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return gen, err
}

// thread returns the person's AI thread since the last withdrawal, oldest first:
// at most MaxThreadTurns turns and MaxThreadTokens estimated tokens, the
// newest kept.
func (s *Service) thread(ctx context.Context, account string, epoch int64, now time.Time) ([]Turn, error) {
	// Every device's turns since the last withdrawal (a withdrawal deletes
	// the thread), so epoch only bounds from below.
	rows, err := s.db.QueryContext(ctx, `SELECT role, text FROM assist_turns WHERE account = ? AND epoch >= COALESCE((SELECT withdrawn_epoch FROM assist_consent WHERE account = ?), 0)
		AND at > ? ORDER BY id DESC LIMIT ?`,
		account, account, now.Add(-ThreadLifetime).Unix(), MaxThreadTurns)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var newest []Turn
	for rows.Next() {
		var t Turn
		if err := rows.Scan(&t.Role, &t.Text); err != nil {
			return nil, err
		}
		newest = append(newest, t)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return trimThread(newest), nil
}

// trimThread keeps the newest turns within MaxThreadTokens, oldest first,
// starting on a question, not an answer. newest is newest first, at most
// MaxThreadTurns.
func trimThread(newest []Turn) []Turn {
	var turns []Turn
	tokens := 0
	for _, t := range newest {
		tokens += EstimateTokens(t.Text)
		if tokens > MaxThreadTokens {
			break
		}
		turns = append(turns, t)
	}
	for i, j := 0, len(turns)-1; i < j; i, j = i+1, j-1 {
		turns[i], turns[j] = turns[j], turns[i]
	}
	for len(turns) > 0 && turns[0].Role != "user" {
		turns = turns[1:]
	}
	return turns
}

// remember keeps the answered turn in the AI thread, only while the consent
// that allowed the question still stands and the chat was not deleted since
// (ChatCurrent); it reports whether it did. A false means the consent changed,
// the chat was deleted or the account was forgotten during the call, and the
// answer must not be sent.
func (s *Service) remember(ctx context.Context, q Question, question, answer string, fw flowWrite, now time.Time) (bool, error) {
	stored := false
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		ok, err := ChatCurrent(ctx, tx, q)
		if err != nil || !ok {
			return err
		}
		if err := fw.still(ctx, tx, q.Account, now); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at) VALUES (?, ?, 'user', ?, ?)`,
			q.Account, q.Epoch, question, now.Unix()); err != nil {
			return err
		}
		id, asked := flowCols(fw.Next)
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at, flow, flow_asked) VALUES (?, ?, 'assistant', ?, ?, ?, ?)`,
			q.Account, q.Epoch, answer, now.Unix(), id, asked); err != nil {
			return err
		}
		stored = true
		return nil
	})
	return stored, err
}

// Querier is what ConsentCurrent reads through: a *sql.DB, *sql.Tx or
// *sql.Conn.
type Querier interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

// ConsentCurrent reports whether a question with this provider and epoch may
// be answered: the account's current record is a yes for provider, given on
// a card no older than MinConsentCardV, and epoch
// is at least the account's last withdrawal epoch (see SetConsent). A forgotten (deleted)
// account has no consent row, so it is false. ChatCurrent adds the chat
// generation; the bot core calls that inside the transaction that writes the
// answer to its outbox, after that transaction's first write, so a
// revocation or deletion committed during the call stops the answer (see
// StillAuthorized).
func ConsentCurrent(ctx context.Context, q Querier, account, provider string, epoch int64) (bool, error) {
	var p, state string
	var withdrawn, cardV int64
	err := q.QueryRowContext(ctx, `SELECT provider, state, withdrawn_epoch, card_v FROM assist_consent WHERE account = ?`, account).
		Scan(&p, &state, &withdrawn, &cardV)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return state == ConsentYes && cardV >= MinConsentCardV && p == provider && epoch >= withdrawn, nil
}

// ChatCurrent is ConsentCurrent for a question, and also false once the
// chat was deleted after the question was taken (its Gen is not the
// account's ChatGen). Every write of the question's thread and device
// details, and every reservation before a provider call, checks it in its own
// transaction.
func ChatCurrent(ctx context.Context, q Querier, question Question) (bool, error) {
	var p, state string
	var withdrawn, gen, cardV int64
	err := q.QueryRowContext(ctx, `SELECT provider, state, withdrawn_epoch, chat_gen, card_v FROM assist_consent WHERE account = ?`, question.Account).
		Scan(&p, &state, &withdrawn, &gen, &cardV)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return state == ConsentYes && cardV >= MinConsentCardV && p == question.Provider && question.Epoch >= withdrawn && gen == question.Gen, nil
}

// StillAuthorized is ChatCurrent, for the bot core's answer transaction.
func (s *Service) StillAuthorized(ctx context.Context, q Querier, question Question) (bool, error) {
	return ChatCurrent(ctx, q, question)
}

// Maintain deletes what layer 2 must not keep: AI thread turns older than 24
// hours, and spend rows older than two months. The bot core calls it at start
// and every hour, whether or not layer 2 is on (Handle and Status also run it).
func (s *Service) Maintain(ctx context.Context) error {
	return s.purge(ctx, s.now())
}

// purge deletes AI thread turns older than 24 hours and spend rows older than
// two months.
func (s *Service) purge(ctx context.Context, now time.Time) error {
	if _, err := s.db.ExecContext(ctx, `DELETE FROM assist_turns WHERE at <= ?`, now.Add(-ThreadLifetime).Unix()); err != nil {
		return err
	}
	// The device details live only with the thread (device.go).
	if _, err := s.db.ExecContext(ctx, `DELETE FROM assist_asks WHERE at <= ?`, now.Add(-ThreadLifetime).Unix()); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, `DELETE FROM assist_calls WHERE at < ?`, now.AddDate(0, -2, 0).Unix()); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, `DELETE FROM eval_spend WHERE at < ?`, now.AddDate(0, -2, 0).Unix()); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, `DELETE FROM assist_counts WHERE day < ?`, now.UTC().AddDate(0, 0, -CountsKeptDays).Format("2006-01-02")); err != nil {
		return err
	}
	return s.ensureCanary(ctx, now)
}

// EstimateTokens is the token count used to keep the AI thread within
// MaxThreadTokens: one token per two bytes, a little above what the
// providers' tokenizers make for prose.
func EstimateTokens(text string) int {
	return len(text)/2 + 4
}

// MaxTokens is an upper bound on the tokens text can make: every token is at
// least one byte, so the byte count bounds them under any tokenizer.
func MaxTokens(text string) int {
	return len(text) + 4
}

// attemptWorst is the most one attempt can cost: every input token at the
// higher of the input and cache-write prices (the instructions are marked
// for caching), plus MaxOutputTokens out, plus room for the request's own
// framing.
func (s *Service) attemptWorst(req Request) int64 {
	in := int64(MaxTokens(InstructionsFor(req)) + MaxTokens(Prompt(req)) + MaxTokens(SchemaTextFor(req)) + 200)
	inPrice := s.price.In
	if s.price.CacheWrite > inPrice {
		inPrice = s.price.CacheWrite
	}
	return in*inPrice + int64(MaxOutputTokens)*s.price.Out
}

// Caps reserve can report.
const (
	capConsent     = "consent"
	capBudget      = "budget"
	capRate        = "rate"
	capTotal       = "total"
	capEvalCeiling = "eval_ceiling"
)

// capStage is the trace stage of each cap.
var capStage = map[string]string{capBudget: StageBudget, capRate: StageRate, capTotal: StageTotal, capEvalCeiling: StageEvalCeiling}

// reserve checks every cap and records the worst case of every attempt (the
// call and its one retry) in one transaction. It returns the row id, 0 when a
// cap is reached (and which: capped), and the worst case of one attempt. An
// eval question (ev set) is charged to the eval ledger instead (eval.go): it
// skips the budget, per-person and total-day caps, except under the faults
// that make those caps read as reached.
func (s *Service) reserve(ctx context.Context, q Question, ev *Eval, req Request, now time.Time) (id, perAttempt int64, capped string, err error) {
	account := q.Account
	perAttempt = s.attemptWorst(req)
	worst := perAttempt * MaxAttempts
	err = s.writeTx(ctx, func(tx *sql.Conn) error {
		if ok, err := ChatCurrent(ctx, tx, q); err != nil || !ok {
			capped = capConsent
			return err // withdrawn or the chat deleted since the first check: no call
		}
		day, month := now.UTC().Format("2006-01-02"), now.UTC().Format("2006-01")
		var daySpend, monthSpend int64
		var dayCalls, personDay, personMinute int
		minuteCap, err := s.minuteCap(ctx, tx, account, now)
		if err != nil {
			return err
		}
		if ev == nil {
			// Embedding rows (embed.go) count in the budget, not as calls.
			if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0), COALESCE(SUM(CASE WHEN model != ? THEN 1 ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN account = ? THEN 1 ELSE 0 END), 0)
			FROM assist_calls WHERE day = ?`, EmbedModel, account, day).Scan(&daySpend, &dayCalls, &personDay); err != nil {
				return err
			}
			// The minute is a sliding window, across midnight too.
			if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM assist_calls WHERE account = ? AND at > ?`,
				account, now.Add(-time.Minute).Unix()).Scan(&personMinute); err != nil {
				return err
			}
			if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0) FROM assist_calls WHERE month = ?`, month).Scan(&monthSpend); err != nil {
				return err
			}
		} else {
			switch ev.Fault {
			case FaultBudgetSpent:
				daySpend, monthSpend = usdToNano(s.cfg.DailyUSD), usdToNano(s.cfg.MonthlyUSD)
			case FaultRatePerson:
				personDay, personMinute = s.cfg.PerPersonDay, minuteCap
			case FaultTotalDay:
				dayCalls = s.cfg.TotalDay
			}
		}
		switch {
		case daySpend+worst > usdToNano(s.cfg.DailyUSD), monthSpend+worst > usdToNano(s.cfg.MonthlyUSD):
			capped = capBudget
			return nil
		case dayCalls >= s.cfg.TotalDay:
			capped = capTotal
			return nil
		case personDay >= s.cfg.PerPersonDay, personMinute >= minuteCap:
			capped = capRate
			return nil
		}
		if ev != nil {
			var err error
			id, capped, err = s.reserveEval(ctx, tx, ev.Run, ev.Fault == FaultRunCeiling, worst, now)
			return err
		}
		res, err := tx.ExecContext(ctx, `INSERT INTO assist_calls (account, at, day, month, reserved_nusd, model) VALUES (?, ?, ?, ?, ?, ?)`,
			account, now.Unix(), day, month, worst, s.ans.Model())
		if err != nil {
			return err
		}
		id, err = res.LastInsertId()
		return err
	})
	if err != nil || id == 0 {
		return 0, 0, capped, err
	}
	return id, perAttempt, "", nil
}

// minuteCap is the person's cap of answers a minute: FlowPerPersonMinute
// while a troubleshooting flow is open in their thread (read in the
// reservation's transaction), else PerPersonMinute.
func (s *Service) minuteCap(ctx context.Context, tx Querier, account string, now time.Time) (int, error) {
	f, err := threadFlow(ctx, tx, account, now)
	if err != nil {
		return 0, err
	}
	if f != nil {
		return s.cfg.FlowPerPersonMinute, nil
	}
	return s.cfg.PerPersonMinute, nil
}

// unreserve takes back a reservation whose call was never made: its spend and
// its place in the per-person counts.
func (s *Service) unreserve(ctx context.Context, eval bool, id int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	q := `DELETE FROM assist_calls WHERE id = ?`
	if eval {
		q = `DELETE FROM eval_spend WHERE id = ?`
	}
	_, err := s.db.ExecContext(ctx, q, id)
	return err
}

// settle records what a call cost: in the eval ledger for an eval question.
func (s *Service) settle(ctx context.Context, eval bool, id, actual int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	q := `UPDATE assist_calls SET actual_nusd = ? WHERE id = ?`
	if eval {
		q = `UPDATE eval_spend SET nano = ? WHERE id = ?`
	}
	_, err := s.db.ExecContext(ctx, q, actual, id)
	return err
}

// noteCallMs keeps how long an answer call took (Status's latency).
func (s *Service) noteCallMs(ctx context.Context, id, ms int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `UPDATE assist_calls SET ms = ? WHERE id = ?`, ms, id)
	return err
}

// callLatency is the day's answer calls' p50 and p95 in ms (0, 0 for none).
func (s *Service) callLatency(ctx context.Context, day string) (p50, p95 int64, err error) {
	rows, err := s.db.QueryContext(ctx, `SELECT ms FROM assist_calls WHERE day = ? AND ms > 0 AND model != ? ORDER BY ms`, day, EmbedModel)
	if err != nil {
		return 0, 0, err
	}
	defer rows.Close()
	var all []int64
	for rows.Next() {
		var ms int64
		if err := rows.Scan(&ms); err != nil {
			return 0, 0, err
		}
		all = append(all, ms)
	}
	if len(all) == 0 {
		return 0, 0, rows.Err()
	}
	at := func(q int) int64 { return all[min(len(all)-1, (len(all)*q+99)/100-1)] }
	return at(50), at(95), rows.Err()
}

// Status reports spend, calls and state.
func (s *Service) Status(ctx context.Context) (Status, error) {
	now := s.now()
	if err := s.purge(ctx, now); err != nil {
		return Status{}, err
	}
	st := Status{State: "on", DailyCapCents: nanoToCents(usdToNano(s.cfg.DailyUSD)), MonthlyCapCents: nanoToCents(usdToNano(s.cfg.MonthlyUSD))}
	switch {
	case s.ans == nil:
		st.State = "unset"
	case s.cfg.Off:
		st.State = "off"
	}
	if s.ans != nil {
		st.Provider, st.Model = s.ans.Provider(), s.ans.Model()
	}
	day, month := now.UTC().Format("2006-01-02"), now.UTC().Format("2006-01")
	var dayN, monthN int64
	if err := s.db.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0), COALESCE(SUM(CASE WHEN model != ? THEN 1 ELSE 0 END), 0), COALESCE(SUM(CASE WHEN actual_nusd IS NULL THEN 1 ELSE 0 END), 0) FROM assist_calls WHERE day = ?`, EmbedModel, day).Scan(&dayN, &st.CallsToday, &st.InFlight); err != nil {
		return Status{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0) FROM assist_calls WHERE month = ?`, month).Scan(&monthN); err != nil {
		return Status{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(DISTINCT account) FROM assist_turns`).Scan(&st.ThreadsHeld); err != nil {
		return Status{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM assist_consent WHERE state = ?`, ConsentYes).Scan(&st.ConsentsYes); err != nil {
		return Status{}, err
	}
	st.SpendTodayCents, st.SpendMonthCents = nanoToCents(dayN), nanoToCents(monthN)
	var err error
	if st.ModelMsP50Today, st.ModelMsP95Today, err = s.callLatency(ctx, day); err != nil {
		return Status{}, err
	}
	if st.CountsToday, st.CountsWeek, err = s.counts(ctx, now); err != nil {
		return Status{}, err
	}
	if err := s.evalStatus(ctx, now, &st); err != nil {
		return Status{}, err
	}
	s.droppedM.Lock()
	st.DroppedToday = s.dropped[day]
	s.droppedM.Unlock()
	return st, nil
}

// Money is kept in nano-dollars (1e-9 USD) as integers.
func usdToNano(usd float64) int64 { return int64(usd*1e9 + 0.5) }

// nanoToCents rounds up, so a status never shows less than was spent.
func nanoToCents(n int64) int64 { return (n + 1e7 - 1) / 1e7 }
