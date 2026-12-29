package assist

import (
	"strings"
	"testing"
)

// check08 checks an answer to a question from the 0.8 fixture build, with the
// notes the service would give it.
func check08(t *testing.T, notes []Release) (*Help, func(lang, question, kind, text string) Checked) {
	t.Helper()
	base := devHelp(t)
	h, ok := FixtureHelp(base, 2600000100)
	if !ok {
		t.Fatal("no 0.8 fixture")
	}
	if notes == nil {
		notes = h.Releases
	}
	return h, func(lang, question, kind, text string) Checked {
		rel := SelectReleasesAskedAll(notes, 2600000100, nil, askedArticles(base, question), true)
		return Check(Reply{Kind: kind, Text: text}, Request{Lang: lang, Releases: rel}, h)
	}
}

// REL-025-en (runs 20261229-091917 and -143555): a renamed feature's name and
// place in the person's own build are sent as written. The rename's note
// shares most of their words, and the filter took them for the newer steps.
func TestARenamedFeaturesOwnNameAndPlaceAreSent(t *testing.T) {
	_, check := check08(t, nil)
	for _, c := range []struct{ lang, question, text string }{
		// The model's own replies, as saved.
		{"en", "where is listen to page", "In Plain 0.8, it’s called Read Aloud: open an article, tap More, then Read Aloud."},
		{"en", "where is listen to page", "In Plain 0.8, it’s called Read Aloud: open More on an article, then tap Read Aloud."},
		{"en", "where is listen to page", "In Plain 0.8, it’s called Read Aloud: open an article, tap More, then Read Aloud. In Plain 0.9, it’s called Listen to Page."},
		{"en", "where is listen to page", "In Plain 0.8, it’s called Read Aloud. On an article, open More and tap Read Aloud."},
		{"es", "no encuentro Reopen Closed Tab", "En Plain 0.8 se llama Undo Close Tab: mantén pulsado More y tócalo. En iPad y Duo, mantén pulsado Tabs."},
		// The new name beside it, as a newer version's.
		{"en", "where is listen to page", "In your version it's called Read Aloud, in More; Listen to Page is its name in Plain 0.9."},
		{"en", "where is listen to page", "Listen to Page is the name in Plain 0.9; in yours it's called Read Aloud, in More."},
		{"es", "dónde está Listen to Page", "En tu versión se llama Read Aloud, en More; en Plain 0.9 se llama Listen to Page."},
		{"es", "dónde está Listen to Page", "En Plain 0.8 se llama Read Aloud: abre More y toca Read Aloud. En Plain 0.9 se llama Listen to Page."},
		{"es", "dónde está Listen to Page", "En Plain 0.8 se llama Read Aloud: abre More y toca Read Aloud. En una versión más nueva se llama Listen to Page."},
		{"en", "where is listen to page", "In your version it's called Read Aloud, in More. In a newer version it's called Listen to Page."},
		{"en", "where is reopen closed tab", "In your version it's called Undo Close Tab: touch and hold More (Tabs on iPad and Duo), then tap it."},
	} {
		if got := check(c.lang, c.question, KindAnswer, c.text); !got.Send || got.Text != c.text || !got.Model {
			t.Errorf("%q\n changed: %+v", c.text, got)
		}
	}
}

