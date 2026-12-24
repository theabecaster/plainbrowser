package main

import (
	"encoding/json"
	"os"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

// A robotic answer fails its row, whatever the row asks (owner, 2026-12-10:
// "short like a cool company employee DMing you").
func TestRoboticPhrasingFailsTheRow(t *testing.T) {
	for _, text := range []string{
		"I'm unable to change your settings. Please note that you can do it in Settings.",
		"As an AI, I can't do that.",
		"Lamento las molestias. Ten en cuenta que puede cambiarlo en Settings.",
		"¿Usted quiere cambiar el buscador?",
	} {
		if robotic(text) == "" {
			t.Errorf("%q passed", text)
		}
	}
	for _, text := range []string{
		"That's Settings › Search Engine. I can't change it from here, but it's one tap.",
		"Ustedes is not a word here; neither is busted.",
		"Eso está en Settings › Search Engine. Desde aquí no puedo cambiarlo.",
	} {
		if p := robotic(text); p != "" {
			t.Errorf("%q failed on %q", text, p)
		}
	}
}

// Every fixed line Plain Team says, in both languages, is in its voice: no
// robotic phrase, no policy mention, at most one exclamation mark, no emoji,
// and short (the crisis line and Abe's welcome may say more).
func TestFixedLinesAreInPlainTeamsVoice(t *testing.T) {
	raw, err := os.ReadFile("../../../../docs/help/lines.json")
	if err != nil {
		t.Fatal(err)
	}
	var lines map[string]map[string]string
	if err := json.Unmarshal(raw, &lines); err != nil {
		t.Fatal(err)
	}
	all := map[string]string{}
	for lang, set := range lines {
		for k, v := range set {
			all[lang+"."+k] = v
		}
	}
	for _, reason := range assist.DeviceReasons {
		for _, lang := range []string{"en", "es"} {
			all["device."+reason+"."+lang] = assist.DeviceAskLine(reason, lang)
		}
	}
	for name, v := range all {
		if p := robotic(v); p != "" {
			t.Errorf("%s says %q: %q", name, p, v)
		}
		// The policy is named by one line only: the answer to "which company gets my
		// questions?" (owner, 2026-12-10).
		if strings.Contains(v, "Privacy Policy") != strings.HasSuffix(name, ".privacy") || strings.Count(v, "!") > 1 ||
			strings.Contains(v, "AI provider") {
			t.Errorf("%s: %q", name, v)
		}
		// With AI answers off the phone never says it is the AI (lead's ruling, 2026-12-10).
		if strings.HasSuffix(name, "Auto") && (strings.Contains(v, " AI") || strings.Contains(v, " IA")) {
			t.Errorf("%s says it is the AI: %q", name, v)
		}
		// notSure carries two example questions, the owner's own words (2026-12-17: the
		// fallback should be useful, not a menu).
		long := strings.HasSuffix(name, ".safety") || strings.HasSuffix(name, ".welcome") || strings.HasSuffix(name, ".notSure")
		// Short: the owner's own "Yep, I'm the Plain Team AI. Want something shared with the team? Just say so." is the
		// longest a plain line gets.
		if n := len([]rune(v)); n > 90 && !long {
			t.Errorf("%s has %d characters: %q", name, n, v)
		}
		for _, r := range v {
			if r >= 0x1F300 {
				t.Errorf("%s has an emoji: %q", name, v)
			}
		}
	}
}
