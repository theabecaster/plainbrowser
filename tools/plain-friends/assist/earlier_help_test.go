package assist

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A build cut after the bot's last deploy has no help file yet: it gets the
// closest earlier build's, never a newer one's (2026-12-21: the owner opened
// a ten-minute-old build and got no answer).
func TestDirSourceEarlierHelp(t *testing.T) {
	dir := t.TempDir()
	writeHelp(t, dir, "help-2612050000.json", 2612050000, nil)
	writeHelp(t, dir, "help-2612090000.json", 2612090000, nil)
	writeHelp(t, dir, DevHelpFile, 0, nil)
	src := &DirSource{Dir: dir}
	for _, tc := range []struct{ build, want int64 }{
		{2612050000, 2612050000}, // its own
		{2612090000, 2612090000},
		{2612090010, 2612090000}, // newer than every file
		{2701010000, 2612090000},
		{2612070000, 2612050000}, // between two: the earlier, never the newer
		{2612049999, 0},          // malformed: minute 99
		{2612042359, 0},          // older than every file
		{2612100060, 0},          // malformed: minute 60
		{2613010000, 0},          // malformed: month 13
		{9999999999, 0},          // malformed
		{26121000000, 0},         // malformed: 11 digits
		{1, 0},                   // Plain Dev's default
		{0, 0},
		{-2612100000, 0},
	} {
		h, ok := src.Help(tc.build)
		if ok != (tc.want != 0) || (ok && h.Build != tc.want) {
			t.Errorf("build %d: ok %v, help %+v, want %d", tc.build, ok, h, tc.want)
		}
	}
	// The build's own file, once it is there, is used without a restart.
	writeHelp(t, dir, "help-2612090010.json", 2612090010, nil)
	if h, ok := src.Help(2612090010); !ok || h.Build != 2612090010 {
		t.Fatal("the build's own help is not used once it is there")
	}
	// An Xcode Cloud build's number is a counter: it never stands in, it may be the newer one.
	writeHelp(t, dir, "help-15.json", 15, nil)
	if h, ok := src.Help(2612040000); ok {
		t.Fatalf("build %d's help for a build that may be older", h.Build)
	}
	if h, ok := src.Help(15); !ok || h.Build != 15 {
		t.Fatal("a Cloud build lost its own help")
	}
	// An unreadable file is no help: the next earlier one serves.
	if err := os.WriteFile(filepath.Join(dir, "help-2612110000.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if h, ok := src.Help(2612120000); !ok || h.Build != 2612090010 {
		t.Fatal("a broken newest file leaves the build without help")
	}
	// The dev server keeps its own rule: help-dev.json, and nothing without it.
	dev := &DirSource{Dir: dir, DevFallback: true}
	if h, ok := dev.Help(2612120000); !ok || h.Build != 0 {
		t.Fatal("the dev server did not answer from help-dev.json")
	}
	os.Remove(filepath.Join(dir, DevHelpFile))
	if _, ok := (&DirSource{Dir: dir, DevFallback: true}).Help(2612120000); ok {
		t.Fatal("the dev server answered from a TestFlight build's help")
	}
}

// A question from a build with no help of its own is answered from the
// closest earlier build's, logged once without the person or their words, and
// the release notes stand right against the person's build.
func TestServiceAnswersFromEarlierHelp(t *testing.T) {
	const f, g = 2612050000, 2612090000 // the two builds with help
	translate := Release{Build: g, Version: "1.3", Lines: []ReleaseLine{line("New", "translate", "Translate a page from More.")}}
	for _, tc := range []struct {
		name        string
		build       int64
		order       int64 // f's note's
		notes       []Release
		from        int64  // the help used, 0 for none
		has, hasNot string // in the prompt
	}{
		{"own help", f, 0, []Release{translate}, f, "Your version: Plain 1.2", ""},
		{"newer than all", 2612100000, 0, nil, f, "", "Your version"},
		// f's note is ordered after its build number, later than the question's
		// build: what it brought is in the person's build, not newer.
		{"note ordered later", 2612050001, 2612050009, nil, f, "", "Newer, in"},
		{"between two", 2612070000, 0, []Release{translate}, f, "Newer, in Plain 1.3: New (translate)", "Your version"},
		{"older than all", 2612040000, 0, nil, 0, "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			notes := append([]Release{{Build: f, Order: tc.order, Version: "1.2", Lines: []ReleaseLine{line("New", "dictate", "Dictate a search.")}}}, tc.notes...)
			writeHelp(t, dir, fmt.Sprintf("help-%d.json", f), f, notes[:1])
			if len(tc.notes) > 0 {
				writeHelp(t, dir, fmt.Sprintf("help-%d.json", g), g, notes)
			}
			c := newClock()
			ans := &fakeAnswerer{reply: func(Request) (Reply, error) { return Reply{Kind: KindUnknown, Text: "Not sure."}, nil }}
			var logs []string
			s := newService(t, ans, c, func(cfg *Config) {
				cfg.Help, cfg.HelpDir = nil, dir
				cfg.Logf = func(format string, a ...any) { logs = append(logs, fmt.Sprintf(format, a...)) }
			})
			q := question(c, "acct-secret", "can plain translate this page")
			q.Build = tc.build
			// The consent gate comes first, as before.
			if out, err := s.Handle(context.Background(), q); err != nil || out.Send || len(logs) != 0 {
				t.Fatalf("answered without consent: %+v %v %v", out, err, logs)
			}
			consent(t, s, "acct-secret", 1)
			out, err := s.Handle(context.Background(), q)
			if err != nil || out.Send != (tc.from != 0) {
				t.Fatalf("sent %v, %v", out.Send, err)
			}
			wantLogs := 0
			if tc.from != 0 && tc.from != tc.build {
				wantLogs = 1
			}
			if len(logs) != wantLogs {
				t.Fatalf("logged %q, want %d lines", logs, wantLogs)
			}
			for _, l := range logs {
				if !strings.Contains(l, fmt.Sprint(tc.build)) || !strings.Contains(l, fmt.Sprint(tc.from)) ||
					strings.Contains(l, "secret") || strings.Contains(l, "translate") {
					t.Fatalf("log line %q", l)
				}
			}
			if tc.from == 0 {
				return
			}
			p := Prompt(ans.lastRequest())
			if tc.has != "" && !strings.Contains(p, tc.has) {
				t.Errorf("%q missing:\n%s", tc.has, p)
			}
			if tc.hasNot != "" && strings.Contains(p, tc.hasNot) {
				t.Errorf("%q in the prompt:\n%s", tc.hasNot, p)
			}
		})
	}
}

