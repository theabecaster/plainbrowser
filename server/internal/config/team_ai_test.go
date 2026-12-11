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
		"PLAIN_TEAM_AI_PROCESSOR_OPENAI must be": {"PLAIN_TEAM_AI_PROCESSOR_OPENAI": strings.Repeat("x", 65)},
		"PLAIN_TEAM_AI_PROCESSOR_GEMINI must be": {"PLAIN_TEAM_AI_PROCESSOR_GEMINI": "Two\nlines"},
	} {
		if _, err := Load(env(base(m))); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v", want, err)
		}
	}
	// One name variable per provider the switch takes, no more.
	if !slices.Equal(TeamProviders, []string{"openai", "anthropic", "gemini"}) {
		t.Fatalf("providers: %v", TeamProviders)
	}
}

// What the config check says about Plain Team's cloud answers: a provider
// with no processor name never gets them, and the line says so.
func TestTeamAISummary(t *testing.T) {
	tm := Team{Processors: map[string]string{"anthropic": "Example Co."}}
	got := tm.AISummary()
	if !strings.Contains(got, "processor names: anthropic") || !strings.Contains(got, "no name (cloud answers off): openai, gemini") ||
		strings.Contains(got, "Example Co.") {
		t.Fatalf("%q", got)
	}
	if got := (Team{}).AISummary(); !strings.Contains(got, "warning: no processor name") {
		t.Fatalf("%q", got)
	}
}
