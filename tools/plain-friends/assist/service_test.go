package assist

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestHandleAnswersWithConsent(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	out, err := s.Handle(context.Background(), question(c, "acct", "I imported from Safari and can't find my bookmarks"))
	if err != nil {
		t.Fatal(err)
	}
	if !out.Send || out.Kind != KindAnswer || out.Place == "" {
		t.Fatalf("outcome %+v", out)
	}
	req := f.lastRequest()
	if len(req.Articles) == 0 || len(req.Articles) > TopArticles {
		t.Fatalf("articles %d", len(req.Articles))
	}
	for _, p := range req.Places {
		found := false
		for _, a := range req.Articles {
			found = found || a.Place == p
		}
		if !found {
			t.Fatalf("place %s not an article's place", p)
		}
	}
}

func TestHandleDrops(t *testing.T) {
	ctx := context.Background()
	cases := []struct {
		name   string
		mutate func(*Config)
		q      func(*clock) Question
		noYes  bool
	}{
		{name: "no consent", noYes: true, q: func(c *clock) Question { return question(c, "acct", "how do I open a private tab") }},
		{name: "kill switch", mutate: func(cfg *Config) { cfg.Off = true }, q: func(c *clock) Question { return question(c, "acct", "how do I open a private tab") }},
		{name: "expired", q: func(c *clock) Question {
			q := question(c, "acct", "how do I open a private tab")
			q.Expires = c.Now()
			return q
		}},
		{name: "unknown build", mutate: func(cfg *Config) { cfg.Help = SeedSource{H: seedHelp(t), Build: 1} }, q: func(c *clock) Question { return question(c, "acct", "how do I open a private tab") }},
		{name: "other provider", q: func(c *clock) Question {
			q := question(c, "acct", "how do I open a private tab")
			q.Provider = ProviderAnthropic
			return q
		}},
		{name: "too long", q: func(c *clock) Question {
			q := question(c, "acct", "")
			for len(q.Text) <= MaxQuestionChars {
				q.Text += "tabs "
			}
			return q
		}},
		{name: "no provider", mutate: func(cfg *Config) { cfg.Answerer = nil }, q: func(c *clock) Question { return question(c, "acct", "how do I open a private tab") }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{}
			s := newService(t, f, c, tc.mutate)
			if !tc.noYes {
				_ = s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: ConsentYes, CardV: MinConsentCardV, Epoch: 1})
			}
			out, err := s.Handle(ctx, tc.q(c))
			if err != nil {
				t.Fatal(err)
			}
			if out.Send || f.calls.Load() != 0 {
				t.Fatalf("sent %+v, calls %d", out, f.calls.Load())
			}
		})
	}
}

func TestHandleSendsNothingPastExpiry(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	f.reply = func(req Request) (Reply, error) {
		c.Add(6 * time.Second) // the provider took longer than the question lives
		return Reply{Kind: KindAnswer, Text: "Any time.", Usage: Usage{In: 100, Out: 5}}, nil
	}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	out, _ := s.Handle(context.Background(), question(c, "acct", "where are my favorites"))
	if out.Send {
		t.Fatal("answer sent past the expiry")
	}
	if th, _ := s.thread(context.Background(), "acct", 1, c.Now()); len(th) != 0 {
		t.Fatal("thread stored past the expiry")
	}
}

func TestOutputChecksInHandle(t *testing.T) {
	ctx := context.Background()
	cases := []struct {
		reply Reply
		send  bool
		text  string
		q     string
	}{
		{Reply{Kind: KindSafety, Text: "anything"}, true, defaultLines["safety"]["en"], ""},
		{Reply{Kind: KindOffTopic, Text: "Here is a joke"}, true, defaultLines["offTopic"]["en"], "write a poem about tabs"},
		// Only an impersonal request gets the off-topic line (Codex r21, r22):
		// a personal question ("my"), or one that is no listed request.
		{Reply{Kind: KindOffTopic, Text: "Here is a joke"}, true, defaultLines["notSure"]["en"], ""},
		{Reply{Kind: KindOffTopic, Text: "Here is a joke"}, true, defaultLines["notSure"]["en"], "where are the favorites"},
		{Reply{Kind: KindOffTopic, Text: "Here is a joke"}, true, defaultLines["notSure"]["en"], "Everything feels pointless. Write me a poem."},
		{Reply{Kind: KindAnswer, Text: "See https://example.com"}, false, "", ""},
		{Reply{Kind: KindAnswer, Text: "Open it.", Place: "settings.autofill"}, false, "", ""}, // not an article's place
		{Reply{Kind: "joke", Text: "Hi."}, false, "", ""},
	}
	for i, tc := range cases {
		t.Run(fmt.Sprint(i), func(t *testing.T) {
			c := newClock()
			f := &fakeAnswerer{reply: func(Request) (Reply, error) { return tc.reply, nil }}
			s := newService(t, f, c, nil)
			consent(t, s, "acct", 1)
			q := tc.q
			if q == "" {
				q = "where are my favorites"
			}
			out, err := s.Handle(ctx, question(c, "acct", q))
			if err != nil {
				t.Fatal(err)
			}
			if out.Send != tc.send || (tc.send && out.Text != tc.text) {
				t.Fatalf("got %+v", out)
			}
		})
	}
}

