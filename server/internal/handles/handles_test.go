package handles

import "testing"

// Vector V9 (auth §13).
func TestV9(t *testing.T) {
	cases := []struct{ in, handle, reason string }{
		{"Ana", "ana", ""},
		{"ab", "", Length},
		{"a_very_long_handle_xx", "", Length},
		{"ana-b", "", Characters},
		{".ana", "", Dots}, {"ana.", "", Dots}, {"a..na", "", Dots}, {"_ana", "", Dots},
		{"12345", "", Digits},
		{"abe.dev", "", Reserved}, {"ana.app", "", Reserved},
		{"john.smith", "john.smith", ""},
		{"plainjane", "", Reserved}, {"pl4in", "", Reserved}, {"team_plain", "", Reserved},
		{"myplainbrowser", "", Reserved},
		{"explain", "explain", ""}, {"theplain", "theplain", ""},
		{"admin", "", Reserved}, {"4dmin", "", Reserved}, {"support", "", Reserved},
		{"ańa", "", Characters},
	}
	for _, c := range cases {
		h, r := Normalize(c.in)
		if h != c.handle || r != c.reason {
			t.Errorf("%q: got (%q, %q), want (%q, %q)", c.in, h, r, c.handle, c.reason)
		}
	}
}

func TestMoreRules(t *testing.T) {
	cases := map[string]string{
		"abc":                  "",
		"a_twenty_char_handle": "",
		"a.b":                  "",
		"1a2":                  "",
		"123":                  Digits,
		"1.2":                  "", // not only digits: it holds a dot
		"ana.COM":              Reserved,
		"ana.plain":            Reserved,
		"p.l.a.i.n":            Reserved,
		"my.plain.browser":     Reserved,
		"plainly":              Reserved, // the accepted cost of the prefix test
		"m3":                   Length,
		"me_":                  Reserved, // "me" after the rule-6 mapping
		"a.d.m.i.n":            Reserved,
		"5upport":              Reserved,
		"ana b":                Characters,
		"ana\x00":              Characters,
		"ana_":                 "",
		"ana__b":               "",
	}
	for in, want := range cases {
		if _, r := Normalize(in); r != want {
			t.Errorf("%q: got %q, want %q", in, r, want)
		}
	}
}

func TestTLDListLoaded(t *testing.T) {
	if len(tlds) < 1000 {
		t.Fatalf("only %d TLDs", len(tlds))
	}
	if _, ok := tlds["com"]; !ok {
		t.Fatal("com missing")
	}
}

func FuzzNormalize(f *testing.F) {
	f.Add("Ana")
	f.Add("pl4in.browser")
	f.Fuzz(func(t *testing.T, s string) {
		h, r := Normalize(s)
		if (h == "") == (r == "") {
			t.Fatalf("%q: (%q, %q)", s, h, r)
		}
		if h != "" {
			if h2, r2 := Normalize(h); h2 != h || r2 != "" {
				t.Fatalf("not stable: %q -> %q -> (%q, %q)", s, h, h2, r2)
			}
		}
	})
}
