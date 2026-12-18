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

// A spent flow takes the question off the end of any model reply; a question
// before other words ends the flow (the words may lean on it).
func TestFlowDropsQuestions(t *testing.T) {
	for _, tc := range []struct{ in, out string }{
		{"Try again. Does it send now?", "Try again."},
		{"Prueba otra vez. ¿Funciona ahora?", "Prueba otra vez."},
		{"Is Wi-Fi on? If so, try again.", ""},
		{`Does it say "Can't connect?" Try again.`, ""},
		{"¿Está el Wi-Fi activado? Si es así, prueba otra vez.", ""},
		{"Is Wi-Fi on?", ""},
	} {
		if got := dropQuestions(tc.in); got != tc.out {
			t.Errorf("dropQuestions(%q) = %q, want %q", tc.in, got, tc.out)
		}
	}
	h := devHelp(t)
	req := Request{Lang: "en", Turns: []Turn{{"user", "no"}}, Flow: &Flow{ID: "fix-downloads", Asked: MaxFlowQuestions}}
	c := Check(Reply{Kind: KindReport, Text: "This looks like a bug. Want to send it to the team?", Offer: OfferReport}, req, h)
	if !c.Send || c.Kind != KindReport || c.Text != "This looks like a bug." {
		t.Errorf("a report's question after the last one: %+v", c)
	}
	if !asksBack(`Does it say "Can't connect?" Try again.`) {
		t.Error("a quoted question before more words")
	}
}

// A scripted device ask counts as a question, as the stored one does.
func TestEvalFlowCountsTheAsk(t *testing.T) {
	f := evalFlow([]EvalTurn{{Role: "user", Text: "x"}, {Role: "assistant", Text: "y"}, {Role: "flow", Text: "fix-downloads", Asked: 3}, {Role: "ask", Reason: ReasonProblem}, {Role: "declined"}})
	if f == nil || f.Asked != MaxFlowQuestions {
		t.Fatalf("scripted ask: %+v", f)
	}
}

// A device ask's one more call answers in the ask's flow, or in the same flow
// walked further since; never in an unrelated one.
func TestFollowFlow(t *testing.T) {
	ask := &Flow{ID: "fix-downloads", Asked: 3}
	if f := followFlow(ask, &Flow{ID: "fix-downloads", Asked: 4}); f.Asked != 4 {
		t.Errorf("walked further: %+v", f)
	}
	if f := followFlow(ask, &Flow{ID: "fix-page-wont-load", Asked: 4}); f != ask {
		t.Errorf("another flow: %+v", f)
	}
	if f := followFlow(ask, nil); f != ask {
		t.Errorf("none open: %+v", f)
	}
	if f := followFlow(nil, &Flow{ID: "fix-downloads", Asked: 1}); f != nil {
		t.Errorf("an ask without a flow: %+v", f)
	}
}

// raceFlow walks the flow to one question left, then asks two questions at
// once; reply answers each by its text. It returns both outcomes.
func raceFlow(t *testing.T, reply func(text string) Reply, texts [2]string) ([2]Outcome, *Service, *clock, *Help) {
	t.Helper()
	ctx := context.Background()
	var racing atomic.Bool
	var arrived atomic.Int32
	both := make(chan struct{})
	var once sync.Once
	s, _, c, h := flowService(t, func(req Request) Reply {
		text := req.Turns[len(req.Turns)-1].Text
		if racing.Load() {
			if arrived.Add(1) == 2 {
				once.Do(func() { close(both) })
			}
			select {
			case <-both:
			case <-time.After(5 * time.Second):
			}
			return reply(text)
		}
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}
	})
	for _, text := range []string{"my message won't send", "no", "nope"} {
		c.Add(time.Second)
		if out, err := s.Handle(ctx, question(c, "acct", text)); err != nil || out.Kind != KindClarify {
			t.Fatalf("%q: %+v %v", text, out, err)
		}
	}
	racing.Store(true)
	c.Add(time.Second)
	var wg sync.WaitGroup
	var outs [2]Outcome
	var errs [2]error
	for i, text := range texts {
		wg.Add(1)
		go func() {
			defer wg.Done()
			q := question(c, "acct", text)
			q.CanDevice = true
			outs[i], errs[i] = s.Handle(ctx, q)
		}()
	}
	wg.Wait()
	select {
	case <-both:
	default:
		t.Fatal("the two questions were not answered at once")
	}
	for _, err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	return outs, s, c, h
}

