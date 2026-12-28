package assist

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
)

// Release knowledge by version (docs/research/team-assistant-next.md §1).
// Each TestFlight build has one note (docs/help/releases/<build>.md), and the
// bot's help copies carry them as `releases`. For a question from build B the
// prompt gets the person's version and the lines of builds newer than B, so
// the model can say a feature comes in a newer version, and answer "where did
// X go" from a Removed line.

// Release is one build's note. Build 0 is next.md: lines no TestFlight build
// has yet ("unreleased"), only in the dev server's help-dev.json.
type Release struct {
	Build   int64         `json:"build"`
	Order   int64         `json:"order"` // the cut's yyMMddHHmm; 0 means the build number
	Version string        `json:"version"`
	Lines   []ReleaseLine `json:"lines"`
}

// ReleaseLine is one line of a note: `- <Kind> <Article>: <Text>`.
type ReleaseLine struct {
	Kind    string `json:"kind"` // New, Changed, Removed, Fixed
	Article string `json:"article"`
	Text    string `json:"text"`
}

// LineRemoved is the kind that answers "where did X go".
const LineRemoved = "Removed"

// ReleaseBudget is the most estimated tokens (EstimateTokens) the releases
// block may add to a prompt: at gpt-6-luna's $0.10 per 1M input tokens,
// +$0.00006 an answer at most.
const ReleaseBudget = 600

// Releases is what one prompt gets: the person's version and the chosen
// lines, in the order they are shown.
type Releases struct {
	Version string // the person's version, "" when no note covers their build
	Lines   []NoteLine
}

// NoteLine is a chosen line and where it stands against the person's build.
type NoteLine struct {
	ReleaseLine
	Version    string // the version it ships in; "" when unreleased
	Unreleased bool   // from next.md: in no version anyone can get yet (dev only)
	Yours      bool   // a Removed line already in the person's version
	// Asked: its article is the newest help's best match for the question
	// itself (Service.releasesFor), shown to the model as matching it.
	Asked bool
}

// Empty reports whether there is nothing to tell the model.
func (r Releases) Empty() bool { return r.Version == "" && len(r.Lines) == 0 }

// Versions are the version names the reply may say: the person's own and
// those of the newer shipped builds shown. An unreleased line has none.
func (r Releases) Versions() []string {
	var out []string
	add := func(v string) {
		if v != "" && !contains(out, v) {
			out = append(out, v)
		}
	}
	add(r.Version)
	for _, l := range r.Lines {
		if !l.Unreleased {
			add(l.Version)
		}
	}
	return out
}

// onScale reports whether a build number is on the yyMMddHHmm scale (ten
// digits), the scale the notes are ordered on.
func onScale(b int64) bool { return b >= 1_000_000_000 && b <= 9_999_999_999 }

func (r Release) order() int64 {
	if r.Order > 0 {
		return r.Order
	}
	return r.Build
}

// notesPosition is where a build with no help of its own stands among the
// notes: its own note's build when there is one, else its number, but never
// before the note of a build under it. A note may be ordered later than its
// build number (Order), and what an earlier build brought is not newer. An
// Xcode Cloud build's number is a counter: only its Order places it.
func notesPosition(notes []Release, build int64) int64 {
	pos := build
	for _, r := range notes {
		if r.Build == build {
			return build
		}
		if buildTime(r.Build) && r.Build < build && r.order() > pos {
			pos = r.order()
		}
	}
	return pos
}

// versionKnown reports whether the notes say which version a build at pos
// (notesPosition) is: its own note does, or the notes just before and just
// after it name the same one.
func versionKnown(notes []Release, build, pos int64) bool {
	var before, after Release
	for _, r := range notes {
		switch {
		case r.Build <= 0:
		case r.Build == build:
			return true
		case r.order() <= pos && (before.Build == 0 || r.order() > before.order()):
			before = r
		case r.order() > pos && (after.Build == 0 || r.order() < after.order()):
			after = r
		}
	}
	return before.Build != 0 && after.Build != 0 && before.Version == after.Version
}

// SelectReleases picks the block for a person on build `build`. Shipped
// notes newer than theirs give every line; their own and older notes give
// only Removed lines. With dev, next.md's lines count as the newest, marked
// unreleased; production never shows them, whatever the notes hold. Lines
// whose article is among `retrieved` come first, then the newest; lines are
// taken while the block stays within ReleaseBudget. A build that no note
// names and that is not on the yyMMddHHmm scale has no place among the notes:
// no block.
func SelectReleases(notes []Release, build int64, retrieved []string, dev bool) Releases {
	return SelectReleasesAsked(notes, build, retrieved, "", dev)
}

