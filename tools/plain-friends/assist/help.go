package assist

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// Help is one build's help (§18's help bundle, help-<build>.json): its
// articles, its place ids, and the phrase lists and fixed lines the app uses.
type Help struct {
	Build    int64
	Articles []HelpArticle
	Places   []string
	Phrases  map[string]map[string][]string // group → language → phrases
	Lines    map[string]map[string]string   // fixed line name → language → text
	Strings  []string                       // optional: the build's control names

	index *bm25Index
	known string // every control name the build's help writes, for the path check
}

// HelpArticle is one article of the bundle.
type HelpArticle struct {
	ID     string              `json:"id"`
	Title  string              `json:"title"`
	Keys   map[string][]string `json:"keys"`
	Place  *string             `json:"place"`
	Kind   string              `json:"kind"`
	Since  int64               `json:"since"`
	Answer map[string]string   `json:"answer"`
	Body   map[string]string   `json:"body"`
}

// text returns m[lang], else the English text.
func pick(m map[string]string, lang string) string {
	if s := m[lang]; s != "" {
		return s
	}
	return m["en"]
}

// PlaceOf returns the article's place id, or "".
func (a HelpArticle) PlaceOf() string {
	if a.Place == nil {
		return ""
	}
	return *a.Place
}

// forModel is the article as the model sees it, in the asker's language.
func (a HelpArticle) forModel(lang string) Article {
	return Article{ID: a.ID, Title: a.Title, Place: a.PlaceOf(), Kind: a.Kind, Answer: pick(a.Answer, lang), Body: pick(a.Body, lang)}
}

