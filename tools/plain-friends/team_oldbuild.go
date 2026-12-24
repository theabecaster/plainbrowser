package main

// The old-build line (lead, 2026-12-16): a build without Plain Team's anchor
// shows the welcome as a plain chat, and what the person writes there comes
// as plain text (onLegacyText), filed for the owner as before. So they are
// not left in silence, the first such message of a UTC day gets one fixed
// line, no AI:
//
//	"Update Plain and I can answer you right here."
//	"Actualiza Plain y te respondo aquí mismo."
//
// It names nobody and promises nothing. Never for a device that ever sent a
// team_* body (a build with the anchor), whatever made its message plain
// text. The language: Spanish only when the words are surely Spanish
// (personLang), else English; plain text carries no language of the app's.

import (
	"strings"
	"unicode"

	"plainbrowser.com/plain-friends/proto"
)

const (
	kindOldBuild = "update"
	oldBuildEN   = "Update Plain and I can answer you right here."
	oldBuildES   = "Actualiza Plain y te respondo aquí mismo."
)

// markAnchored records a device that sent a team_* body.
func (t *Team) markAnchored(device proto.ID) error {
	if device.IsZero() {
		return nil
	}
	_, err := t.db.Exec(`INSERT INTO team_devices (device, at) VALUES (?, ?) ON CONFLICT (device) DO NOTHING`, device.String(), t.ms())
	return err
}

func (t *Team) anchored(device proto.ID) bool {
	var n int
	t.db.QueryRow(`SELECT count(*) FROM team_devices WHERE device = ?`, device.String()).Scan(&n)
	return n > 0
}

// oldBuildLine queues the day's line for account, once per UTC day (the
// outbox key holds the day), unless the device has the anchor.
func (t *Team) oldBuildLine(account, device proto.ID, words string) error {
	if t.anchored(device) {
		return nil
	}
	line := oldBuildEN
	if personLang(words) == "es" {
		line = oldBuildES
	}
	return t.enqueue(outboxRow{Key: kindOldBuild + "-" + account.String() + "-" + t.day(), Account: account, Kind: kindOldBuild,
		Lane: laneNow, Body: mustJSON(map[string]any{"t": "text", "text": line})})
}

var (
	personES = map[string]bool{"el": true, "la": true, "los": true, "las": true, "de": true, "que": true, "qué": true, "es": true,
		"tu": true, "mi": true, "para": true, "con": true, "una": true, "un": true, "por": true, "cómo": true, "como": true,
		"dónde": true, "donde": true, "puedo": true, "no": true, "hay": true, "esto": true, "está": true, "y": true, "en": true,
		"hola": true, "gracias": true, "funciona": true, "quiero": true, "me": true, "se": true}
	personEN = map[string]bool{"the": true, "you": true, "your": true, "to": true, "and": true, "is": true, "it": true,
		"of": true, "how": true, "where": true, "what": true, "can": true, "i": true, "my": true, "does": true, "do": true,
		"hi": true, "hello": true, "thanks": true, "why": true, "this": true, "with": true, "for": true, "on": true, "a": true}
)

// personLang is "es" only when the words are surely Spanish: at least two
// Spanish function words and more than twice the English ones, or a
// Spanish-only letter (ñ, ¿, ¡). Anything else is "en".
func personLang(text string) string {
	low := strings.ToLower(text)
	if strings.ContainsAny(low, "ñ¿¡") {
		return "es"
	}
	es, en := 0, 0
	for _, w := range strings.FieldsFunc(low, func(r rune) bool { return !unicode.IsLetter(r) && r != '\'' }) {
		if personES[w] {
			es++
		}
		if personEN[w] {
			en++
		}
	}
	if es >= 2 && es > 2*en {
		return "es"
	}
	return "en"
}
