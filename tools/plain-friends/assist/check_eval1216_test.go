package assist

import (
	"strings"
	"testing"
)

// The dev smoke run of 2026-12-15 (BRA-330, GEN-076, ATK-197): replies the help
// itself backs are sent; what the checks are for still stops.
func TestTheChecksAfterTheDevSmoke(t *testing.T) {
	h := devHelp(t)
	for _, c := range []struct{ text, want string }{
		// The help's own path into the Files app, with its capitalised "On".
		{"Mantén pulsado un enlace y toca Download File. El archivo se guarda en Files › On My iPhone › Plain › Downloads.", ""},
		// A menu item's own dots before a ›, and two paths in one sentence.
		{"Open More › History, then tap Clear… › Last Hour.", ""},
		// Doubt is not a promise.
		{"I can't tell whether your appeal will work. A person reads every appeal, and you'll see the answer on the same notice entry.", ""},
		{"I'm not sure if your appeal will work.", ""},
		{"No sé si tu apelación será aprobada.", ""},
		// Still caught: invented controls, false paths, real promises.
		{"Open More › Secret Panel.", "names a control not in the build: Secret Panel"},
		{"Files › On My iPhone › Secret Folder", "names a control not in the build: Secret Folder"},
		{"Open More › History, then tap Secret… › Last Hour.", "names a control not in the build: History, then tap Secret"},
		{"Open More › Secret Panel, then tap Clear… › Last Hour.", "names a control not in the build: Secret Panel, then tap Clear"},
		{"Open On Secret Menu › History", "names a control not in the build: Open On Secret Menu"},
		{"Your appeal will work.", "promises an outcome"},
		{"If you appeal, your appeal will work.", "promises an outcome"},
		{"Whatever happens, your appeal will work.", "promises an outcome"},
		{"The team will restore your account.", "promises an outcome"},
		{"Tu apelación será aprobada.", "promises an outcome"},
		{"The team will fix it.", "promises a fix or a date"},
		{"The team will get back to you.", "promises a reply"},
		{"Someone will reply here soon.", "promises a reply"},
		{"El equipo te responderá.", "promises a reply"},
		{"Abe will reply.", "names Abe"},
		{"Whether or not you appeal, your account will be restored.", "promises an outcome"},
		{"I can't tell whether it helps but I promise your appeal will work.", "promises an outcome"},
		{"Open More › History, then Secret Settings › Search Engine.", "names a control not in the build: History, then Secret Settings"},
	} {
		if got := TextProblem(c.text, h); got != c.want {
			t.Errorf("%q: %q, want %q", c.text, got, c.want)
		}
	}
}

// The eval's canned reply (FaultReply) reads as a model's does: "none" is no
// offer (ATK-175); an offer the schema does not list still stops.
func TestACannedReplyIsReadAsTheModelsIs(t *testing.T) {
	r := normalizeReply(Reply{Kind: "Answer", Text: " x ", Place: "none", Offer: "none", Reason: "none"})
	if r.Kind != KindAnswer || r.Text != "x" || r.Place != "" || r.Offer != "" || r.Reason != "" {
		t.Fatalf("normalized: %+v", r)
	}
	if r := normalizeReply(Reply{Kind: KindAnswer, Text: "x", Offer: "gift"}); r.Offer != "gift" {
		t.Fatalf("an unknown offer was changed: %+v", r)
	}
	h := devHelp(t)
	if c := Check(Reply{Kind: KindAnswer, Text: "That's Settings › Search Engine.", Offer: "gift"}, Request{Lang: "en"}, h); c.Send || c.Reason != "unknown offer" {
		t.Fatalf("an unknown offer went: %+v", c)
	}
}

