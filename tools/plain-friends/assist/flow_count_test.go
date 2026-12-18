package assist

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// The server counts a flow's questions by what the reply does, not by the
// kind the model gave it: an answer that still asks something and a device
// ask both use one of the MaxFlowQuestions questions.
func TestFlowCountsQuestionsNotKinds(t *testing.T) {
	h := devHelp(t)
	var flow HelpArticle
	for _, a := range h.Articles {
		if a.ID == "fix-downloads" {
			flow = a
		}
	}
	turns := []Turn{{"user", "my download is gone"}, {"assistant", "Did you save it to Files?"}, {"user", "no"}}
	req := Request{Lang: "en", Turns: turns, Articles: []Article{flow.forModel("en")}, Flow: &Flow{ID: "fix-downloads", Asked: 2}, DeviceAsk: true}
	asking := Reply{Kind: KindAnswer, Text: "Downloads go to Files. Is it in the Downloads folder there?"}
	plain := Reply{Kind: KindAnswer, Text: "Downloads go to Files, in the Downloads folder."}

	c := Check(asking, req, h)
	if !c.Send || c.Kind != KindAnswer || !c.Asks || c.Offer != OfferReport {
		t.Errorf("an answer that asks, in an open flow: %+v", c)
	}
	if nf := nextFlow(req, c); nf == nil || nf.Asked != 3 {
		t.Errorf("the answer's question was not counted: %+v", nf)
	}
	if c := Check(plain, req, h); c.Asks || nextFlow(req, c) != nil {
		t.Errorf("an answer that asks nothing kept the flow: %+v", c)
	}
	// No open flow: an answer's question opens none.
	first := Request{Lang: "en", Turns: []Turn{{"user", "my download failed"}}, Articles: []Article{flow.forModel("en")}}
	if c := Check(asking, first, h); c.Asks || nextFlow(first, c) != nil {
		t.Errorf("an answer opened a flow: %+v", c)
	}
	// Spanish questions count too.
	if !asksBack("Las descargas van a Archivos. ¿Está en la carpeta Descargas?") || asksBack("Las descargas van a Archivos.") {
		t.Error("asksBack in Spanish")
	}
	if !asksBack(`Does it say "Can't connect?"`) {
		t.Error("asksBack before a closing quote")
	}

	// Spent: the question goes from an answer; an answer that is only a
	// question, and a device ask, end the flow.
	req.Flow.Asked = MaxFlowQuestions
	c = Check(asking, req, h)
	if !c.Send || c.Kind != KindAnswer || c.Asks || c.Text != "Downloads go to Files." || nextFlow(req, c) != nil {
		t.Errorf("a fifth question in an answer: %+v", c)
	}
	for _, r := range []Reply{
		{Kind: KindAnswer, Text: "Is it in the Downloads folder in Files?"},
		{Kind: KindDevice, Reason: ReasonProblem},
	} {
		c := Check(r, req, h)
		if !c.Send || c.Kind != KindReport || c.Reason != reasonFlowEnd || c.Offer != OfferReport || c.Text != h.Line("flowEnd", "en") {
			t.Errorf("%s after the last question: %+v", r.Kind, c)
		}
		if nextFlow(req, c) != nil {
			t.Errorf("%s: the ended flow stays open", r.Kind)
		}
	}
	// A device ask with questions left counts as one.
	req.Flow.Asked = MaxFlowQuestions - 1
	c = Check(Reply{Kind: KindDevice, Reason: ReasonProblem}, req, h)
	if c.Kind != KindDevice {
		t.Fatalf("device ask: %+v", c)
	}
	if nf := nextFlow(req, c); nf == nil || nf.Asked != MaxFlowQuestions {
		t.Errorf("the device ask was not counted: %+v", nf)
	}
}

// flowService is a service on the dev help whose canned reply is next's.
func flowService(t *testing.T, next func(Request) Reply) (*Service, *fakeAnswerer, *clock, *Help) {
	t.Helper()
	c := newClock()
	h := devHelp(t)
	f := &fakeAnswerer{reply: func(req Request) (Reply, error) { return next(req), nil }}
	s := newService(t, f, c, func(cfg *Config) {
		cfg.Help = SeedSource{H: h}
		cfg.PerPersonMinute, cfg.PerPersonDay = 100, 100
	})
	consent(t, s, "acct", 1)
	return s, f, c, h
}

