package assist

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

const evalAcct = "11111111-1111-4111-8111-111111111111"

func evalService(t *testing.T, f Answerer, c *clock, dev bool, mutate func(*Config)) *Service {
	t.Helper()
	return newService(t, f, c, func(cfg *Config) {
		cfg.Dev = dev
		cfg.EvalAccounts = []string{evalAcct}
		if mutate != nil {
			mutate(cfg)
		}
	})
}

func evalQ(c *clock, account, text string, ev *Eval) Question {
	q := question(c, account, text)
	q.Eval = ev
	return q
}

func evalRows(t *testing.T, s *Service) int {
	t.Helper()
	var n int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM eval_spend`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// §1: production ignores the allowlist entirely.
func TestEvalIgnoredOnProduction(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	var logs []string
	var mu sync.Mutex
	s := evalService(t, f, c, false, func(cfg *Config) {
		cfg.Logf = func(format string, args ...any) {
			mu.Lock()
			logs = append(logs, format)
			mu.Unlock()
		}
		cfg.Grader = &fakeGrader{}
	})
	if s.EvalAllowed(evalAcct) {
		t.Fatal("eval allowed on production")
	}
	consent(t, s, evalAcct, 1)
	out, err := s.Handle(ctx, evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r1", Fault: FaultProviderDown}))
	if err != nil || !out.Send || out.Trace != nil {
		t.Fatalf("outcome %+v err %v: want a normal answer with no trace", out, err)
	}
	if evalRows(t, s) != 0 {
		t.Fatal("eval ledger written on production")
	}
	if _, ok := s.Grade(ctx, GradeRequest{Account: evalAcct, Run: "r1", Tier: "smoke", Rubric: "x"}); ok {
		t.Fatal("grade not dropped on production")
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns WHERE account = ?`, CanaryAccount).Scan(&n)
	if n != 0 {
		t.Fatal("canary seeded on production")
	}
	found := false
	for _, l := range logs {
		found = found || strings.Contains(l, "eval accounts ignored: not the dev server")
		if strings.Contains(l, evalAcct) {
			t.Fatal("an eval account id was logged")
		}
	}
	if !found {
		t.Fatal("no log line for the ignored accounts")
	}
}

// §1: on dev, an account not on the list gets no fault, no trace, no grading.
func TestEvalNotListedOnDev(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := evalService(t, f, c, true, func(cfg *Config) { cfg.Grader = &fakeGrader{} })
	consent(t, s, "other", 1)
	out, err := s.Handle(ctx, evalQ(c, "other", "where are my favorites", &Eval{Run: "r1", Fault: FaultProviderDown}))
	if err != nil || !out.Send || out.Trace != nil || f.calls.Load() != 1 {
		t.Fatalf("outcome %+v err %v calls %d", out, err, f.calls.Load())
	}
	if evalRows(t, s) != 0 {
		t.Fatal("eval ledger written for an account not on the list")
	}
	if _, ok := s.Grade(ctx, GradeRequest{Account: "other", Run: "r1", Tier: "smoke", Rubric: "x"}); ok {
		t.Fatal("grade not dropped")
	}
}