// A device ask racing a question back for the last question: one of them
// asks, the other ends the flow.
func TestFlowCountIsAtomicWithAnAsk(t *testing.T) {
	outs, _, _, h := raceFlow(t, func(text string) Reply {
		if text == "still no" {
			return Reply{Kind: KindDevice, Reason: ReasonProblem}
		}
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}
	}, [2]string{"still no", "not that either"})
	asked, ends := 0, 0
	for i, out := range outs {
		switch {
		case out.Send && (out.Kind == KindDevice || out.Kind == KindClarify):
			asked++
		case out.Send && out.Kind == KindReport && out.Text == h.Line("flowEnd", "en"):
			ends++
		default:
			t.Fatalf("reply %d: %+v", i, out)
		}
	}
	if asked != 1 || ends != 1 {
		t.Fatalf("%d questions and %d flow ends", asked, ends)
	}
}

// A broad question racing the flow's last question: the retry drops the flow
// for the tour (pinFlow) and settles; nothing loops or fails.
func TestFlowRetryWithABroadQuestion(t *testing.T) {
	outs, s, c, _ := raceFlow(t, func(text string) Reply {
		if text == "what can you do" {
			return Reply{Kind: KindAnswer, Text: "I can help with tabs, Favorites and more."}
		}
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}
	}, [2]string{"what can you do", "still no"})
	for i, out := range outs {
		if !out.Send {
			t.Fatalf("reply %d not sent: %+v", i, out)
		}
	}
	if _, err := s.openFlow(context.Background(), "acct", c.Now()); err != nil {
		t.Fatal(err)
	}
}

// While a flow is open the person may ask FlowPerPersonMinute questions a
// minute; with none open, PerPersonMinute again.
func TestFlowMinuteCap(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	h := devHelp(t)
	f := &fakeAnswerer{reply: func(Request) (Reply, error) {
		return Reply{Kind: KindClarify, Text: "Is there a red mark under it?"}, nil
	}}
	s := newService(t, f, c, func(cfg *Config) { cfg.Help = SeedSource{H: h} })
	consent(t, s, "acct", 1)
	if s.cfg.PerPersonMinute != DefaultPerPersonMinute || s.cfg.FlowPerPersonMinute != DefaultFlowPerPersonMinute {
		t.Fatalf("caps %d %d", s.cfg.PerPersonMinute, s.cfg.FlowPerPersonMinute)
	}
	if n, err := s.minuteCap(ctx, s.db, "acct", c.Now()); err != nil || n != DefaultPerPersonMinute {
		t.Fatalf("no flow: %d %v", n, err)
	}
	texts := []string{"my message won't send", "no", "nope", "still no", "not that either", "what now"}
	for i, text := range texts {
		c.Add(time.Second)
		out, err := s.Handle(ctx, question(c, "acct", text))
		if err != nil {
			t.Fatal(err)
		}
		switch {
		case i == 1:
			if n, err := s.minuteCap(ctx, s.db, "acct", c.Now()); err != nil || n != DefaultFlowPerPersonMinute {
				t.Fatalf("open flow: %d %v", n, err)
			}
		case i == 4:
			// The fifth call of the minute, past the plain cap: the flow's end.
			if !out.Send || out.Text != h.Line("flowEnd", "en") {
				t.Fatalf("the flow's end: %+v", out)
			}
		}
	}
	// The flow ended: the sixth question of the minute is over the plain cap.
	if n := f.calls.Load(); n != 5 {
		t.Fatalf("%d calls, want 5: the cap after the flow is not %d", n, DefaultPerPersonMinute)
	}
	c.Add(time.Minute)
	if out, _ := s.Handle(ctx, question(c, "acct", "where are my favorites")); f.calls.Load() != 6 || !out.Send {
		t.Fatalf("a new minute: %+v", out)
	}
}
