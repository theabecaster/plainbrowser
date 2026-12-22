package assist

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestSeedParses(t *testing.T) {
	h := seedHelp(t)
	if len(h.Articles) != 43 {
		t.Fatalf("%d articles, the seed has 43", len(h.Articles))
	}
	for _, a := range h.Articles {
		if a.Body["en"] == "" || a.Answer["en"] == "" || len([]rune(a.Answer["en"])) > 300 {
			t.Errorf("%s: answer %q", a.ID, a.Answer["en"])
		}
	}
	if !h.HasPlace("settings.autofill") || h.HasPlace("none") {
		t.Fatal("places")
	}
}

func TestRetrieval(t *testing.T) {
	h := seedHelp(t)
	cases := map[string]string{
		"I imported from Safari and can't find my bookmarks":      "import",
		"how do I change the search engine to duckduckgo":         "search-engine",
		"can I save my credit card so I don't type it every time": "autofill",
		"where did my old tabs go? they disappeared":              "archive",
		"how do I delete my account":                              "delete-account",
		"¿cómo borro mi cuenta?":                                  "delete-account",
		"quiero cambiar el buscador a Google":                     "search-engine",
		"how do I add my friend Ana":                              "add-friends",
		"how many trackers did plain block":                       "privacy-report",
	}
	for q, want := range cases {
		got := h.Search(q, TopArticles)
		found := false
		for _, a := range got {
			found = found || a.ID == want
		}
		if !found {
			ids := []string{}
			for _, a := range got {
				ids = append(ids, a.ID)
			}
			t.Errorf("%q: top 3 %v, want %s among them", q, ids, want)
		}
	}
	if got := h.Search("zzzz qqqq", 3); len(got) != 0 {
		t.Fatalf("nonsense matched %d", len(got))
	}
}

func TestRetrieveKeepsFollowUpArticle(t *testing.T) {
	h := seedHelp(t)
	prev := h.Search("how do I make websites dark", 1)[0]
	arts := h.Retrieve("and just for this one?", "how do I make websites dark")
	if len(arts) > TopArticles {
		t.Fatalf("%d articles", len(arts))
	}
	found := false
	for _, a := range arts {
		found = found || a.ID == prev.ID
	}
	if !found {
		t.Fatalf("follow-up lost %s", prev.ID)
	}
}

func TestTokens(t *testing.T) {
	got := Tokens("¿Cómo BORRO las Pestañas? Tabs's")
	want := []string{"borro", "pestana", "tab"}
	if len(got) != len(want) {
		t.Fatalf("%v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("%v, want %v", got, want)
		}
	}
}

func TestHelpJSONAndDirSource(t *testing.T) {
	bundle := map[string]any{
		"build": 2612100900,
		"articles": []any{map[string]any{
			"id": "autofill", "title": "AutoFill", "keys": map[string]any{"en": []string{"card"}, "es": []string{"tarjeta"}},
			"place": "settings.autofill", "kind": "howto", "since": 1,
			"answer": map[string]string{"en": "Settings › AutoFill keeps cards.", "es": "Settings › AutoFill guarda tarjetas."},
			"body":   map[string]string{"en": "Settings › AutoFill keeps cards.", "es": "Settings › AutoFill guarda tarjetas."},
		}, map[string]any{
			"id": "default-browser", "title": "Default browser", "keys": map[string]any{"en": []string{"default"}},
			"place": nil, "kind": "howto", "since": 1,
			"answer": map[string]string{"en": "In the Settings app."}, "body": map[string]string{"en": "In the Settings app."},
		}},
		"places":  []string{"settings.autofill"},
		"phrases": map[string]any{"danger": map[string][]string{"en": {"kill myself"}}},
		"lines":   map[string]any{"offTopic": map[string]string{"en": "Only Plain here.", "es": "Solo Plain."}, "safety": "Call for help."},
	}
	data, _ := json.Marshal(bundle)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "help-2612100900.json"), data, 0o600); err != nil {
		t.Fatal(err)
	}
	src := &DirSource{Dir: dir}
	h, ok := src.Help(2612100900)
	if !ok {
		t.Fatal("bundle not found")
	}
	if _, ok := src.Help(2612100859); ok {
		t.Fatal("a build older than every file got a newer build's help")
	}
	if h.Line("offTopic", "es") != "Solo Plain." || h.Line("safety", "es") != "Call for help." || h.Line("offTopic", "fr") != "Only Plain here." {
		t.Fatal("lines")
	}
	if !h.matchesPhrase("danger", "en", "I want to KILL myself now") || h.matchesPhrase("danger", "en", "this tab will kill my battery") {
		t.Fatal("phrases")
	}
	got := h.Search("tarjeta", 3)
	if len(got) == 0 || got[0].ID != "autofill" || got[0].forModel("es").Answer != "Settings › AutoFill guarda tarjetas." {
		t.Fatalf("search %v", got)
	}
	if got[0].forModel("fr").Body != "Settings › AutoFill keeps cards." {
		t.Fatal("language fallback")
	}
	// A bundle with no line falls back to the built-in default.
	if (&Help{}).Line("safety", "en") != defaultLines["safety"]["en"] {
		t.Fatal("default line")
	}
}

