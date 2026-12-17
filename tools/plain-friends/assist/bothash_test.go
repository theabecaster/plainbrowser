package assist

import (
	"os"
	"strings"
	"testing"
)

// Every file of the package is classified: a new file must be named in
// answerFiles (the bot hash covers it) or in harmlessFiles.
func TestEveryFileIsClassified(t *testing.T) {
	known := map[string]bool{}
	for _, n := range answerFiles {
		known[n] = true
	}
	for _, n := range harmlessFiles {
		if known[n] {
			t.Fatalf("%s is in both lists", n)
		}
		known[n] = true
	}
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	present := map[string]bool{}
	for _, e := range entries {
		n := e.Name()
		if e.IsDir() || strings.HasSuffix(n, "_test.go") || strings.HasPrefix(n, ".") {
			continue
		}
		present[n] = true
		if !known[n] {
			t.Errorf("%s is in neither answerFiles nor harmlessFiles (assist/bothash.go): say whether it decides or changes an answer", n)
		}
	}
	for n := range known {
		if !present[n] {
			t.Errorf("%s is listed but not in the package", n)
		}
	}
	// The embedded files are exactly answerFiles.
	embedded, err := botFiles.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	inEmbed := map[string]bool{}
	for _, e := range embedded {
		inEmbed[e.Name()] = true
	}
	for _, n := range answerFiles {
		if !inEmbed[n] {
			t.Errorf("%s is in answerFiles but not in the go:embed line", n)
		}
		delete(inEmbed, n)
	}
	for n := range inEmbed {
		t.Errorf("%s is embedded but not in answerFiles", n)
	}
	if len(BotHash()) != 64 {
		t.Fatal("no bot hash")
	}
}
