package assist

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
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
	Off      bool   // PLAIN_TEAM_AI=off: the kill switch
	HelpDir  string // PLAIN_TEAM_HELP_DIR: help-<build>.json per shipped build

	DailyUSD   float64 // PLAIN_TEAM_AI_DAILY_USD, default 0.50
	MonthlyUSD float64 // PLAIN_TEAM_AI_MONTHLY_USD, default 10

	// Caps from §4.5; zero means the default.
	MaxConcurrent   int // 2
	PerPersonDay    int // 10
	PerPersonMinute int // 3
	TotalDay        int // 500

	// For tests, dry runs and the eval: a help source in place of HelpDir,
	// an answerer in place of the provider, and the provider's base URL.
	Help     HelpSource
	Answerer Answerer
	BaseURL  string
	Logf     func(format string, args ...any)
}

// SlotWait is how long a question waits for one of the MaxConcurrent call
// slots before falling back to layer 1.
const SlotWait = time.Second

// Defaults (§4.5).
const (
	DefaultDailyUSD        = 0.50
	DefaultMonthlyUSD      = 10.0
	DefaultMaxConcurrent   = 2
	DefaultPerPersonDay    = 10
	DefaultPerPersonMinute = 3
	DefaultTotalDay        = 500
)

// ConfigFromEnv reads the host variables. A bad number is ignored (the
// default holds), so a typo can only make the caps tighter, never looser.
func ConfigFromEnv() Config {
	c := Config{
		Provider: strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_PROVIDER")),
		Model:    strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_MODEL")),
		Key:      strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI_KEY")),
		Off:      strings.EqualFold(strings.TrimSpace(os.Getenv("PLAIN_TEAM_AI")), "off"),
		HelpDir:  strings.TrimSpace(os.Getenv("PLAIN_TEAM_HELP_DIR")),
	}
	if v, err := strconv.ParseFloat(os.Getenv("PLAIN_TEAM_AI_DAILY_USD"), 64); err == nil && v >= 0 {
		c.DailyUSD = v
		if v == 0 {
			c.Off = true // a zero budget means no calls, not the default
		}
	}
	if v, err := strconv.ParseFloat(os.Getenv("PLAIN_TEAM_AI_MONTHLY_USD"), 64); err == nil && v >= 0 {
		c.MonthlyUSD = v
		if v == 0 {
			c.Off = true
		}
	}
	return c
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
	if c.TotalDay <= 0 {
		c.TotalDay = DefaultTotalDay
	}
	if c.Help == nil && c.HelpDir != "" {
		c.Help = &DirSource{Dir: c.HelpDir}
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
	Expires                                   time.Time
}

// Outcome is what the bot core sends. Send false means send nothing: the app
// shows layer 1 after its own 6 s wait.
type Outcome struct {
	Send                     bool
	Kind, Text, Place, Offer string
}

// Consent is a team_consent body (§18).
type Consent struct {
	Provider, State string
	CardV, Epoch    int64
}

// Consent states.
const (
	ConsentYes = "yes"
	ConsentNo  = "no"
	ConsentOff = "off"
)

// Status is for `plain-team status --json` (§8.4).
type Status struct {
	State           string `json:"state"` // "on", "off" (kill switch), "unset" (no provider)
	Provider        string `json:"provider"`
	Model           string `json:"model"`
	SpendTodayCents int64  `json:"spend_today_cents"` // settled plus reserved, rounded up
	SpendMonthCents int64  `json:"spend_month_cents"`
	DailyCapCents   int64  `json:"daily_cap_cents"`
	MonthlyCapCents int64  `json:"monthly_cap_cents"`
	CallsToday      int    `json:"calls_today"`
	InFlight        int    `json:"in_flight"`
	DroppedToday    int    `json:"dropped_today"` // over a cap, for the digest
	ThreadsHeld     int    `json:"threads_held"`
	ConsentsYes     int    `json:"consents_yes"`
}

// Service is layer 2 in the bot: consent, the AI thread, caps and the call.
type Service struct {
	db    *sql.DB
	cfg   Config
	now   func() time.Time
	ans   Answerer
	price Price

	mu       sync.Mutex // serialises reservations and settles (one process, §8.1)
	slots    chan struct{}
	dropped  map[string]int // day → over-cap drops, in memory, for Status
	droppedM sync.Mutex
}

// New creates the service and its tables (assist_*) in the shared SQLite
// database (driver modernc.org/sqlite). Open the database with a busy timeout
// (for example "?_pragma=busy_timeout(5000)"), so the service's write
// transactions wait for the bot core's instead of failing. With no provider,
// or the kill switch, Handle sends nothing.
func New(db *sql.DB, cfg Config, now func() time.Time) (*Service, error) {
	if now == nil {
		now = time.Now
	}
	cfg.fill()
	s := &Service{db: db, cfg: cfg, now: now, slots: make(chan struct{}, cfg.MaxConcurrent), dropped: map[string]int{}}
	if err := s.migrate(context.Background()); err != nil {
		return nil, err
	}
	switch {
	case cfg.Answerer != nil:
		s.ans = cfg.Answerer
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
			at INTEGER NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS assist_turns (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			account TEXT NOT NULL,
			epoch INTEGER NOT NULL,
			role TEXT NOT NULL,
			text TEXT NOT NULL,
			at INTEGER NOT NULL)`,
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
	}
	for _, q := range stmts {
		if _, err := s.db.ExecContext(ctx, q); err != nil {
			return fmt.Errorf("assist: create tables: %w", err)
		}
	}
	return nil
}

// Handle answers one question, or decides to send nothing. An error means a
// database failure; the bot core treats it like Send false and logs it.
func (s *Service) Handle(ctx context.Context, q Question) (Outcome, error) {
	now := s.now()
	if err := s.purge(ctx, now); err != nil {
		return Outcome{}, err
	}
	if s.cfg.Off || s.ans == nil {
		return Outcome{}, nil
	}
	if q.Expires.IsZero() || !now.Before(q.Expires) {
		return Outcome{}, nil
	}
	n := utf8.RuneCountInString(q.Text)
	if q.Account == "" || n == 0 || n > MaxQuestionChars {
		return Outcome{}, nil
	}
	if q.Provider != s.ans.Provider() {
		return Outcome{}, nil
	}
	ok, err := s.consented(ctx, q.Account, q.Provider, q.Epoch)
	if err != nil || !ok {
		return Outcome{}, err
	}
	if s.cfg.Help == nil {
		return Outcome{}, nil
	}
	h, ok := s.cfg.Help.Help(q.Build)
	if !ok {
		return Outcome{}, nil
	}
	lang := q.Lang
	if lang == "" {
		lang = "en"
	}

	// The danger phrases are matched on the phone and never sent; this is a
	// second net for a build whose list missed one (§11).
	if h.matchesPhrase("danger", lang, q.Text) {
		return Outcome{Send: true, Kind: KindSafety, Text: h.Line(KindSafety, lang)}, nil
	}

	thread, err := s.thread(ctx, q.Account, q.Epoch, now)
	if err != nil {
		return Outcome{}, err
	}
	req := BuildRequest(h, q.Text, lang, thread)

	// At most MaxConcurrent calls at once; wait for a slot at most SlotWait,
	// so a short burst queues and a long one falls back to layer 1.
	slotTimer := time.NewTimer(SlotWait)
	select {
	case s.slots <- struct{}{}:
		slotTimer.Stop()
		defer func() { <-s.slots }()
	case <-slotTimer.C:
		s.drop(now)
		return Outcome{}, nil
	case <-ctx.Done():
		slotTimer.Stop()
		return Outcome{}, nil
	}
	now = s.now()
	callID, reserved, err := s.reserve(ctx, q.Account, req, now)
	if err != nil {
		return Outcome{}, err
	}
	if callID == 0 {
		s.drop(now)
		return Outcome{}, nil
	}

	callCtx, cancel := context.WithDeadline(ctx, q.Expires)
	defer cancel()
	reply, callErr := s.ans.Answer(callCtx, req)
	actual := reserved // a failed call may still be billed: keep the worst case
	if callErr == nil {
		actual = s.price.Cost(reply.Usage)
	} else if u, ok := UsageOf(callErr); ok {
		actual = s.price.Cost(u)
	}
	if err := s.settle(ctx, callID, actual); err != nil {
		return Outcome{}, err
	}
	if callErr != nil {
		s.cfg.Logf("assist: no answer: %v", callErr)
		return Outcome{}, nil
	}
	if !s.now().Before(q.Expires) {
		return Outcome{}, nil // past the expiry: send nothing, store nothing
	}
	c := Check(reply, req, h)
	if !c.Send {
		s.cfg.Logf("assist: reply refused by the checks: %s", c.Reason)
		return Outcome{}, nil
	}
	if err := s.remember(ctx, q.Account, q.Epoch, q.Text, c.Text, now); err != nil {
		return Outcome{}, err
	}
	return Outcome{Send: true, Kind: c.Kind, Text: c.Text, Place: c.Place, Offer: c.Offer}, nil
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

func (h *Help) matchesPhrase(group, lang, text string) bool {
	if h == nil {
		return false
	}
	byLang := h.Phrases[group]
	if byLang == nil {
		return false
	}
	t := " " + strings.Join(Words(text), " ") + " "
	for _, l := range []string{lang, "en"} {
		for _, p := range byLang[l] {
			p = strings.Join(Words(p), " ")
			if p != "" && strings.Contains(t, " "+p+" ") {
				return true
			}
		}
		if l == "en" {
			break
		}
	}
	return false
}

func (s *Service) consented(ctx context.Context, account, provider string, epoch int64) (bool, error) {
	var p, state string
	var e int64
	err := s.db.QueryRowContext(ctx, `SELECT provider, state, epoch FROM assist_consent WHERE account = ?`, account).Scan(&p, &state, &e)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return state == ConsentYes && p == provider && e == epoch, nil
}

// SetConsent records a team_consent body. The newest epoch wins; an older one
// is ignored. Anything but a yes for the same provider and epoch deletes the
// person's AI thread at once.
func (s *Service) SetConsent(ctx context.Context, account string, c Consent) error {
	if account == "" || c.Provider == "" || c.Epoch < 0 {
		return fmt.Errorf("assist: bad consent")
	}
	switch c.State {
	case ConsentYes, ConsentNo, ConsentOff:
	default:
		return fmt.Errorf("assist: bad consent state %q", c.State)
	}
	return s.writeTx(ctx, func(tx *sql.Conn) error {
		var curProvider, curState string
		var curEpoch int64
		err := tx.QueryRowContext(ctx, `SELECT provider, state, epoch FROM assist_consent WHERE account = ?`, account).Scan(&curProvider, &curState, &curEpoch)
		switch {
		case errors.Is(err, sql.ErrNoRows):
		case err != nil:
			return err
		case c.Epoch < curEpoch:
			return nil // stale: a newer consent already arrived
		}
		keep := err == nil && c.State == ConsentYes && curState == ConsentYes && curProvider == c.Provider && curEpoch == c.Epoch
		if !keep {
			if _, err := tx.ExecContext(ctx, `DELETE FROM assist_turns WHERE account = ?`, account); err != nil {
				return err
			}
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO assist_consent (account, provider, state, card_v, epoch, at) VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(account) DO UPDATE SET provider = excluded.provider, state = excluded.state, card_v = excluded.card_v, epoch = excluded.epoch, at = excluded.at`,
			account, c.Provider, c.State, c.CardV, c.Epoch, s.now().Unix()); err != nil {
			return err
		}
		return nil
	})
}