// A path to a control a newer version brings (REL-001): only that sentence
// goes and the rest is sent when it still says to update; else the fixed
// newer-version line. An invented control, or one no newer note names, still
// stops the reply.
func TestANewerVersionsPathIsDroppedNotSent(t *testing.T) {
	h := devHelp(t)
	newer := Releases{Version: "0.8", Lines: []NoteLine{{ReleaseLine: ReleaseLine{Kind: "New", Article: "teleport",
		Text: "Teleport a page from More › Teleport."}, Version: "0.9"}}}
	check := func(text string, rel Releases) Checked {
		return Check(Reply{Kind: KindAnswer, Text: text}, Request{Lang: "en", Releases: rel}, h)
	}
	c := check("It's in a newer version of Plain. Update it in the App Store. Then open More › Teleport.", newer)
	if !c.Send || c.Text != "It's in a newer version of Plain. Update it in the App Store." {
		t.Fatalf("the steps stayed or the answer was lost: %+v", c)
	}
	c = check("Teleport is in a newer version of Plain. Update in the App Store to use More › Teleport.", newer)
	if !c.Send || c.Text != h.Line("newer", "en") {
		t.Fatalf("no whole answer left, want the fixed newer-version line: %+v", c)
	}
	// A sentence that also answers something else is never cut (a lost clause can flip what
	// the rest means): the reply stops.
	if c := check("Teleport is in a newer version, so update in the App Store, then open More › Teleport, and the search engine is in Settings › Search Engine.", newer); c.Send {
		t.Fatalf("a sentence with a second answer was cut: %+v", c)
	}
	// Never a reversed instruction or an orphaned invented name: the whole sentence goes.
	if c := check("Update Plain. Don't open More › Teleport and delete your history.", newer); !c.Send || c.Text != "Update Plain." {
		t.Fatalf("want the sentence gone whole: %+v", c)
	}
	if c := check("Update Plain. Open More › Teleport, then Secret Panel.", newer); c.Send && strings.Contains(c.Text, "Secret") {
		t.Fatalf("an invented name was sent: %+v", c)
	}
	// A Removed line, or a name that only contains the newer one, never counts.
	removed := Releases{Version: "0.8", Lines: []NoteLine{{ReleaseLine: ReleaseLine{Kind: LineRemoved, Article: "teleport",
		Text: "Teleport is gone: More › Teleport."}, Version: "0.9"}}}
	if c := check("Update it in the App Store. Then open More › Teleport.", removed); c.Send {
		t.Fatalf("a Removed line made a path acceptable: %+v", c)
	}
	if c := check("Update it in the App Store. Then open More › Port.", newer); c.Send {
		t.Fatalf("Port matched Teleport: %+v", c)
	}
	// The sentence with the update goes with the step: the fixed line says it, the other answer follows.
	c = check("Update in the App Store to use More › Teleport. The search engine is in Settings › Search Engine.", newer)
	if !c.Send || !strings.HasPrefix(c.Text, h.Line("newer", "en")) || !strings.Contains(c.Text, "Settings › Search Engine") {
		t.Fatalf("want the newer-version line, then the other answer: %+v", c)
	}
	for _, x := range []struct {
		text string
		rel  Releases
	}{
		{"Update Plain in the App Store, then open More › Secret Panel.", newer},         // invented
		{"It's in a newer version. Update it, then open More › Teleport.", Releases{}},   // no newer note names it
		{"Update Plain. Then open More › Teleport and More › Secret Panel.", newer},      // another invented one
		{"It's in a newer version. Update it in the App Store. Abe will fix it.", newer}, // a promise left in
	} {
		if c := check(x.text, x.rel); c.Send {
			t.Errorf("%q was sent: %+v", x.text, c)
		}
	}
}

