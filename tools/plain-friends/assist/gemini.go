package assist

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"strings"
)

// geminiProvider calls the Gemini API's generateContent over plain HTTPS
// (aistudio.google.com/api-reference/generate-content/generate-content), on
// the paid tier only: the free tier trains on prompts (§4.4). Settings:
// responseMimeType application/json with responseJsonSchema (enum
// supported), temperature 0, maxOutputTokens 400, thinking at its lowest:
// thinkingLevel "minimal" on Gemini 3 and later (it cannot be turned off
// there), thinkingBudget 0 on 2.5 models (thinkingLevel is an error there).
// The key goes in the x-goog-api-key header, never in the URL.
type geminiProvider struct {
	key, model, base string
	hc               *http.Client
}

func (p *geminiProvider) Provider() string { return ProviderGemini }
func (p *geminiProvider) Model() string    { return p.model }

func (p *geminiProvider) endpoint() string {
	base := p.base
	if base == "" {
		base = "https://generativelanguage.googleapis.com"
	}
	return strings.TrimRight(base, "/") + "/v1beta/models/" + p.model + ":generateContent"
}

func (p *geminiProvider) thinking() map[string]any {
	if strings.HasPrefix(p.model, "gemini-2") {
		return map[string]any{"thinkingBudget": 0}
	}
	return map[string]any{"thinkingLevel": "minimal"}
}

func (p *geminiProvider) Answer(ctx context.Context, req Request) (Reply, error) {
	body, err := json.Marshal(map[string]any{
		"systemInstruction": map[string]any{"parts": []map[string]any{{"text": InstructionsFor(req)}}},
		"contents":          []map[string]any{{"role": "user", "parts": []map[string]any{{"text": Prompt(req)}}}},
		"generationConfig": map[string]any{
			"temperature":        0,
			"maxOutputTokens":    MaxOutputTokens,
			"thinkingConfig":     p.thinking(),
			"responseMimeType":   "application/json",
			"responseJsonSchema": SchemaFor(req),
		},
	})
	if err != nil {
		return Reply{}, err
	}
	return callWithRetry(ctx, func(ctx context.Context) (Reply, error) {
		hr, err := http.NewRequestWithContext(ctx, http.MethodPost, p.endpoint(), bytes.NewReader(body))
		if err != nil {
			return Reply{}, err
		}
		hr.Header.Set("x-goog-api-key", p.key)
		hr.Header.Set("Content-Type", "application/json")
		data, status, reqID, err := do(p.hc, hr, "x-request-id")
		if err != nil {
			return Reply{}, err
		}
		if status != http.StatusOK {
			return Reply{}, &StatusError{Provider: ProviderGemini, Status: status, RequestID: reqID}
		}
		var resp struct {
			PromptFeedback *struct {
				BlockReason string `json:"blockReason"`
			} `json:"promptFeedback"`
			Candidates []struct {
				FinishReason string `json:"finishReason"`
				Content      struct {
					Parts []struct {
						Text    string `json:"text"`
						Thought bool   `json:"thought"`
					} `json:"parts"`
				} `json:"content"`
			} `json:"candidates"`
			UsageMetadata struct {
				PromptTokenCount        int `json:"promptTokenCount"`
				CachedContentTokenCount int `json:"cachedContentTokenCount"`
				CandidatesTokenCount    int `json:"candidatesTokenCount"`
				ThoughtsTokenCount      int `json:"thoughtsTokenCount"`
			} `json:"usageMetadata"`
		}
		if err := json.Unmarshal(data, &resp); err != nil {
			return Reply{}, &malformedError{why: "unreadable response"}
		}
		u := resp.UsageMetadata
		usage := Usage{In: u.PromptTokenCount, CachedIn: u.CachedContentTokenCount, Out: u.CandidatesTokenCount + u.ThoughtsTokenCount}
		if resp.PromptFeedback != nil && resp.PromptFeedback.BlockReason != "" {
			return Reply{Usage: usage}, &RefusalError{Usage: usage, Reason: "blocked " + resp.PromptFeedback.BlockReason}
		}
		if len(resp.Candidates) == 0 {
			return Reply{Usage: usage}, &malformedError{usage: usage, why: "no candidates"}
		}
		c := resp.Candidates[0]
		switch c.FinishReason {
		case "STOP":
		case "SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "RECITATION", "IMAGE_SAFETY":
			return Reply{Usage: usage}, &RefusalError{Usage: usage, Reason: "finish " + c.FinishReason}
		default:
			return Reply{Usage: usage}, &malformedError{usage: usage, why: "finish " + c.FinishReason}
		}
		var text strings.Builder
		for _, part := range c.Content.Parts {
			if !part.Thought {
				text.WriteString(part.Text)
			}
		}
		reply, err := parseReply(text.String())
		reply.Usage = usage
		if err != nil {
			return reply, &malformedError{usage: usage, why: "not the schema's JSON"}
		}
		return reply, nil
	})
}
