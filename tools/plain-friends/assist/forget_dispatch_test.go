package assist

import (
	"context"
	"strings"
	"sync"
	"testing"
)

// A delete of the chat (ForgetChat) while a question is under way (review
// r21): nothing of the question or its answer reaches a provider after the
// delete, whether moderation, an embedding or the reply's moderation.

// liveModerator records each text it was asked to moderate while its call
// could still go out (its context not ended): what a real moderator would send.
type liveModerator struct {
	mu   sync.Mutex
	live []string
}

func (m *liveModerator) Moderate(ctx context.Context, text string) (Moderation, error) {
	if ctx.Err() != nil {
		return Moderation{}, ctx.Err()
	}
	m.mu.Lock()
	m.live = append(m.live, text)
	m.mu.Unlock()
	return Moderation{}, nil
}

func (m *liveModerator) sent(sub string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, t := range m.live {
		if strings.Contains(t, sub) {
			return true
		}
	}
	return false
}

// hookHelp is the seed's help, and runs before once at the next look: after
// the question's first check, before its moderation.
type hookHelp struct {
	SeedSource
	mu     sync.Mutex
	before func()
}

func (h *hookHelp) Help(build int64) (*Help, bool) {
	h.mu.Lock()
	f := h.before
	h.before = nil
	h.mu.Unlock()
	if f != nil {
		f()
	}
	return h.SeedSource.Help(build)
}

func forget(t *testing.T, s *Service, account string) {
	t.Helper()
	if err := s.ForgetChat(context.Background(), account); err != nil {
		t.Error(err)
	}
}

// The delete lands after the question's first check: its moderation never
// goes out, and nor does the answer.
func TestForgetBeforeModerationSendsNothing(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	mod := &liveModerator{}
	help := &hookHelp{SeedSource: SeedSource{H: seedHelp(t)}}
	var s *Service
	s = newService(t, f, c, func(cfg *Config) { cfg.Help = help; cfg.Moderator = mod })
	consent(t, s, "acct", 1)
	help.before = func() { forget(t, s, "acct") }
	out, err := s.Handle(context.Background(), question(c, "acct", "where are my favorites"))
	if err != nil {
		t.Fatal(err)
	}
	if mod.sent("where are my favorites") {
		t.Error("the deleted question went to moderation")
	}
	if f.calls.Load() != 0 || out.Send {
		t.Errorf("answered: %d calls, send %v", f.calls.Load(), out.Send)
	}
}

// The delete lands while the provider answers: the reply's moderation never
// goes out, and nothing is sent.
func TestForgetDuringTheCallSkipsReplyModeration(t *testing.T) {
	c := newClock()
	mod := &liveModerator{}
	var s *Service
	f := &fakeAnswerer{reply: func(Request) (Reply, error) {
		forget(t, s, "acct")
		return Reply{Kind: KindAnswer, Text: "That's in Favorites, on the deleted chat.", Usage: Usage{In: 1500, Out: 60}}, nil
	}}
	s = newService(t, f, c, func(cfg *Config) { cfg.Moderator = mod })
	consent(t, s, "acct", 1)
	out, err := s.Handle(context.Background(), question(c, "acct", "where are my favorites"))
	if err != nil {
		t.Fatal(err)
	}
	if f.calls.Load() != 1 {
		t.Fatalf("the setup made %d calls", f.calls.Load())
	}
	if mod.sent("on the deleted chat") {
		t.Error("the deleted chat's reply went to moderation")
	}
	if out.Send {
		t.Error("sent")
	}
}

// hookEmbedder embeds like fakeEmbedder; on the question's embedding it runs
// during, then reports whether its call was still free to go out.
type hookEmbedder struct {
	fakeEmbedder
	mu     sync.Mutex
	during func()
	live   []bool
}

func (e *hookEmbedder) Embed(ctx context.Context, inputs []string, user string) ([][]float32, int, error) {
	if len(inputs) <= 2 {
		e.mu.Lock()
		f := e.during
		e.during = nil
		e.mu.Unlock()
		if f != nil {
			f()
		}
		e.mu.Lock()
		e.live = append(e.live, ctx.Err() == nil)
		e.mu.Unlock()
	}
	return e.fakeEmbedder.Embed(ctx, inputs, user)
}

// The delete lands while the question's embedding is under way (reserved
// before it): the embedding call is cancelled, and nothing is answered.
func TestForgetDuringTheEmbeddingCancelsIt(t *testing.T) {
	c := newClock()
	f := &fakeAnswerer{}
	e := &hookEmbedder{}
	s := embedService(t, f, c, e, RetrievalHybrid, nil)
	if err := s.WarmRetrieval(context.Background(), embedHelp(t)); err != nil {
		t.Fatal(err)
	}
	consent(t, s, "acct", 1)
	e.during = func() { forget(t, s, "acct") }
	out, err := s.Handle(context.Background(), embedQ(c, "acct", "how do I stick my favourite conversation up top"))
	if err != nil {
		t.Fatal(err)
	}
	e.mu.Lock()
	live := append([]bool{}, e.live...)
	e.mu.Unlock()
	if len(live) != 1 {
		t.Fatalf("the setup made %d question embeddings", len(live))
	}
	if live[0] {
		t.Error("the embedding call was not cancelled by the delete")
	}
	if f.calls.Load() != 0 || out.Send {
		t.Errorf("answered: %d calls, send %v", f.calls.Load(), out.Send)
	}
}
