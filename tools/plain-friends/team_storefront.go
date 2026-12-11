package main

import (
	"errors"
	"strings"
)

// The EU gate on the bot (docs/research/team-friend-design.md §10.7): the
// app sends its App Store storefront (ISO 3166-1 alpha-3) with each team_q
// and team_consent. A question from a storefront on the list never reaches
// the model, and neither does one that names none (a build from before the
// gate) or a malformed one: the gate fails closed. The server's team_assist
// applies the same list, so the app shows no consent card there; this is
// the second net, for older builds and anything that slips past.

// euEEAStorefronts is the default list, the same as the server's
// (server/internal/config/team_ai.go; a test holds them equal): the EU's
// 27 and Iceland, Liechtenstein and Norway. The UK waits for the lawyer.
var euEEAStorefronts = []string{
	"AUT", "BEL", "BGR", "HRV", "CYP", "CZE", "DNK", "EST", "FIN", "FRA", "DEU", "GRC", "HUN", "IRL",
	"ITA", "LVA", "LTU", "LUX", "MLT", "NLD", "POL", "PRT", "ROU", "SVK", "SVN", "ESP", "SWE",
	"ISL", "LIE", "NOR",
}

// storefrontCode is a storefront as sent, upper-cased; "" unless it is
// three letters A to Z.
func storefrontCode(s string) string {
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

// storefrontOpen reports whether the model may answer someone in this
// storefront: a well-formed code that is not on the list.
func storefrontOpen(off map[string]bool, storefront string) bool {
	code := storefrontCode(storefront)
	return code != "" && !off[code]
}

// parseOffStorefronts reads PLAIN_TEAM_AI_OFF_STOREFRONTS: unset is the EU
// and EEA, "none" is no storefront, anything else comma-separated codes.
func parseOffStorefronts(v string) (map[string]bool, error) {
	v = strings.TrimSpace(v)
	out := map[string]bool{}
	switch v {
	case "":
		for _, c := range euEEAStorefronts {
			out[c] = true
		}
		return out, nil
	case "none":
		return out, nil
	}
	for _, part := range strings.Split(v, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		code := storefrontCode(part)
		if code == "" {
			return nil, errors.New("PLAIN_TEAM_AI_OFF_STOREFRONTS must be storefront codes (ISO 3166-1 alpha-3, like FRA), comma-separated, or none")
		}
		out[code] = true
	}
	if len(out) == 0 {
		return nil, errors.New("PLAIN_TEAM_AI_OFF_STOREFRONTS must list at least one storefront, or be none or unset")
	}
	return out, nil
}
