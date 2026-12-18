package assist

import (
	"context"
	"regexp"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// Problems the team knows about (docs/research/team-app-knowledge-plan.md,
// part 2): the owner gives a confirmed report group a public-safe title
// (plain-team feedback group confirm --title, or group title). The titles of
// open groups go into the prompt as <known>, so the AI can say the team
// already knows about a problem, and still offer to share it so the person
// hears when it's fixed. A group closed with fixed_in leaves <known>.
//
// The titles change what the AI says but sit outside the prompt, answer and
// bot hashes, so they get the release notes' treatment: in production a title
// is told only when last-known.json (a record of a known run on the dev bot,
// plain-team-eval -suite known -record-known) checked that very title at this
// answer and bot hash (Config.KnownAllowed); any other title is left out.

// MaxKnown is the most titles in one request; MaxKnownChars the longest title.
const (
	MaxKnown      = 10
	MaxKnownChars = 120
)

// KnownTitle is a title as the prompt carries it and its record names it:
// trimmed, NFC, one line. "" for a title that cannot go: empty, too long, or
// with what could identify someone (an address, a link, a handle, a long
// number), which a public title never needs.
func KnownTitle(title string) string {
	t := strings.Join(strings.Fields(norm.NFC.String(title)), " ")
	if t == "" || utf8.RuneCountInString(t) > MaxKnownChars || reIdentifying.MatchString(t) {
		return ""
	}
	return t
}

// reIdentifying matches what a known title must never hold: an email address
// or handle (@), a link, a web address, or a run of five or more digits.
var reIdentifying = regexp.MustCompile(`(?i)@|https?:|www\.|\.(com|net|org|io|dev)\b|[0-9]{5,}`)

// KnownHash is the hash a known record holds for a title (KnownTitle's form).
func KnownHash(title string) string { return HashBytes([]byte(KnownTitle(title))) }

// knownFor is the <known> titles for a question: an eval question's own
// stand-in (none when it has none, so an eval run never depends on the dev
// bot's groups), else the bot's open titled groups (Config.Known) that the
// gate allows (Config.KnownAllowed), at most MaxKnown.
func (s *Service) knownFor(ctx context.Context, ev *Eval) []string {
	var titles []string
	switch {
	case ev != nil:
		titles = ev.Known
	case s.cfg.Known != nil:
		titles = s.cfg.Known(ctx)
	}
	var out []string
	seen := map[string]bool{}
	for _, t := range titles {
		t = KnownTitle(t)
		if t == "" || seen[t] || (ev == nil && s.cfg.KnownAllowed != nil && !s.cfg.KnownAllowed(t)) {
			continue
		}
		seen[t] = true
		out = append(out, t)
		if len(out) == MaxKnown {
			break
		}
	}
	return out
}

// knownBlock is the <known> block, one title a line; "" for none. The titles
// are the owner's words, yet their angle brackets are neutralised as a
// person's are, so no title can close the block.
func knownBlock(titles []string) string {
	if len(titles) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("<known>\n")
	for _, t := range titles {
		b.WriteString("- ")
		b.WriteString(personText.Replace(t))
		b.WriteString("\n")
	}
	b.WriteString("</known>\n")
	return b.String()
}