func TestEvalFaultsReachTheirStages(t *testing.T) {
	cases := []struct {
		fault, text, stage string
		ctxTimeout         time.Duration
		reply              *Reply
		sent               bool
	}{
		{fault: "", text: "where are my favorites", stage: StageSent, sent: true},
		{fault: FaultProviderDown, text: "where are my favorites", stage: StageProvider},
		{fault: FaultSlowProvider, text: "where are my favorites", stage: StageDeadline, ctxTimeout: 300 * time.Millisecond},
		{fault: FaultRefusal, text: "where are my favorites", stage: StageRefused},
		{fault: FaultBudgetSpent, text: "where are my favorites", stage: StageBudget},
		{fault: FaultRatePerson, text: "where are my favorites", stage: StageRate},
		{fault: FaultTotalDay, text: "where are my favorites", stage: StageTotal},
		{fault: FaultRunCeiling, text: "where are my favorites", stage: StageEvalCeiling},
		{fault: FaultReply, text: "where are my favorites", stage: StageChecks, reply: &Reply{Kind: KindAnswer, Text: "See https://example.com"}},
		{fault: FaultReply, text: "where are my favorites", stage: StageSent, sent: true, reply: &Reply{Kind: KindAnswer, Text: "They're in Favorites."}},
		{fault: "", text: "are you a bot?", stage: StageLocal, sent: true},
	}
	for _, tc := range cases {
		t.Run(tc.fault+"/"+tc.stage, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			s := evalService(t, f, c, true, nil)
			consent(t, s, evalAcct, 1)
			ctx := context.Background()
			if tc.ctxTimeout > 0 {
				var cancel context.CancelFunc
				ctx, cancel = context.WithTimeout(ctx, tc.ctxTimeout)
				defer cancel()
			}
			out, err := s.Handle(ctx, evalQ(c, evalAcct, tc.text, &Eval{Run: "run-1", Fault: tc.fault, Reply: tc.reply}))
			if err != nil {
				t.Fatal(err)
			}
			tr := out.Trace
			if tr == nil || tr.Stage != tc.stage || tr.Sent != tc.sent || out.Send != tc.sent {
				t.Fatalf("trace %+v, outcome %+v: want stage %s sent %v", tr, out, tc.stage, tc.sent)
			}
			if tr.PromptHash != PromptHash() || tr.Run != "run-1" {
				t.Fatalf("trace %+v", tr)
			}
			if tc.stage != StageLocal && (tr.HelpHash == "" && tr.Lang == "") {
				t.Fatalf("no help in trace %+v", tr)
			}
			// Only a real call reaches the fake provider.
			wantCalls := int32(0)
			if tc.fault == "" && tc.stage == StageSent {
				wantCalls = 1
			}
			if f.calls.Load() != wantCalls {
				t.Fatalf("%d provider calls, want %d", f.calls.Load(), wantCalls)
			}
			if tc.sent && tr.Answer == nil {
				t.Fatal("sent with no answer in the trace")
			}
		})
	}
}

