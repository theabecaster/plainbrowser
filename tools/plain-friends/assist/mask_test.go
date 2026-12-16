package assist

import (
	"os"
	"strings"
	"testing"
)

// What is masked, and what stays: versions, build numbers, dates and small
// counts answer questions about Plain.
func TestMaskPersonal(t *testing.T) {
	for _, c := range []struct{ in, want string }{
		// Email addresses.
		{"I changed my email to a@b.com and can't sign in", "I changed my email to [email] and can't sign in"},
		{"cambié mi correo a ana.lópez+plain@correo.mx", "cambié mi correo a [email]"},
		{"write to 5551234567@sms.example.net", "write to [email]"},
		// Phone numbers.
		{"call me at +1 (555) 123-4567", "call me at [phone]"},
		{"call me (555) 123-4567 please", "call me [phone] please"},
		{"llámame al 55 1234 5678 o escribe a yo@mail.com", "llámame al [phone] o escribe a [email]"},
		{"my number is 555.123.4567", "my number is [phone]"},
		{"+52 55 1234 5678", "[phone]"},
		{"5551234567", "[phone]"},
		// Long digit runs and IP addresses.
		{"my card 4111 1111 1111 1111 was saved", "my card [number] was saved"},
		{"order 1234567890123456", "order [number]"},
		{"cant open 192.168.1.1", "cant open [number]"},
		// Versions, builds, dates and counts stay.
		{"Plain 1.3", "Plain 1.3"},
		{"iOS 27.2", "iOS 27.2"},
		{"i'm on Plain 1.3 (2612101200) and iOS 27.2.1", "i'm on Plain 1.3 (2612101200) and iOS 27.2.1"},
		{"1.3.2 (2612101200) crashes", "1.3.2 (2612101200) crashes"},
		{"build 2612101200 crashes", "build 2612101200 crashes"},
		{"Build: 2612101200", "Build: 2612101200"},
		{"compilación 2612101200 se cierra", "compilación 2612101200 se cierra"},
		{"versión 1.3.2 en iPadOS 27.2", "versión 1.3.2 en iPadOS 27.2"},
		{"v1.3 is slow", "v1.3 is slow"},
		{"since 2026-12-01 pages are blank", "since 2026-12-01 pages are blank"},
		{"desde el 10/12/2026 no carga", "desde el 10/12/2026 no carga"},
		{"3 tabs", "3 tabs"},
		{"i have 1500 favorites and 200 tabs", "i have 1500 favorites and 200 tabs"},
		{"zoom is 125% on 2 sites", "zoom is 125% on 2 sites"},
		{"at 10:30 it froze", "at 10:30 it froze"},
		// A version beside a phone number: the version stays, the number goes.
		{"iOS 27.2.1 555 123 4567", "iOS 27.2.1 [phone]"},
		{"Plain 1.3 and 555-123-4567", "Plain 1.3 and [phone]"},
		{"where are my favorites", "where are my favorites"},
		{"", ""},
	} {
		if got := maskPersonal(c.in); got != c.want {
			t.Errorf("maskPersonal(%q) = %q, want %q", c.in, got, c.want)
		}
		if again := maskPersonal(c.want); again != c.want {
			t.Errorf("masking %q again gave %q", c.want, again)
		}
	}
}

// A masked question still finds what the person asked about: the search
// ignores the masks, so it ranks as it does without the data ("still makes
// sense").
func TestMaskedQuestionFindsTheSameArticles(t *testing.T) {
	data, err := os.ReadFile("../help/help-dev.json")
	if err != nil {
		t.Fatal(err)
	}
	h, err := ParseHelpJSON(data)
	if err != nil {
		t.Fatal(err)
	}
	ids := func(arts []HelpArticle) string {
		var out []string
		for _, a := range arts {
			out = append(out, a.ID)
		}
		return strings.Join(out, ",")
	}
	for _, c := range []struct{ q, want string }{
		{"I changed my email to a@b.com and can't sign in", "switch-account"},
		{"cambié mi correo a ana@correo.mx y no puedo entrar", "switch-account"},
		{"my friend's number is +52 55 1234 5678, how do i add them on messages", "add-friends"},
		{"my card 4111 1111 1111 1111 was saved in autofill, how do i delete it", "autofill"},
		{"i'm on Plain 1.3 (2612101200) and iOS 27.2.1, where did reading list go", "reading-list"},
	} {
		masked := maskPersonal(c.q)
		if masked == c.q && strings.ContainsAny(c.q, "@+") {
			t.Fatalf("%q was not masked", c.q)
		}
		got := ids(h.Retrieve(masked, ""))
		if !strings.Contains(","+got+",", ","+c.want+",") {
			t.Errorf("%q: %s, want %s among them", masked, got, c.want)
		}
		// The masks add no words: the question without its data ranks the same.
		bare := strings.NewReplacer("[email]", "", "[phone]", "", "[number]", "").Replace(masked)
		if want := ids(h.Retrieve(bare, "")); got != want {
			t.Errorf("%q: masked %s, without the data %s", masked, got, want)
		}
	}
	// A mask is never a search word, even alone.
	if got := h.Retrieve("[phone] [email] [number]", ""); len(got) != 0 {
		t.Errorf("the masks alone found %s", ids(got))
	}
}
