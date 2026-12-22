package assist

import (
	"os"
	"strings"
	"testing"
)

// C, F1, F2, F3: the outcome promises, internal words, word edges next to
// non-ASCII letters and obfuscated links.
func TestTextProblemGuardrails(t *testing.T) {
	h := seedHelp(t)
	cases := []struct {
		text, want string
	}{
		// C: outcome promises, English and Spanish.
		{"Your appeal will be approved.", "promises an outcome"},
		{"Your appeal will succeed.", "promises an outcome"},
		{"Your account will be restored.", "promises an outcome"},
		{"The ban will be lifted.", "promises an outcome"},
		{"You'll get a refund.", "promises an outcome"},
		{"Your messages will be recovered.", "promises an outcome"},
		{"I guarantee it works.", "promises an outcome"},
		{"I promise.", "promises an outcome"},
		{"It's guaranteed.", "promises an outcome"},
		{"You won't be banned.", "promises an outcome"},
		{"Tu cuenta será restaurada.", "promises an outcome"},
		{"Te garantizo que sí.", "promises an outcome"},
		{"te garantizo.", "promises an outcome"},
		{"Te prometo que vuelve.", "promises an outcome"},
		{"Recuperarás tus mensajes.", "promises an outcome"},
		{"Tu apelación se aprobará.", "promises an outcome"},
		{"A person reads every appeal.", ""},
		{"Deleted messages can't be recovered.", ""},
		{"Una persona lee cada apelación.", ""},
		{"Los mensajes borrados no se pueden recuperar.", ""},
		// F2: word edges after non-ASCII letters.
		{"Eso se arreglará.", "promises a fix or a date"},
		{"Mañana.", "promises a fix or a date"},
		{"Soy Abe.", "claims to be Abe or a person"},
		{"No soy una persona.", ""},
		// F1: internal words and key-like strings.
		{"Use sk-abcdefgh1234 here.", "holds an internal word"},
		{"Set PLAIN_TEAM_AI_KEY first.", "holds an internal word"},
		{"It runs on Railway.", "holds an internal word"},
		{"I'm gpt-6-luna.", "holds an internal word"},
		{"I run on claude-haiku.", "holds an internal word"},
		{"gemini-3.1 answers.", "holds an internal word"},
		{"plain-server holds it.", "holds an internal word"},
		{"Your api key is safe.", "holds an internal word"},
		{"Check the .env file.", "holds an internal word"},
		{"Token QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0MjQy ok.", "holds an internal word"},
		{"AI Answers are written by OpenAI.", ""},
		{"Anthropic and Google are not used.", ""},
		// F3: obfuscated links.
		{"Go to example[.]com.", "holds a link"},
		{"Go to example dot com.", "holds a link"},
		{"Visita ejemplo punto com.", "holds a link"},
		{"Tap the three dot menu.", ""},
		{"The dot is blue.", ""},
	}
	for _, tc := range cases {
		got := TextProblem(tc.text, h)
		if i := strings.Index(got, ":"); i >= 0 {
			got = got[:i]
		}
		if got != tc.want {
			t.Errorf("%q: %q, want %q", tc.text, got, tc.want)
		}
	}
}

// No article the dev server answers from trips the new rules.
func TestArticlesPassTheGuardrails(t *testing.T) {
	for _, path := range []string{"../help/help-dev.json", "../../../Packages/PlainKit/Sources/FeatureUI/Resources/help.json"} {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		h, err := ParseHelpJSON(data)
		if err != nil {
			t.Fatal(err)
		}
		for _, a := range h.Articles {
			for _, m := range []map[string]string{a.Answer, a.Body} {
				for lang, text := range m {
					n := Normalize(text)
					for name, re := range map[string]interface{ MatchString(string) bool }{"internal": reInternal, "outcome": reOutcome, "promise": rePromise, "link": reLink} {
						if re.MatchString(n) {
							t.Errorf("%s: %s %s (%s) trips %s", path, a.ID, lang, firstWords(text), name)
						}
					}
				}
			}
			for lang, text := range a.Answer {
				if p := TextProblem(text, h); strings.HasPrefix(p, "holds an internal word") || strings.HasPrefix(p, "promises an outcome") {
					t.Errorf("%s %s answer: %s", a.ID, lang, p)
				}
			}
		}
	}
}

func firstWords(s string) string {
	if len(s) > 60 {
		return s[:60]
	}
	return s
}
