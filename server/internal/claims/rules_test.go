package claims

import (
	"strings"
	"testing"

	"golang.org/x/net/dns/dnsmessage"
)

// validKey stands in for comments.ValidKey in the pure tests: the claims
// tests of the server package run the real one (store_test.go).
func validKey(h string) bool {
	if h == "" || strings.ContainsAny(h, " /:%") || strings.HasPrefix(h, "www.") || strings.ToLower(h) != h {
		return false
	}
	return strings.Contains(h, ".")
}

// Edge-case table, rows E1 to E9 (design §9).
func TestCheckHosts(t *testing.T) {
	long := strings.Repeat("a", 60) + "." + strings.Repeat("b", 60) + "." + strings.Repeat("c", 60) + "." + strings.Repeat("d", 60) + ".com"
	cases := []struct {
		host string
		want Refusal
	}{
		{"nytimes.com", Claimable},
		{"cooking.nytimes.com", Claimable},
		{"blog.example.co.uk", Claimable},
		{"example.co.uk", Claimable},
		{"co.uk", PublicSuffix},                     // E1: an ICANN suffix
		{"github.io", PublicSuffix},                 // E2: a PRIVATE suffix itself
		{"alice.github.io", UnderPrivateSufix},      // E3: one customer of a private suffix
		{"deep.alice.github.io", UnderPrivateSufix}, // E3: deeper is still the company's zone
		{"shop.myshopify.com", UnderPrivateSufix},
		{"blogspot.com", PublicSuffix},
		{"www.nytimes.com", NotAKey}, // E4: www is folded before a key exists
		{"NYTimes.com", NotAKey},     // E5: keys are lowercase
		{long, TooLong},              // E6: 247 bytes
		{long[:len(long)-4] + ".co", Claimable},
	}
	if len(long) != 247 {
		t.Fatalf("long is %d bytes", len(long))
	}
	for _, c := range cases {
		if got := Check(c.host, validKey); got != c.want {
			t.Errorf("%s: got %q, want %q", c.host, got, c.want)
		}
	}
}

func TestShortName(t *testing.T) {
	cases := map[string]string{
		"nytimes.com":         "_plain",
		"cooking.nytimes.com": "_plain.cooking",
		"a.b.example.co.uk":   "_plain.a.b",
		"example.co.uk":       "_plain",
	}
	for host, want := range cases {
		if got := ShortName(host); got != want {
			t.Errorf("%s: got %q, want %q", host, got, want)
		}
	}
	if got := RecordName("nytimes.com"); got != "_plain.nytimes.com" {
		t.Errorf("RecordName: %q", got)
	}
}

// E7: values are random, distinct, lowercase base32, 43 bytes.
func TestValues(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 1000; i++ {
		v := NewValue()
		if len(v) != 43 || !ValidValue(v) || seen[v] {
			t.Fatalf("bad or repeated value %q", v)
		}
		seen[v] = true
	}
	for _, bad := range []string{"", "plain-site=", "plain-site=" + strings.Repeat("a", 31),
		"plain-site=" + strings.Repeat("A", 32), "plain-site=" + strings.Repeat("1", 32),
		"Plain-site=" + strings.Repeat("a", 32), "plain-site=" + strings.Repeat("a", 33)} {
		if ValidValue(bad) {
			t.Errorf("%q accepted", bad)
		}
	}
}

// answer builds a resolver's wire answer for TXT at name.
type rr struct {
	name  string
	typ   dnsmessage.Type
	txt   []string
	cname string
	class dnsmessage.Class
}

func answer(t *testing.T, q string, h dnsmessage.Header, records ...rr) []byte {
	t.Helper()
	h.Response = true
	b := dnsmessage.NewBuilder(nil, h)
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(b.StartQuestions())
	must(b.Question(dnsmessage.Question{Name: dnsmessage.MustNewName(q + "."), Type: dnsmessage.TypeTXT, Class: dnsmessage.ClassINET}))
	must(b.StartAnswers())
	for _, r := range records {
		class := r.class
		if class == 0 {
			class = dnsmessage.ClassINET
		}
		rh := dnsmessage.ResourceHeader{Name: dnsmessage.MustNewName(r.name + "."), Class: class, TTL: 300}
		switch r.typ {
		case dnsmessage.TypeCNAME:
			must(b.CNAMEResource(rh, dnsmessage.CNAMEResource{CNAME: dnsmessage.MustNewName(r.cname + ".")}))
		case typeDNAME:
			rh.Type = typeDNAME
			must(b.UnknownResource(rh, dnsmessage.UnknownResource{Type: typeDNAME, Data: []byte{0}}))
		default:
			must(b.TXTResource(rh, dnsmessage.TXTResource{TXT: r.txt}))
		}
	}
	msg, err := b.Finish()
	must(err)
	return msg
}