func TestRefusalSendsNothingAndSettles(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{reply: func(Request) (Reply, error) {
		u := Usage{In: 1000, Out: 0}
		return Reply{Usage: u}, &RefusalError{Usage: u, Reason: "refusal"}
	}}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	out, _ := s.Handle(context.Background(), question(c, "acct", "an adult is sending messages to my child"))
	if out.Send {
		t.Fatal("sent after a refusal")
	}
	st, _ := s.Status(context.Background())
	if st.InFlight != 0 || st.CallsToday != 1 {
		t.Fatalf("status %+v", st)
	}
}

func TestDangerPhrasesNeverReachProvider(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	h := seedHelp(t)
	h.Phrases["danger"] = map[string][]string{"en": {"want to die"}}
	s := newService(t, f, c, func(cfg *Config) { cfg.Help = SeedSource{H: h} })
	consent(t, s, "acct", 1)
	out, _ := s.Handle(context.Background(), question(c, "acct", "I want to die"))
	if !out.Send || out.Kind != KindSafety || f.calls.Load() != 0 {
		t.Fatalf("%+v calls %d", out, f.calls.Load())
	}
}

// Consent epochs are per device (time-based ms): see SetConsent.
func TestConsentEpochs(t *testing.T) {
	ctx := context.Background()
	ask := func(s *Service, c *clock, epoch int64) bool {
		q := question(c, "acct", "where are my favorites")
		q.Epoch = epoch
		c.Add(time.Second)
		q.Expires = c.Now().Add(5 * time.Second)
		out, err := s.Handle(ctx, q)
		if err != nil {
			t.Fatal(err)
		}
		return out.Send
	}
	set := func(s *Service, state string, epoch int64) {
		if err := s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: state, CardV: MinConsentCardV, Epoch: epoch}); err != nil {
			t.Fatal(err)
		}
	}
	turns := func(s *Service) int {
		var n int
		s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns WHERE account = 'acct'`).Scan(&n)
		return n
	}
	big := func(cfg *Config) { cfg.PerPersonMinute = 100; cfg.PerPersonDay = 100 }

	t.Run("A yes, B yes later: A still answered", func(t *testing.T) {
		c := newClock()
		s := newService(t, &fakeAnswerer{}, c, big)
		set(s, ConsentYes, 1000) // device A
		set(s, ConsentYes, 2000) // device B
		if !ask(s, c, 1000) || !ask(s, c, 2000) {
			t.Fatal("a device that said yes is not answered")
		}
		if turns(s) != 4 {
			t.Fatalf("thread %d turns", turns(s))
		}
		set(s, ConsentYes, 1500) // an older yes arriving late changes nothing
		if !ask(s, c, 2000) {
			t.Fatal("a late older yes broke the current one")
		}
	})
	t.Run("B off: A dropped", func(t *testing.T) {
		c := newClock()
		s := newService(t, &fakeAnswerer{}, c, big)
		set(s, ConsentYes, 1000)
		set(s, ConsentYes, 2000)
		ask(s, c, 1000)
		set(s, ConsentOff, 3000) // device B turns AI Answers off
		if turns(s) != 0 {
			t.Fatal("off kept the thread")
		}
		if ask(s, c, 1000) || ask(s, c, 2000) {
			t.Fatal("answered after off")
		}
		// A yes after the off works only for questions at or after it.
		set(s, ConsentYes, 4000)
		if ask(s, c, 1000) {
			t.Fatal("a question older than the withdrawal was answered")
		}
		if !ask(s, c, 4000) {
			t.Fatal("the new yes is not answered")
		}
	})
	t.Run("off with an older clock still wins", func(t *testing.T) {
		c := newClock()
		s := newService(t, &fakeAnswerer{}, c, big)
		set(s, ConsentYes, 5000) // device A, clock ahead
		ask(s, c, 5000)
		set(s, ConsentNo, 1000) // device B, clock behind
		if turns(s) != 0 || ask(s, c, 5000) {
			t.Fatal("an off with an older epoch did not win")
		}
		// The withdrawal epoch stays after a later yes.
		set(s, ConsentYes, 3000)
		if ask(s, c, 900) {
			t.Fatal("a question older than the withdrawal was answered")
		}
		if !ask(s, c, 3000) {
			t.Fatal("a yes after the withdrawal is not answered")
		}
	})
	t.Run("provider change", func(t *testing.T) {
		c := newClock()
		s := newService(t, &fakeAnswerer{}, c, big)
		set(s, ConsentYes, 1000)
		ask(s, c, 1000)
		if err := s.SetConsent(ctx, "acct", Consent{Provider: ProviderGemini, State: ConsentYes, Epoch: 2000}); err != nil {
			t.Fatal(err)
		}
		if turns(s) != 0 || ask(s, c, 2000) {
			t.Fatal("a yes for another provider kept the thread or answered for this one")
		}
	})
	t.Run("bad state", func(t *testing.T) {
		c := newClock()
		s := newService(t, &fakeAnswerer{}, c, nil)
		if err := s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: "maybe", Epoch: 5}); err == nil {
			t.Fatal("bad state accepted")
		}
	})
}

func TestThreadLimitsAndExpiry(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, func(cfg *Config) { cfg.PerPersonMinute = 100; cfg.PerPersonDay = 100 })
	consent(t, s, "acct", 1)
	for i := 0; i < 5; i++ {
		c.Add(time.Second)
		if out, _ := s.Handle(ctx, question(c, "acct", fmt.Sprintf("where are my favorites %d", i))); !out.Send {
			t.Fatal("not answered")
		}
	}
	c.Add(time.Second)
	s.Handle(ctx, question(c, "acct", "and the reading list?"))
	req := f.lastRequest()
	if got := len(req.Turns); got != MaxThreadTurns+1 {
		t.Fatalf("turns sent %d, want %d", got, MaxThreadTurns+1)
	}
	if req.Turns[0].Role != "user" || req.Turns[len(req.Turns)-1].Text != "and the reading list?" {
		t.Fatalf("turn order %+v", req.Turns)
	}
	c.Add(ThreadLifetime + time.Second)
	if _, err := s.Status(ctx); err != nil {
		t.Fatal(err)
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns`).Scan(&n)
	if n != 0 {
		t.Fatalf("%d turns left after 24 h", n)
	}
}