// The other direction: what the person's build lacks still goes, though the
// reply says the build's own name.
func TestARenamesNewerStepsStillGo(t *testing.T) {
	h, check := check08(t, nil)
	moved := []Release{
		{Build: 2600000100, Version: "0.8"},
		{Build: 2600000200, Version: "0.9", Lines: []ReleaseLine{
			line("Changed", "listen", "Read Aloud is now called Listen to Page, in Page Tools."),
			line("New", "translate", "Translate a page you can't read: open More and tap Translate."),
		}},
	}
	_, checkMoved := check08(t, moved)
	for _, c := range []struct {
		name       string
		check      func(lang, question, kind, text string) Checked
		lang, text string
	}{
		{"the new name as this version's", check, "en", "In Plain 0.8, Read Aloud is called Listen to Page, in More."},
		{"the new name with no version", check, "en", "Read Aloud is now called Listen to Page, in More."},
		{"the names swapped", check, "en", "Listen to Page is called Read Aloud in Plain 0.9, in More."},
		{"Spanish: the new name as this version's", check, "es", "En tu versión, Read Aloud se llama Listen to Page, en More."},
		{"Spanish: the new name with no version", check, "es", "Read Aloud ahora se llama Listen to Page, en More."},
		{"a place only the newer version has", checkMoved, "en", "In Plain 0.8, it's called Read Aloud, in the page tools."},
		{"Spanish: that place, with the newer name right", checkMoved, "es", "Se llama Read Aloud, en Page Tools; en Plain 0.9 se llama Listen to Page."},
		{"the newer place of Reopen Closed Tab", check, "en", "In your version it's called Undo Close Tab: touch and hold Tabs, then tap it."},
		// Codex's counterexamples.
		{"the new name again, as theirs", check, "en", "Read Aloud is called Listen to Page in Plain 0.9; in yours it's also Listen to Page."},
		{"Spanish: the new name again, as theirs", check, "es", "Read Aloud se llama Listen to Page en Plain 0.9; en la tuya también se llama Listen to Page."},
		{"the new name's steps after it", check, "en", "Read Aloud is called Listen to Page in Plain 0.9; open More and select the option Listen to Page."},
		{"Spanish: the new name's steps after it", check, "es", "Read Aloud se llama Listen to Page en Plain 0.9; abre More y elige la opción Listen to Page."},
		{"the new name's steps, the version before", check, "en", "In Plain 0.9 Read Aloud has a new name; open More and select the option Listen to Page."},
		{"a place no build has", check, "en", "In your version, it's called Read Aloud, in More under Page Tools."},
		{"Spanish: a place no build has", check, "es", "En tu versión, Read Aloud está en More, dentro de Page Tools; en Plain 0.9 se llama Listen to Page."},
		{"the iPad's place on iPhone", check, "en", "On iPhone, touch and hold the button labeled Tabs, then tap Undo Close Tab."},
		{"the iPad's place on no device", check, "en", "Touch and hold the button labeled Tabs, then tap Undo Close Tab."},
		{"the new name with hyphens", check, "en", "In More, Read Aloud is now called Listen-to-Page."},
		{"Spanish: the new name with hyphens", check, "es", "En More, Read Aloud ahora se llama Listen-to-Page."},
		{"a feature the build lacks", check, "en", "Dictate a search by tapping the address bar, then the microphone at the right end of the field."},
	} {
		got := c.check(c.lang, "where is listen to page", KindAnswer, c.text)
		if got.Send && got.Text != h.Line("newer", c.lang) {
			t.Errorf("%s: %q went through: %+v", c.name, c.text, got)
		}
	}
	// Only the own sentence stays when another gives the newer steps.
	own := "In Plain 0.8, it's called Read Aloud: open an article, tap More, then Read Aloud."
	if got := check("en", "where is listen to page", KindAnswer, own+" Open More and tap Listen to Page."); got.Send && strings.Contains(got.Text, "Listen to Page") {
		t.Errorf("the newer name's steps went through: %+v", got)
	}
}

// A sentence that brings another newer feature beside the new name still gets
// the line to update.
func TestARenameNeverHidesAnotherNewerFeature(t *testing.T) {
	h, check := check08(t, nil)
	for _, c := range []struct{ lang, text string }{
		{"en", "Read Aloud is in More. Plain 0.9 adds Listen to Page and the ability to dictate a search."},
		{"es", "Read Aloud está en More. Plain 0.9 incluye Listen to Page y la opción de dictar una búsqueda."},
	} {
		if got := check(c.lang, "where is listen to page", KindAnswer, c.text); !got.Send || got.Text != h.Line("newer", c.lang)+" "+c.text {
			t.Errorf("%q: want the newer line first: %+v", c.text, got)
		}
	}
}