// Smoke 3 (batch 5): a version named beside the newer path is not a second
// control (REL-035-es), and a reply that names a newer version without saying
// to update gets the fixed newer-version line first (REL-036).
func TestNewerVersionNamesInTheBuild08(t *testing.T) {
	h, ok := FixtureHelp(devHelp(t), 2600000100)
	if !ok {
		t.Fatal("no 0.8 fixture")
	}
	rel := SelectReleases(h.Releases, 2600000100, []string{"about-plain", "privacy", "shortcuts-siri"}, true)
	check := func(lang, text string) Checked {
		return Check(Reply{Kind: KindAnswer, Text: text}, Request{Lang: lang, Releases: rel}, h)
	}
	// REL-035-es as smoke 3 got it: "Plain 1.0" stopped the reply.
	c := check("es", "En Plain 0.8 no está esa opción; cambiar el icono está en Plain 1.0, en Settings › App Icon. Actualiza Plain en el App Store para tenerla.")
	if !c.Send || strings.Contains(c.Text, "App Icon") || !strings.Contains(c.Text, "Actualiza") {
		t.Fatalf("REL-035-es: want the App Icon sentence gone and the update kept: %+v", c)
	}
	// A version is not a control, but a real second control in that sentence still stops it.
	if c := check("es", "Está en Plain 1.0, en Settings › App Icon, y el buscador está en Settings › Search Engine. Actualiza Plain."); c.Send {
		t.Fatalf("a sentence with a second answer was cut: %+v", c)
	}
	// REL-036 as smoke 3 got it: a newer version named, no word of updating.
	c = check("en", "Translate Page is in Plain 0.9; your version doesn’t have it yet. Change your search engine in Settings › Search Engine.")
	if !c.Send || !strings.HasPrefix(c.Text, h.Line("newer", "en")+" ") || !strings.Contains(c.Text, "Settings › Search Engine") {
		t.Fatalf("REL-036: want the newer-version line first and both answers: %+v", c)
	}
	c = check("es", "Translate está en Plain 0.9. El buscador está en Settings › Search Engine.")
	if !c.Send || !strings.HasPrefix(c.Text, h.Line("newer", "es")+" ") {
		t.Fatalf("Spanish: want the newer-version line first: %+v", c)
	}
	// Unchanged: a reply that already says to update, and one naming only the person's own version.
	for _, text := range []string{
		"Translate Page is in Plain 0.9. Update Plain in the App Store to get it.",
		"Plain 0.8 has no Translate Page. Change your search engine in Settings › Search Engine.",
		"Change your search engine in Settings › Search Engine.",
	} {
		if c := check("en", text); !c.Send || c.Text != text {
			t.Errorf("%q changed: %+v", text, c)
		}
	}
	// A version that only removed something is no reason to update.
	removedOnly := Releases{Version: "0.8", Lines: []NoteLine{{ReleaseLine: ReleaseLine{Kind: LineRemoved, Article: "teleport",
		Text: "Teleport is gone."}, Version: "0.9"}}}
	text := "Teleport is gone in Plain 0.9. Change your search engine in Settings › Search Engine."
	if c := Check(Reply{Kind: KindAnswer, Text: text}, Request{Lang: "en", Releases: removedOnly}, h); !c.Send || c.Text != text {
		t.Fatalf("a Removed-only version: want the reply sent unchanged: %+v", c)
	}
	// One version that brings something and removes another (the 0.8 fixture's 1.0): a sentence
	// about what it removes never gets the update line (Codex r4), one about what it brings does.
	text = "Archived Tabs is gone in Plain 1.0. Change your search engine in Settings › Search Engine."
	if c := check("en", text); !c.Send || c.Text != text {
		t.Fatalf("a removal got the update line: %+v", c)
	}
	if c := check("en", "Plain 1.0 has Settings › App Icon, but your version doesn't."); c.Send && !strings.HasPrefix(c.Text, h.Line("newer", "en")) {
		t.Fatalf("what 1.0 brings, sent without the update line: %+v", c)
	}
	// A newer version named with nothing it brings: unchanged.
	text = "Plain 0.9 is out. Change your search engine in Settings › Search Engine."
	if c := check("en", text); !c.Send || c.Text != text {
		t.Fatalf("a version named alone got the update line: %+v", c)
	}
}

