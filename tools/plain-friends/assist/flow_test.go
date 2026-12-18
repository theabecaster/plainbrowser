package assist

import (
	"context"
	"strings"
	"testing"
	"time"
)

func flowIDs(arts []HelpArticle) (flows, others []string) {
	for _, a := range arts {
		if a.Kind == KindFix {
			flows = append(flows, a.ID)
		} else {
			others = append(others, a.ID)
		}
	}
	return
}

// A flow rides along: the three articles that are not flows stay as they were
// without the flows, and at most one flow joins them.
func TestFlowRidesAlong(t *testing.T) {
	h := devHelp(t)
	var plain []HelpArticle
	for _, a := range h.Articles {
		if a.Kind != KindFix {
			plain = append(plain, a)
		}
	}
	bare := &Help{Articles: plain, index: newBM25(plain, false)}
	n := 0
	for _, q := range []string{
		"my message won't send", "mi mensaje no se envía", "a site looks broken", "where are my downloads",
		"no notifications from Plain", "how do I reopen a closed tab", "how do i find one tab out of like fifty",
		"arriba de mis chats sale un aviso de que no hay conexion", "plain crashed", "my friend can't find me",
	} {
		got := h.Retrieve(q, "")
		flows, others := flowIDs(got)
		_, want := flowIDs(bare.Retrieve(q, ""))
		if strings.Join(others, ",") != strings.Join(want, ",") {
			t.Errorf("%q: articles %v, want %v as without the flows", q, others, want)
		}
		if len(flows) > 1 {
			t.Errorf("%q: %d flows", q, len(flows))
		}
		n += len(flows)
	}
	if n < 6 {
		t.Errorf("only %d of the problem questions got their flow", n)
	}
	if flows, _ := flowIDs(h.Retrieve("my message won't send", "")); len(flows) != 1 || flows[0] != "fix-message-wont-send" {
		t.Errorf("message won't send: flows %v", flows)
	}
}

// The flow walks one question a turn, is kept with the thread, and the server
// ends it after MaxFlowQuestions with the report offer, never a fifth question.
func TestFlowWalksAndEnds(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	h := devHelp(t)
	f := &fakeAnswerer{reply: func(req Request) (Reply, error) {
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?", Usage: Usage{In: 1500, Out: 20}}, nil
	}}
	s := newService(t, f, c, func(cfg *Config) {
		cfg.Help = SeedSource{H: h}
		cfg.PerPersonMinute, cfg.PerPersonDay = 100, 100
	})
	consent(t, s, "acct", 1)
	ask := func(text string) Outcome {
		t.Helper()
		c.Add(time.Second)
		out, err := s.Handle(ctx, question(c, "acct", text))
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	if out := ask("my message won't send"); !out.Send || out.Kind != KindClarify {
		t.Fatalf("first: %+v", out)
	}
	if f.lastRequest().Flow != nil {
		t.Fatal("a flow open before any question")
	}
	for i, text := range []string{"no", "nope", "still no"} {
		out := ask(text)
		req := f.lastRequest()
		if req.Flow == nil || req.Flow.ID != "fix-message-wont-send" || req.Flow.Asked != i+1 {
			t.Fatalf("turn %d: flow %+v", i+2, req.Flow)
		}
		if req.Articles[0].ID != "fix-message-wont-send" {
			t.Fatalf("turn %d: the flow is not pinned first: %v", i+2, req.Articles[0].ID)
		}
		if !strings.Contains(Prompt(req), `<flow article="fix-message-wont-send"`) {
			t.Fatalf("turn %d: no <flow> in the prompt", i+2)
		}
		if !out.Send || out.Kind != KindClarify || out.Offer != OfferReport {
			t.Fatalf("turn %d: a question back while the flow has questions left: %+v", i+2, out)
		}
	}
	out := ask("not that either")
	if req := f.lastRequest(); req.Flow == nil || req.Flow.Asked != MaxFlowQuestions {
		t.Fatalf("last: flow %+v", req.Flow)
	}
	if !out.Send || out.Kind != KindReport || out.Offer != OfferReport || out.AI || out.Text != h.Line("flowEnd", "en") {
		t.Fatalf("the fifth question went: %+v", out)
	}
	ask("ok thanks")
	if req := f.lastRequest(); req.Flow != nil {
		t.Fatalf("the ended flow is still open: %+v", req.Flow)
	}
}

// An answer ends the flow; a thread past its lifetime keeps none.
func TestFlowEndsWithAnAnswerAndTheThread(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	h := devHelp(t)
	kind := KindClarify
	f := &fakeAnswerer{reply: func(req Request) (Reply, error) {
		if kind == KindClarify {
			return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}, nil
		}
		return Reply{Kind: KindAnswer, Text: "That's how Plain works: it waits for the connection."}, nil
	}}
	s := newService(t, f, c, func(cfg *Config) {
		cfg.Help = SeedSource{H: h}
		cfg.PerPersonMinute, cfg.PerPersonDay = 100, 100
	})
	consent(t, s, "acct", 1)
	c.Add(time.Second)
	s.Handle(ctx, question(c, "acct", "my message won't send"))
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl == nil || fl.Asked != 1 {
		t.Fatalf("open flow %+v %v", fl, err)
	}
	c.Add(ThreadLifetime + time.Second)
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl != nil {
		t.Fatalf("a flow past the thread's lifetime: %+v %v", fl, err)
	}
	s.Handle(ctx, question(c, "acct", "my message won't send again"))
	kind = KindAnswer
	c.Add(time.Second)
	s.Handle(ctx, question(c, "acct", "yes there is"))
	if req := f.lastRequest(); req.Flow == nil {
		t.Fatal("the reply lost its flow")
	}
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl != nil {
		t.Fatalf("an answer left the flow open: %+v %v", fl, err)
	}
	if fl, err := s.openFlow(ctx, "nobody", c.Now()); err != nil || fl != nil {
		t.Fatalf("no thread: %+v %v", fl, err)
	}
}

