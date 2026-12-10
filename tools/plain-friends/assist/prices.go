package assist

import (
	"fmt"
	"net/http"
	"time"
)

// Providers.
const (
	ProviderOpenAI    = "openai"
	ProviderAnthropic = "anthropic"
	ProviderGemini    = "gemini"
)

// DefaultModels are the cheapest current model of each provider, as verified
// on 2026-12-09 (design doc §4.4).
var DefaultModels = map[string]string{
	ProviderOpenAI:    "gpt-6-luna",
	ProviderAnthropic: "claude-haiku-5-5",
	ProviderGemini:    "gemini-3.1-flash-lite",
}

// Price is a model's list price in nano-dollars (1e-9 USD) per token, which
// equals dollars per billion tokens: $0.10 per million tokens is 100.
type Price struct {
	In, CachedIn, CacheWrite, Out int64
}

// Cost of a usage, in nano-dollars. Uncached input is In minus the cached
// and cache-write tokens.
func (p Price) Cost(u Usage) int64 {
	fresh := int64(u.In - u.CachedIn - u.CacheWriteIn)
	if fresh < 0 {
		fresh = 0
	}
	return fresh*p.In + int64(u.CachedIn)*p.CachedIn + int64(u.CacheWriteIn)*p.CacheWrite + int64(u.Out)*p.Out
}

// prices, from each provider's own pricing page, fetched 2026-12-09. Only
// prompts under each provider's long-prompt threshold (Anthropic 100K,
// OpenAI 272K tokens) are priced here; a help prompt is about 4K. A model
// missing from this table cannot be used: New refuses it, so the caps can
// never be computed from a guess.
var prices = map[string]Price{
	// https://developers.openai.com/api/docs/pricing and
	// https://developers.openai.com/api/docs/models/gpt-6-luna:
	// $0.10 in, $0.01 cached, $0.125 cache write, $0.50 out per 1M.
	ProviderOpenAI + "/gpt-6-luna": {In: 100, CachedIn: 10, CacheWrite: 125, Out: 500},
	// The release-tier eval grader (cmd/plain-team-eval). From
	// https://developers.openai.com/api/docs/pricing, checked 2026-12-10:
	// $1.00 in, $5.00 out per 1M. Cached and cache-write input are priced at
	// the input rate, so the eval ledger never counts less than was spent.
	ProviderOpenAI + "/gpt-6.1-terra": {In: 1000, CachedIn: 1000, CacheWrite: 1000, Out: 5000},
	// https://platform.claude.com/docs/en/about-claude/pricing:
	// $0.10 in, $0.01 cache hit, $0.125 5-minute cache write, $0.50 out per 1M (prompts ≤ 100K).
	ProviderAnthropic + "/claude-haiku-5-5": {In: 100, CachedIn: 10, CacheWrite: 125, Out: 500},
	// https://aistudio.google.com/docs/pricing (paid tier):
	// $0.25 in, $0.025 cached, $1.50 out (thinking included) per 1M.
	ProviderGemini + "/gemini-3.1-flash-lite": {In: 250, CachedIn: 25, CacheWrite: 250, Out: 1500},
	// Same page: $0.10 in, $0.01 cached, $0.40 out per 1M; open only to
	// projects that already used 2.5 models.
	ProviderGemini + "/gemini-2.5-flash-lite": {In: 100, CachedIn: 10, CacheWrite: 100, Out: 400},
}

// PriceOf returns the list price of a provider's model.
func PriceOf(provider, model string) (Price, bool) {
	p, ok := prices[provider+"/"+model]
	return p, ok
}

// NewAnswerer makes the answerer for a provider. An empty model means the
// provider's default. baseURL overrides the provider's endpoint (tests).
func NewAnswerer(provider, model, key, baseURL string) (Answerer, error) {
	if model == "" {
		model = DefaultModels[provider]
	}
	if key == "" {
		return nil, fmt.Errorf("assist: no key for %s", provider)
	}
	hc := &http.Client{Timeout: CallDeadline + time.Second}
	switch provider {
	case ProviderOpenAI:
		return &openAIProvider{key: key, model: model, base: baseURL, hc: hc}, nil
	case ProviderAnthropic:
		return newAnthropic(key, model, baseURL, hc), nil
	case ProviderGemini:
		return &geminiProvider{key: key, model: model, base: baseURL, hc: hc}, nil
	}
	return nil, fmt.Errorf("assist: unknown provider %q", provider)
}
