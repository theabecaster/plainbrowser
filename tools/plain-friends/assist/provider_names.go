package assist

import (
	_ "embed"
	"regexp"
	"strings"
)

// No AI provider's name in Plain Team's answers (owner, 2026-12-10): the
// provider may change, and only the privacy policy names it. The names are
// the list the app's lint reads (scripts/provider-name-lint.py).
//
//go:embed provider_names.txt
var providerNamesFile string

// reProvider matches any name of the list as a whole word, case ignored.
var reProvider = regexp.MustCompile(`(?i)` + wordStart + `(` + strings.Join(providerPatterns(providerNamesFile), "|") + `)` + wordEnd)

// providerPatterns reads the [names] section: one pattern per line, a
// comment after "#".
func providerPatterns(file string) []string {
	var out []string
	section := ""
	for _, line := range strings.Split(file, "\n") {
		t := strings.TrimSpace(line)
		if t == "" || strings.HasPrefix(t, "#") {
			continue
		}
		if strings.HasPrefix(t, "[") {
			section = t
			continue
		}
		if section == "[names]" {
			if p := strings.TrimSpace(strings.SplitN(t, "#", 2)[0]); p != "" {
				out = append(out, p)
			}
		}
	}
	return out
}

// providerName returns the first provider name text holds that the
// request's articles do not ("" for none). An article may name one in
// another sense (the search engines ChatGPT and Perplexity), and an answer
// from it may repeat it; Plain Team's own provider is in no article
// (the lint).
func providerName(text string, req Request) string {
	t := Normalize(text)
	var src strings.Builder
	for _, a := range req.Articles {
		src.WriteString(a.Title + "\n" + a.Body + "\n")
	}
	articles := strings.ToLower(Normalize(src.String()))
	for _, m := range reProvider.FindAllStringSubmatch(t, -1) {
		if !strings.Contains(articles, strings.ToLower(m[2])) {
			return m[2]
		}
	}
	return ""
}

// asksProvider reports whether a question asks which AI answers, who makes
// it, or whether it is a named one ("are you ChatGPT?", "¿qué IA usas?").
func asksProvider(q string) bool {
	if reProvider.MatchString(Normalize(q)) {
		return true
	}
	ai, asks := false, false
	for _, w := range phraseFold(q) {
		switch w {
		case "ai", "ia", "llm", "model", "modelo", "provider", "proveedor":
			ai = true
		case "which", "what", "who", "whose", "company", "cual", "que", "quien", "empresa", "behind", "detra", "power", "powered":
			asks = true
		}
	}
	return ai && asks
}