// reQuestionParts splits a question into its parts: "and", "y", commas,
// semicolons and question marks.
var reQuestionParts = regexp.MustCompile(`(?i)[,;?¿]|\s(and|y|e|also|también)\s`)

// QuestionParts is the question's parts of at least two words, then the
// whole question.
func QuestionParts(q string) []string {
	var out []string
	for _, p := range reQuestionParts.Split(q, -1) {
		if p = strings.TrimSpace(p); len(strings.Fields(p)) >= 2 {
			out = append(out, p)
		}
	}
	return append(out, strings.TrimSpace(q))
}

// "Cuándo llega X a mi versión" asks for X: its arrival in the person's version
// is the frame. "Llega" is a word of the sign-in flow ("no me llega el código"),
// and it won the match from Translate, whose line then lost its mark
// (REL-009-es, 2026-12-27). On the question's folded words (Words).
var (
	reMyVersion = regexp.MustCompile(`\b(a|en|para) (mi|esta) version\b`)
	reArrives   = regexp.MustCompile(`\blleg(a|an|ara|aran|o|aron)\b`)
)

// withoutArrival is a question's part without that frame, for the match with
// the release lines only. A part with only half of it ("qué hay de nuevo en mi
// versión", "cuándo me llega el aviso") or with nothing else stays as it is.
func withoutArrival(part string) string {
	words := strings.Join(Words(unmasked(part)), " ")
	if !reMyVersion.MatchString(words) || !reArrives.MatchString(words) {
		return part
	}
	rest := reArrives.ReplaceAllString(reMyVersion.ReplaceAllString(words, " "), " ")
	if len(Tokens(rest)) == 0 {
		return part
	}
	return rest
}

// askedArticles is the newest help's best article for each part of the
// question (QuestionParts), once each.
func askedArticles(newest *Help, question string) []string {
	var asked []string
	if newest == nil || strings.TrimSpace(question) == "" {
		return nil
	}
	for _, part := range QuestionParts(question) {
		if best := newest.Search(withoutArrival(part), 1); len(best) == 1 && !contains(asked, best[0].ID) {
			asked = append(asked, best[0].ID)
		}
	}
	return asked
}

// SelectReleasesAsked is SelectReleases with the article that best matches
// the question itself (asked, "" for none): its lines are marked Asked and go
// first, before the budget is counted.
func SelectReleasesAsked(notes []Release, build int64, retrieved []string, asked string, dev bool) Releases {
	var set []string
	if asked != "" {
		set = []string{asked}
	}
	return SelectReleasesAskedAll(notes, build, retrieved, set, dev)
}

// SelectReleasesAskedAll is SelectReleasesAsked with every article a part of
// the question matches best (askedParts): a two-part question ("can it
// translate, and where is the search engine") marks the lines of both.
func SelectReleasesAskedAll(notes []Release, build int64, retrieved []string, asked []string, dev bool) Releases {
	isAsked := map[string]bool{}
	for _, a := range asked {
		if a != "" {
			isAsked[a] = true
		}
	}
	var shipped []Release
	var pending *Release
	for i := range notes {
		switch r := notes[i]; {
		case r.Build == 0:
			if dev && pending == nil {
				pending = &notes[i]
			}
		case r.Build > 0:
			shipped = append(shipped, r)
		}
	}
	sort.SliceStable(shipped, func(i, j int) bool {
		if shipped[i].order() != shipped[j].order() {
			return shipped[i].order() < shipped[j].order()
		}
		return shipped[i].Build < shipped[j].Build
	})
	pos, known := int64(0), false
	for _, r := range shipped {
		if r.Build == build {
			pos, known = r.order(), true
		}
	}
	if !known {
		if !onScale(build) {
			return Releases{}
		}
		pos = build
	}
	var out Releases
	type cand struct {
		line  NoteLine
		rank  int64 // newer first
		match bool
	}
	var cands []cand
	hit := map[string]bool{}
	for _, id := range retrieved {
		hit[id] = true
	}
	for _, r := range shipped {
		newer := r.order() > pos
		if !newer {
			out.Version = r.Version // the newest note at or before theirs
		}
		for _, l := range r.Lines {
			if !newer && l.Kind != LineRemoved {
				continue
			}
			cands = append(cands, cand{NoteLine{ReleaseLine: l, Version: r.Version, Yours: !newer, Asked: isAsked[l.Article]}, r.order(), hit[l.Article]})
		}
	}
	if pending != nil {
		for _, l := range pending.Lines {
			cands = append(cands, cand{NoteLine{ReleaseLine: l, Unreleased: true, Asked: isAsked[l.Article]}, 1 << 62, hit[l.Article]})
		}
	}
	// The question's own match first, then those of the retrieved articles, then the newest;
	// a note's own lines keep their order.
	sort.SliceStable(cands, func(i, j int) bool {
		if cands[i].line.Asked != cands[j].line.Asked {
			return cands[i].line.Asked
		}
		if cands[i].match != cands[j].match {
			return cands[i].match
		}
		return cands[i].rank > cands[j].rank
	})
	for _, c := range cands {
		next := out
		next.Lines = append(append([]NoteLine{}, out.Lines...), c.line)
		if EstimateTokens(releasesBlock(next)) > ReleaseBudget {
			break
		}
		out = next
	}
	return out
}

