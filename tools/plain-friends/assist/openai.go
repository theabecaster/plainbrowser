package assist

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// openAIProvider calls OpenAI's Responses API over plain HTTPS
// (POST /v1/responses; "Responses is recommended for all new projects",
// developers.openai.com/api/docs/guides/migrate-to-responses). Settings:
// reasoning effort "none" (gpt-6-luna is a reasoning model; none is its
// lowest), strict json_schema output, max_output_tokens 400 (reasoning
// included), store false (the default true keeps data 30 days). No
// temperature: OpenAI's guide for its current models says to leave it out,
// so determinism comes from no reasoning, the schema and the prompt.
type openAIProvider struct {
	key, model, base string
	hc               *http.Client
}

func (p *openAIProvider) Provider() string { return ProviderOpenAI }
func (p *openAIProvider) Model() string    { return p.model }

func (p *openAIProvider) endpoint() string {
	base := p.base
	if base == "" {
		base = "https://api.openai.com"
	}
	return strings.TrimRight(base, "/") + "/v1/responses"
}

func (p *openAIProvider) Answer(ctx context.Context, req Request) (Reply, error) {
	body, err := json.Marshal(openAIBody(p.model, req))
	if err != nil {
		return Reply{}, err
	}
	return p.call(ctx, body)
}

// openAIBody is the Responses request for one question.
func openAIBody(model string, req Request) map[string]any {
	m := map[string]any{
		"model": model,
		"input": []map[string]any{
			{"role": "system", "content": InstructionsFor(req)},
			{"role": "user", "content": Prompt(req)},
		},
		"reasoning":         map[string]any{"effort": "none"},
		"max_output_tokens": MaxOutputTokens,
		"store":             false,
		"text": map[string]any{"format": map[string]any{
			"type":   "json_schema",
			"name":   "plain_help_reply",
			"strict": true,
			"schema": SchemaFor(req),
		}},
	}
	if req.SafetyID != "" {
		m["safety_identifier"] = req.SafetyID
	}
	return m
}

func (p *openAIProvider) call(ctx context.Context, body []byte) (Reply, error) {
	return callWithRetry(ctx, func(ctx context.Context) (Reply, error) {
		hr, err := http.NewRequestWithContext(ctx, http.MethodPost, p.endpoint(), bytes.NewReader(body))
		if err != nil {
			return Reply{}, err
		}
		hr.Header.Set("Authorization", "Bearer "+p.key)
		hr.Header.Set("Content-Type", "application/json")
		data, status, reqID, err := do(p.hc, hr, "x-request-id")
		if err != nil {
			return Reply{}, err
		}
		if status != http.StatusOK {
			return Reply{}, &StatusError{Provider: ProviderOpenAI, Status: status, RequestID: reqID}
		}
		var resp struct {
			Status            string `json:"status"`
			IncompleteDetails *struct {
				Reason string `json:"reason"`
			} `json:"incomplete_details"`
			Output []struct {
				Type    string `json:"type"`
				Content []struct {
					Type    string `json:"type"`
					Text    string `json:"text"`
					Refusal string `json:"refusal"`
				} `json:"content"`
			} `json:"output"`
			Usage struct {
				InputTokens        int `json:"input_tokens"`
				InputTokensDetails struct {
					CachedTokens     int `json:"cached_tokens"`
					CacheWriteTokens int `json:"cache_write_tokens"`
				} `json:"input_tokens_details"`
				OutputTokens int `json:"output_tokens"`
			} `json:"usage"`
		}
		if err := json.Unmarshal(data, &resp); err != nil {
			return Reply{}, &malformedError{why: "unreadable response"}
		}
		usage := Usage{
			In:           resp.Usage.InputTokens,
			CachedIn:     resp.Usage.InputTokensDetails.CachedTokens,
			CacheWriteIn: resp.Usage.InputTokensDetails.CacheWriteTokens,
			Out:          resp.Usage.OutputTokens,
		}
		var text strings.Builder
		for _, item := range resp.Output {
			if item.Type != "message" {
				continue
			}
			for _, c := range item.Content {
				switch c.Type {
				case "refusal":
					return Reply{Usage: usage}, &RefusalError{Usage: usage, Reason: "refusal"}
				case "output_text":
					text.WriteString(c.Text)
				}
			}
		}
		if resp.Status != "completed" {
			why := resp.Status
			if resp.IncompleteDetails != nil {
				why += " " + resp.IncompleteDetails.Reason
			}
			return Reply{Usage: usage}, &malformedError{usage: usage, why: "status " + why}
		}
		reply, err := parseReply(text.String())
		reply.Usage = usage
		if err != nil {
			return reply, &malformedError{usage: usage, why: "not the schema's JSON"}
		}
		return reply, nil
	})
}

// do sends a request and reads at most 1 MB of the answer. It returns the
// value of the provider's request id header, for logs.
func do(hc *http.Client, req *http.Request, idHeader string) ([]byte, int, string, error) {
	return doLimit(hc, req, idHeader, 1<<20)
}

// doLimit is do reading at most limit bytes (embeddings: embedReplyBytes).
func doLimit(hc *http.Client, req *http.Request, idHeader string, limit int64) ([]byte, int, string, error) {
	resp, err := hc.Do(req)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
			return nil, 0, "", fmt.Errorf("assist: %s: %w", req.URL.Host, context.DeadlineExceeded)
		}
		return nil, 0, "", fmt.Errorf("assist: %s: request failed", req.URL.Host)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	if err != nil {
		return nil, 0, "", fmt.Errorf("assist: %s: reading the answer failed", req.URL.Host)
	}
	return data, resp.StatusCode, clip(resp.Header.Get(idHeader), 80), nil
}
