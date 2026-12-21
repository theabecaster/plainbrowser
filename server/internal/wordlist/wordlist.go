// Package wordlist is the Site Comments word list: the built-in file, the
// PLAIN_BLOCKED_WORDS value that replaces it in production, the checks every
// list passes, and the filter that matches it (filter.go). It is a leaf (no
// database, no HTTP), so config.Load checks the list with the matcher's own
// folding before a start touches the database
// (docs/research/private-tuning-design.md §2).
//
// Nothing here prints or returns an entry: errors name a line number, a
// count or a limit, and a list is identified by its hash.
package wordlist

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
	"unicode/utf8"
)

// Var is the variable that holds production's list.
const Var = "PLAIN_BLOCKED_WORDS"

// The limits of a list (design §2). A value past one is refused, never cut.
const (
	MaxEncoded    = 64 << 10  // bytes of the variable's value
	MaxDecoded    = 256 << 10 // bytes of the list once gunzipped
	MaxEntries    = 10_000
	MaxEntryBytes = 100
)

// The sources of a list, as the start log names them.
const (
	SourceEnv     = "env"     // PLAIN_BLOCKED_WORDS holds the list
	SourceBuiltin = "builtin" // PLAIN_BLOCKED_WORDS=builtin: the built-in list, chosen
	SourceDefault = "default" // unset: the built-in list (dev only; prod refuses)
)

//go:embed blocked-words.txt
var builtinFile string

// List is the word list a server runs with.
type List struct {
	Source  string
	Entries []string
}

// Hash is the first 12 hex digits of the SHA-256 of the entries joined by
// line feeds: what the start log and `words encode` print to say which
// list runs, without a word.
func (l List) Hash() string {
	sum := sha256.Sum256([]byte(strings.Join(l.Entries, "\n")))
	return hex.EncodeToString(sum[:])[:12]
}

// Summary is the one line the start log and check-config print.
func (l List) Summary() string {
	return fmt.Sprintf("word list: source=%s entries=%d sha256=%s", l.Source, len(l.Entries), l.Hash())
}

// Builtin returns the built-in list's entries.
func Builtin() []string { return Lines(builtinFile) }

// Default is the list of a dev server with the variable unset.
func Default() List { return List{Source: SourceDefault, Entries: Builtin()} }

// Lines returns a list file's entries: one a line, trimmed, blank lines
// and lines starting with # left out.
func Lines(file string) []string {
	var out []string
	for _, line := range strings.Split(file, "\n") {
		line = strings.TrimSpace(line)
		if line != "" && !strings.HasPrefix(line, "#") {
			out = append(out, line)
		}
	}
	return out
}

// Load reads the variable's value: unset is the default list (config
// refuses it in prod), "builtin" the built-in list, anything else an
// encoded list that replaces the built-in one. A malformed value is an
// error in every environment; it never falls back.
func Load(value string) (List, error) {
	switch v := strings.TrimSpace(value); v {
	case "":
		return Default(), nil
	case SourceBuiltin:
		return List{Source: SourceBuiltin, Entries: Builtin()}, nil
	default:
		entries, err := Decode(v)
		if err != nil {
			return List{}, err
		}
		return List{Source: SourceEnv, Entries: entries}, nil
	}
}

// Decode reads an encoded list: base64 (standard or URL alphabet, padded or
// not) of the gzip of the list's text. The gzip is read to its own end, where
// Go checks its checksum and length, so a cut value is refused and never
// yields the entries before the cut.
func Decode(value string) ([]string, error) {
	fail := func(why string) error { return errors.New(Var + " " + why) }
	value = strings.TrimSpace(value)
	if len(value) > MaxEncoded {
		return nil, fail(fmt.Sprintf("is over %d KiB", MaxEncoded>>10))
	}
	raw, ok := decodeBase64(value)
	if !ok {
		return nil, fail("is not base64 (it holds the base64 of the gzipped list, or builtin)")
	}
	gz, err := gzip.NewReader(bytes.NewReader(raw))
	if err != nil {
		return nil, fail("is not gzip data")
	}
	text, err := io.ReadAll(io.LimitReader(gz, MaxDecoded+1))
	if len(text) > MaxDecoded {
		return nil, fail(fmt.Sprintf("decodes to over %d KiB", MaxDecoded>>10))
	}
	if err != nil {
		return nil, fail("is cut or damaged gzip data")
	}
	entries, err := parse(string(text))
	if err != nil {
		return nil, fail(err.Error())
	}
	return entries.texts(), nil
}