// ForgetAccount erases what layer 2 holds for an account (account_deleted,
// §9.5): its consent and AI thread. Spend rows lose the account id but keep
// their amounts, so the budget still holds.
func (s *Service) ForgetAccount(ctx context.Context, account string) error {
	return s.writeTx(ctx, func(tx *sql.Conn) error {
		for _, q := range []string{
			`DELETE FROM assist_turns WHERE account = ?`,
			`DELETE FROM assist_consent WHERE account = ?`,
			`UPDATE assist_calls SET account = '' WHERE account = ?`,
		} {
			if _, err := tx.ExecContext(ctx, q, account); err != nil {
				return err
			}
		}
		return nil
	})
}

// thread returns the person's AI thread for the current epoch, oldest first:
// at most MaxThreadTurns turns and MaxThreadTokens estimated tokens, the
// newest kept.
func (s *Service) thread(ctx context.Context, account string, epoch int64, now time.Time) ([]Turn, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT role, text FROM assist_turns WHERE account = ? AND epoch = ? AND at > ? ORDER BY id DESC LIMIT ?`,
		account, epoch, now.Add(-ThreadLifetime).Unix(), MaxThreadTurns)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var turns []Turn
	tokens := 0
	for rows.Next() {
		var t Turn
		if err := rows.Scan(&t.Role, &t.Text); err != nil {
			return nil, err
		}
		tokens += EstimateTokens(t.Text)
		if tokens > MaxThreadTokens {
			break
		}
		turns = append(turns, t)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// Newest first → oldest first; start on a question, not an answer.
	for i, j := 0, len(turns)-1; i < j; i, j = i+1, j-1 {
		turns[i], turns[j] = turns[j], turns[i]
	}
	for len(turns) > 0 && turns[0].Role != "user" {
		turns = turns[1:]
	}
	return turns, nil
}

func (s *Service) remember(ctx context.Context, account string, epoch int64, question, answer string, now time.Time) error {
	return s.writeTx(ctx, func(tx *sql.Conn) error {
		// The consent may have changed while the provider was answering: keep
		// nothing for a thread that has since been turned off or replaced.
		var state string
		var e int64
		if err := tx.QueryRowContext(ctx, `SELECT state, epoch FROM assist_consent WHERE account = ?`, account).Scan(&state, &e); err != nil || state != ConsentYes || e != epoch {
			if errors.Is(err, sql.ErrNoRows) || err == nil {
				return nil
			}
			return err
		}
		for _, t := range []Turn{{"user", question}, {"assistant", answer}} {
			if _, err := tx.ExecContext(ctx, `INSERT INTO assist_turns (account, epoch, role, text, at) VALUES (?, ?, ?, ?, ?)`,
				account, epoch, t.Role, t.Text, now.Unix()); err != nil {
				return err
			}
		}
		return nil
	})
}

// purge deletes AI thread turns older than 24 hours and spend rows older than
// two months.
func (s *Service) purge(ctx context.Context, now time.Time) error {
	if _, err := s.db.ExecContext(ctx, `DELETE FROM assist_turns WHERE at <= ?`, now.Add(-ThreadLifetime).Unix()); err != nil {
		return err
	}
	_, err := s.db.ExecContext(ctx, `DELETE FROM assist_calls WHERE at < ?`, now.AddDate(0, -2, 0).Unix())
	return err
}

// EstimateTokens is a deliberately high token count for text: one token per
// two bytes plus a little. Every tokenizer in use makes fewer, so a
// reservation made with it is a true worst case.
func EstimateTokens(text string) int {
	return len(text)/2 + 4
}

// worstCase is the most a request can cost: every input token uncached at the
// input price, and MaxOutputTokens out.
func (s *Service) worstCase(req Request) int64 {
	in := EstimateTokens(Instructions) + EstimateTokens(Prompt(req)) + EstimateTokens(SchemaText(req.Places)) + 50
	return s.price.Cost(Usage{In: in, Out: MaxOutputTokens})
}

// reserve checks every cap and records the worst case in one transaction.
// It returns 0 when a cap is reached.
func (s *Service) reserve(ctx context.Context, account string, req Request, now time.Time) (int64, int64, error) {
	worst := s.worstCase(req)
	var id int64
	err := s.writeTx(ctx, func(tx *sql.Conn) error {
		day, month := now.UTC().Format("2006-01-02"), now.UTC().Format("2006-01")
		var daySpend, monthSpend int64
		var dayCalls, personDay, personMinute int
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0), COUNT(*),
		COALESCE(SUM(CASE WHEN account = ? THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN account = ? AND at > ? THEN 1 ELSE 0 END), 0)
		FROM assist_calls WHERE day = ?`, account, account, now.Add(-time.Minute).Unix(), day).Scan(&daySpend, &dayCalls, &personDay, &personMinute); err != nil {
			return err
		}
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0) FROM assist_calls WHERE month = ?`, month).Scan(&monthSpend); err != nil {
			return err
		}
		switch {
		case daySpend+worst > usdToNano(s.cfg.DailyUSD),
			monthSpend+worst > usdToNano(s.cfg.MonthlyUSD),
			dayCalls >= s.cfg.TotalDay,
			personDay >= s.cfg.PerPersonDay,
			personMinute >= s.cfg.PerPersonMinute:
			return nil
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
		return 0, 0, err
	}
	return id, worst, nil
}

func (s *Service) settle(ctx context.Context, id, actual int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `UPDATE assist_calls SET actual_nusd = ? WHERE id = ?`, actual, id)
	return err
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
	if err := s.db.QueryRowContext(ctx, `SELECT COALESCE(SUM(COALESCE(actual_nusd, reserved_nusd)), 0), COUNT(*), COALESCE(SUM(CASE WHEN actual_nusd IS NULL THEN 1 ELSE 0 END), 0) FROM assist_calls WHERE day = ?`, day).Scan(&dayN, &st.CallsToday, &st.InFlight); err != nil {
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
	s.droppedM.Lock()
	st.DroppedToday = s.dropped[day]
	s.droppedM.Unlock()
	return st, nil
}

// Money is kept in nano-dollars (1e-9 USD) as integers.
func usdToNano(usd float64) int64 { return int64(usd*1e9 + 0.5) }

// nanoToCents rounds up, so a status never shows less than was spent.
func nanoToCents(n int64) int64 { return (n + 1e7 - 1) / 1e7 }
