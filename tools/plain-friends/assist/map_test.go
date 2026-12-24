package assist

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
)

// mapHelp is a small bundle with a map: three articles, rows for each, one
// name two rows share, and more rows of one article than the cap.
func mapHelp(t *testing.T) *Help {
	t.Helper()
	art := func(id, title, body string) map[string]any {
		return map[string]any{"id": id, "title": title, "kind": "howto", "since": 1, "place": nil,
			"keys":   map[string]any{"en": []string{title}, "es": []string{title}},
			"answer": map[string]string{"en": body, "es": body}, "body": map[string]string{"en": body, "es": body}}
	}
	row := func(row, name, where, article string) map[string]string {
		return map[string]string{"row": row, "name": name, "where": where, "does": "does " + name,
			"shows": "shows " + name, "article": article}
	}
	var rows []map[string]string
	for i := 0; i < 10; i++ {
		rows = append(rows, row("Comments › c"+string(rune('a'+i)), "Comment Thing "+string(rune('A'+i)), "Address bar › Site Comments", "site-comments"))
	}
	rows = append(rows,
		row("Bar › Tabs", "Tabs", "Bar › Tabs", "tab-switcher"),
		row("More menu › Share", "Share", "More › Share", "share"),
		row("Messages › Share", "Share", "Messages › Share", "messages"),
		row("Tabs › New Private Tab", "New Private Tab", "Tabs › New Private Tab", "private-tabs"),
		row("Tabs › Private", "Private", "Tabs › Private", "private-tabs"),
		row("Library › Reading List", "Reading List / Read Later", "More › Reading List", "reading-list"),
		row("Bar › Swipe up", "", "Swipe up on the bar", "tab-switcher"),
	)
	b0, _ := json.Marshal(rows)
	var withMatch []map[string]any
	json.Unmarshal(b0, &withMatch)
	withMatch[len(withMatch)-1]["match"] = []string{"Close N Other Tabs"}
	b, _ := json.Marshal(map[string]any{"build": 1, "places": []string{},
		"articles": []any{
			art("site-comments", "Site Comments", "Tap the comment bubble."),
			art("tab-switcher", "Tabs", "Tap Tabs."),
			art("share", "Share a page", "Tap More › Share."),
			art("messages", "Messages", "Open Messages."),
			art("private-tabs", "Private tabs", "Tap Tabs."),
			art("reading-list", "Reading List", "Tap More."),
		},
		"map": withMatch})
	h, err := ParseHelpJSON(b)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func arts(h *Help, ids ...string) []Article {
	var out []Article
	for _, id := range ids {
		for _, a := range h.Articles {
			if a.ID == id {
				out = append(out, a.forModel("en"))
			}
		}
	}
	return out
}

func rowNames(rows []MapRow) []string {
	var out []string
	for _, r := range rows {
		out = append(out, r.Row)
	}
	return out
}

func TestMapParsesAndCaps(t *testing.T) {
	h := mapHelp(t)
	if len(h.Map) != 17 {
		t.Fatalf("map rows: %d", len(h.Map))
	}
	got := h.MapFor("how do comments work", arts(h, "site-comments", "tab-switcher"))
	if len(got) != MaxMapRows {
		t.Fatalf("got %d rows, want the cap %d: %v", len(got), MaxMapRows, rowNames(got))
	}
	for i, r := range got {
		if want := "Comments › c" + string(rune('a'+i)); r.Row != want {
			t.Errorf("row %d: %s, want %s (the top article's rows in map order)", i, r.Row, want)
		}
	}
}

func TestMapOrderTopArticleThenOthers(t *testing.T) {
	h := mapHelp(t)
	got := rowNames(h.MapFor("how do i open tabs", arts(h, "tab-switcher", "private-tabs", "reading-list")))
	want := []string{"Bar › Tabs", "Bar › Swipe up", "Tabs › New Private Tab", "Tabs › Private", "Library › Reading List"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestMapNamedRowJoinsFirst(t *testing.T) {
	h := mapHelp(t)
	// A name of several words matches in any case.
	if got := rowNames(h.MapFor("where did new private tab go", nil)); len(got) != 1 || got[0] != "Tabs › New Private Tab" {
		t.Fatalf("lowercase name: %v", got)
	}
	// Named, though its article was not sent.
	got := rowNames(h.MapFor("where did New Private Tab go?", arts(h, "site-comments")))
	if len(got) == 0 || got[0] != "Tabs › New Private Tab" {
		t.Fatalf("named row not first: %v", got)
	}
	if len(got) != MaxMapRows {
		t.Fatalf("the articles' rows fill the rest: %v", got)
	}
	// "Private" is inside the longer name the question names: not a name of its own.
	for _, r := range got {
		if r == "Tabs › Private" {
			t.Fatalf("a name inside a longer match counted: %v", got)
		}
	}
	// The same word on its own elsewhere in the question still names its row.
	got = rowNames(h.MapFor("New Private Tab and Private", nil))
	if len(got) != 2 || got[0] != "Tabs › New Private Tab" || got[1] != "Tabs › Private" {
		t.Fatalf("a second, standalone name: %v", got)
	}
	// One of several names of a row brings it.
	got = rowNames(h.MapFor("why can't I see Read Later", nil))
	if len(got) != 1 || got[0] != "Library › Reading List" {
		t.Fatalf("second name: %v", got)
	}
}

func TestMapSharedNameBringsBoth(t *testing.T) {
	h := mapHelp(t)
	got := rowNames(h.MapFor("Where is Share?", arts(h, "messages")))
	// Both rows named Share; the sent article's row first.
	if len(got) < 2 || got[0] != "Messages › Share" || got[1] != "More menu › Share" {
		t.Fatalf("got %v", got)
	}
}

func TestMapOneWordNameOnlyCapitalised(t *testing.T) {
	h := mapHelp(t)
	if got := h.MapFor("how do i share a page", nil); len(got) != 0 {
		t.Fatalf("an everyday word pulled rows: %v", rowNames(got))
	}
	if got := h.MapFor("¿dónde está Share?", nil); len(got) != 2 {
		t.Fatalf("a Spanish question naming Share: %v", rowNames(got))
	}
	if got := h.MapFor("Sharepoint", nil); len(got) != 0 {
		t.Fatalf("a name inside a word: %v", rowNames(got))
	}
}

func TestMapNoneWithoutMap(t *testing.T) {
	h := seedHelp(t)
	if got := h.MapFor("where is Share", nil); got != nil {
		t.Fatalf("a bundle without a map gave rows: %v", got)
	}
	req := BuildRequest(h, "where is Share", "en", nil)
	if strings.Contains(Prompt(req), "<map>") {
		t.Fatal("a <map> block without a map")
	}
}

func TestMapInPromptAndChecks(t *testing.T) {
	h := mapHelp(t)
	req := BuildRequest(h, "where did New Private Tab go", "en", nil)
	p := Prompt(req)
	if !strings.Contains(p, "<map>\n- New Private Tab (Tabs › New Private Tab): does New Private Tab. Shows: shows New Private Tab.\n") {
		t.Fatalf("prompt has no map row:\n%s", p)
	}
	if strings.Index(p, "</articles>") > strings.Index(p, "<map>") || strings.Index(p, "<map>") > strings.Index(p, "<question") {
		t.Fatal("the map block goes after the articles, before the question")
	}
	// A name and path only the map holds are known to the checks.
	if prob := TextProblem("Open More › Read Later.", h); prob != "" {
		t.Fatalf("a map name was refused: %s", prob)
	}
	// A match-only name picks its row but is never shown or made known.
	req = BuildRequest(h, "where is close n other tabs", "en", nil)
	if len(req.Map) == 0 || req.Map[0].Row != "Bar › Swipe up" {
		t.Fatalf("match-only name: %v", rowNames(req.Map))
	}
	p = Prompt(req)
	if !strings.Contains(p, "- Swipe up on the bar: does . Shows: shows .\n") || strings.Contains(p, "Close N Other Tabs") {
		t.Fatalf("a nameless row renders by its place, without its match names:\n%s", p)
	}
	if prob := TextProblem("Open More › Close N Other Tabs.", h); prob == "" {
		t.Fatal("a match-only name became known to the checks")
	}
	if prob := TextProblem("It's in Address bar › Secret Panel.", h); prob == "" {
		t.Fatal("a name in neither the map nor the articles passed")
	}
}

// The bot's real help: the map is there, its rows name real articles, and a
// "where did it go" question names its row.
func TestMapInDevHelp(t *testing.T) {
	data, err := os.ReadFile("../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	h, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	if len(h.Map) < 300 {
		t.Fatalf("help-dev.json has %d map rows", len(h.Map))
	}
	ids := map[string]bool{}
	for _, a := range h.Articles {
		ids[a.ID] = true
	}
	for _, r := range h.Map {
		if r.Where == "" || r.Does == "" || r.Shows == "" || (r.Article != "" && !ids[r.Article]) {
			t.Fatalf("bad map row %+v", r)
		}
	}
	req := BuildRequest(h, "where did Site Comments go", "en", nil)
	if len(req.Map) == 0 || len(req.Map) > MaxMapRows || !strings.Contains(req.Map[0].Name, "Site Comments") {
		t.Fatalf("site comments: %v", rowNames(req.Map))
	}
}