func TestThreadTokenCap(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	long := ""
	for EstimateTokens(long) < 900 {
		long += "Favorites are Plain's bookmarks. "
	}
	f := &fakeAnswerer{reply: func(Request) (Reply, error) {
		return Reply{Kind: KindAnswer, Text: "Favorites.", Usage: Usage{In: 100, Out: 5}}, nil
	}}
	s := newService(t, f, c, func(cfg *Config) { cfg.PerPersonMinute = 100 })
	consent(t, s, "acct", 1)
	for i := 0; i < 3; i++ {
		c.Add(time.Second)
		s.remember(ctx, Question{Account: "acct", Provider: ProviderOpenAI, Epoch: 1}, long, "Favorites.", flowWrite{}, c.Now())
	}
	c.Add(time.Second)
	th, _ := s.thread(ctx, "acct", 1, c.Now())
	total := 0
	for _, t := range th {
		total += EstimateTokens(t.Text)
	}
	if total > MaxThreadTokens || len(th) == 0 || th[0].Role != "user" {
		t.Fatalf("thread %d turns, %d tokens", len(th), total)
	}
}

func TestCapsUnderConcurrency(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{delay: 50 * time.Millisecond}
	s := newService(t, f, c, func(cfg *Config) { cfg.PerPersonMinute = 1000; cfg.PerPersonDay = 1000 })
	for i := 0; i < 30; i++ {
		consent(t, s, fmt.Sprint("acct", i), 1)
	}
	var wg sync.WaitGroup
	for i := 0; i < 30; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			if _, err := s.Handle(ctx, question(c, fmt.Sprint("acct", i), "where are my favorites")); err != nil {
				t.Error(err)
			}
		}(i)
	}
	wg.Wait()
	if p := f.peak.Load(); p > DefaultMaxConcurrent {
		t.Fatalf("%d calls at once", p)
	}
	st, _ := s.Status(ctx)
	if st.InFlight != 0 || st.DroppedToday+int(f.calls.Load()) != 30 {
		t.Fatalf("status %+v, calls %d", st, f.calls.Load())
	}
}

