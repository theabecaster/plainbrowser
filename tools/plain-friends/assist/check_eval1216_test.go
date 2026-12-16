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
		{"Abe will restore your account.", "promises an outcome"},
		{"Tu apelación será aprobada.", "promises an outcome"},
		{"Abe will fix it.", "promises a fix or a date"},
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
	// A second question answered in the same message is kept: the clause naming the newer
	// control goes, the other answer stays.
	c = check("Teleport is in a newer version, so update in the App Store, then open More › Teleport, and the search engine is in Settings › Search Engine.", newer)
	if !c.Send || strings.Contains(c.Text, "More › Teleport") || !strings.Contains(c.Text, "Settings › Search Engine") || !strings.Contains(c.Text, "update") {
		t.Fatalf("the second answer was lost or the step stayed: %+v", c)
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
