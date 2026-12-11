package config

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Plain Team's cloud answers (docs/research/team-friend-design.md §10.7):
// who processes the questions, by provider. It fails closed: a provider
// with no name gets no cloud answers.

// TeamProviders are the cloud providers `team assist on --provider` takes
// (the bot's PLAIN_TEAM_AI_PROVIDER values). Each has its own processor
// name variable, PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>.
var TeamProviders = []string{"openai", "anthropic", "gemini"}

// ProcessorNameMax is the longest processor name, in characters: a company
// name on one small line of the consent card.
const ProcessorNameMax = 64

// ProcessorVar is the variable that holds provider's processor name.
func ProcessorVar(provider string) string {
	return "PLAIN_TEAM_AI_PROCESSOR_" + strings.ToUpper(provider)
}

// loadTeamAI reads the processor names. Errors name the variable, never
// its value.
func loadTeamAI(get Getenv, t *Team) []string {
	var errs []string
	for _, p := range TeamProviders {
		name := strings.TrimSpace(get(ProcessorVar(p)))
		if name == "" {
			continue
		}
		if utf8.RuneCountInString(name) > ProcessorNameMax || strings.IndexFunc(name, unicode.IsControl) >= 0 {
			errs = append(errs, fmt.Sprintf("%s must be the company's name on one line, at most %d characters", ProcessorVar(p), ProcessorNameMax))
			continue
		}
		if t.Processors == nil {
			t.Processors = map[string]string{}
		}
		t.Processors[p] = name
	}
	return errs
}

// AISummary is the line check-config prints for Plain Team's cloud
// answers: which providers have a processor name and which do not (their
// cloud answers stay off). Names of companies stay out of it, as values do.
func (t Team) AISummary() string {
	var named, unnamed []string
	for _, p := range TeamProviders {
		if t.Processors[p] != "" {
			named = append(named, p)
		} else {
			unnamed = append(unnamed, p)
		}
	}
	if len(named) == 0 {
		return "plain team: warning: no processor name (PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>), cloud answers stay off"
	}
	out := "plain team: processor names: " + strings.Join(named, ", ")
	if len(unnamed) > 0 {
		out += "; no name (cloud answers off): " + strings.Join(unnamed, ", ")
	}
	return out
}