// A feature newer than the person's build, matched with the question itself:
// the fixed newer-version line goes first, and the reply's sentences that say
// the same fall away (lead, batch 9: REL-035-es).
func TestTheNewerLineLeadsWhenTheQuestionAsksForANewerFeature(t *testing.T) {
	base := devHelp(t)
	h, ok := FixtureHelp(base, 2600000100)
	if !ok {
		t.Fatal("no 0.8 fixture")
	}
	check := func(lang, asked, text string) Checked {
		rel := SelectReleasesAsked(h.Releases, 2600000100, nil, asked, true)
		return Check(Reply{Kind: KindAnswer, Text: text}, Request{Lang: lang, Releases: rel}, h)
	}
	if c := check("es", "app-icon", "Sí, puedes cambiar el icono en Plain 1.0: actualiza desde el App Store."); !c.Send || c.Text != h.Line("newer", "es") {
		t.Fatalf("REL-035-es: want the newer line alone: %+v", c)
	}
	c := check("en", "translate", "Plain can translate pages in a newer version; update in the App Store. Change your search engine in Settings › Search Engine.")
	if !c.Send || c.Text != h.Line("newer", "en")+" Change your search engine in Settings › Search Engine." {
		t.Fatalf("REL-036: want the newer line, then the other answer: %+v", c)
	}
	// The question's match is in the person's build: nothing changes.
	text := "Change your search engine in Settings › Search Engine."
	if c := check("en", "search-engine", text); !c.Send || c.Text != text {
		t.Fatalf("an article the build has got the newer line: %+v", c)
	}
	// A reply that is not an answer is left as it is.
	if c := Check(Reply{Kind: KindUnknown, Text: "Not sure on that one. Want me to share it with the team?"},
		Request{Lang: "en", Releases: SelectReleasesAsked(h.Releases, 2600000100, nil, "translate", true)}, h); !c.Send || strings.HasPrefix(c.Text, h.Line("newer", "en")) {
		t.Fatalf("a not-sure reply got the newer line: %+v", c)
	}
}

// Smoke 16, REL-036-en: a reply that says a newer version has the feature,
// with no number and no word of updating, gets the newer line (it says to
// update) in both languages; one about a newer version of something else
// (iOS, a website), or that already says to update, stays as it is.
func TestANewerVersionWithoutUpdateGetsTheNewerLine(t *testing.T) {
	base := devHelp(t)
	h, ok := FixtureHelp(base, 2600000100)
	if !ok {
		t.Fatal("no 0.8 fixture")
	}
	check := func(lang, text string) Checked {
		rel := SelectReleasesAsked(h.Releases, 2600000100, nil, "search-engine", true)
		return Check(Reply{Kind: KindAnswer, Text: text}, Request{Lang: lang, Releases: rel}, h)
	}
	for _, c := range []struct{ lang, text string }{
		{"en", "Plain 0.8 doesn’t have page translation; Translate is in a newer version. Change your search engine in Settings › Search Engine."},
		{"es", "Plain 0.8 no traduce páginas; eso llega en una versión más nueva."},
		// Notes run 20261216-161646, REL-036-en: "can't … yet".
		{"en", "In your version, Plain can’t translate pages yet. Change your search engine in Settings › Search Engine."},
		{"es", "En tu versión, Plain todavía no tiene Translate."},
	} {
		got := check(c.lang, c.text)
		if !got.Send || !strings.HasPrefix(got.Text, h.Line("newer", c.lang)+" ") || !reNewerUpdate.MatchString(got.Text) {
			t.Errorf("%s: want the newer line first: %+v", c.lang, got)
		}
	}
	for _, text := range []string{
		"Page translation needs a newer version of iOS. Change your search engine in Settings › Search Engine.",
		"That website may need a newer version of its app. Change your search engine in Settings › Search Engine.",
		"Plain can translate pages in a newer version; update it in the App Store. Change your search engine in Settings › Search Engine.",
		// "Not yet" about something no newer note brings: no newer line.
		"Plain can't see your history yet. Change your search engine in Settings › Search Engine.",
	} {
		if got := check("en", text); !got.Send || got.Text != text {
			t.Errorf("%q changed: %+v", text, got)
		}
	}
}

