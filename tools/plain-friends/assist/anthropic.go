package assist

import (
	"context"
	"errors"
	"net/http"
	"strings"

	"github.com/anthropics/anthropic-sdk-go/v2"
	"github.com/anthropics/anthropic-sdk-go/v2/option"
)

// anthropicProvider calls the Messages API through the official Go SDK
// (github.com/anthropics/anthropic-sdk-go/v2). Haiku 5.5 settings, from
// Anthropic's docs (§4.4, §16): thinking disabled, which the model accepts
// at effort low; effort low; no temperature (Haiku 5.5 rejects non-default
// sampling values, so determinism comes from the schema and the prompt);
// structured output through output_config.format; the fixed instructions
// marked for the prompt cache (a prefix under the model's minimum is simply
// not cached, at no cost).
type anthropicProvider struct {
	client anthropic.Client
	model  string
}

func newAnthropic(key, model, baseURL string, hc *http.Client) *anthropicProvider {
	opts := []option.RequestOption{
		// Nothing from the host's environment (ANTHROPIC_* variables, a
		// profile on disk): the key is PLAIN_TEAM_AI_KEY and nothing else.
		option.WithoutEnvironmentDefaults(),
		option.WithAPIKey(key),   // this SDK sends it as "Authorization: Bearer"
		option.WithMaxRetries(0), // callWithRetry owns the single retry
	}
	if baseURL != "" {
		opts = append(opts, option.WithBaseURL(baseURL))
	}
	if hc != nil {
		opts = append(opts, option.WithHTTPClient(hc))
	}
	return &anthropicProvider{client: anthropic.NewClient(opts...), model: model}
}

func (p *anthropicProvider) Provider() string { return ProviderAnthropic }
func (p *anthropicProvider) Model() string    { return p.model }

func (p *anthropicProvider) Answer(ctx context.Context, req Request) (Reply, error) {
	params := anthropic.MessageNewParams{
		Model:     anthropic.Model(p.model),
		MaxTokens: MaxOutputTokens,
		System: []anthropic.TextBlockParam{{
			Text:         Instructions,
			CacheControl: anthropic.NewCacheControlEphemeralParam(),
		}},
		Thinking: anthropic.ThinkingConfigParamUnion{OfDisabled: &anthropic.ThinkingConfigDisabledParam{}},
		OutputConfig: anthropic.OutputConfigParam{
			Effort: anthropic.OutputConfigEffortLow,
			Format: anthropic.JSONOutputFormatParam{Schema: Schema(req.Places)},
		},
		Messages: []anthropic.MessageParam{
			anthropic.NewUserMessage(anthropic.NewTextBlock(Prompt(req))),
		},
	}
	return callWithRetry(ctx, func(ctx context.Context) (Reply, error) {
		msg, err := p.client.Messages.New(ctx, params)
		if err != nil {
			var apiErr *anthropic.Error
			if errors.As(err, &apiErr) {
				return Reply{}, &StatusError{Provider: ProviderAnthropic, Status: apiErr.StatusCode, Body: clip(apiErr.RawJSON(), 200)}
			}
			return Reply{}, err
		}
		usage := Usage{
			In:           int(msg.Usage.InputTokens + msg.Usage.CacheReadInputTokens + msg.Usage.CacheCreationInputTokens),
			CachedIn:     int(msg.Usage.CacheReadInputTokens),
			CacheWriteIn: int(msg.Usage.CacheCreationInputTokens),
			Out:          int(msg.Usage.OutputTokens),
		}
		if msg.StopReason == anthropic.StopReasonRefusal {
			return Reply{Usage: usage}, &RefusalError{Usage: usage, Reason: "refusal " + string(msg.StopDetails.Category)}
		}
		if msg.StopReason != anthropic.StopReasonEndTurn {
			return Reply{Usage: usage}, &malformedError{usage: usage, why: "stop reason " + string(msg.StopReason)}
		}
		var text strings.Builder
		for _, block := range msg.Content {
			if t, ok := block.AsAny().(anthropic.TextBlock); ok {
				text.WriteString(t.Text)
			}
		}
		reply, err := parseReply(text.String())
		reply.Usage = usage
		if err != nil {
			return reply, &malformedError{usage: usage, why: err.Error()}
		}
		return reply, nil
	})
}

// malformedError carries the usage of a call whose output was unusable.
type malformedError struct {
	usage Usage
	why   string
}

func (e *malformedError) Error() string { return "assist: malformed reply: " + e.why }
func (e *malformedError) Unwrap() error { return ErrMalformed }

// UsageOf returns the usage an error carries, if the call got that far.
func UsageOf(err error) (Usage, bool) {
	var r *RefusalError
	if errors.As(err, &r) {
		return r.Usage, true
	}
	var m *malformedError
	if errors.As(err, &m) {
		return m.usage, true
	}
	return Usage{}, false
}

func clip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}
