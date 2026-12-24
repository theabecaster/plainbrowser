package assist

import (
	"regexp"
	"strings"
)

// Personal data is masked before anything leaves for a provider (OWASP
// LLM02; docs/decisions.md, "Personal data is masked"): in the question, the
// earlier turns and Abe's words, an email address becomes "[email]", a phone
// number "[phone]", and a long digit run (a card or account number) or an IP
// address "[number]". The masked question is what the moderation, the
// embedding and the answer call get, and what the thread keeps. Versions,
// build numbers and dates stay as typed: they answer questions about Plain.
// The owner's reading log (team_chats.go) keeps the words as typed: it never
// leaves the server.

// The masks.
const (
	MaskEmail  = "[email]"
	MaskPhone  = "[phone]"
	MaskNumber = "[number]"
)

// reKeep matches what looks like a phone number and is not: a dotted version
// after a version word ("Plain 1.3", "iOS 27.2.1", "v1.3", "versión 1.3"),
// with its build in brackets ("1.3 (2612101200)"), a build number after
// "build" or "compilación", and a date ("2026-12-10", "10/12/2026").
const reKeep = `\b(?:plain|ios|ipados|version|versi[oó]n|v)\s*\d+(?:\.\d+)+(?:\s*\(\d+\))?` +
	`|\b\d+\.\d+(?:\.\d+)?\s*\(\d+\)` +
	`|\b(?:build|compilaci[oó]n)\s*[:#]?\s*\d+` +
	`|\b\d{4}-\d{1,2}-\d{1,2}\b|\b\d{1,2}[-./]\d{1,2}[-./]\d{4}\b`

// rePersonal finds, left to right, what to keep (group 1), an email address
// (group 2, reEmail) and a phone number or digit run (group 3, rePhone, with
// an opening bracket before it). At one position the first that matches wins,
// so a version is kept before rePhone can read it as a number.
var rePersonal = regexp.MustCompile(`(?i)(` + reKeep + `)|(` + reEmail.String() + `)|(\(?` + rePhone.String() + `)`)

var reDottedQuad = regexp.MustCompile(`^\d{1,3}(?:\.\d{1,3}){3}$`)

// maskPersonal returns text with its email addresses, phone numbers and long
// digit runs masked.
func maskPersonal(text string) string {
	if !strings.ContainsAny(text, "@0123456789") {
		return text
	}
	var b strings.Builder
	last := 0
	for _, m := range rePersonal.FindAllStringSubmatchIndex(text, -1) {
		if m[2] >= 0 {
			continue // kept
		}
		b.WriteString(text[last:m[0]])
		if m[4] >= 0 {
			b.WriteString(MaskEmail)
		} else {
			b.WriteString(numberMask(text[m[0]:m[1]]))
		}
		last = m[1]
	}
	if last == 0 {
		return text
	}
	b.WriteString(text[last:])
	return b.String()
}

// numberMask is the mask for a run rePhone matched: "[number]" for 13 digits
// or more without a leading "+" (a card or account number) and for an IP
// address, "[phone]" for the rest.
func numberMask(run string) string {
	digits := 0
	for _, r := range run {
		if r >= '0' && r <= '9' {
			digits++
		}
	}
	switch {
	case reDottedQuad.MatchString(run):
		return MaskNumber
	case digits >= 13 && !strings.HasPrefix(strings.TrimPrefix(run, "("), "+"):
		return MaskNumber
	}
	return MaskPhone
}

// maskWords turns the masks into spaces.
var maskWords = strings.NewReplacer(MaskEmail, " ", MaskPhone, " ", MaskNumber, " ")

// unmasked is text without its masks, for the search: a mask stands for the
// person's data, not for a word they wrote.
func unmasked(text string) string {
	if !strings.Contains(text, "[") {
		return text
	}
	return maskWords.Replace(text)
}

// providerText is text as it may leave for a provider: normalized first
// (plainText, Normalize without the link check's undotting: NFKC, and no
// zero-width, tag or variation selector characters), then masked. The order
// matters: a zero-width space inside an address ("ana\u200b@example.com") or
// full-width digits would hide it from the mask (docs/decisions.md, "Hidden
// characters").
func providerText(text string) string {
	return maskPersonal(plainText(text))
}

// maskTurns returns turns with their text as it may leave (providerText).
func maskTurns(turns []Turn) []Turn {
	if len(turns) == 0 {
		return turns
	}
	out := make([]Turn, len(turns))
	for i, t := range turns {
		out[i] = Turn{Role: t.Role, Text: providerText(t.Text)}
	}
	return out
}

// maskAll returns texts as they may leave (providerText).
func maskAll(texts []string) []string {
	if len(texts) == 0 {
		return texts
	}
	out := make([]string, len(texts))
	for i, t := range texts {
		out[i] = providerText(t)
	}
	return out
}