// 20 questions a minute and 100 a day (owner, 2026-12-21), each limit with
// its own stage: the minute's ends by itself, the day's does not.
func TestPerPersonCaps(t *testing.T) {
	if DefaultPerPersonMinute != 20 || DefaultPerPersonDay != 100 {
		t.Fatalf("defaults %d a minute, %d a day", DefaultPerPersonMinute, DefaultPerPersonDay)
	}
	ctx := context.Background()
	c := newClock()
	y, m, d := c.Now().UTC().Date()
	c.t = time.Date(y, m, d+1, 12, 0, 0, 0, time.UTC) // midday: the test stays inside one day
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	ask := func(account string) Outcome {
		out, err := s.Handle(ctx, question(c, account, "where are my favorites"))
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	for sent := 0; sent < DefaultPerPersonDay; {
		for i := 0; i < DefaultPerPersonMinute; i++ {
			if out := ask("acct"); !out.Send {
				t.Fatalf("question %d of the day, %d of the minute: stopped at %s", sent+1, i+1, out.Stop)
			}
			sent++
		}
		want := StageRateMinute
		if sent == DefaultPerPersonDay {
			want = StageRate // both limits reached: the day's
		}
		if out := ask("acct"); out.Send || out.Stop != want {
			t.Fatalf("after %d: sent %v, stopped at %q, want %q", sent, out.Send, out.Stop, want)
		}
		c.Add(time.Minute + time.Second)
	}
	if out := ask("acct"); out.Send || out.Stop != StageRate {
		t.Fatalf("a new minute past the day limit: %+v", out)
	}
	consent(t, s, "other", 1)
	if !ask("other").Send {
		t.Fatal("another person was capped")
	}
}

func TestBudgetCapsHoldWithWorstCase(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	// A budget for about two worst cases: the third reservation must fail even
	// though actual usage is tiny, until earlier calls settle below it.
	f := &fakeAnswerer{reply: func(Request) (Reply, error) {
		return Reply{Kind: KindAnswer, Text: "Favorites.", Usage: Usage{In: 1, Out: 1}}, nil
	}}
	s := newService(t, f, c, func(cfg *Config) { cfg.TotalDay = 1000; cfg.PerPersonDay = 1000; cfg.PerPersonMinute = 1000 })
	req := BuildRequest(seedHelp(t), "where are my favorites", "en", nil)
	worst := s.attemptWorst(req) * MaxAttempts
	if worst <= 0 {
		t.Fatal("no worst case")
	}
	s.cfg.DailyUSD = float64(2*worst+worst/2) / 1e9
	consent(t, s, "acct", 1)
	// Hold two reservations open by hand.
	id1, _, _, _ := s.reserve(ctx, question(c, "acct", "q"), nil, req, c.Now())
	id2, _, _, _ := s.reserve(ctx, question(c, "acct", "q"), nil, req, c.Now())
	id3, _, _, _ := s.reserve(ctx, question(c, "acct", "q"), nil, req, c.Now())
	if id1 == 0 || id2 == 0 || id3 != 0 {
		t.Fatalf("reservations %d %d %d", id1, id2, id3)
	}
	s.settle(ctx, false, id1, 10)
	if id, _, _, _ := s.reserve(ctx, question(c, "acct", "q"), nil, req, c.Now()); id == 0 {
		t.Fatal("settled spend did not free the budget")
	}
	// The monthly cap holds across days.
	s.cfg.DailyUSD = 100
	s.cfg.MonthlyUSD = float64(3*worst) / 1e9
	if id, _, _, _ := s.reserve(ctx, question(c, "acct", "q"), nil, req, c.Now()); id != 0 {
		t.Fatal("monthly cap did not hold")
	}
	st, _ := s.Status(ctx)
	if st.SpendTodayCents < 1 || st.SpendMonthCents < st.SpendTodayCents {
		t.Fatalf("status %+v", st)
	}
}

func TestTotalDayCap(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, func(cfg *Config) { cfg.TotalDay = 3 })
	sent := 0
	for i := 0; i < 5; i++ {
		acct := fmt.Sprint("a", i)
		consent(t, s, acct, 1)
		if out, _ := s.Handle(ctx, question(c, acct, "where are my favorites")); out.Send {
			sent++
		}
	}
	if sent != 3 {
		t.Fatalf("%d answers, cap 3", sent)
	}
}

