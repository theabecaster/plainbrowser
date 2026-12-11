package config

import (
	"slices"
	"strings"
	"testing"
)

// The processor names (Apple 5.1.2(i): the consent card says who processes
// the questions) and the storefronts with no cloud answers (the EU gate).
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
	// Unset: the EU's 27 and the EEA's other 3, by their alpha-3 codes.
	if !c.Team.OffStorefrontsDefault || len(c.Team.OffStorefronts) != 30 {
		t.Fatalf("default list: %d %v", len(c.Team.OffStorefronts), c.Team.OffStorefrontsDefault)
	}
	for _, code := range []string{"AUT", "BEL", "BGR", "HRV", "CYP", "CZE", "DNK", "EST", "FIN", "FRA", "DEU", "GRC", "HUN", "IRL",
		"ITA", "LVA", "LTU", "LUX", "MLT", "NLD", "POL", "PRT", "ROU", "SVK", "SVN", "ESP", "SWE", "ISL", "LIE", "NOR"} {
		if !c.Team.OffStorefronts[code] {
			t.Errorf("%s is not in the default list", code)
		}
	}
	if c.Team.OffStorefronts["USA"] || c.Team.OffStorefronts["GBR"] || c.Team.OffStorefronts["CHE"] {
		t.Error("the default list holds a country outside the EU and EEA")
	}

	c, err = Load(env(base(map[string]string{
		"PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC": "  Example Co.  ",
		"PLAIN_TEAM_AI_OFF_STOREFRONTS":     "fra, DEU,gbr",
	})))
	if err != nil || c.Team.Processors["anthropic"] != "Example Co." || len(c.Team.Processors) != 1 {
		t.Fatalf("set: %+v %v", c.Team.Processors, err)
	}
	if c.Team.OffStorefrontsDefault || len(c.Team.OffStorefronts) != 3 || !c.Team.OffStorefronts["GBR"] || c.Team.OffStorefronts["ITA"] {
		t.Fatalf("own list: %v", c.Team.OffStorefronts)
	}
	c, err = Load(env(base(map[string]string{"PLAIN_TEAM_AI_OFF_STOREFRONTS": "none"})))
	if err != nil || len(c.Team.OffStorefronts) != 0 || c.Team.OffStorefrontsDefault {
		t.Fatalf("none: %v %v", c.Team.OffStorefronts, err)
	}

	for want, m := range map[string]map[string]string{
		"PLAIN_TEAM_AI_PROCESSOR_OPENAI must be":  {"PLAIN_TEAM_AI_PROCESSOR_OPENAI": strings.Repeat("x", 65)},
		"PLAIN_TEAM_AI_PROCESSOR_GEMINI must be":  {"PLAIN_TEAM_AI_PROCESSOR_GEMINI": "Two\nlines"},
		"PLAIN_TEAM_AI_OFF_STOREFRONTS must be":   {"PLAIN_TEAM_AI_OFF_STOREFRONTS": "FR,DE"},
		"PLAIN_TEAM_AI_OFF_STOREFRONTS must list": {"PLAIN_TEAM_AI_OFF_STOREFRONTS": " , "},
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
	tm := Team{Processors: map[string]string{"anthropic": "Example Co."}, OffStorefronts: defaultOffStorefronts(), OffStorefrontsDefault: true}
	got := tm.AISummary()
	if !strings.Contains(got, "processor names: anthropic") || !strings.Contains(got, "no name (cloud answers off): openai, gemini") ||
		!strings.Contains(got, "30 storefronts (the EU and EEA)") || strings.Contains(got, "Example Co.") {
		t.Fatalf("%q", got)
	}
	none := Team{OffStorefronts: map[string]bool{}}
	if got := none.AISummary(); !strings.Contains(got, "warning: no processor name") || !strings.Contains(got, "no storefront") {
		t.Fatalf("%q", got)
	}
}