// oneLine makes a note's words safe inside the block: one line, and no angle
// bracket that could close or open a tag (personText, as for a person's words).
func oneLine(s string) string {
	return personText.Replace(strings.Join(strings.Fields(s), " "))
}

// releasesBlock renders the block for the prompt, or "" when there is nothing.
func releasesBlock(r Releases) string {
	if r.Empty() {
		return ""
	}
	var b strings.Builder
	b.WriteString("<releases>\n")
	if r.Version != "" {
		fmt.Fprintf(&b, "Your version: Plain %s\n", oneLine(r.Version))
	}
	for _, l := range r.Lines {
		if l.Asked {
			b.WriteString("Matches the question. ")
		}
		switch {
		case l.Unreleased:
			b.WriteString("Unreleased, in no version yet: ")
		case l.Yours:
			fmt.Fprintf(&b, "Already in your version (Plain %s): ", oneLine(l.Version))
		default:
			fmt.Fprintf(&b, "Newer, in Plain %s: ", oneLine(l.Version))
		}
		fmt.Fprintf(&b, "%s (%s): %s\n", oneLine(l.Kind), oneLine(l.Article), oneLine(l.Text))
	}
	b.WriteString("</releases>\n")
	return b.String()
}

// NotesSource is a help source that also knows the newest release notes: a
// build's own bundle holds only the notes up to it, and an older build's
// person needs the newer ones.
type NotesSource interface {
	Notes() []Release
}

var reHelpFile = regexp.MustCompile(`^help-([1-9][0-9]*)\.json$`)

// Notes gives the newest notes in the directory. Production reads the
// highest build's help-<n>.json and drops any unreleased note it might hold;
// the dev server (DevFallback) reads help-dev.json, which adds next.md, and
// falls back to the highest build's file. The file is read again only when
// the newest file changes, so a file the lead adds is found without a restart.
func (d *DirSource) Notes() []Release {
	if d.Dir == "" {
		return nil
	}
	name := ""
	if d.DevFallback {
		if _, err := os.Stat(filepath.Join(d.Dir, DevHelpFile)); err == nil {
			name = DevHelpFile
		}
	}
	if name == "" {
		entries, err := os.ReadDir(d.Dir)
		if err != nil {
			return nil
		}
		var best int64
		for _, e := range entries {
			m := reHelpFile.FindStringSubmatch(e.Name())
			if m == nil {
				continue
			}
			if n, err := strconv.ParseInt(m[1], 10, 64); err == nil && n > best {
				best, name = n, e.Name()
			}
		}
	}
	if name == "" {
		return nil
	}
	d.notesMu.Lock()
	defer d.notesMu.Unlock()
	if name == d.notesFile && d.notes != nil {
		return d.notes
	}
	data, err := os.ReadFile(filepath.Join(d.Dir, name))
	if err != nil {
		return nil
	}
	h, err := ParseHelpJSON(data)
	if err != nil {
		return nil
	}
	notes := []Release{}
	for _, r := range h.Releases {
		if r.Build == 0 && !d.DevFallback {
			continue
		}
		if d.NoteAllowed != nil && !d.NoteAllowed(r.Build, r.Hash()) {
			continue
		}
		notes = append(notes, r)
	}
	d.notesFile, d.notes = name, notes
	return notes
}

// notesMu guards DirSource's notes cache.
type notesCache struct {
	notesMu   sync.Mutex
	notesFile string
	notes     []Release
}