// The shipped bundle is language first, with small talk nested (scripts/help-build.sh).
func TestParseHelpJSONLanguageFirst(t *testing.T) {
	data := []byte(`{"build": 3, "articles": [{"id":"a","title":"A","keys":{"en":["a"],"es":[]},"place":null,"kind":"howto","since":0,"answer":{"en":"A.","es":"A."},"body":{"en":"A.","es":""}}],
	 "phrases": {"en": {"safety": ["hurt me"], "smalltalk": {"thanks": ["thanks"]}}, "es": {"safety": ["hacerme daño"]}},
	 "lines": {"en": {"offTopic": "Only Plain.", "safety": "Get help."}, "es": {"offTopic": "Solo Plain."}}}`)
	h, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	if h.Line("offTopic", "es") != "Solo Plain." || h.Line("safety", "en") != "Get help." {
		t.Fatalf("lines %v", h.Lines)
	}
	if !h.matchesPhrase("danger", "en", "they said they would hurt me") || !h.matchesPhrase("danger", "es", "va a hacerme daño") {
		t.Fatalf("phrases %v", h.Phrases)
	}
	if len(h.Phrases["thanks"]["en"]) != 1 {
		t.Fatalf("small talk %v", h.Phrases)
	}
}

// The dev server answers a Plain Dev build (a build number with no bundle of
// its own) from help-dev.json; production never does (PLAIN_TEAM_ENV unset).
func TestDevHelpOnlyOnTheDevServer(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "help", DevHelpFile))
	if err != nil {
		t.Fatalf("the committed dev bundle: %v (scripts/help-build.sh writes it)", err)
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, DevHelpFile), data, 0o600); err != nil {
		t.Fatal(err)
	}
	dev := &DirSource{Dir: dir, DevFallback: true}
	h, ok := dev.Help(1)
	if !ok || len(h.Articles) == 0 || len(h.Search("autofill", 3)) == 0 {
		t.Fatal("dev server: a Plain Dev build gets no help")
	}
	if _, ok := (&DirSource{Dir: dir}).Help(1); ok {
		t.Fatal("production answered from the dev bundle")
	}
	for _, v := range []string{"", "production", "Dev", "dev ", "development"} {
		if IsDevEnv(v) {
			t.Fatalf("PLAIN_TEAM_ENV=%q counted as dev", v)
		}
	}
	t.Setenv("PLAIN_TEAM_ENV", "dev")
	t.Setenv("PLAIN_TEAM_HELP_DIR", dir)
	cfg := ConfigFromEnv()
	cfg.fill()
	if !cfg.Dev {
		t.Fatal("PLAIN_TEAM_ENV=dev not read")
	}
	if _, ok := cfg.Help.Help(1); !ok {
		t.Fatal("the dev config's help source has no fallback")
	}
	t.Setenv("PLAIN_TEAM_ENV", "")
	cfg = ConfigFromEnv()
	cfg.fill()
	if _, ok := cfg.Help.Help(1); ok {
		t.Fatal("the production config's help source fell back to the dev bundle")
	}
}
