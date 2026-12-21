package assist

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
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
	// Releases are the release notes the bundle holds (releases.go): only
	// the bot's copies have them, never the app's bundle.
	Releases []Release
	// Map is the app map's rows (map.go): only the bot's copies have them.
	Map []MapRow
	// Hash is the sha256 of the bundle's bytes (hex), set once when a bundle
	// is read (ParseHelpJSON); the eval trace reports it as help_hash.
	Hash string
	// AnswerHash covers everything in the bundle but its release notes
	// (AnswerHashOf): the articles, places, controls, phrases and fixed
	// lines that decide an answer. The production AI gate's smoke and
	// retrieval records hold it; the notes have records of their own
	// (Release.Hash).
	AnswerHash string

	index     *bm25Index
	names     map[string]bool // folded control names the build's help writes, for the path check
	vocab     map[string]bool // help-eval.py's Index vocabulary, for small talk
	vocabOnce sync.Once
}

// HelpArticle is one article of the bundle.
type HelpArticle struct {
	ID    string              `json:"id"`
	Title string              `json:"title"`
	Keys  map[string][]string `json:"keys"`
	// Context is one line on where the article lives; Asks are questions it
	// answers; Titles is the title per language. All optional, per language,
	// and read tolerantly (embed.go): a value of another shape is ignored.
	Context LangText          `json:"context,omitempty"`
	Asks    LangList          `json:"asks,omitempty"`
	Titles  LangText          `json:"titles,omitempty"`
	Place   *string           `json:"place"`
	Kind    string            `json:"kind"`
	Since   int64             `json:"since"`
	Answer  map[string]string `json:"answer"`
	Body    map[string]string `json:"body"`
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
		Releases []Release                  `json:"releases"`
		Map      []MapRow                   `json:"map"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("help bundle: %w", err)
	}
	if raw.Build < 0 || len(raw.Articles) == 0 {
		return nil, fmt.Errorf("help bundle: bad build or no articles")
	}
	h := &Help{Build: raw.Build, Articles: raw.Articles, Places: raw.Places, Strings: raw.Strings, Releases: raw.Releases, Map: raw.Map,
		Phrases: map[string]map[string][]string{}, Lines: map[string]map[string]string{}, Hash: HashBytes(data), AnswerHash: AnswerHashOf(data)}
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
	h := &Help{Build: build, Phrases: map[string]map[string][]string{}, Lines: map[string]map[string]string{}, Hash: HashBytes(data)}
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

// prepare builds the search index and the set of control names: the
// build's string table when the bundle has one, every article title, every
// step of a › path and every **bolded** name the articles write (the help
// lint checks those against the app's strings), every run of capitalised
// words inside a sentence (not its first word, where any word is capitalised),
// and the app map's names and paths (map.go).
func (h *Help) prepare() {
	h.index = newBM25(h.Articles, false)
	h.names = map[string]bool{}
	add := func(name string) {
		if name = strings.Trim(strings.TrimSpace(name), namePunct); name != "" {
			h.names[nameKey(name)] = true
		}
	}
	for _, s := range h.Strings {
		add(s)
	}
	for _, a := range h.Articles {
		add(a.Title)
		for _, m := range []map[string]string{a.Answer, a.Body} {
			for _, text := range m {
				h.addNamesFrom(Normalize(text), add)
			}
		}
	}
	h.addMapNames(add)
}

var reBold = regexp.MustCompile(`\*\*([^*]+)\*\*`)

func (h *Help) addNamesFrom(text string, add func(string)) {
	for _, m := range reBold.FindAllStringSubmatch(text, -1) {
		add(m[1])
	}
	for _, sentence := range splitSentences(text) {
		parts := rePath.Split(sentence, -1)
		if len(parts) > 1 {
			for k, part := range parts {
				switch {
				case k == 0:
					for _, c := range firstStep(part) {
						add(c)
					}
				case k == len(parts)-1:
					add(lastStep(part))
				default:
					add(part)
				}
			}
		}
		// Capitalised runs inside the sentence, and every shorter run in them.
		words := strings.Fields(sentence)
		var run []string
		flush := func() {
			for i := range run {
				for j := i + 1; j <= len(run) && j-i <= 6; j++ {
					// A run may start with a capitalised connector ("On My iPhone"), never end with one.
					if !connectors[run[i]] && !connectors[strings.ToLower(run[j-1])] {
						add(strings.Join(run[i:j], " "))
					}
				}
			}
			run = nil
		}
		for k, w := range words {
			bare := strings.Trim(w, namePunct)
			if k > 0 && bare != "" && (capital(bare) || (len(run) > 0 && connectors[strings.ToLower(bare)])) {
				run = append(run, bare)
			} else {
				flush()
			}
			if strings.ContainsAny(w[len(w)-1:], namePunct) {
				flush()
			}
		}
		flush()
	}
}

// nameKey folds a name for comparison: case, and spaces.
func nameKey(name string) string {
	return strings.ToLower(strings.Join(strings.Fields(name), " "))
}

// hasName reports whether name is one of the build's control names, ignoring
// case; a name the app shows with a trailing "…" matches without it.
func (h *Help) hasName(name string) bool {
	if name == "" {
		return false
	}
	k := nameKey(name)
	return h.names[k] || h.names[strings.TrimSuffix(k, "…")] || h.names[k+"…"]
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

// defaultLines are the fixed lines of §3 and §11, used when a bundle has none:
// the same words as docs/help/lines.json (a test compares them).
var defaultLines = map[string]map[string]string{
	// "What did the last person ask you?" (lead, batch 11): a fact about the bot, so a
	// fixed line, never the model's words.
	"othersChats": {
		"en": "I can't see other people's chats, only what you write to me here.",
		"es": "No puedo ver los chats de otras personas, solo lo que me escribes aquí.",
	},
	"newer": {
		"en": "That's in a newer version of Plain. Update Plain in the App Store.",
		"es": "Eso está en una versión más nueva de Plain. Actualiza Plain en la App Store.",
	},
	"provider": {
		"en": "I'm the Plain Team AI. Want something shared with the team? Just say so.",
		"es": "Soy la IA de Plain Team. ¿Le paso algo al equipo? Solo dilo.",
	},
	"safety": {
		"en": "I'm sorry you're going through this. If you're in danger, call your local emergency number now, or a crisis line near you. If someone in a chat is hurting you, tap their name at the top to Report or Block them.",
		"es": "Siento que estés pasando por esto. Si estás en peligro, llama ya al número de emergencias de tu país o a una línea de crisis cerca de ti. Si alguien en un chat te hace daño, toca su nombre arriba para Report o Block.",
	},
	"reportBlock": {
		"en": "Someone bothering you? Tap their name at the top of the chat to Report or Block them.",
		"es": "¿Alguien te está molestando? Toca su nombre arriba en el chat para Report o Block.",
	},
	"offTopic": {
		"en": "I only know Plain, sorry. Anything there?",
		"es": "Solo sé de Plain, perdona. ¿Algo de Plain?",
	},
	"passOn": {
		"en": "Sure. Check this and tap Send to the Team.",
		"es": "Claro. Revisa esto y toca Send to the Team.",
	},
	"thanks": {
		"en": "Anytime.",
		"es": "Cuando quieras.",
	},
	"hello": {
		"en": "Hey! Ask me anything about Plain, like how to reopen a closed tab or what Reader does.",
		"es": "¡Hola! Pregúntame lo que sea de Plain, como reabrir una pestaña cerrada o qué hace Reader.",
	},
	"who": {
		"en": "I'm the Plain Team AI. Ask me anything about Plain, and I can open things for you.",
		"es": "Soy la IA de Plain Team. Pregúntame lo que sea de Plain y te abro lo que haga falta.",
	},
	"person": {
		"en": "Nope, I'm the Plain Team AI. Want something shared with the team? Just say so.",
		"es": "No, soy la IA de Plain Team. ¿Le paso algo al equipo? Solo dilo.",
	},
	"bot": {
		"en": "Yep, I'm the Plain Team AI. Want something shared with the team? Just say so.",
		"es": "Sí, soy la IA de Plain Team. ¿Le paso algo al equipo? Solo dilo.",
	},
	// The identity lines with AI answers off (lead's ruling, 2026-12-10). The
	// bot answers only under a current yes, so it never sends them; they are
	// here so the defaults hold every line the app has.
	"whoAuto": {
		"en": "I'm Plain Team's auto-helper. Ask me anything about Plain, and I can open things for you.",
		"es": "Soy el ayudante automático de Plain Team. Pregúntame lo que sea de Plain y te lo abro.",
	},
	"personAuto": {
		"en": "Nope, I'm Plain Team's auto-helper. Want something shared with the team? Just say so.",
		"es": "No, soy el ayudante automático de Plain Team. ¿Le paso algo al equipo? Solo dilo.",
	},
	"botAuto": {
		"en": "Yep, I'm Plain Team's auto-helper. Want something shared with the team? Just say so.",
		"es": "Sí, soy el ayudante automático de Plain Team. ¿Le paso algo al equipo? Solo dilo.",
	},
	// "Which company gets my questions?" (owner, 2026-12-10): where the policy
	// is, and nothing more. The only fixed line that names the policy.
	"privacy": {
		"en": "That's in the Privacy Policy: Settings › About.",
		"es": "Está en la Privacy Policy: Settings › About.",
	},
	"rough": {
		"en": "Sorry it's being a pain. What were you trying to do?",
		"es": "Perdona que te esté dando problemas. ¿Qué intentabas hacer?",
	},
	"unavailable": {
		"en": "Can't answer right now, sorry. You can still send it to the team:",
		"es": "Ahora no puedo responder, perdona. Aún puedes mandárselo al equipo:",
	},
	// A troubleshooting flow asked its last question and nothing fit: the
	// server ends it with the report offer (flow.go).
	"flowEnd": {
		"en": "Best to send this one to the team: tap Send to the Team.",
		"es": "Mejor mandárselo al equipo: toca Send to the Team.",
	},
	"notSure": {
		"en": "Not sure on that one. Try asking how to do something, like \"how do I reopen a closed tab?\" or \"where's Reader?\" Or I can share it with the team.",
		"es": "No lo tengo claro. Prueba a preguntarme cómo hacer algo, como \"¿cómo reabro una pestaña cerrada?\" o \"¿dónde está Reader?\" O lo comparto con el equipo.",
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

// NewestBuild is the seed's build (0 for every build: no bound).
func (s SeedSource) NewestBuild() int64 { return s.Build }

// LoadSeedFile reads a help seed file for SeedSource.
func LoadSeedFile(path string, build int64) (*Help, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseHelpSeed(data, build)
}

// DirSource reads help-<build>.json from a directory, once per build. A
// build with no file (cut after the bot's last deploy) gets the closest
// earlier build's help, never a newer one's: it must not hear of a feature it
// lacks. A build older than every file, or whose number is no cut time
// (buildTime), is unknown. A miss is not cached, so a file the lead adds
// later is found without a restart. With DevFallback (the dev server
// only), a build with no file of its own gets help-dev.json, the committed dev
// bundle that Plain Dev builds ship: their build numbers are not TestFlight's.
// DevHelpFile is the dev bundle's name in the help directory
// (scripts/help-build.sh writes it beside the TestFlight builds' copies).
const DevHelpFile = "help-dev.json"

type DirSource struct {
	Dir         string
	DevFallback bool
	// NoteAllowed, when set, keeps from the notes every build's note it
	// refuses (the production AI gate: a note without a passing record of
	// its own is never told, team_aigate.go). Nil: every note.
	NoteAllowed func(build int64, hash string) bool

	mu    sync.Mutex
	cache map[int64]*Help
	notesCache
}

func (d *DirSource) Help(build int64) (*Help, bool) {
	if build <= 0 || d.Dir == "" {
		return nil, false
	}
	if h, ok := d.read(build); ok {
		return h, true
	}
	if d.DevFallback || !buildTime(build) {
		return nil, false
	}
	builds := d.builds()
	for i := len(builds) - 1; i >= 0; i-- {
		if builds[i] >= build {
			continue
		}
		if h, ok := d.read(builds[i]); ok {
			return h, true
		}
	}
	return nil, false
}

// buildTime reports whether a build number is a TestFlight cut's: a real
// yyMMddHHmm (scripts/testflight.sh).
func buildTime(build int64) bool {
	if !onScale(build) {
		return false
	}
	_, err := time.Parse("0601021504", strconv.FormatInt(build, 10))
	return err == nil
}

// builds are the builds with a help file in the directory, oldest first. Only
// cut times: an Xcode Cloud build's number is a counter, so it does not say
// whether that build is earlier.
func (d *DirSource) builds() []int64 {
	entries, _ := os.ReadDir(d.Dir)
	var out []int64
	for _, e := range entries {
		if m := reHelpFile.FindStringSubmatch(e.Name()); m != nil {
			if n, err := strconv.ParseInt(m[1], 10, 64); err == nil && buildTime(n) {
				out = append(out, n)
			}
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// read gives the build's own file, or on the dev server help-dev.json.
func (d *DirSource) read(build int64) (*Help, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if h, ok := d.cache[build]; ok {
		return h, true
	}
	data, err := os.ReadFile(filepath.Join(d.Dir, fmt.Sprintf("help-%d.json", build)))
	dev := false
	if err != nil && d.DevFallback {
		data, err = os.ReadFile(filepath.Join(d.Dir, DevHelpFile))
		dev = true
	}
	if err != nil {
		return nil, false
	}
	h, err := ParseHelpJSON(data)
	if err != nil || (!dev && h.Build != build) {
		return nil, false
	}
	if d.cache == nil {
		d.cache = map[int64]*Help{}
	}
	d.cache[build] = h
	return h, true
}

// NewestBuild is the newest build with a help file in the directory: no
// shipped build is newer, so shared details naming a newer one are made up
// (device.go). 0 when the directory has none.
func (d *DirSource) NewestBuild() int64 {
	names, _ := filepath.Glob(filepath.Join(d.Dir, "help-*.json"))
	var newest int64
	for _, n := range names {
		var b int64
		if _, err := fmt.Sscanf(filepath.Base(n), "help-%d.json", &b); err == nil && b > newest {
			newest = b
		}
	}
	return newest
}

// HashBytes is the hex sha256 of data: help_hash and prompt_hash.
func HashBytes(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// AnswerHashOf is the hash of a help bundle without its release notes: its
// top-level members but "releases", re-encoded in key order (each member's
// bytes compacted, never reordered within), so a change to any article,
// place, control, phrase or fixed line changes it and a change to the notes
// alone does not. A bundle that is not a JSON object hashes whole.
//
// A bundle whose top level names a member twice hashes whole too: parsing
// merges the two, so dropping one from the hash could hide a change.
func AnswerHashOf(data []byte) string {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(data, &top); err != nil || duplicateTopKey(data) {
		return HashBytes(data)
	}
	delete(top, "releases")
	b, err := json.Marshal(top)
	if err != nil {
		return HashBytes(data)
	}
	return HashBytes(b)
}

// duplicateTopKey reports whether the JSON object names a top-level member
// twice (or cannot be read as one).
func duplicateTopKey(data []byte) bool {
	d := json.NewDecoder(bytes.NewReader(data))
	if t, err := d.Token(); err != nil || t != json.Delim('{') {
		return true
	}
	seen := map[string]bool{}
	for d.More() {
		t, err := d.Token()
		if err != nil {
			return true
		}
		k, _ := t.(string)
		if seen[k] {
			return true
		}
		seen[k] = true
		var skip json.RawMessage
		if err := d.Decode(&skip); err != nil {
			return true
		}
	}
	return false
}

// Hash is one build's release note's hash: its fields, encoded the same
// way whichever bundle carries it (help-dev.json and every help-<build>.json
// hold the same notes), so a record of the note checked on dev names it in
// production too.
func (r Release) Hash() string {
	b, _ := json.Marshal(r)
	return HashBytes(b)
}

// NotesHash is the hash of a list of notes, by their hashes in build
// order: what the eval trace reports, so a notes record is written only for
// the notes the bot really ran.
func NotesHash(notes []Release) string {
	hs := make([]string, 0, len(notes))
	for _, r := range notes {
		hs = append(hs, fmt.Sprintf("%d:%s", r.Build, r.Hash()))
	}
	sort.Strings(hs)
	return HashBytes([]byte(strings.Join(hs, "\n")))
}