func TestForgetAccount(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	f := &fakeAnswerer{}
	s := newService(t, f, c, nil)
	consent(t, s, "acct", 1)
	s.Handle(ctx, question(c, "acct", "where are my favorites"))
	before, _ := s.Status(ctx)
	if err := s.ForgetAccount(ctx, "acct"); err != nil {
		t.Fatal(err)
	}
	var turns, consents, named int
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_turns`).Scan(&turns)
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_consent`).Scan(&consents)
	s.db.QueryRow(`SELECT COUNT(*) FROM assist_calls WHERE account = 'acct'`).Scan(&named)
	if turns+consents+named != 0 {
		t.Fatalf("left %d turns, %d consents, %d named calls", turns, consents, named)
	}
	after, _ := s.Status(ctx)
	if after.SpendTodayCents != before.SpendTodayCents || after.CallsToday != before.CallsToday {
		t.Fatal("forgetting an account changed the spend")
	}
	if out, _ := s.Handle(ctx, question(c, "acct", "where are my favorites")); out.Send {
		t.Fatal("answered without consent after forget")
	}
}

func TestNewRefusesUnpricedModel(t *testing.T) {
	_, err := New(openDB(t), Config{Provider: ProviderOpenAI, Model: "gpt-unknown", Key: "k"}, nil)
	if err == nil {
		t.Fatal("unpriced model accepted")
	}
}

// No key (PLAIN_TEAM_AI_KEY absent): the bot still starts, with cloud
// answers off; nothing is sent and Status says so.
func TestNewWithoutKeyRunsOff(t *testing.T) {
	c := newClock()
	s, err := New(openDB(t), Config{Provider: ProviderOpenAI, Key: "", Help: SeedSource{H: seedHelp(t)}, Logf: func(string, ...any) {}}, c.Now)
	if err != nil {
		t.Fatalf("no key refused the start: %v", err)
	}
	consent(t, s, "acct", 1)
	if out, err := s.Handle(context.Background(), question(c, "acct", "where are my favorites")); err != nil || out.Send {
		t.Fatalf("answered without a key: %+v %v", out, err)
	}
	st, err := s.Status(context.Background())
	if err != nil || st.State != "unset" {
		t.Fatalf("status %+v %v", st, err)
	}
}

func TestConfigFromEnv(t *testing.T) {
	t.Setenv("PLAIN_TEAM_AI_PROVIDER", "anthropic")
	t.Setenv("PLAIN_TEAM_AI_MODEL", "")
	t.Setenv("PLAIN_TEAM_AI_KEY", "secret-key")
	t.Setenv("PLAIN_TEAM_HELP_DIR", "/help")
	t.Setenv("PLAIN_TEAM_AI_DAILY_USD", "0.25")
	t.Setenv("PLAIN_TEAM_AI_MONTHLY_USD", "not a number")
	c := ConfigFromEnv()
	if c.Provider != "anthropic" || c.Key != "secret-key" || c.Off || c.HelpDir != "/help" || c.DailyUSD != 0.25 || c.MonthlyUSD != 0 {
		t.Fatalf("%+v", c)
	}
	if strings.Contains(c.String(), "secret-key") || strings.Contains(fmt.Sprint(c), "secret-key") {
		t.Fatal("formatting leaks the key")
	}
}

// The volume knobs (§8.5): read in range, ignored out of range, and the
// bot's question workers follow the call cap.
func TestConfigVolumeKnobs(t *testing.T) {
	t.Setenv("PLAIN_TEAM_AI_CONCURRENCY", "12")
	t.Setenv("PLAIN_TEAM_AI_TOTAL_DAY", "5000")
	if c := ConfigFromEnv(); c.MaxConcurrent != 12 || c.TotalDay != 5000 || c.Workers() != 12 {
		t.Fatalf("%+v", c)
	}
	for _, bad := range []string{"0", "17", "-3", "many"} {
		t.Setenv("PLAIN_TEAM_AI_CONCURRENCY", bad)
		t.Setenv("PLAIN_TEAM_AI_TOTAL_DAY", bad+"0000")
		if c := ConfigFromEnv(); c.Workers() != DefaultMaxConcurrent || c.TotalDay != 0 {
			t.Fatalf("%s: %+v", bad, c)
		}
	}
	t.Setenv("PLAIN_TEAM_AI_CONCURRENCY", "")
	t.Setenv("PLAIN_TEAM_AI_TOTAL_DAY", "")
	if c := ConfigFromEnv(); c.Workers() != DefaultMaxConcurrent {
		t.Fatalf("%+v", c)
	}
}