func TestCheckFlow(t *testing.T) {
	h := devHelp(t)
	var flow HelpArticle
	for _, a := range h.Articles {
		if a.ID == "fix-downloads" {
			flow = a
		}
	}
	clarify := Reply{Kind: KindClarify, Text: "Did the download finish?"}
	asked := []Turn{{"user", "my download is gone"}, {"assistant", "Did you save it to Files?"}, {"user", "no"}}
	// No flow: a second question in a row is the not-sure line.
	if c := Check(clarify, Request{Lang: "en", Turns: asked}, h); c.Kind != KindUnknown {
		t.Errorf("no flow, asked back again: %+v", c)
	}
	// Opening a flow is an ordinary question back: never right after the
	// model's own question.
	if c := Check(clarify, Request{Lang: "en", Turns: asked, Articles: []Article{flow.forModel("en")}}, h); c.Kind != KindUnknown {
		t.Errorf("a flow opened right after a question: %+v", c)
	}
	// An open flow with questions left: it may ask, and the question keeps
	// the report one tap away whatever offer the model gave.
	req := Request{Lang: "en", Turns: asked, Articles: []Article{flow.forModel("en")}, Flow: &Flow{ID: "fix-downloads", Asked: 2}}
	if c := Check(clarify, req, h); !c.Send || c.Kind != KindClarify || !c.Model || c.Offer != OfferReport {
		t.Errorf("open flow: %+v", c)
	}
	first := Request{Lang: "en", Turns: []Turn{{"user", "my download failed"}}, Articles: []Article{flow.forModel("en")}}
	if c := Check(clarify, first, h); !c.Send || c.Kind != KindClarify || c.Offer != OfferReport {
		t.Errorf("a flow's first question: %+v", c)
	}
	if c := Check(clarify, Request{Lang: "en", Turns: []Turn{{"user", "where is X or Y"}}}, h); c.Offer != "" {
		t.Errorf("an ordinary question back got the report offer: %+v", c)
	}
	if nf := nextFlow(req, Check(clarify, req, h)); nf == nil || nf.Asked != 3 {
		t.Errorf("next flow %+v", nf)
	}
	// Spent: the flowEnd line, in the person's language.
	req.Flow.Asked, req.Lang = MaxFlowQuestions, "es"
	c := Check(clarify, req, h)
	if !c.Send || c.Kind != KindReport || c.Offer != OfferReport || c.Model || c.Text != h.Line("flowEnd", "es") || c.Reason != reasonFlowEnd {
		t.Errorf("spent flow: %+v", c)
	}
	if nextFlow(req, c) != nil {
		t.Error("the ended flow stays open")
	}
	// A device ask is a question too: it counts.
	req.Flow.Asked = 2
	if nf := nextFlow(req, Checked{Send: true, Kind: KindDevice}); nf == nil || nf.Asked != 3 {
		t.Errorf("device ask: %+v", nf)
	}
	// A flow among the articles opens at 1 with the model's question.
	open := Request{Lang: "en", Articles: []Article{flow.forModel("en")}}
	if nf := nextFlow(open, Checked{Send: true, Kind: KindClarify, Model: true, Asks: true}); nf == nil || nf.ID != "fix-downloads" || nf.Asked != 1 {
		t.Errorf("open: %+v", nf)
	}
	// Never a flow on a broad question.
	if flowMayAsk(Request{Lang: "en", Articles: []Article{{ID: TourArticle}}}) {
		t.Error("a broad question may ask")
	}
}

// A broad question ends an open flow: the tour answers it, first.
func TestBroadQuestionEndsTheFlow(t *testing.T) {
	h := devHelp(t)
	q := "what can you do"
	req := Request{Lang: "en", Turns: []Turn{{"user", q}}, Flow: &Flow{ID: "fix-downloads", Asked: 1}}
	req.useArticles(h, h.Retrieve(q, ""), q)
	if len(req.Articles) == 0 || req.Articles[0].ID != TourArticle {
		t.Fatalf("not a broad question to this help: %v", req.Articles)
	}
	req.pinFlow(h, q)
	if req.Flow != nil || req.Articles[0].ID != TourArticle {
		t.Fatalf("the flow outranked the tour: %+v %s", req.Flow, req.Articles[0].ID)
	}
}