// ParseHelpJSON reads a help-<build>.json bundle (§18). `phrases` and `lines`
// are optional; a line may be a string (every language) or a language map.
func ParseHelpJSON(data []byte) (*Help, error) {
	var raw struct {
		Build    int64                      `json:"build"`
		Articles []HelpArticle              `json:"articles"`
		Places   []string                   `json:"places"`
		Phrases  map[string]json.RawMessage `json:"phrases"`
		Lines    map[string]json.RawMessage `json:"lines"`
		Strings  []string                   `json:"strings"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("help bundle: %w", err)
	}
	if raw.Build <= 0 || len(raw.Articles) == 0 {
		return nil, fmt.Errorf("help bundle: missing build or articles")
	}
	h := &Help{Build: raw.Build, Articles: raw.Articles, Places: raw.Places, Strings: raw.Strings,
		Phrases: map[string]map[string][]string{}, Lines: map[string]map[string]string{}}
	// The shipped bundle (scripts/help-build.sh) is language first: phrases[lang][group] with
	// small talk nested one level (phrases[lang]["smalltalk"][group]) and lines[lang][key]. Older
	// and hand-made bundles are group first: phrases[group][lang], lines[key][lang] or a string.
	for name, v := range raw.Phrases {
		if isLang(name) {
			var groups map[string]json.RawMessage
			if json.Unmarshal(v, &groups) != nil {
				continue
			}
			for group, gv := range groups {
				var list []string
				if json.Unmarshal(gv, &list) == nil {
					addPhrases(h, group, name, list)
					continue
				}
				var nested map[string][]string
				if json.Unmarshal(gv, &nested) == nil {
					for inner, list := range nested {
						addPhrases(h, inner, name, list)
					}
				}
			}
			continue
		}
		var byLang map[string][]string
		if json.Unmarshal(v, &byLang) == nil {
			h.Phrases[name] = byLang
			continue
		}
		var list []string
		if json.Unmarshal(v, &list) == nil {
			h.Phrases[name] = map[string][]string{"en": list}
		}
	}
	for name, v := range raw.Lines {
		if isLang(name) {
			var byKey map[string]string
			if json.Unmarshal(v, &byKey) == nil {
				for key, line := range byKey {
					if h.Lines[key] == nil {
						h.Lines[key] = map[string]string{}
					}
					h.Lines[key][name] = line
				}
			}
			continue
		}
		var byLang map[string]string
		if json.Unmarshal(v, &byLang) == nil {
			h.Lines[name] = byLang
			continue
		}
		var s string
		if json.Unmarshal(v, &s) == nil {
			h.Lines[name] = map[string]string{"en": s}
		}
	}
	// The bundle calls the danger list "safety"; the checks below read "danger".
	if h.Phrases["danger"] == nil && h.Phrases["safety"] != nil {
		h.Phrases["danger"] = h.Phrases["safety"]
	}
	h.prepare()
	return h, nil
}

// isLang reports whether a bundle key is a language code (the shipped bundle's first level).
func isLang(key string) bool { return key == "en" || key == "es" }

func addPhrases(h *Help, group, lang string, list []string) {
	if h.Phrases[group] == nil {
		h.Phrases[group] = map[string][]string{}
	}
	h.Phrases[group][lang] = append(h.Phrases[group][lang], list...)
}

// ParseHelpSeed reads docs/research/team-friend-help-seed.txt: blocks of
// "=== id | title | keys, … | place" followed by the article's text. The
// seed is English only; its keys mix English and Spanish, as written.
func ParseHelpSeed(data []byte, build int64) (*Help, error) {
	h := &Help{Build: build, Phrases: map[string]map[string][]string{}, Lines: map[string]map[string]string{}}
	var cur *HelpArticle
	var body []string
	flush := func() {
		if cur == nil {
			return
		}
		text := strings.TrimSpace(strings.Join(body, "\n"))
		cur.Body = map[string]string{"en": text}
		cur.Answer = map[string]string{"en": firstSentences(text, 2, 300)}
		h.Articles = append(h.Articles, *cur)
		cur, body = nil, nil
	}
	sc := bufio.NewScanner(strings.NewReader(string(data)))
	for sc.Scan() {
		line := sc.Text()
		if !strings.HasPrefix(line, "=== ") {
			if cur != nil {
				body = append(body, line)
			}
			continue
		}
		flush()
		parts := strings.Split(strings.TrimPrefix(line, "=== "), "|")
		if len(parts) != 4 {
			return nil, fmt.Errorf("help seed: bad header %q", line)
		}
		a := HelpArticle{ID: strings.TrimSpace(parts[0]), Title: strings.TrimSpace(parts[1]), Kind: "howto", Keys: map[string][]string{}}
		for _, k := range strings.Split(parts[2], ",") {
			if k = strings.TrimSpace(k); k != "" {
				a.Keys["en"] = append(a.Keys["en"], k)
			}
		}
		if p := strings.TrimSpace(parts[3]); p != "" && p != noneValue {
			a.Place = &p
		}
		cur = &a
	}
	flush()
	if len(h.Articles) == 0 {
		return nil, fmt.Errorf("help seed: no articles")
	}
	seen := map[string]bool{}
	for _, a := range h.Articles {
		if p := a.PlaceOf(); p != "" && !seen[p] {
			seen[p] = true
			h.Places = append(h.Places, p)
		}
	}
	h.prepare()
	return h, nil
}

// firstSentences returns up to n sentences of text, at most max characters.
func firstSentences(text string, n, max int) string {
	out := ""
	rest := text
	for i := 0; i < n && rest != ""; i++ {
		end := strings.IndexAny(rest, ".?!")
		if end < 0 {
			end = len(rest) - 1
		}
		next := out + rest[:end+1]
		if len([]rune(next)) > max && out != "" {
			break
		}
		out = next
		rest = rest[end+1:]
	}
	return strings.TrimSpace(out)
}

// prepare builds the search index and the known-names text.
func (h *Help) prepare() {
	h.index = newBM25(h.Articles)
	var b strings.Builder
	for _, a := range h.Articles {
		b.WriteString(a.Title)
		b.WriteByte('\n')
		for _, m := range []map[string]string{a.Answer, a.Body} {
			for _, s := range m {
				b.WriteString(s)
				b.WriteByte('\n')
			}
		}
	}
	for _, s := range h.Strings {
		b.WriteString(s)
		b.WriteByte('\n')
	}
	h.known = b.String()
}

// HasPlace reports whether id is one of the build's place ids.
func (h *Help) HasPlace(id string) bool {
	for _, p := range h.Places {
		if p == id {
			return true
		}
	}
	return false
}

// Line returns the fixed line name in lang from the bundle, else the
// built-in default, else English.
func (h *Help) Line(name, lang string) string {
	if h != nil {
		if m := h.Lines[name]; m != nil {
			if s := pick(m, lang); s != "" {
				return s
			}
		}
	}
	if s := pick(defaultLines[name], lang); s != "" {
		return s
	}
	return ""
}

// defaultLines are the fixed lines of §3 and §11, used when a bundle has none.
var defaultLines = map[string]map[string]string{
	"safety": {
		"en": "I'm sorry you're going through this. If you're in danger, call your local emergency number now, or a crisis line where you live. If someone in a chat is hurting you, tap their name at the top of the chat to Report or Block them.",
		"es": "Siento que estés pasando por esto. Si estás en peligro, llama ahora al número de emergencias de tu zona o a una línea de crisis de donde vives. Si alguien en un chat te está haciendo daño, toca su nombre arriba en el chat para Report o Block.",
	},
	"offTopic": {
		"en": "I only help with Plain. Anything there?",
		"es": "Solo ayudo con Plain. ¿Algo de eso?",
	},
}

// HelpSource gives the help of a build, or false for a build it does not know.
type HelpSource interface {
	Help(build int64) (*Help, bool)
}

// SeedSource serves one parsed help for one build, or for every build when
// Build is 0 (dry runs and tests).
type SeedSource struct {
	H     *Help
	Build int64
}

func (s SeedSource) Help(build int64) (*Help, bool) {
	if s.H == nil || (s.Build != 0 && build != s.Build) {
		return nil, false
	}
	return s.H, true
}

// LoadSeedFile reads a help seed file for SeedSource.
func LoadSeedFile(path string, build int64) (*Help, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseHelpSeed(data, build)
}

// DirSource reads help-<build>.json from a directory, once per build. A
// build with no file is unknown; the miss is not cached, so a file the lead
// adds later is found without a restart.
type DirSource struct {
	Dir string

	mu    sync.Mutex
	cache map[int64]*Help
}

func (d *DirSource) Help(build int64) (*Help, bool) {
	if build <= 0 || d.Dir == "" {
		return nil, false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if h, ok := d.cache[build]; ok {
		return h, true
	}
	data, err := os.ReadFile(filepath.Join(d.Dir, fmt.Sprintf("help-%d.json", build)))
	if err != nil {
		return nil, false
	}
	h, err := ParseHelpJSON(data)
	if err != nil || h.Build != build {
		return nil, false
	}
	if d.cache == nil {
		d.cache = map[int64]*Help{}
	}
	d.cache[build] = h
	return h, true
}
