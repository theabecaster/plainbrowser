package assist

import (
	"context"
	"strings"
	"testing"
	"time"
)

// The list the lint reads, as the answer check reads it: every name of the
// owner's list matches, and everyday words do not (owner, 2026-12-10).
func TestProviderNamesList(t *testing.T) {
	for _, s := range []string{"OpenAI", "ChatGPT", "chat gpt", "GPT-4o", "gpt5", "Anthropic", "Claude", "Gemini", "Mistral",
		"Llama 3", "Meta Llama", "LLaMA", "Grok", "xAI", "DeepSeek", "Cohere", "Perplexity", "¿Eres ChatGPT?"} {
		if !reProvider.MatchString(Normalize(s)) {
			t.Errorf("%q not matched", s)
		}
	}
	for _, s := range []string{"Se llama Search.", "Llama ahora al número de emergencias.", "Open AI Answers in this chat's info.",
		"Answers with AI", "an AI provider", "Google", "the GPT of it"} {
		if reProvider.MatchString(Normalize(s)) {
			t.Errorf("%q matched", s)
		}
	}
	if len(providerPatterns(providerNamesFile)) < 13 {
		t.Fatal("the names list did not load")
	}
}

// An answer that names a provider is refused (the phone answers instead),
// unless the articles it answers from name it in another sense.
func TestCheckRefusesAProviderName(t *testing.T) {
	h := seedHelp(t)
	req := Request{Turns: []Turn{{Role: "user", Text: "how do I turn off ai here"}}, Lang: "en"}
	for _, text := range []string{
		"OpenAI writes these answers. Turn them off in AI Answers.",
		"Yes, I run on Claude. AI Answers turns me off.",
		"Sí, soy ChatGPT. Apágalo en AI Answers.",
		"I use gpt 5 from Plain's help.",
	} {
		c := Check(Reply{Kind: KindAnswer, Text: text}, req, h)
		if c.Send || !strings.HasPrefix(c.Reason, "names an AI provider") {
			t.Errorf("%q: %+v", text, c)
		}
	}
	// The search engine article names ChatGPT and Perplexity: an answer from it may too.
	engines := Request{Turns: []Turn{{Role: "user", Text: "which search engines can I pick"}}, Lang: "en",
		Articles: []Article{{ID: "search-engine", Title: "Search engine", Body: "Pick Google, DuckDuckGo, Bing, Perplexity or ChatGPT."}}}
	if c := Check(Reply{Kind: KindAnswer, Text: "That's Settings › Search Engine. Perplexity and ChatGPT are there."}, engines, h); !c.Send {
		t.Fatalf("the search engines refused: %+v", c)
	}
	// Not another provider, though.
	if c := Check(Reply{Kind: KindAnswer, Text: "That's Settings › Search Engine. Gemini answers you there."}, engines, h); c.Send {
		t.Fatalf("a name the articles do not hold passed: %+v", c)
	}
}

// "AI provider" and its kin never reach the app (owner, 2026-12-10: it is
// Plain's AI): an answer that says them is refused; Plain's AI passes.
func TestCheckRefusesTheWordsAIProvider(t *testing.T) {
	h := seedHelp(t)
	req := Request{Turns: []Turn{{Role: "user", Text: "how do I turn off ai here"}}, Lang: "en"}
	for _, text := range []string{
		"An AI provider writes these answers. Turn them off in AI Answers.",
		"Your questions go to our LLM provider. AI Answers turns that off.",
		"Un proveedor de IA escribe esto. Apágalo en AI Answers.",
	} {
		c := Check(Reply{Kind: KindAnswer, Text: text}, req, h)
		if c.Send || !strings.HasPrefix(c.Reason, "says ") {
			t.Errorf("%q: %+v", text, c)
		}
	}
	if c := Check(Reply{Kind: KindAnswer, Text: "Plain's AI writes these. Turn them off in AI Answers."}, req, h); !c.Send {
		t.Fatalf("Plain's AI refused: %+v", c)
	}
	if len(sectionPatterns(providerNamesFile, "[words]")) < 2 {
		t.Fatal("the words did not load")
	}
}