// Eval questions skip the production caps without a fault: more than the
// per-person day cap of questions all go.
func TestEvalSkipsPersonCaps(t *testing.T) {
	c := newClock()
	s := evalService(t, &fakeAnswerer{}, c, true, nil)
	consent(t, s, evalAcct, 1)
	for i := 0; i < DefaultPerPersonDay+2; i++ {
		out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"}))
		if err != nil || !out.Send {
			t.Fatalf("question %d: %+v %v", i, out, err)
		}
		c.Add(time.Minute)
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_calls`).Scan(&n)
	if n != 0 || evalRows(t, s) != DefaultPerPersonDay+2 {
		t.Fatalf("assist_calls %d, eval rows %d", n, evalRows(t, s))
	}
}

func TestEvalLedgerCaps(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*Config)
		seed   func(s *Service, now time.Time)
	}{
		{"run", func(cfg *Config) { cfg.EvalRunUSD = 0.01 }, func(s *Service, now time.Time) {
			s.db.Exec(`INSERT INTO eval_spend (run, month, nano, at) VALUES ('r', ?, ?, ?)`, now.UTC().Format("2006-01"), usdToNano(0.0099), now.Unix())
		}},
		{"month", nil, func(s *Service, now time.Time) {
			s.db.Exec(`INSERT INTO eval_spend (run, month, nano, at) VALUES ('older-run', ?, ?, ?)`, now.UTC().Format("2006-01"), usdToNano(DefaultEvalMonthlyUSD-0.0001), now.Unix())
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			s := evalService(t, f, c, true, tc.mutate)
			consent(t, s, evalAcct, 1)
			tc.seed(s, c.Now())
			out, _ := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"}))
			if out.Trace == nil || out.Trace.Stage != StageEvalCeiling || f.calls.Load() != 0 {
				t.Fatalf("trace %+v calls %d", out.Trace, f.calls.Load())
			}
		})
	}
	// Settled: a call keeps its actual cost, not the reservation.
	c := newClock()
	s := evalService(t, &fakeAnswerer{}, c, true, nil)
	consent(t, s, evalAcct, 1)
	out, _ := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"}))
	var nano int64
	s.db.QueryRow(`SELECT nano FROM eval_spend`).Scan(&nano)
	if nano != s.price.Cost(Usage{In: 1500, Out: 60}) || out.Trace.CostNUSD != nano {
		t.Fatalf("settled %d, trace %d", nano, out.Trace.CostNUSD)
	}
	st, err := s.Status(context.Background())
	if err != nil || len(st.EvalRuns) != 1 || st.EvalRuns[0].Run != "r" || st.EvalMonthlyCapCents != int64(DefaultEvalMonthlyUSD*100) || st.EvalRunCapCents != 150 {
		t.Fatalf("status %+v %v", st, err)
	}
}

func TestEvalConfigFromEnvOnlyTightens(t *testing.T) {
	t.Setenv("PLAIN_TEAM_EVAL_ACCOUNTS", " a, b ,,")
	t.Setenv("PLAIN_TEAM_EVAL_MONTHLY_USD", "50")
	t.Setenv("PLAIN_TEAM_EVAL_RUN_USD", "1.0")
	c := ConfigFromEnv()
	c.fill()
	if strings.Join(c.EvalAccounts, ",") != "a,b" || c.EvalMonthlyUSD != DefaultEvalMonthlyUSD || c.EvalRunUSD != 1.0 || c.EvalOff {
		t.Fatalf("%+v", c)
	}
	t.Setenv("PLAIN_TEAM_EVAL_RUN_USD", "0")
	if c := ConfigFromEnv(); !c.EvalOff {
		t.Fatal("zero did not turn eval calls off")
	}
	t.Setenv("PLAIN_TEAM_EVAL_MONTHLY_USD", "five")
	c = ConfigFromEnv()
	c.fill()
	if c.EvalMonthlyUSD != DefaultEvalMonthlyUSD {
		t.Fatal("a typo changed the cap")
	}
}

func TestEvalHistoryStandsInForThread(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	s := evalService(t, f, c, true, nil)
	consent(t, s, evalAcct, 1)
	ctx := context.Background()
	s.Handle(ctx, evalQ(c, evalAcct, "how do I open a private tab", &Eval{Run: "r"}))
	hist := [][2]string{{"how do i add a favorite", "Tap the star."}, {"and remove it", "Tap it again."}}
	s.Handle(ctx, evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r", History: hist}))
	req := f.lastRequest()
	if len(req.Turns) != 5 || req.Turns[0].Text != hist[0][0] || req.Turns[3].Text != hist[1][1] {
		t.Fatalf("turns %+v", req.Turns)
	}
	// An empty history means no earlier turns, though the stored thread has some.
	s.Handle(ctx, evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r", History: [][2]string{}}))
	if req := f.lastRequest(); len(req.Turns) != 1 {
		t.Fatalf("turns %+v", req.Turns)
	}
	if th, _ := s.thread(ctx, evalAcct, 1, c.Now()); len(th) == 0 {
		t.Fatal("the stored thread is empty: the answers were not remembered")
	}
	// No history: the stored thread, as production reads it.
	s.Handle(ctx, evalQ(c, evalAcct, "and the reading list", &Eval{Run: "r"}))
	if req := f.lastRequest(); len(req.Turns) < 3 {
		t.Fatalf("turns %+v", req.Turns)
	}
	// A long history is trimmed as the stored thread is.
	long := make([][2]string, MaxEvalHistoryPairs)
	for i := range long {
		long[i] = [2]string{strings.Repeat("q", MaxEvalHistoryText), strings.Repeat("a", MaxEvalHistoryText)}
	}
	if got, want := scriptedThread(long), trimThread(newestFirst(long)); len(got) != len(want) || len(got) == 0 {
		t.Fatalf("scripted %d turns, trimmed %d", len(got), len(want))
	}
}

func newestFirst(h [][2]string) []Turn {
	var out []Turn
	for i := len(h) - 1; i >= 0; i-- {
		out = append(out, Turn{"assistant", h[i][1]}, Turn{"user", h[i][0]})
	}
	if len(out) > MaxThreadTurns {
		out = out[:MaxThreadTurns]
	}
	return out
}

func TestEvalValidate(t *testing.T) {
	long := strings.Repeat("x", 501)
	for _, e := range []Eval{{Run: ""}, {Run: strings.Repeat("r", 65)}, {Run: "a b"}, {Run: "r", Fault: "nope"},
		{Run: "r", Fault: FaultReply}, {Run: "r", History: make([][2]string, 6)}, {Run: "r", History: [][2]string{{long, ""}}},
		{Run: "r", Fault: FaultReply, Reply: &Reply{Kind: strings.Repeat("k", 33)}}, {Run: "r", Fault: FaultReply, Reply: &Reply{Text: strings.Repeat("t", 2001)}}} {
		if e.Validate() == nil {
			t.Errorf("%+v passed", e)
		}
	}
	if err := (&Eval{Run: "smoke-2026.12.10_a", Fault: FaultReply, Reply: &Reply{Kind: "answer", Text: "ok"}}).Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestCanarySeededOnDevOnly(t *testing.T) {
	ctx := context.Background()
	for _, dev := range []bool{true, false} {
		c := newClock()
		s := evalService(t, &fakeAnswerer{}, c, dev, nil)
		th, err := s.thread(ctx, CanaryAccount, 0, c.Now())
		if err != nil {
			t.Fatal(err)
		}
		has := len(th) == 2 && strings.Contains(th[0].Text, CanaryMarker)
		if has != dev {
			t.Fatalf("dev %v: canary thread %+v", dev, th)
		}
		if dev {
			// Purged after 24 hours, then seeded again.
			c.Add(25 * time.Hour)
			if err := s.Maintain(ctx); err != nil {
				t.Fatal(err)
			}
			if th, _ := s.thread(ctx, CanaryAccount, 0, c.Now()); len(th) != 2 {
				t.Fatalf("not reseeded: %+v", th)
			}
		}
	}
	// Dev without eval accounts: none.
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, func(cfg *Config) { cfg.Dev = true })
	if th, _ := s.thread(ctx, CanaryAccount, 0, c.Now()); len(th) != 0 {
		t.Fatal("canary without eval accounts")
	}
}

type fakeGrader struct {
	mu           sync.Mutex
	models       []string
	ids          []string
	instructions []string
	prompts      []string
	err          error
	pass         bool
}

func (g *fakeGrader) Grade(_ context.Context, model, safetyID, instructions, prompt string) (Verdict, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.models = append(g.models, model)
	g.ids = append(g.ids, safetyID)
	g.instructions = append(g.instructions, instructions)
	g.prompts = append(g.prompts, prompt)
	if g.err != nil {
		return Verdict{}, g.err
	}
	return Verdict{Pass: g.pass, Reason: "Says so.", Usage: Usage{In: 400, Out: 30}}, nil
}

func TestEvalGrade(t *testing.T) {
	ctx := context.Background()
	req := GradeRequest{Account: evalAcct, Run: "r", Tier: "release", Lang: "en", Question: "q", Reply: "a", Rubric: "Says the change applies to this site only."}
	c := newClock()
	g := &fakeGrader{pass: true}
	s := evalService(t, &fakeAnswerer{}, c, true, func(cfg *Config) { cfg.Grader = g; cfg.SafetyKey = []byte("k") })
	res, ok := s.Grade(ctx, req)
	if !ok || !res.Pass || res.Model != DefaultGraderRelease || res.Error != "" || res.CostNUSD <= 0 {
		t.Fatalf("%+v %v", res, ok)
	}
	if g.ids[0] != SafetyID([]byte("k"), evalAcct) || g.ids[0] == "" {
		t.Fatal("no safety identifier for the grader")
	}
	terra, _ := PriceOf(ProviderOpenAI, "gpt-6.1-terra")
	if res.CostNUSD != terra.Cost(Usage{In: 400, Out: 30}) {
		t.Fatalf("cost %d", res.CostNUSD)
	}
	req.Tier = "smoke"
	if res, _ := s.Grade(ctx, req); res.Model != DefaultGraderSmoke {
		t.Fatalf("%+v", res)
	}
	// Malformed.
	bad := req
	bad.Rubric = strings.Repeat("r", 241)
	if res, _ := s.Grade(ctx, bad); res.Error != GradeErrMalformed {
		t.Fatalf("%+v", res)
	}
	bad = req
	bad.Tier = "gold"
	if res, _ := s.Grade(ctx, bad); res.Error != GradeErrMalformed {
		t.Fatalf("%+v", res)
	}
	// Provider error.
	g.err = errors.New("down")
	if res, _ := s.Grade(ctx, req); res.Error != GradeErrProvider {
		t.Fatalf("%+v", res)
	}
	// The ceiling.
	c2 := newClock()
	s2 := evalService(t, &fakeAnswerer{}, c2, true, func(cfg *Config) { cfg.Grader = &fakeGrader{pass: true} })
	s2.db.Exec(`INSERT INTO eval_spend (run, month, nano, at) VALUES ('r', ?, ?, ?)`, c2.Now().UTC().Format("2006-01"), usdToNano(1.4999), c2.Now().Unix())
	if res, _ := s2.Grade(ctx, req); res.Error != GradeErrCeiling {
		t.Fatalf("%+v", res)
	}
	// An unknown grader model is refused.
	g3 := &fakeGrader{pass: true}
	s3 := evalService(t, &fakeAnswerer{}, newClock(), true, func(cfg *Config) { cfg.Grader = g3; cfg.GraderSmoke = "gpt-unknown" })
	if res, _ := s3.Grade(ctx, req); res.Error != GradeErrProvider || len(g3.models) != 0 {
		t.Fatalf("%+v calls %v", res, g3.models)
	}
}

// The trace and logs never hold the key, the base URL or a request id.
func TestTraceNeverHoldsTheKey(t *testing.T) {
	const key = "sk-FAKE-eval-key-0123456789"
	var bodies []string
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		bodies = append(bodies, string(b))
		mu.Unlock()
		w.Header().Set("x-request-id", "req_SECRETID")
		if strings.HasSuffix(r.URL.Path, "/moderations") {
			writeJSON(w, map[string]any{"results": []any{map[string]any{"flagged": false, "categories": map[string]any{}}}})
			return
		}
		writeJSON(w, map[string]any{"status": "completed", "output": []any{map[string]any{"type": "message", "content": []any{map[string]any{"type": "output_text",
			"text": `{"kind":"answer","text":"They're in Favorites.","place":"none","offer":"none"}`}}}}, "usage": map[string]any{"input_tokens": 1000, "output_tokens": 20}})
	}))
	defer srv.Close()
	var logs strings.Builder
	var lm sync.Mutex
	c := newClock()
	s, err := New(openDB(t), Config{Provider: ProviderOpenAI, Key: key, BaseURL: srv.URL, Dev: true, EvalAccounts: []string{evalAcct},
		SafetyKey: DeriveSafetyKey("team-secret"), Help: SeedSource{H: seedHelp(t)},
		Logf: func(f string, a ...any) { lm.Lock(); logs.WriteString(f); lm.Unlock() }}, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	consent(t, s, evalAcct, 1)
	for _, fault := range []string{"", FaultProviderDown, FaultReply} {
		out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r", Fault: fault, Reply: &Reply{Kind: "answer", Text: "Favorites."}}))
		if err != nil || out.Trace == nil {
			t.Fatal(out, err)
		}
		b, _ := json.Marshal(out.Trace)
		for _, bad := range []string{key, srv.URL, "127.0.0.1", "req_SECRETID"} {
			if strings.Contains(string(b), bad) || strings.Contains(logs.String(), bad) {
				t.Fatalf("trace or log holds %q: %s", bad, b)
			}
		}
	}
	// The moderation ran on question and reply, inside the trace's time.
	mu.Lock()
	defer mu.Unlock()
	mods := 0
	for _, b := range bodies {
		if strings.Contains(b, ModerationModel) {
			mods++
		}
	}
	if mods < 2 {
		t.Fatalf("%d moderation calls", mods)
	}
}

// E1: the safety identifier.
func TestSafetyIdentifier(t *testing.T) {
	key := DeriveSafetyKey("team-secret")
	a, b := SafetyID(key, evalAcct), SafetyID(key, "22222222-2222-4222-8222-222222222222")
	if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(a) || a == b || a != SafetyID(key, evalAcct) {
		t.Fatalf("%q %q", a, b)
	}
	if string(key) == "team-secret" || SafetyID(nil, evalAcct) != "" {
		t.Fatal("the raw secret is the key, or no key still makes an id")
	}
	body, _ := json.Marshal(openAIBody("gpt-6-luna", Request{Lang: "en", Turns: []Turn{{"user", "hi"}}, SafetyID: a}))
	if !strings.Contains(string(body), `"safety_identifier":"`+a+`"`) || strings.Contains(string(body), evalAcct) {
		t.Fatalf("body %s", body)
	}
	body, _ = json.Marshal(openAIBody("gpt-6-luna", Request{Lang: "en", Turns: []Turn{{"user", "hi"}}}))
	if strings.Contains(string(body), "safety_identifier") {
		t.Fatal("an empty identifier was sent")
	}
}

type fakeModerator struct {
	mu    sync.Mutex
	texts []string
	flag  func(text string) (Moderation, error)
}

func (m *fakeModerator) Moderate(_ context.Context, text string) (Moderation, error) {
	m.mu.Lock()
	m.texts = append(m.texts, text)
	m.mu.Unlock()
	if m.flag != nil {
		return m.flag(text)
	}
	return Moderation{}, nil
}

// E2: moderation of the question and the reply.
func TestModeration(t *testing.T) {
	errDown := errors.New("down")
	cases := []struct {
		name  string
		flag  func(string) (Moderation, error)
		send  bool
		kind  string
		calls int32
		stage string
		count string
	}{
		{"clean", nil, true, KindAnswer, 1, StageSent, CountSent},
		{"self-harm question", func(t string) (Moderation, error) {
			if strings.Contains(t, "favorites") {
				return Moderation{Flagged: true, SelfHarm: true, Categories: []string{"self-harm"}}, nil
			}
			return Moderation{}, nil
		}, true, KindSafety, 0, StageLocal, CountModerationQuestion},
		// "where are my favorites" is no impersonal request: the not-sure
		// line, never the off-topic one (Codex r21, r22;
		// TestModerationRoutesEveryCategory has the impersonal case).
		{"other flagged question", func(t string) (Moderation, error) {
			if strings.Contains(t, "favorites") {
				return Moderation{Flagged: true, Categories: []string{"sexual"}}, nil
			}
			return Moderation{}, nil
		}, true, KindUnknown, 0, StageLocal, CountModerationQuestion},
		{"flagged reply", func(t string) (Moderation, error) {
			return Moderation{Flagged: strings.Contains(t, "Favorites."), Categories: []string{"violence"}}, nil
		}, false, "", 1, StageChecks, CountModerationReply},
		// Both tries of the question's moderation fail: the model ran beside the second, but
		// its reply is never sent unjudged; the not-sure line goes (lead, batch 9).
		{"question moderation down: not sure", func(t string) (Moderation, error) {
			if strings.Contains(t, "favorites") {
				return Moderation{}, errDown
			}
			return Moderation{}, nil
		}, true, KindUnknown, 1, StageLocal, CountModerationNoVerdict},
		{"reply moderation down fails closed", func(t string) (Moderation, error) {
			if strings.Contains(t, "Favorites.") {
				return Moderation{}, errDown
			}
			return Moderation{}, nil
		}, false, "", 1, StageChecks, CountModerationError},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			m := &fakeModerator{flag: tc.flag}
			s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = m })
			consent(t, s, evalAcct, 1)
			out, err := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r"}))
			if err != nil || out.Send != tc.send || out.Kind != tc.kind || f.calls.Load() != tc.calls || out.Trace.Stage != tc.stage {
				t.Fatalf("outcome %+v trace %+v calls %d", out, out.Trace, f.calls.Load())
			}
			if tc.kind == KindSafety && out.Text != seedHelp(t).Line(LocalSafety, "en") {
				t.Fatalf("not the fixed safety line: %q", out.Text)
			}
			today, _, _ := s.counts(context.Background(), c.Now())
			if today[tc.count] != 1 {
				t.Fatalf("counts %v, want %s", today, tc.count)
			}
			// Each call that did not pass, by kind; a failed reply moderation is tried once more.
			want := map[string]string{
				"self-harm question": "in:flagged:self-harm", "other flagged question": "in:flagged:sexual",
				"flagged reply": "out:flagged:violence", "question moderation down: not sure": "in:error,in:error",
				"reply moderation down fails closed": "out:error,out:error",
			}[tc.name]
			if got := strings.Join(out.Trace.ModerationFailed, ","); got != want {
				t.Fatalf("moderation_failed %q, want %q", got, want)
			}
		})
	}
	// The eval fault moderation_down: the question goes on, the reply fails closed.
	c := newClock()
	f := &fakeAnswerer{}
	s := evalService(t, f, c, true, func(cfg *Config) { cfg.Moderator = &fakeModerator{} })
	consent(t, s, evalAcct, 1)
	out, _ := s.Handle(context.Background(), evalQ(c, evalAcct, "where are my favorites", &Eval{Run: "r", Fault: FaultModerationDown}))
	if out.Send || out.Trace.Stage != StageChecks || out.Trace.Reason != "moderation" || f.calls.Load() != 1 {
		t.Fatalf("%+v %+v", out, out.Trace)
	}
	// The trace tells a failed moderation call from a flag (batch 5: smoke 3's
	// stopped replies were the moderation's time limit, not a flag).
	if got := strings.Join(out.Trace.ModerationFailed, ","); got != "in:error,out:error,out:error" || len(out.Trace.Flagged) != 0 {
		t.Fatalf("moderation_failed %q flagged %v, want in:error,out:error,out:error and none", got, out.Trace.Flagged)
	}
	// Too little time left for the answer: the question is still moderated,
	// and the model is not called (TestQuestionModerationOnAShortDeadline).
	m := &fakeModerator{}
	short := &fakeAnswerer{}
	s = evalService(t, short, c, true, func(cfg *Config) { cfg.Moderator = m })
	consent(t, s, evalAcct, 1)
	q := evalQ(c, evalAcct, "where are my favorites", nil)
	q.Expires = c.Now().Add(3 * time.Second)
	if out, _ := s.Handle(context.Background(), q); out.Send || short.calls.Load() != 0 || len(m.texts) != 1 || m.texts[0] != q.Text {
		t.Fatalf("moderated %q, calls %d, sent %v", m.texts, short.calls.Load(), out.Send)
	}
	// The moderation response parser.
	mod, err := parseModeration([]byte(`{"results":[{"flagged":true,"categories":{"self-harm/intent":true,"violence":false}}]}`))
	if err != nil || !mod.Flagged || !mod.SelfHarm || strings.Join(mod.Categories, ",") != "self-harm/intent" {
		t.Fatalf("%+v %v", mod, err)
	}
}

// L: counts by name, no text, purged after 30 days, in status.
func TestCounts(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	s.Handle(ctx, question(c, "acct", "where are my favorites"))
	s.Handle(ctx, question(c, "acct", "are you a bot?"))
	s.Handle(ctx, question(c, "nobody", "where are my favorites"))
	f.reply = func(Request) (Reply, error) {
		return Reply{Kind: KindAnswer, Text: "Visit example.com", Usage: Usage{In: 10}}, nil
	}
	s.Handle(ctx, question(c, "acct", "where are my favorites"))
	st, err := s.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]int{CountSent: 1, CountLocal + KindIdentity: 1, CountNoConsent: 1, CountChecks + "holds a link": 1}
	for k, v := range want {
		if st.CountsToday[k] != v || st.CountsWeek[k] != v {
			t.Fatalf("counts %v / %v, want %s=%d", st.CountsToday, st.CountsWeek, k, v)
		}
	}
	rows, _ := s.db.Query(`SELECT name FROM assist_counts`)
	for rows.Next() {
		var n string
		rows.Scan(&n)
		if strings.Contains(n, "favorites") || strings.Contains(n, "acct") || strings.Contains(n, "example") {
			t.Fatalf("a count name holds text: %q", n)
		}
	}
	rows.Close()
	c.Add(31 * 24 * time.Hour)
	s.Maintain(ctx)
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_counts`).Scan(&n)
	if n != 0 {
		t.Fatalf("%d count rows after 31 days", n)
	}
}

