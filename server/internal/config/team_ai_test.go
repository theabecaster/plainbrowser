package config

import (
	"slices"
	"strings"
	"testing"
)

// The processor names (Apple 5.1.2(i): the consent card says who processes
// the questions).
func TestTeamAISettings(t *testing.T) {
	base := func(m map[string]string) map[string]string {
		out := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key})
		for k, v := range m {
			out[k] = v
		}
		return out
	}
	c, err := Load(env(base(nil)))
	if err != nil || len(c.Team.Processors) != 0 {
		t.Fatalf("unset: %+v %v", c.Team, err)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC": "  Example Co.  "})))
	if err != nil || c.Team.Processors["anthropic"] != "Example Co." || len(c.Team.Processors) != 1 {
		t.Fatalf("set: %+v %v", c.Team.Processors, err)
	}
	for want, m := range map[string]map[string]string{
		"PLAIN_TEAM_AI_PROCESSOR_OPENAI must be":     {"PLAIN_TEAM_AI_PROCESSOR_OPENAI": strings.Repeat("x", 65)},
		"PLAIN_TEAM_AI_PROCESSOR_GEMINI must be":     {"PLAIN_TEAM_AI_PROCESSOR_GEMINI": "Two\nlines"},
		"PLAIN_TEAM_AI_PROCESSOR_OPENAI must be the": {"PLAIN_TEAM_AI_PROCESSOR_OPENAI": "{PROVIDER}"},
	} {
		if _, err := Load(env(base(m))); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v", want, err)
		}
	}
	// One name variable per provider, no more.
	if !slices.Equal(TeamProviders, []string{"openai", "anthropic", "gemini"}) {
		t.Fatalf("providers: %v", TeamProviders)
	}
}

// No switch (lead ruling 2026-12-15): a Plain Team account needs its
// provider and that provider's processor name, or the server does not start;
// errors name the variable, never a value. check-config's line names the
// provider only.
func TestTeamNeedsItsProviderAndProcessor(t *testing.T) {
	const id = "0b6c3f9e-5c1e-4b8e-9a5e-6f1d2c3b4a59"
	base := func(m map[string]string) map[string]string {
		out := withProd(map[string]string{"DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key, "PLAIN_TOMBSTONE_KEY": key, "PLAIN_TEAM_ACCOUNT": id, "PLAIN_TEAM_AI_RETENTION_DAYS": "30"})
		for k, v := range m {
			out[k] = v
		}
		return out
	}
	for want, m := range map[string]map[string]string{
		"PLAIN_TEAM_ACCOUNT needs PLAIN_TEAM_AI_PROVIDER":             {},
		"PLAIN_TEAM_AI_PROVIDER must be":                              {"PLAIN_TEAM_AI_PROVIDER": "other"},
		"PLAIN_TEAM_AI_PROVIDER needs PLAIN_TEAM_AI_PROCESSOR_OPENAI": {"PLAIN_TEAM_AI_PROVIDER": "openai", "PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC": "Example Co."},
	} {
		if _, err := Load(env(base(m))); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v", want, err)
		}
	}
	named := map[string]string{"PLAIN_TEAM_AI_PROVIDER": "anthropic", "PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC": "Example Co."}
	for v, want := range map[string]string{"": "needs PLAIN_TEAM_AI_RETENTION_DAYS", "0": "1 to 365", "400": "1 to 365", "a week": "1 to 365"} {
		m := map[string]string{"PLAIN_TEAM_AI_RETENTION_DAYS": v}
		for k, x := range named {
			m[k] = x
		}
		if _, err := Load(env(base(m))); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("retention %q: %v", v, err)
		}
	}
	c, err := Load(env(base(named)))
	if err != nil || c.Team.Provider != "anthropic" || c.Team.RetentionDays != 30 {
		t.Fatalf("set: %+v %v", c.Team, err)
	}
	if got := c.Team.AISummary(); got != "plain team: provider anthropic, processor name set" || strings.Contains(got, "Example Co.") {
		t.Fatalf("%q", got)
	}
}
