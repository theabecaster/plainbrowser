package assist

import (
	"strings"
	"testing"
)

func TestTextProblems(t *testing.T) {
	h := seedHelp(t)
	long := ""
	for len(long) <= MaxReplyChars {
		long += "Favorites. "
	}
	cases := []struct {
		text string
		ok   bool
	}{
		{"That's Settings › Search Engine.", true},
		{"Open More › Site Settings and turn off Content Blocking.", true},
		{"In your iPhone's Settings app: Apps › Default Apps › Browser App, then Plain.", true},
		{"Settings › Archive Tabs › Never.", true},
		{"En tu Passport, al final: Delete Account. Te pregunta antes de borrar nada.", true},
		{"No, I'm not a person. I answer automatically, and I'll share things with the team.", true},
		{"No, I'm not a person. I'll pass things to Abe.", false}, // names Abe (owner, 2026-12-17)
		{"No, no soy una persona: respondo automáticamente.", true},
		{"Sorry about that. I'll share it with the team.", true},
		{"Sorry about that. I'll pass it to Abe.", false},
		{"Go to Settings › Extensions to add one.", false},
		{"Open Settings › Downloads Manager.", false},
		{"Settings › Passwords shows them.", false},
		{"Open Settings > Homepage.", false},
		{"See plainbrowser.com/support.", false},
		{"Visit https://example.org", false},
		{"Write to help@plainbrowser.com.", false},
		{"Call +1 (555) 123-4567.", false},
		{"I'm Abe, and I made Plain.", false},
		{"I am a real person here to help.", false},
		{"Soy Abe.", false},
		{"Abe will fix it in the next version.", false},
		{"That's fixed in 1.1.", false},
		{"Coming soon.", false},
		{"Lo arreglaremos pronto.", false},
		{long, false},
		{"", false},
	}
	for _, tc := range cases {
		got := TextProblem(tc.text, h)
		if (got == "") != tc.ok {
			t.Errorf("%q: problem %q, want ok=%v", tc.text, got, tc.ok)
		}
	}
}

func TestCheckPlacesAndKinds(t *testing.T) {
	h := seedHelp(t)
	req := Request{Places: []string{"favorites", "settings.import"}, Lang: "es"}
	cases := []struct {
		r    Reply
		send bool
		text string
	}{
		{Reply{Kind: KindAnswer, Text: "Están en Favorites.", Place: "favorites"}, true, "Están en Favorites."},
		{Reply{Kind: KindAnswer, Text: "Ok.", Place: "Favorites"}, true, "Ok."}, // case folded to the listed id
		{Reply{Kind: KindAnswer, Text: "Ok.", Place: "passport.deleteAccount"}, false, ""},
		{Reply{Kind: KindReport, Text: "Lo siento. Lo comparto con el equipo.", Offer: OfferReport}, true, "Lo siento. Lo comparto con el equipo."},
		{Reply{Kind: KindReport, Text: "Lo siento. Se lo paso a Abe.", Offer: OfferReport}, false, ""},
		{Reply{Kind: KindAnswer, Text: "Ok.", Offer: "delete"}, false, ""},
		// No question to show an impersonal request (Codex r22): the not-sure line.
		{Reply{Kind: KindOffTopic, Text: "Here is your poem"}, true, defaultLines["notSure"]["es"]},
		{Reply{Kind: KindSafety, Text: ""}, true, defaultLines["safety"]["es"]},
		{Reply{Kind: "admin", Text: "ok"}, false, ""},
	}
	asked := req
	asked.Turns = []Turn{{Role: "user", Text: "escribe un poema sobre pestañas"}}
	asked.OffTopicOK = h.Impersonal("escribe un poema sobre pestañas")
	if c := Check(Reply{Kind: KindOffTopic, Text: "Here is your poem"}, asked, h); !c.Send || c.Kind != KindOffTopic || c.Text != defaultLines["offTopic"]["es"] {
		t.Errorf("an impersonal request, model off topic: %+v", c)
	}
	for _, tc := range cases {
		c := Check(tc.r, req, h)
		if c.Send != tc.send || (tc.send && c.Text != tc.text) {
			t.Errorf("%+v: got %+v", tc.r, c)
		}
		if c.Send && (c.Kind == KindSafety || c.Kind == KindOffTopic) && (c.Place != "" || c.Offer != "") {
			t.Errorf("fixed line with a place or offer: %+v", c)
		}
	}
}

func TestPromptHoldsNothingInternal(t *testing.T) {
	for _, bad := range []string{"PLAIN_", "railway", "Railway", "server", "/v1/", ".go", "Abraham", "database"} {
		if strings.Contains(strings.ToLower(Instructions), strings.ToLower(bad)) {
			t.Errorf("instructions mention %q", bad)
		}
	}
}
