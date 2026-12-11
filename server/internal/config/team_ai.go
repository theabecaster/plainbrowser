package config

import (
	"fmt"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Plain Team's cloud answers (docs/research/team-friend-design.md §10.7):
// who processes the questions, by provider, and the App Store storefronts
// whose people get no cloud answers. Both fail closed: no name, no cloud
// answers; no storefront, no cloud answers.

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

// euEEAStorefronts are the EU's 27 members and the EEA's other three
// (Iceland, Liechtenstein, Norway), as the App Store's storefront codes
// (ISO 3166-1 alpha-3). The UK is not in it: that waits for the lawyer.
var euEEAStorefronts = []string{
	"AUT", "BEL", "BGR", "HRV", "CYP", "CZE", "DNK", "EST", "FIN", "FRA", "DEU", "GRC", "HUN", "IRL",
	"ITA", "LVA", "LTU", "LUX", "MLT", "NLD", "POL", "PRT", "ROU", "SVK", "SVN", "ESP", "SWE",
	"ISL", "LIE", "NOR",
}

func defaultOffStorefronts() map[string]bool {
	out := make(map[string]bool, len(euEEAStorefronts))
	for _, c := range euEEAStorefronts {
		out[c] = true
	}
	return out
}

// StorefrontCode is a storefront code as the app sends it, upper-cased;
// "" unless it is three letters A to Z.
func StorefrontCode(s string) string {
	s = strings.ToUpper(s)
	if len(s) != 3 {
		return ""
	}
	for _, r := range s {
		if r < 'A' || r > 'Z' {
			return ""
		}
	}
	return s
}

// loadTeamAI reads the processor names and the storefront list. Errors
// name the variable, never its value.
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
	v := strings.TrimSpace(get("PLAIN_TEAM_AI_OFF_STOREFRONTS"))
	switch {
	case v == "":
		t.OffStorefronts, t.OffStorefrontsDefault = defaultOffStorefronts(), true
	case v == "none":
		t.OffStorefronts = map[string]bool{}
	default:
		list := map[string]bool{}
		for _, part := range strings.Split(v, ",") {
			part = strings.TrimSpace(part)
			if part == "" {
				continue
			}
			code := StorefrontCode(part)
			if code == "" {
				errs = append(errs, "PLAIN_TEAM_AI_OFF_STOREFRONTS must be storefront codes (ISO 3166-1 alpha-3, like FRA), comma-separated, or none")
				return errs
			}
			list[code] = true
		}
		if len(list) == 0 {
			errs = append(errs, "PLAIN_TEAM_AI_OFF_STOREFRONTS must list at least one storefront, or be none or unset")
			return errs
		}
		t.OffStorefronts = list
	}
	return errs
}

// AISummary is the line check-config prints for Plain Team's cloud
// answers: which providers have a processor name, which do not (their
// cloud answers stay off), and how many storefronts get none. Names of
// companies stay out of it, as values do.
func (t Team) AISummary() string {
	var named, unnamed []string
	for _, p := range TeamProviders {
		if t.Processors[p] != "" {
			named = append(named, p)
		} else {
			unnamed = append(unnamed, p)
		}
	}
	var b strings.Builder
	if len(named) == 0 {
		b.WriteString("plain team: warning: no processor name (PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>), cloud answers stay off")
	} else {
		fmt.Fprintf(&b, "plain team: processor names: %s", strings.Join(named, ", "))
		if len(unnamed) > 0 {
			fmt.Fprintf(&b, "; no name (cloud answers off): %s", strings.Join(unnamed, ", "))
		}
	}
	switch {
	case len(t.OffStorefronts) == 0:
		b.WriteString("; cloud answers off in no storefront (only where none is sent)")
	case t.OffStorefrontsDefault:
		fmt.Fprintf(&b, "; cloud answers off in %d storefronts (the EU and EEA)", len(t.OffStorefronts))
	default:
		codes := t.OffStorefrontList()
		fmt.Fprintf(&b, "; cloud answers off in %d storefronts (%s)", len(codes), strings.Join(codes, ","))
	}
	return b.String()
}

// OffStorefrontList is the list, sorted.
func (t Team) OffStorefrontList() []string {
	codes := make([]string, 0, len(t.OffStorefronts))
	for c := range t.OffStorefronts {
		codes = append(codes, c)
	}
	slices.Sort(codes)
	return codes
}
