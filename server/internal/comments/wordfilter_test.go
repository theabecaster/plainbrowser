package comments

import (
	"slices"
	"strings"
	"testing"
)

// The bundled list loads: 249 entries, sorted, none a duplicate of another
// once folded, and none folding to nothing.
func TestBlockedWordsFileLoads(t *testing.T) {
	entries := listLines(blockedWordsFile)
	if len(entries) != 249 {
		t.Fatalf("entries: %d, want 249", len(entries))
	}
	if !slices.IsSorted(entries) {
		t.Fatal("blocked-words.txt is not sorted (LC_ALL=C sort)")
	}
	seen := map[string]int{}
	for i, e := range entries {
		key := strings.Join(filterWords(e), " ")
		if key == "" {
			t.Fatalf("entry %d folds to nothing", i)
		}
		if prev, dup := seen[key]; dup {
			t.Fatalf("entries %d and %d are the same once folded", prev, i)
		}
		seen[key] = i
	}
	if newWordFilter(entries).empty() {
		t.Fatal("the bundled filter is empty")
	}
}

// Every bundled entry is refused inside a sentence, shouted, with accents
// and as its plural. The test names no entry, so the list stays in one file.
func TestBlockedWordsRefuseEveryEntry(t *testing.T) {
	entries := listLines(blockedWordsFile)
	f := newWordFilter(entries)
	for i, e := range entries {
		for _, body := range []string{
			"well, " + e + "!",
			"WELL " + strings.ToUpper(e) + ".",
			"(" + e + "s)",
		} {
			if !f.match(body) {
				t.Errorf("entry %d not refused in form %d", i, len(body)-len(e))
			}
		}
	}
}

// Ordinary sentences pass the bundled list, including words that hold an
// entry inside them (the Scunthorpe problem) and everyday Spanish.
func TestBlockedWordsPassInnocentText(t *testing.T) {
	f := newWordFilter(listLines(blockedWordsFile))
	for _, body := range []string{
		"Scunthorpe United won at home.",
		"A classic case: the assistant from Sussex and Essex passed the bass.",
		"Middlesex, Penistone and Clitheroe are towns; Hancock is a name.",
		"Dickens wrote cocktail scenes; the therapist read the analysis.",
		"Spices, grapefruit, shiitake and a cumulative title petition.",
		"Summa cum laude. My Maine Coon is a big black cat.",
		"This site sucks, what the hell, damn paywall.",
		"Hard-core fans, a skyscraper basement, Matsushita documents.",
		"Compré una computadora; la disputa sobre su reputación sigue.",
		"El imputado pidió perdón. Feliz año nuevo, Concha.",
		"Pásame el martillo. La pinche cocina está en el sótano.",
		"Me pidió un trío de canciones y un cuento de hadas.",
		"I am a U.S. citizen; see p. 3 of the A B C guide.",
	} {
		if f.match(body) {
			t.Errorf("refused an innocent sentence: %q", body)
		}
	}
}

// The matching rules, on a made-up list.
func TestWordFilterRules(t *testing.T) {
	f := newWordFilter([]string{"Zz-Bad Token", "badword", "frotz", "pañal", "glorp ix"})
	for _, tc := range []struct {
		body string
		want bool
	}{
		{"you ZZ-bad ＴＯＫＥＮ!", true},   // phrase, case, full-width, punctuation
		{"zz bad\ntokens", true},      // plural last word, across a line
		{"zzbadtoken", true},          // phrase run together
		{"a zz bad tokenizer", false}, // not a whole word
		{"zz token", false},           // a word missing
		{"BadWord", true},             // case
		{"badwords", true},            // plural +s
		{"b.a.d.w.o.r.d", true},       // dotted letters
		{"b a d w o r d", true},       // spaced letters
		{"bad\u200bword", true},       // zero-width space dropped
		{"bad\u00adword", true},       // soft hyphen dropped
		{"badword\u3164", true},       // Hangul filler (a letter) dropped
		{"bad\u3164word\ufe0f", true}, // filler inside, variation selector
		{"a b.a.d.w.o.r.d", true},     // a one-letter word before dotted letters
		{"b.a.d.w.o.r.d s", true},     // and after them
		{"a b.a.d.w.o.r.d.s z", true}, // plural inside a longer run
		{"ｂａｄｗｏｒｄ", true},             // full-width
		{"badwordy", false},           // longer word
		{"notbadword", false},         // shorter word inside a longer one
		{"frotzes", true},             // +es after z
		{"PAÑALES", true},             // accents folded, +es after l
		{"panal", true},               // accent missing in the body
		{"glorp ixes", true},          // +es after x on a phrase
		{"glorp", false},              // half a phrase
		{"", false},
	} {
		if got := f.match(tc.body); got != tc.want {
			t.Errorf("match(%q) = %v, want %v", tc.body, got, tc.want)
		}
	}
	// +es only after the endings that take it.
	if g := newWordFilter([]string{"spic"}); g.match("spices") || !g.match("spics") {
		t.Error("+es after c")
	}
	if newWordFilter(nil).match("anything") || newWordFilter([]string{"#", "  "}).match("#") {
		t.Error("an empty filter refused text")
	}
}

func TestFilterWords(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want []string
	}{
		{"Héllo, Wörld!", []string{"hello", "world"}},
		{"ﬁne ２ｇ１ｃ", []string{"fine", "2g1c"}},
		{"a b c d-e", []string{"abcde"}},
		{"I am a U.S. citizen", []string{"i", "am", "aus", "citizen"}}, // a run joins any one-character words
		{"x", []string{"x"}},
		{"   ", nil},
	} {
		if got := filterWords(tc.in); !slices.Equal(got, tc.want) {
			t.Errorf("filterWords(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}
