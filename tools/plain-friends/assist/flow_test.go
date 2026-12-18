package assist

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

// devHelp is the committed dev bundle, which has the flows (docs/help/fix-*.md).
func devHelp(t testing.TB) *Help {
	t.Helper()
	data, err := os.ReadFile("../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	h, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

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
		if !out.Send || out.Kind != KindClarify {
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
	// An open flow with questions left: it may ask.
	req := Request{Lang: "en", Turns: asked, Articles: []HelpArticle{flow}, Flow: &Flow{ID: "fix-downloads", Asked: 2}}
	if c := Check(clarify, req, h); !c.Send || c.Kind != KindClarify || !c.Model {
		t.Errorf("open flow: %+v", c)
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
	// A device ask keeps the flow as it is.
	req.Flow.Asked = 2
	if nf := nextFlow(req, Checked{Send: true, Kind: KindDevice}); nf == nil || nf.Asked != 2 {
		t.Errorf("device ask: %+v", nf)
	}
	// A flow among the articles opens at 1 with the model's question.
	open := Request{Lang: "en", Articles: []HelpArticle{flow}}
	if nf := nextFlow(open, Checked{Send: true, Kind: KindClarify, Model: true}); nf == nil || nf.ID != "fix-downloads" || nf.Asked != 1 {
		t.Errorf("open: %+v", nf)
	}
	// Never a flow on a broad question.
	if flowMayAsk(Request{Lang: "en", Articles: []HelpArticle{{ID: TourArticle}}}) {
		t.Error("a broad question may ask")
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
	for _, w := range []string{"Abe", "AI provider", "OpenAI", "Anthropic"} {
		if strings.Contains(Instructions[strings.Index(Instructions, "Troubleshooting"):], w) {
			t.Errorf("the Troubleshooting section names %q", w)
		}
	}
}