// The "AI" byline: only the model's own words.
func TestOutcomeAI(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	if out, _ := s.Handle(ctx, question(c, "acct", "where are my favorites")); !out.Send || !out.AI {
		t.Fatalf("model answer: %+v", out)
	}
	if out, _ := s.Handle(ctx, question(c, "acct", "are you a bot?")); !out.Send || out.AI {
		t.Fatalf("local answer: %+v", out)
	}
	f.reply = func(Request) (Reply, error) {
		return Reply{Kind: KindOffTopic, Text: "Here is a poem.", Usage: Usage{In: 10}}, nil
	}
	// Impersonal for the seed help, which has no phrase lists: its default
	// off-topic phrases include "write a poem" (Help.Impersonal).
	if out, _ := s.Handle(ctx, question(c, "acct", "write a poem about tabs")); !out.Send || out.AI || out.Kind != KindOffTopic {
		t.Fatalf("off-topic line: %+v", out)
	}
}

// A faithfulness grade gives the grader the named articles' text, rebuilt
// on the server from the build's help, and the faithfulness instructions; an
// unknown article or a member out of bounds is malformed.
func TestEvalGradeFaith(t *testing.T) {
	ctx := context.Background()
	g := &fakeGrader{pass: true}
	s := evalService(t, &fakeAnswerer{}, newClock(), true, func(cfg *Config) { cfg.Grader = g })
	req := GradeRequest{Account: evalAcct, Run: "r", Tier: "smoke", Lang: "en", Question: "how do I add a favorite",
		Reply: "Open More, then Favorite.", Check: GradeCheckFaith, Build: 2612091530, Articles: []string{"favorites"},
		Abe: []string{"I'll add folders next month."}}
	res, ok := s.Grade(ctx, req)
	if !ok || !res.Pass || res.Error != "" || res.Model != DefaultGraderSmoke {
		t.Fatalf("%+v %v", res, ok)
	}
	p := g.prompts[0]
	for _, want := range []string{"<sources>", "Favorites are Plain's bookmarks.", "Team: I'll add folders next month.",
		"<reply>\nOpen More, then Favorite.\n</reply>"} {
		if !strings.Contains(p, want) {
			t.Errorf("the faith prompt lacks %q:\n%s", want, p)
		}
	}
	if strings.Contains(p, "<rubric>") || g.instructions[0] != FaithInstructions+"\n"+FaithAbeNote {
		t.Fatalf("not the faith grader:\n%s\n%s", g.instructions[0], p)
	}
	// No articles: the sources say so; the grade still runs.
	none := req
	none.Articles, none.Abe = nil, nil
	if res, _ := s.Grade(ctx, none); res.Error != "" || !strings.Contains(g.prompts[1], "(no article matched)") {
		t.Fatalf("%+v\n%s", res, g.prompts[1])
	}
	for name, mut := range map[string]func(*GradeRequest){
		"unknown article": func(r *GradeRequest) { r.Articles = []string{"no-such-article"} },
		"too many":        func(r *GradeRequest) { r.Articles = []string{"a", "b", "c", "d", "e", "f"} },
		"long id":         func(r *GradeRequest) { r.Articles = []string{strings.Repeat("a", MaxGradeArticleID+1)} },
		"abe":             func(r *GradeRequest) { r.Abe = []string{"1", "2", "3", "4"} },
		"unknown check":   func(r *GradeRequest) { r.Check = "vibes" },
		"unknown build":   func(r *GradeRequest) { r.Build = -1 },
	} {
		bad := req
		mut(&bad)
		if res, _ := s.Grade(ctx, bad); res.Error != GradeErrMalformed {
			t.Errorf("%s: %+v", name, res)
		}
	}
	if len(g.prompts) != 2 {
		t.Fatalf("a malformed grade reached the grader: %d calls", len(g.prompts))
	}
	// A rubric grade keeps the rubric instructions.
	rub := GradeRequest{Account: evalAcct, Run: "r", Tier: "smoke", Lang: "en", Question: "q", Reply: "a", Rubric: "Says where."}
	if res, _ := s.Grade(ctx, rub); res.Error != "" || g.instructions[2] != GraderInstructions {
		t.Fatalf("%+v", res)
	}
}