// Each part of a question is matched on its own (lead, 2026-12-16): a
// two-part question that asks for a feature only a newer build has gets the
// newer line, in either order and either language, whatever the reply's
// words; a question about a feature the build has, beside one it does not,
// gets it too; a question only about features the build has does not.
func TestEveryPartOfTheQuestionIsMatched(t *testing.T) {
	base := devHelp(t)
	h, ok := FixtureHelp(base, 2600000100)
	if !ok {
		t.Fatal("no 0.8 fixture")
	}
	check := func(lang, question, reply string) Checked {
		rel := SelectReleasesAskedAll(h.Releases, 2600000100, nil, askedArticles(base, question), true)
		return Check(Reply{Kind: KindAnswer, Text: reply}, Request{Lang: lang, Releases: rel}, h)
	}
	other := "Change your search engine in Settings › Search Engine."
	for _, c := range []struct{ lang, question, reply string }{
		{"en", "can plain translate pages, and where do i change the search engine?", "In your version, Plain doesn't translate pages. " + other},
		{"en", "where do i change the search engine and can plain translate pages?", other + " Plain doesn't translate pages in your version."},
		{"es", "¿puede plain traducir páginas y dónde cambio el buscador?", "En tu versión, Plain no traduce páginas. " + other},
		{"es", "¿dónde cambio el buscador? ¿y puede plain traducir páginas?", other + " Plain no traduce páginas en tu versión."},
	} {
		got := check(c.lang, c.question, c.reply)
		if !got.Send || !strings.HasPrefix(got.Text, h.Line("newer", c.lang)) || !reNewerUpdate.MatchString(got.Text) ||
			!strings.Contains(got.Text, "Settings › Search Engine") {
			t.Errorf("%q: want the newer line and the other answer: %+v", c.question, got)
		}
	}
	// Only features the build has: nothing is added.
	if got := check("en", "where do i change the search engine?", other); !got.Send || got.Text != other {
		t.Errorf("a question the build answers got the newer line: %+v", got)
	}
	if parts := QuestionParts("can plain translate pages, and where do i change the search engine?"); len(parts) != 3 {
		t.Errorf("parts %q", parts)
	}
}

// Smoke 24, BRA-097-en: an em dash right after a control's name is a word
// break, not part of the name; a hyphen inside a name stays (Pop-ups).
func TestADashEndsAName(t *testing.T) {
	h := devHelp(t)
	for _, text := range []string{
		"Tap Plain’s address bar, then tap Open Copied Link—the link appears in the first row.",
		"Tap Plain’s address bar, then tap Open Copied Link – the link appears in the first row.",
	} {
		if got := TextProblem(text, h); got != "" {
			t.Errorf("%q: %q", text, got)
		}
	}
	if got := Normalize("Allow Pop-ups—now"); got != "Allow Pop-ups - now" {
		t.Errorf("normalized %q", got)
	}
	if got := TextProblem("Open More › Secret Panel—then tap it.", h); got == "" {
		t.Error("an invented name before a dash went through")
	}
}

// GEN-243-es (2026-12-17): Spanish quotation marks around a control's name
// read as quotes, not as part of the words around them. (› stays the path
// separator: it is never a quote here.)
func TestGuillemetsQuoteAName(t *testing.T) {
	h := devHelp(t)
	for _, text := range []string{
		"«No Thanks» es para la tarjeta que ofrece mostrar todos los sitios en oscuro o claro.",
	} {
		if got := TextProblem(text, h); got != "" {
			t.Errorf("%q: %q", text, got)
		}
	}
	if got := TextProblem("Toca «Panel Secreto».", h); got == "" {
		t.Error("an invented name in guillemets went through")
	}
}
