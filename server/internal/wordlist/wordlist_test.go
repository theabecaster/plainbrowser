package wordlist

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"
	"testing"
)

// Made-up entries only: no test names a real entry.
const fixture = "# a made-up list\nzqxv token\nfrobnitz\nglorpwort\n"

var fixtureEntries = []string{"zqxv token", "frobnitz", "glorpwort"}

func gz(t testing.TB, text string) []byte {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	if _, err := w.Write([]byte(text)); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func b64(raw []byte) string { return base64.StdEncoding.EncodeToString(raw) }

// noLeak fails when an error names a fixture entry.
func noLeak(t *testing.T, err error, words ...string) {
	t.Helper()
	for _, w := range append(words, fixtureEntries...) {
		if err != nil && strings.Contains(strings.ToLower(err.Error()), strings.ToLower(w)) {
			t.Errorf("error names an entry: %v", err)
		}
	}
}

func TestLoadSources(t *testing.T) {
	for _, v := range []string{"", "  ", "\n"} {
		l, err := Load(v)
		if err != nil || l.Source != SourceDefault || !slices.Equal(l.Entries, Builtin()) {
			t.Fatalf("unset %q: %v %s", v, err, l.Source)
		}
	}
	for _, v := range []string{"builtin", " builtin\n"} {
		l, err := Load(v)
		if err != nil || l.Source != SourceBuiltin || !slices.Equal(l.Entries, Builtin()) {
			t.Fatalf("%q: %v %s", v, err, l.Source)
		}
	}
	raw := gz(t, fixture)
	for name, v := range map[string]string{
		"std":       base64.StdEncoding.EncodeToString(raw),
		"raw std":   base64.RawStdEncoding.EncodeToString(raw),
		"url":       base64.URLEncoding.EncodeToString(raw),
		"raw url":   base64.RawURLEncoding.EncodeToString(raw),
		"line feed": b64(raw) + "\n",
		"spaces":    "  " + b64(raw) + " \r\n",
	} {
		l, err := Load(v)
		if err != nil || l.Source != SourceEnv || !slices.Equal(l.Entries, fixtureEntries) {
			t.Errorf("%s: %v %v", name, err, l.Entries)
		}
	}
}

// Every malformed value is an error, in every environment, and the error
// names the variable and never an entry.
func TestDecodeRefusals(t *testing.T) {
	good := gz(t, fixture)
	cut := func(n int) string { return b64(good[:len(good)-n]) }
	badSum := append([]byte(nil), good...)
	badSum[len(badSum)-5] ^= 0xff // the CRC-32 in the trailer
	badLen := append([]byte(nil), good...)
	badLen[len(badLen)-1] ^= 0x01 // the length in the trailer
	// A bomb: a small value that expands past 256 KiB.
	bomb := gz(t, "zqxv\n"+strings.Repeat("#", MaxDecoded+10))
	// A valid list, then more than the limit: the prefix is never accepted.
	overflow := gz(t, fixture+strings.Repeat("# pad\n", MaxDecoded/6+10))
	var many strings.Builder
	for i := range MaxEntries + 1 {
		fmt.Fprintf(&many, "w%d\n", i)
	}
	cases := map[string]struct{ value, want string }{
		"not base64":      {"not base64 !!", "not base64"},
		"not gzip":        {b64([]byte("zqxv token\n")), "not gzip"},
		"cut trailer":     {cut(4), "cut or damaged"},
		"cut body":        {cut(len(good) / 2), "cut or damaged"},
		"bad checksum":    {b64(badSum), "cut or damaged"},
		"bad length":      {b64(badLen), "cut or damaged"},
		"trailing bytes":  {b64(append(append([]byte(nil), good...), "junk"...)), "cut or damaged"},
		"bomb":            {b64(bomb), "over 256 KiB"},
		"valid prefix":    {b64(overflow), "over 256 KiB"},
		"encoded too big": {strings.Repeat("A", MaxEncoded+1), "over 64 KiB"},
		"not UTF-8":       {b64(gz(t, "zqxv\n\xff\xfe\n")), "not UTF-8"},
		"no entry":        {b64(gz(t, "# only a comment\n\n  \n")), "no entry"},
		"empty gzip":      {b64(gz(t, "")), "no entry"},
		"folds to none":   {b64(gz(t, "frobnitz\n--- !!\n")), "line 2"},
		"Hangul filler":   {b64(gz(t, "frobnitz\n\u3164\n")), "line 2"},
		"long entry":      {b64(gz(t, "frobnitz\n"+strings.Repeat("z", MaxEntryBytes+1)+"\n")), "line 2 is over 100 bytes"},
		"too many":        {b64(gz(t, many.String())), "over 10000 entries"},
	}
	for name, tc := range cases {
		_, err := Load(tc.value)
		if err == nil || !strings.Contains(err.Error(), tc.want) || !strings.Contains(err.Error(), Var) {
			t.Errorf("%s: got %v, want %q", name, err, tc.want)
		}
		noLeak(t, err)
	}
}

// The limits are inclusive: a list of exactly 256 KiB and exactly 10,000
// entries, and an entry of exactly 100 bytes, pass.
func TestDecodeLimitsInclusive(t *testing.T) {
	text := fixture
	text += strings.Repeat("#", MaxDecoded-len(text)-1) + "\n"
	if len(text) != MaxDecoded {
		t.Fatalf("fixture is %d bytes", len(text))
	}
	l, err := Load(b64(gz(t, text)))
	if err != nil || !slices.Equal(l.Entries, fixtureEntries) {
		t.Fatalf("exactly 256 KiB: %v", err)
	}
	var many strings.Builder
	for i := range MaxEntries {
		fmt.Fprintf(&many, "w%d\n", i)
	}
	if l, err := Load(b64(gz(t, many.String()))); err != nil || len(l.Entries) != MaxEntries {
		t.Fatalf("exactly 10,000 entries: %v", err)
	}
	if l, err := Load(b64(gz(t, "w1\n"+strings.Repeat("y", MaxEntryBytes)+"\n"))); err != nil || len(l.Entries) != 2 {
		t.Fatalf("an entry of exactly 100 bytes: %v", err)
	}
}

// A byte-order mark before a # line is dropped: the line stays a comment
// and makes no entry.
func TestByteOrderMark(t *testing.T) {
	l, err := Load(b64(gz(t, "\ufeff# header\nfrobnitz\n")))
	if err != nil || !slices.Equal(l.Entries, []string{"frobnitz"}) {
		t.Fatalf("%v %d", err, len(l.Entries))
	}
}

// The hash is the SHA-256 of the entries joined by line feeds, 12 hex
// digits, and the summary names source, count and hash only.
func TestHashAndSummary(t *testing.T) {
	l := List{Source: SourceEnv, Entries: fixtureEntries}
	sum := sha256.Sum256([]byte("zqxv token\nfrobnitz\nglorpwort"))
	if want := hex.EncodeToString(sum[:])[:12]; l.Hash() != want {
		t.Fatalf("hash %s, want %s", l.Hash(), want)
	}
	if got, want := l.Summary(), "word list: source=env entries=3 sha256="+l.Hash(); got != want {
		t.Fatalf("summary %q", got)
	}
	for _, w := range fixtureEntries {
		if strings.Contains(l.Summary(), w) {
			t.Fatal("the summary names an entry")
		}
	}
	// Comments and blank lines do not change the hash; an entry does.
	a, _ := Load(b64(gz(t, fixture)))
	b, _ := Load(b64(gz(t, "\n# other comment\nzqxv token\n\nfrobnitz\nglorpwort")))
	c, _ := Load(b64(gz(t, fixture+"plover\n")))
	if a.Hash() != b.Hash() || a.Hash() == c.Hash() {
		t.Fatal("the hash does not follow the entries")
	}
}

// Encode round-trips through Load and drops comments; Check refuses
// folded duplicates, an entry missed in a form and an innocent sentence
// refused, naming lines, never words.
func TestEncodeAndCheck(t *testing.T) {
	value, l, err := Encode(fixture)
	if err != nil {
		t.Fatal(err)
	}
	back, err := Load(value)
	if err != nil || back.Source != SourceEnv || !slices.Equal(back.Entries, fixtureEntries) || back.Hash() != l.Hash() {
		t.Fatalf("round trip: %v", err)
	}
	raw, _ := base64.StdEncoding.DecodeString(value)
	if r, _ := gzip.NewReader(bytes.NewReader(raw)); r != nil {
		var out bytes.Buffer
		_, _ = out.ReadFrom(r)
		if strings.Contains(out.String(), "#") {
			t.Fatal("the value keeps comments")
		}
	}
	for name, tc := range map[string]struct{ text, want string }{
		"duplicate":  {"frobnitz\nzqxv\nFRÓBNITZ\n", "lines 1 and 3 are the same once folded"},
		"spaced dup": {"zqxv\nz q x v\n", "lines 1 and 2"},
		"innocent":   {"frobnitz\nscunthorpe\n", "innocent sentence 1"},
		"malformed":  {"frobnitz\n***\n", "line 2"},
		"empty":      {"# nothing\n", "no entry"},
	} {
		_, _, err := Encode(tc.text)
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: got %v, want %q", name, err, tc.want)
		}
		noLeak(t, err, "scunthorpe", "zqxv")
	}
}

// The same list from the variable and from the file behaves the same: the
// built-in list, encoded, decodes to the same entries and hash, and both
// filters refuse and pass the same bodies.
func TestSameListEitherSource(t *testing.T) {
	value, _, err := Encode(builtinFile)
	if err != nil {
		t.Fatal(err)
	}
	env, err := Load(value)
	if err != nil {
		t.Fatal(err)
	}
	file, _ := Load("builtin")
	if !slices.Equal(env.Entries, file.Entries) || env.Hash() != file.Hash() || env.Hash() != Default().Hash() {
		t.Fatal("the encoded built-in list differs from the file")
	}
	fe, ff := NewFilter(env.Entries), NewFilter(file.Entries)
	bodies := append([]string{"", "a fine comment", "zqxv token"}, Innocent...)
	for _, e := range file.Entries {
		bodies = append(bodies, Forms(e)...)
		bodies = append(bodies, strings.Join(strings.Split(e, ""), "."))
	}
	for i, b := range bodies {
		if fe.Match(b) != ff.Match(b) {
			t.Errorf("body %d: the two sources disagree", i)
		}
	}
}