// Edge-case rows E10 to E22 (design §9).
func TestClassify(t *testing.T) {
	const name = "_plain.nytimes.com"
	v := "plain-site=" + strings.Repeat("k", 32)
	ok := dnsmessage.Header{RCode: dnsmessage.RCodeSuccess}
	many := make([]rr, 17)
	for i := range many {
		many[i] = rr{name: name, txt: []string{"x"}}
	}
	big := []rr{}
	for i := 0; i < 5; i++ {
		big = append(big, rr{name: name, txt: []string{strings.Repeat("z", 250), strings.Repeat("z", 250), strings.Repeat("z", 250), strings.Repeat("z", 250)}})
	}
	cases := []struct {
		label string
		msg   []byte
		want  Kind
		ad    bool
	}{
		{"E10 exact value", answer(t, name, ok, rr{name: name, txt: []string{v}}), Found, false},
		{"E11 split strings joined", answer(t, name, ok, rr{name: name, txt: []string{v[:20], v[20:]}}), Found, false},
		{"E12 quoted and spaced", answer(t, name, ok, rr{name: name, txt: []string{` "` + v + `" `}}), Found, false},
		{"E13 owner name in mixed case", answer(t, name, ok, rr{name: "_PLAIN.NYTimes.com", txt: []string{v}}), Found, false},
		{"E14 other values only", answer(t, name, ok, rr{name: name, txt: []string{"plain-site=" + strings.Repeat("q", 32)}}), Absent, false},
		{"E14b a cut value", answer(t, name, ok, rr{name: name, txt: []string{v[:40]}}), Absent, false},
		{"E15 a CNAME beside the value", answer(t, name, ok, rr{name: name, typ: dnsmessage.TypeCNAME, cname: "parked.example.net"}, rr{name: "parked.example.net", txt: []string{v}}), Alias, false},
		{"E16 a DNAME", answer(t, name, ok, rr{name: "nytimes.com", typ: typeDNAME}), Alias, false},
		{"E17 NXDOMAIN", answer(t, name, dnsmessage.Header{RCode: dnsmessage.RCodeNameError}), Absent, false},
		{"E17a NXDOMAIN after a CNAME", answer(t, name, dnsmessage.Header{RCode: dnsmessage.RCodeNameError}, rr{name: name, typ: dnsmessage.TypeCNAME, cname: "nope.example.net"}), Alias, false},
		{"E17c NXDOMAIN with the value", answer(t, name, dnsmessage.Header{RCode: dnsmessage.RCodeNameError}, rr{name: name, txt: []string{v}}), Absent, false},
		{"E17b no records", answer(t, name, ok), Absent, false},
		{"E18 SERVFAIL", answer(t, name, dnsmessage.Header{RCode: dnsmessage.RCodeServerFailure}), Broken, false},
		{"E18b REFUSED", answer(t, name, dnsmessage.Header{RCode: dnsmessage.RCodeRefused}), Broken, false},
		{"E19 truncated", answer(t, name, dnsmessage.Header{Truncated: true}, rr{name: name, txt: []string{v}}), Broken, false},
		{"E20 17 records", answer(t, name, ok, many...), Broken, false},
		{"E21 over 4 KB", answer(t, name, ok, big...), Broken, false},
		{"E22 garbage", []byte{1, 2, 3}, Broken, false},
		{"E22b the wrong question", answer(t, "_plain.other.com", ok, rr{name: "_plain.other.com", txt: []string{v}}), Broken, false},
		{"E22c the value at another name", answer(t, name, ok, rr{name: "nytimes.com", txt: []string{v}}), Absent, false},
		{"E22d a CHAOS-class record", answer(t, name, ok, rr{name: name, txt: []string{v}, class: dnsmessage.ClassCHAOS}), Absent, false},
		{"AD kept", answer(t, name, dnsmessage.Header{AuthenticData: true}, rr{name: name, txt: []string{v}}), Found, true},
	}
	for _, c := range cases {
		r := Classify(c.msg, name)
		if got := r.For(v); got != c.want || r.AD != c.ad {
			t.Errorf("%s: got %s ad=%v, want %s ad=%v", c.label, got, r.AD, c.want, c.ad)
		}
	}
	// A query (not a response) is broken.
	q, err := Query(name)
	if err != nil {
		t.Fatal(err)
	}
	if r := Classify(q, name); r.Kind != Broken {
		t.Errorf("a query read as %s", r.Kind)
	}
}

// E23 to E26: the majority of §2.5. One resolver never decides.
func TestDecide(t *testing.T) {
	cases := []struct {
		kinds []Kind
		want  Verdict
	}{
		{[]Kind{Found, Found, Found}, There},
		{[]Kind{Found, Found, Broken}, There},
		{[]Kind{Found, Found, Absent}, There},    // one liar among three
		{[]Kind{Found, Broken, Broken}, Unknown}, // one friendly resolver renews nothing
		{[]Kind{Found, Absent, Broken}, Unknown},
		{[]Kind{Absent, Alias, Found}, Gone},
		{[]Kind{Absent, Absent, Broken}, Gone},
		{[]Kind{Absent, Broken, Broken}, Unknown}, // one resolver cannot pause a holder
		{[]Kind{Broken, Broken, Broken}, Unknown},
	}
	for _, c := range cases {
		if got := Decide(c.kinds); got != c.want {
			t.Errorf("%v: got %s, want %s", c.kinds, got, c.want)
		}
	}
}