// An Xcode Cloud build's note is placed by its cut (Order), never its number.
func TestNotesPositionWithCloudBuilds(t *testing.T) {
	notes := []Release{{Build: 2612010000, Version: "1.1"}, {Build: 15, Order: 2612050000, Version: "1.2"}, {Build: 2612090000, Version: "1.2"}}
	for _, tc := range []struct {
		build int64
		known bool
	}{{2612030000, false}, {2612060000, true}, {2612090000, true}, {2612100000, false}} {
		pos := notesPosition(notes, tc.build)
		if pos != tc.build {
			t.Errorf("build %d stands at %d", tc.build, pos)
		}
		if got := versionKnown(notes, tc.build, pos); got != tc.known {
			t.Errorf("build %d: version known %v", tc.build, got)
		}
	}
}

// The committed help: a build after the newest file is answered from it, and
// no line of any note is called newer.
func TestCommittedHelpServesTheNextBuild(t *testing.T) {
	src := &DirSource{Dir: filepath.Join("..", "help")}
	const next = 9912312359
	h, ok := src.Help(next)
	if !ok || h.Build != src.NewestBuild() {
		t.Fatalf("ok %v", ok)
	}
	s := &Service{cfg: Config{Help: src}}
	r := s.releasesFor(h, h, next, false, nil, "what is new")
	if r.Version != "" {
		t.Errorf("says the version is %s", r.Version)
	}
	for _, l := range r.Lines {
		if !l.Yours {
			t.Errorf("called newer: %+v", l)
		}
	}
}