// Encode checks a list's text (Check) and returns the variable's value:
// base64 of the gzip of its entries, one a line. Comments are left out. The
// value is read back through Decode before it is returned.
func Encode(text string) (string, List, error) {
	entries, err := Check(text)
	if err != nil {
		return "", List{}, err
	}
	var b bytes.Buffer
	gz, _ := gzip.NewWriterLevel(&b, gzip.BestCompression)
	_, _ = gz.Write([]byte(strings.Join(entries, "\n") + "\n"))
	if err := gz.Close(); err != nil {
		return "", List{}, err
	}
	value := base64.StdEncoding.EncodeToString(b.Bytes())
	if len(value) > MaxEncoded {
		return "", List{}, fmt.Errorf("the encoded list is over %d KiB", MaxEncoded>>10)
	}
	back, err := Load(value)
	if err != nil || strings.Join(back.Entries, "\n") != strings.Join(entries, "\n") {
		return "", List{}, errors.New("the encoded list does not read back as the same list")
	}
	return value, back, nil
}

// Check is the loader's checks plus the lint a new list must pass before it
// is encoded: no two entries the same once folded; every entry refused
// inside a sentence, shouted and as its plural (Forms); no innocent sentence
// refused (Innocent). It returns the entries.
func Check(text string) ([]string, error) {
	entries, err := parse(text)
	if err != nil {
		return nil, err
	}
	seen := map[string]int{}
	for _, e := range entries {
		key := strings.Join(filterWords(e.text), " ")
		if prev, dup := seen[key]; dup {
			return nil, fmt.Errorf("lines %d and %d are the same once folded", prev, e.line)
		}
		seen[key] = e.line
	}
	f := NewFilter(entries.texts())
	for _, e := range entries {
		for i, body := range Forms(e.text) {
			if !f.Match(body) {
				return nil, fmt.Errorf("line %d is not refused in form %d", e.line, i+1)
			}
		}
	}
	for i, s := range Innocent {
		if f.Match(s) {
			return nil, fmt.Errorf("innocent sentence %d (wordlist.Innocent) is refused", i+1)
		}
	}
	return entries.texts(), nil
}

// Forms are the three bodies every entry must be refused in: inside a
// sentence, shouted, and as its plural in brackets.
func Forms(entry string) []string {
	return []string{"well, " + entry + "!", "WELL " + strings.ToUpper(entry) + ".", "(" + entry + "s)"}
}

// Innocent are ordinary sentences no list may refuse, including words that
// hold an entry inside them (the Scunthorpe problem) and everyday Spanish.
var Innocent = []string{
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
}

type entry struct {
	text string
	line int
}

type entries []entry

func (es entries) texts() []string {
	out := make([]string, len(es))
	for i, e := range es {
		out[i] = e.text
	}
	return out
}

// parse is the loader's check of a list's text: UTF-8, a leading
// byte-order mark dropped, one entry a line, # comments, at least one
// entry, the limits, and no entry that folds to nothing (it would refuse
// nothing, and a list of such entries would be an empty filter).
func parse(text string) (entries, error) {
	if !utf8.ValidString(text) {
		return nil, errors.New("is not UTF-8")
	}
	text = strings.TrimPrefix(text, "\ufeff")
	var out entries
	for i, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if len(line) > MaxEntryBytes {
			return nil, fmt.Errorf("line %d is over %d bytes", i+1, MaxEntryBytes)
		}
		if len(filterWords(line)) == 0 {
			return nil, fmt.Errorf("line %d has no letter or digit the filter reads", i+1)
		}
		if len(out) == MaxEntries {
			return nil, fmt.Errorf("holds over %d entries", MaxEntries)
		}
		out = append(out, entry{text: line, line: i + 1})
	}
	if len(out) == 0 {
		return nil, errors.New("holds no entry")
	}
	return out, nil
}

// decodeBase64 accepts the forms config's keys accept: standard or URL
// alphabet, padded or not.
func decodeBase64(s string) ([]byte, bool) {
	if s == "" {
		return nil, false
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(s); err == nil {
			return b, true
		}
	}
	return nil, false
}