// A device ask's one more call answers in the flow its ask left open, not
// the newest answer's.
func TestAskFlow(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	s := newService(t, &fakeAnswerer{}, c, nil)
	at := c.Now().Unix()
	res, err := s.db.Exec(`INSERT INTO assist_turns (account, epoch, role, text, at, flow, flow_asked) VALUES ('acct', 1, 'assistant', 'May I see your version?', ?, 'fix-downloads', 2)`, at)
	if err != nil {
		t.Fatal(err)
	}
	aturn, _ := res.LastInsertId()
	s.db.Exec(`INSERT INTO assist_turns (account, epoch, role, text, at) VALUES ('acct', 1, 'assistant', 'Something else.', ?)`, at+1)
	if _, err := s.db.Exec(`INSERT INTO assist_asks (qid, account, device, epoch, provider, build, lang, reason, uturn, aturn, at) VALUES ('q1', 'acct', 'd1', 1, 'openai', 1, 'en', 'problem', 0, ?, ?)`, aturn, at); err != nil {
		t.Fatal(err)
	}
	if f, err := s.askFlow(ctx, "acct", "q1"); err != nil || f == nil || f.ID != "fix-downloads" || f.Asked != 2 {
		t.Fatalf("ask flow %+v %v", f, err)
	}
	if f, err := s.openFlow(ctx, "acct", c.Now()); err != nil || f != nil {
		t.Fatalf("the newest answer left none: %+v %v", f, err)
	}
	if f, err := s.askFlow(ctx, "other", "q1"); err != nil || f != nil {
		t.Fatalf("another account's ask: %+v %v", f, err)
	}
}

// A database whose start stopped between the two flow columns gets the second.
func TestFlowColumnsMigrate(t *testing.T) {
	db := openDB(t)
	if _, err := db.Exec(`CREATE TABLE assist_turns (id INTEGER PRIMARY KEY AUTOINCREMENT, account TEXT NOT NULL, epoch INTEGER NOT NULL,
		role TEXT NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL, flow TEXT NOT NULL DEFAULT '')`); err != nil {
		t.Fatal(err)
	}
	c := newClock()
	cfg := Config{Help: SeedSource{H: seedHelp(t)}, Answerer: &fakeAnswerer{}, Logf: func(string, ...any) {}}
	if _, err := New(db, cfg, c.Now); err != nil {
		t.Fatal(err)
	}
	var n int
	db.QueryRow(`SELECT COUNT(*) FROM pragma_table_info('assist_turns') WHERE name = 'flow_asked'`).Scan(&n)
	if n != 1 {
		t.Fatal("flow_asked missing")
	}
}

func TestEvalFlowHistory(t *testing.T) {
	turns, _, err := EvalHistory([][]string{{"user", "my download is gone"}, {"assistant", "Did it finish?"}, {"flow", "fix-downloads", "1"}, {"user", "no"}})
	if err != nil {
		t.Fatal(err)
	}
	if f := evalFlow(turns); f == nil || f.ID != "fix-downloads" || f.Asked != 1 {
		t.Fatalf("flow %+v", f)
	}
	turns, _, _ = EvalHistory([][]string{{"user", "a"}, {"assistant", "b?"}, {"flow", "fix-downloads", "2"}, {"user", "c"}, {"assistant", "d"}})
	if f := evalFlow(turns); f != nil {
		t.Fatalf("a later answer kept the flow: %+v", f)
	}
	for _, bad := range [][]string{{"flow", "fix-downloads", "0"}, {"flow", "fix-downloads", "5"}, {"flow", "", "1"}, {"flow", "fix-downloads"}} {
		if _, _, err := EvalHistory([][]string{{"user", "a"}, bad}); err == nil {
			t.Errorf("%v accepted", bad)
		}
	}
}

func TestFlowArticlesInThePrompt(t *testing.T) {
	h := devHelp(t)
	var req Request
	req.Lang = "en"
	req.useArticles(h, h.Retrieve("my message won't send", ""), "my message won't send")
	p := Prompt(req)
	if !strings.Contains(p, `kind="fix"`) {
		t.Error("no flow marked in the prompt")
	}
	if !strings.Contains(p, "[design]") || strings.Contains(p, "[design:") {
		t.Error("the flow's marks are not the bare ones the instructions name")
	}
	if !strings.Contains(Instructions, "Troubleshooting") {
		t.Error("no Troubleshooting section")
	}
	sec := Instructions[strings.Index(Instructions, "\nTroubleshooting\n"):]
	sec = sec[:strings.Index(sec, "\nVersions\n")]
	for _, w := range []string{"Abe", "AI provider", "OpenAI", "Anthropic"} {
		if strings.Contains(sec, w) {
			t.Errorf("the Troubleshooting section names %q", w)
		}
	}
}
