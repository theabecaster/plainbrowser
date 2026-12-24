package config

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Plain Team's cloud answers (docs/research/team-friend-design.md §10.7):
// the provider and who processes the questions. No switch (lead ruling
// 2026-12-15): with a Plain Team account both are required, and a server
// without them refuses to start.

// TeamProviders are the cloud providers PLAIN_TEAM_AI_PROVIDER takes (the
// bot's values). Each has its own processor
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
		if utf8.RuneCountInString(name) > ProcessorNameMax || strings.IndexFunc(name, unicode.IsControl) >= 0 || strings.ContainsAny(name, "{}") {
			errs = append(errs, fmt.Sprintf("%s must be the company's name on one line, at most %d characters", ProcessorVar(p), ProcessorNameMax))
			continue
		}
		if t.Processors == nil {
			t.Processors = map[string]string{}
		}
		t.Processors[p] = name
	}
	t.Provider = strings.TrimSpace(get("PLAIN_TEAM_AI_PROVIDER"))
	switch {
	case t.Account == [16]byte{}:
		if t.Provider != "" && !slices.Contains(TeamProviders, t.Provider) {
			errs = append(errs, "PLAIN_TEAM_AI_PROVIDER must be "+strings.Join(TeamProviders, ", ")+" or "+"unset")
		}
	case t.Provider == "":
		errs = append(errs, "PLAIN_TEAM_ACCOUNT needs PLAIN_TEAM_AI_PROVIDER ("+strings.Join(TeamProviders, ", ")+")")
	case !slices.Contains(TeamProviders, t.Provider):
		errs = append(errs, "PLAIN_TEAM_AI_PROVIDER must be "+strings.Join(TeamProviders, ", "))
	case t.Processors[t.Provider] == "":
		errs = append(errs, "PLAIN_TEAM_AI_PROVIDER needs "+ProcessorVar(t.Provider)+" (the processor the privacy policy names)")
	}
	if v := strings.TrimSpace(get("PLAIN_TEAM_AI_RETENTION_DAYS")); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 365 {
			errs = append(errs, "PLAIN_TEAM_AI_RETENTION_DAYS must be a number of days, 1 to 365")
		} else {
			t.RetentionDays = n
		}
	} else if t.Account != [16]byte{} {
		errs = append(errs, "PLAIN_TEAM_ACCOUNT needs PLAIN_TEAM_AI_RETENTION_DAYS (the days the privacy policy says the provider keeps what it gets)")
	}
	return errs
}

// AISummary is the line check-config prints for Plain Team's cloud
// answers: the provider and that its processor has a name (Load refuses a
// Plain Team without both). Names of companies stay out of it, as values do.
func (t Team) AISummary() string {
	return "plain team: provider " + t.Provider + ", processor name set"
}
