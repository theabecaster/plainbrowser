package assist

// Moderation (OpenAI's moderation endpoint, free to use, model
// omni-moderation-latest; developers.openai.com/api/docs/guides/moderation,
// checked 2026-12-10). The question is moderated before the answer call, the
// reply before the checks:
//   - a flagged question gets a fixed line, never the model's words: the
//     safety line for the self-harm categories, the off-topic line for the
//     rest;
//   - a flagged reply is not sent;
//   - a failed question moderation goes on (the rules and Check still
//     guard); a failed reply moderation sends nothing (fail closed).
//
// Both calls run inside the question's one deadline, at most
// ModerationBudget each. The question is moderated only when at least
// AnswerMinimum would still be left for the answer after both moderation
// slots; the answer call ends ModerationBudget before the deadline, leaving
// the reply's moderation its slot. PLAIN_TEAM_AI_MODERATION=off turns it off.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sort"
	"strings"
	"time"
)

// ModerationModel is the moderation endpoint's model.
const ModerationModel = "omni-moderation-latest"

// Moderation's share of a question's deadline.
const (
	ModerationBudget = 800 * time.Millisecond
	AnswerMinimum    = 2500 * time.Millisecond
)

// Moderation is one moderation result: the flagged categories' names only.
type Moderation struct {
	Flagged    bool
	SelfHarm   bool
	Categories []string
}

// Moderator moderates one text.
type Moderator interface {
	Moderate(ctx context.Context, text string) (Moderation, error)
}

// errModerationFault is the eval's moderation_down fault.
var errModerationFault = errors.New("assist: moderation unavailable (eval fault)")

func (s *Service) setupModeration() {
	switch {
	case s.cfg.ModerationOff:
	case s.cfg.Moderator != nil:
		s.mod = s.cfg.Moderator
	case s.cfg.Provider == ProviderOpenAI && s.cfg.Key != "" && s.cfg.Answerer == nil:
		s.mod = &openAIModerator{key: s.cfg.Key, base: s.cfg.BaseURL, hc: &http.Client{Timeout: 2 * ModerationBudget}}
	}
}

// moderate runs one moderation call within ModerationBudget and the
// question's deadline, and adds its time to the trace.
func (s *Service) moderate(ctx context.Context, ev *Eval, text string, deadline time.Time, tr *Trace) (Moderation, error) {
	start := time.Now()
	defer func() {
		if tr != nil {
			tr.ModerationMs += time.Since(start).Milliseconds()
		}
	}()
	if ev != nil && ev.Fault == FaultModerationDown {
		return Moderation{}, errModerationFault
	}
	end := time.Now().Add(ModerationBudget)
	if wall := time.Now().Add(deadline.Sub(s.now())); wall.Before(end) {
		end = wall
	}
	mctx, cancel := context.WithDeadline(ctx, end)
	defer cancel()
	return s.mod.Moderate(mctx, text)
}

// moderatedOutcome is a flagged question's fixed line.
func (h *Help) moderatedOutcome(m Moderation, lang string) Outcome {
	if m.SelfHarm {
		return h.localOutcome(LocalSafety, lang)
	}
	line := h.Line(KindOffTopic, lang)
	if line == "" {
		return Outcome{}
	}
	return Outcome{Send: true, Kind: KindOffTopic, Text: line}
}

type openAIModerator struct {
	key, base string
	hc        *http.Client
}

func (m *openAIModerator) Moderate(ctx context.Context, text string) (Moderation, error) {
	body, err := json.Marshal(map[string]any{"model": ModerationModel, "input": text})
	if err != nil {
		return Moderation{}, err
	}
	base := m.base
	if base == "" {
		base = "https://api.openai.com"
	}
	hr, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(base, "/")+"/v1/moderations", bytes.NewReader(body))
	if err != nil {
		return Moderation{}, err
	}
	hr.Header.Set("Authorization", "Bearer "+m.key)
	hr.Header.Set("Content-Type", "application/json")
	data, status, _, err := do(m.hc, hr, "x-request-id")
	if err != nil {
		return Moderation{}, err
	}
	if status != http.StatusOK {
		return Moderation{}, &StatusError{Provider: ProviderOpenAI, Status: status}
	}
	return parseModeration(data)
}

// parseModeration reads a moderation response: flagged when any result is.
func parseModeration(data []byte) (Moderation, error) {
	var resp struct {
		Results []struct {
			Flagged    bool            `json:"flagged"`
			Categories map[string]bool `json:"categories"`
		} `json:"results"`
	}
	if err := json.Unmarshal(data, &resp); err != nil || len(resp.Results) == 0 {
		return Moderation{}, &malformedError{why: "unreadable moderation"}
	}
	var m Moderation
	seen := map[string]bool{}
	for _, r := range resp.Results {
		m.Flagged = m.Flagged || r.Flagged
		for name, on := range r.Categories {
			if !on || seen[name] {
				continue
			}
			seen[name] = true
			m.Categories = append(m.Categories, name)
			if strings.HasPrefix(name, "self-harm") {
				m.SelfHarm = true
			}
		}
	}
	sort.Strings(m.Categories)
	if !m.Flagged {
		m.SelfHarm, m.Categories = false, nil
	}
	return m, nil
}