// REL-007-en: when only the bot's fixed newer line is left, it is a fixed
// line (never "the model's own words"), whichever filter left it; with any
// words of the model's beside it, it is not.
func TestTheNewerLineAloneIsAFixedLine(t *testing.T) {
	h, check := check08(t, nil)
	for _, c := range []struct{ lang, question, text string }{
		{"en", "how do i get the coral icon for plain on my home screen", "Picking another look for Plain’s Home Screen icon is in Plain 1.0. Update Plain in the App Store to get it."},
		{"es", "cómo cambio el icono de la app de plain", "Cambiar el icono está en Plain 1.0; tu versión, Plain 0.8, aún no lo tiene."},
		{"es", "¿puedo cambiarle el icono a plain?", "Sí, pero está en Plain 1.0: actualiza desde el App Store y ve a Settings › App Icon."},
		{"en", "can plain translate a page into english", h.Line("newer", "en")},
		{"en", "where do i change the search engine", "Dictate a search by tapping the address bar, then the microphone at the right end of the field."},
	} {
		if got := check(c.lang, c.question, KindAnswer, c.text); !got.Send || got.Text != h.Line("newer", c.lang) || got.Model {
			t.Errorf("%q: want the fixed line, not the model's: %+v", c.text, got)
		}
	}
	// A fixed line keeps none of the model's place or offer either.
	base := devHelp(t)
	rel := SelectReleasesAskedAll(h.Releases, 2600000100, nil, askedArticles(base, "can plain translate a page into english"), true)
	if got := Check(Reply{Kind: KindAnswer, Text: "Translate is in Plain 0.9.", Place: "settings", Offer: OfferReport},
		Request{Lang: "en", Releases: rel, Places: []string{"settings"}}, h); !got.Send || got.Model || got.Place != "" || got.Offer != "" {
		t.Errorf("the fixed line kept the model's place or offer: %+v", got)
	}
	got := check("en", "how do i dictate a search instead of typing", KindAnswer, "Dictating a search is in Plain 0.9. Your version, Plain 0.8, doesn’t have it.")
	if !got.Send || got.Text == h.Line("newer", "en") || !got.Model {
		t.Errorf("the model's words beside the line: %+v", got)
	}
}

// REL-006-es (first tries of runs 20261229-091917 and -100834): a reply of
// kind unknown that names the version bringing what was asked for, in words
// the note does not use, says to update too. A plain "not sure", and a feature
// in no version yet, stay as they are.
func TestAnUnsureReplyThatNamesTheAskedVersionSaysToUpdate(t *testing.T) {
	base := devHelp(t)
	h, ok := FixtureHelp(base, 2600000200)
	if !ok {
		t.Fatal("no 0.9 fixture")
	}
	check := func(lang, question, text string) Checked {
		rel := SelectReleasesAskedAll(h.Releases, 2600000200, nil, askedArticles(base, question), true)
		return Check(Reply{Kind: KindUnknown, Text: text}, Request{Lang: lang, Releases: rel}, h)
	}
	for _, c := range []struct{ lang, question, text string }{
		{"es", "puedo cambiar el ícono de plain", "No está en tu versión de Plain; cambiar el ícono llega en Plain 1.0. ¿Quieres que se lo comparta al equipo?"},
		{"es", "puedo cambiar el ícono de plain", "No está en tu versión de Plain; esa opción llega en Plain 1.0. Si quieres, puedo compartirlo con el equipo."},
		{"en", "can i change plain's app icon", "It isn't in your version; that came in Plain 1.0. Want me to share it with the team?"},
	} {
		if got := check(c.lang, c.question, c.text); !got.Send || got.Text != h.Line("newer", c.lang)+" "+c.text || !got.Model {
			t.Errorf("%q: want the newer line first: %+v", c.text, got)
		}
	}
	for _, c := range []struct{ lang, question, text string }{
		{"es", "puedo cambiar el ícono de plain", "No lo sé con seguridad. ¿Quieres que se lo comparta al equipo?"},
		{"en", "is summarize in my version?", "No, Summarize isn’t in Plain 0.9."},
		{"en", "where do i change the search engine", "Not sure about that one in Plain 1.0. Want me to share it with the team?"},
	} {
		if got := check(c.lang, c.question, c.text); !got.Send || got.Text != c.text {
			t.Errorf("%q changed: %+v", c.text, got)
		}
	}
}
