package wordlist

import (
	"slices"
	"testing"
)

// The built-in list loads: 249 entries, sorted, and it passes every check
// a configured list passes (Check: none folds to nothing or duplicates
// another once folded, every entry is refused in its three forms, no
// innocent sentence is refused). The test names no entry, so the list stays
// in one file.
func TestBuiltinListPassesCheck(t *testing.T) {
	entries := Builtin()
	if len(entries) != 249 {
		t.Fatalf("entries: %d, want 249", len(entries))
	}
	if !slices.IsSorted(entries) {
		t.Fatal("blocked-words.txt is not sorted (LC_ALL=C sort)")
	}
	checked, err := Check(builtinFile)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(checked, entries) {
		t.Fatal("Check and Builtin read the file differently")
	}
	if NewFilter(entries).Empty() {
		t.Fatal("the built-in filter is empty")
	}
}

// Every built-in entry is refused inside a sentence, shouted, with accents
// and as its plural, and every innocent sentence passes. Check runs the same
// on any list; this names the forms in the failure.
func TestBuiltinRefusesEveryEntry(t *testing.T) {
	entries := Builtin()
	f := NewFilter(entries)
	for i, e := range entries {
		for k, body := range Forms(e) {
			if !f.Match(body) {
				t.Errorf("entry %d not refused in form %d", i, k+1)
			}
		}
	}
	for i, body := range Innocent {
		if f.Match(body) {
			t.Errorf("refused innocent sentence %d: %q", i+1, body)
		}
	}
}

// The matching rules, on a made-up list.
func TestWordFilterRules(t *testing.T) {
	f := NewFilter([]string{"Zz-Bad Token", "badword", "frotz", "pañal", "glorp ix"})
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
		if got := f.Match(tc.body); got != tc.want {
			t.Errorf("match(%q) = %v, want %v", tc.body, got, tc.want)
		}
	}
	// +es only after the endings that take it.
	if g := NewFilter([]string{"spic"}); g.Match("spices") || !g.Match("spics") {
		t.Error("+es after c")
	}
	if NewFilter(nil).Match("anything") || NewFilter([]string{"#", "  "}).Match("#") {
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