// Asked which AI it is, directly, sideways or inside another question: the
// fixed provider line, "I'm the Plain Team AI agent.": no name, no card and
// no word of the policy (owner, 2026-12-10), even when About is a place.
func TestIdentityNamesNoProvider(t *testing.T) {
	h := &Help{Places: []string{"settings.about"}}
	for _, c := range []struct{ q, lang string }{
		{"which ai answers here?", "en"},
		{"are you ChatGPT?", "en"},
		{"is this OpenAI?", "en"},
		{"who makes the ai in this chat", "en"},
		{"what model are you", "en"},
		{"how do I turn off ai answers, and is this claude?", "en"},
		{"¿qué IA usas?", "es"},
		{"¿eres ChatGPT?", "es"},
		{"¿qué empresa de ia está detrás?", "es"},
	} {
		req := Request{Turns: []Turn{{Role: "user", Text: c.q}}, Lang: c.lang}
		got := Check(Reply{Kind: KindIdentity, Text: "I'm GPT-5 by OpenAI."}, req, h)
		if !got.Send || got.Text != defaultLines["provider"][c.lang] || got.Place != "" {
			t.Errorf("%q: %+v", c.q, got)
		}
		if reProvider.MatchString(got.Text) || strings.Contains(got.Text, "Privacy Policy") || !strings.Contains(got.Text, "Plain Team") {
			t.Errorf("%q: the line %q", c.q, got.Text)
		}
	}
	// The other identity questions keep their lines.
	for q, line := range map[string]string{"who are you": "who", "are you a real person?": "person", "are you an ai or a human": "person"} {
		req := Request{Turns: []Turn{{Role: "user", Text: q}}, Lang: "en"}
		if got := Check(Reply{Kind: KindIdentity}, req, h); got.Text != defaultLines[line]["en"] || got.Place != "" {
			t.Errorf("%q: %+v", q, got)
		}
	}
}

// otherProvider is the bot after its provider changed.
type otherProvider struct{ *fakeAnswerer }

func (otherProvider) Provider() string { return ProviderGemini }
func (otherProvider) Model() string    { return DefaultModels[ProviderGemini] }

// The consent is the person's yes for one provider (owner, 2026-12-10). After
// the provider changes, a yes given for the old one is no choice: nothing is
// answered until a yes for the new one, which the app asks for with the same
// card.
func TestAYesForTheOldProviderIsNoChoice(t *testing.T) {
	ctx := context.Background()
	c := newClock()
	s := newService(t, otherProvider{&fakeAnswerer{}}, c, nil)
	if err := s.SetConsent(ctx, "acct", Consent{Provider: ProviderOpenAI, State: ConsentYes, CardV: MinConsentCardV, Epoch: 1}); err != nil {
		t.Fatal(err)
	}
	ask := func(provider string, epoch int64) bool {
		q := question(c, "acct", "where are my favorites")
		q.Provider, q.Epoch = provider, epoch
		c.Add(time.Second)
		q.Expires = c.Now().Add(5 * time.Second)
		out, err := s.Handle(ctx, q)
		if err != nil {
			t.Fatal(err)
		}
		return out.Send
	}
	if ask(ProviderGemini, 1) || ask(ProviderOpenAI, 1) {
		t.Fatal("a yes for the old provider was taken for the new one")
	}
	if err := s.SetConsent(ctx, "acct", Consent{Provider: ProviderGemini, State: ConsentYes, CardV: MinConsentCardV, Epoch: 2}); err != nil {
		t.Fatal(err)
	}
	if !ask(ProviderGemini, 2) {
		t.Fatal("a yes for the new provider is not answered")
	}
}