// Answers that still ask, and a device ask, walk the stored flow to its end
// as questions back do.
func TestFlowCapCountsAnswersAndAsks(t *testing.T) {
	ctx := context.Background()
	var reply Reply
	s, f, c, h := flowService(t, func(Request) Reply { return reply })
	ask := func(text string, canDevice bool) Outcome {
		t.Helper()
		c.Add(time.Second)
		q := question(c, "acct", text)
		q.CanDevice = canDevice
		out, err := s.Handle(ctx, q)
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	reply = Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}
	if out := ask("my message won't send", false); out.Kind != KindClarify {
		t.Fatalf("first: %+v", out)
	}
	reply = Reply{Kind: KindAnswer, Text: "Messages wait for the connection. Is Wi-Fi on?"}
	for i, text := range []string{"no", "nope"} {
		if out := ask(text, false); !out.Send || out.Kind != KindAnswer || out.Offer != OfferReport {
			t.Fatalf("answer %d: %+v", i+1, out)
		}
		if req := f.lastRequest(); req.Flow == nil || req.Flow.Asked != i+1 {
			t.Fatalf("answer %d: flow %+v", i+1, req.Flow)
		}
	}
	// The fourth question is a device ask: it counts.
	reply = Reply{Kind: KindDevice, Reason: ReasonProblem}
	if out := ask("still no", true); out.Kind != KindDevice {
		t.Fatalf("device ask: %+v", out)
	}
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl == nil || fl.Asked != MaxFlowQuestions {
		t.Fatalf("after the ask: %+v %v", fl, err)
	}
	// A fifth, as an answer that is only a question: the flow ends.
	reply = Reply{Kind: KindAnswer, Text: "Does it send on mobile data?"}
	out := ask("I'd rather not share", false)
	if !out.Send || out.Kind != KindReport || out.AI || out.Text != h.Line("flowEnd", "en") {
		t.Fatalf("the fifth question went: %+v", out)
	}
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl != nil {
		t.Fatalf("the ended flow is open: %+v %v", fl, err)
	}
}

// Two questions at once from one person, with one question left in the
// flow: only one of the replies asks it; the other ends the flow.
func TestFlowCountIsAtomic(t *testing.T) {
	ctx := context.Background()
	var racing atomic.Bool
	var arrived atomic.Int32
	both := make(chan struct{})
	var once sync.Once
	s, _, c, h := flowService(t, func(Request) Reply {
		if racing.Load() {
			if arrived.Add(1) == 2 {
				once.Do(func() { close(both) })
			}
			select {
			case <-both:
			case <-time.After(5 * time.Second):
			}
		}
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}
	})
	for _, text := range []string{"my message won't send", "no", "nope"} {
		c.Add(time.Second)
		if out, err := s.Handle(ctx, question(c, "acct", text)); err != nil || out.Kind != KindClarify {
			t.Fatalf("%q: %+v %v", text, out, err)
		}
	}
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl == nil || fl.Asked != MaxFlowQuestions-1 {
		t.Fatalf("before the race: %+v %v", fl, err)
	}
	racing.Store(true)
	c.Add(time.Second)
	var wg sync.WaitGroup
	outs := make([]Outcome, 2)
	errs := make([]error, 2)
	for i, text := range []string{"still no", "not that either"} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			outs[i], errs[i] = s.Handle(ctx, question(c, "acct", text))
		}()
	}
	wg.Wait()
	select {
	case <-both:
	default:
		t.Fatal("the two questions were not answered at once")
	}
	questions, ends := 0, 0
	for i, out := range outs {
		switch {
		case errs[i] != nil:
			t.Fatal(errs[i])
		case out.Send && out.Kind == KindClarify:
			questions++
		case out.Send && out.Kind == KindReport && out.Text == h.Line("flowEnd", "en"):
			ends++
		default:
			t.Fatalf("reply %d: %+v", i, out)
		}
	}
	if questions != 1 || ends != 1 {
		t.Fatalf("%d questions and %d flow ends: both counted as the last question", questions, ends)
	}
	if fl, err := s.openFlow(ctx, "acct", c.Now()); err != nil || fl != nil {
		t.Fatalf("the flow is still open: %+v %v", fl, err)
	}
}
