package comments

import (
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"
)

// The fixtures are shared with the app (docs/messages-fixtures).
func fixture(t *testing.T, name string, v any) {
	t.Helper()
	b, err := os.ReadFile("../../../docs/messages-fixtures/" + name)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b, v); err != nil {
		t.Fatal(err)
	}
}

func TestHostKeyFixture(t *testing.T) {
	var cases []struct {
		URL string  `json:"url"`
		Key *string `json:"key"`
	}
	fixture(t, "comment-hosts.json", &cases)
	if len(cases) < 16 {
		t.Fatalf("%d vectors", len(cases))
	}
	for _, c := range cases {
		key, ok := KeyOfURL(c.URL)
		switch {
		case c.Key == nil && ok:
			t.Errorf("%s: got %q, want none", c.URL, key)
		case c.Key != nil && (!ok || key != *c.Key):
			t.Errorf("%s: got %q %v, want %q", c.URL, key, ok, *c.Key)
		}
		if c.Key != nil {
			// A key is a fixed point: the server accepts it as sent.
			if !ValidKey(*c.Key) {
				t.Errorf("key %q is not accepted", *c.Key)
			}
			continue
		}
		// bad_host for every "none" vector: whatever host a device could
		// cut out of it is refused.
		if h, ok := hostOfURL(c.URL); ok && ValidKey(h) {
			t.Errorf("%s: host %q is accepted as a key", c.URL, h)
		}
	}
}

// The pinned host mapping (docs/messages-api.md §16a, "Host mapping"):
// the app's tests read the same vectors. ascii is the URL Standard's domain
// to ASCII, lowercased (null: refused); key is the thread key of that host
// (null: no thread).
func TestHostIDNAFixture(t *testing.T) {
	var cases []struct {
		Host  string  `json:"host"`
		ASCII *string `json:"ascii"`
		Key   *string `json:"key"`
	}
	fixture(t, "comment-host-idna.json", &cases)
	if len(cases) < 60 {
		t.Fatalf("%d vectors", len(cases))
	}
	for _, c := range cases {
		a, err := domainToASCII.ToASCII(c.Host)
		switch {
		case c.ASCII == nil && err == nil:
			t.Errorf("%+q: mapped to %q, want refused", c.Host, a)
		case c.ASCII != nil && (err != nil || strings.ToLower(a) != *c.ASCII):
			t.Errorf("%+q: mapped to %q %v, want %q", c.Host, a, err, *c.ASCII)
		}
		key, ok := keyOfHost(c.Host)
		switch {
		case c.Key == nil && ok:
			t.Errorf("%+q: key %q, want none", c.Host, key)
		case c.Key != nil && (!ok || key != *c.Key):
			t.Errorf("%+q: key %q %v, want %q", c.Host, key, ok, *c.Key)
		}
		// The same through a link's URL, and every key is one the server
		// accepts as sent.
		if k, ok := KeyOfURL("https://" + c.Host + "/"); ok != (c.Key != nil) || ok && k != *c.Key {
			t.Errorf("%+q: from a URL %q %v", c.Host, k, ok)
		}
		if c.Key != nil && !ValidKey(*c.Key) {
			t.Errorf("key %q is refused", *c.Key)
		}
	}
}

func TestValidKey(t *testing.T) {
	for _, h := range []string{"nytimes.com", "cooking.nytimes.com", "xn--bcher-kva.de", "www.com", "a.b.c.example.org"} {
		if !ValidKey(h) {
			t.Errorf("%q refused", h)
		}
	}
	long := strings.Repeat("a", 63) + "." + strings.Repeat("a", 63) + "." + strings.Repeat("a", 63) + "." + strings.Repeat("a", 58) + ".com"
	if len(long) != 254 || ValidKey(long) {
		t.Errorf("a 254-byte host is accepted")
	}
	for _, h := range []string{"", "com", "www.nytimes.com", "NYTimes.com", "nytimes.com.", "bücher.de", "example.com:443",
		"https://example.com", "example.com/a", "192.168.1.1", "::1", "[::1]", "localhost", "a.localhost", "printer.local",
		"payroll.corp", "box.tail8657d0.ts.net", "nas.internal", "router.lan", "x.home.arpa", "x.arpa", "x.onion", "x.test",
		"x.example", "x.invalid", "example.notatld", "example..com", ".example.com", "-a.example.com", "a-.example.com",
		"exa mple.com", "exa_mple.com", "xn--.com", "xn--a.com", "xn--bcher-kva-.de", "ab--c.com", "u@example.com",
		strings.Repeat("a", 64) + ".com", "xn--bcher-KVA.de", "ｅｘａｍｐｌｅ.com", "example。com"} {
		if ValidKey(h) {
			t.Errorf("%q accepted", h)
		}
	}
}

// A '%' anywhere in a host is refused, as a key and from a URL: an escape
// is never decoded into another host (audit, 2026-12-08).
func TestPercentHostRefused(t *testing.T) {
	for _, c := range []struct{ name, host string }{
		{"escaped dot", "exa%2emple.com"},
		{"escaped dot upper", "exa%2Emple.com"},
		{"escaped letter", "%65xample.com"},
		{"nul", "example.com%00.evil.com"},
		{"nul at end", "example.com%00"},
		{"bare", "%"},
		{"bare in a label", "exa%mple.com"},
		{"trailing", "example.com%"},
		{"utf-8 escape", "b%C3%BCcher.de"},
		{"ipv6 zone id", "[fe80::1%25en0]"},
		{"ipv6 zone id bare", "fe80::1%en0"},
		{"fullwidth percent", "exa\uff05mple.com"},
	} {
		t.Run(c.name, func(t *testing.T) {
			if ValidKey(c.host) {
				t.Errorf("%q accepted as a key", c.host)
			}
			if k, ok := keyOfHost(c.host); ok {
				t.Errorf("%q has key %q", c.host, k)
			}
			for _, scheme := range []string{"https://", "http://"} {
				if k, ok := KeyOfURL(scheme + c.host + "/"); ok {
					t.Errorf("%s%s/ has key %q", scheme, c.host, k)
				}
				// The URL step refuses a raw '%' itself; a mapped one goes at step 3.
				if h, ok := hostOfURL(scheme + c.host + "/x"); ok && strings.Contains(c.host, "%") {
					t.Errorf("%s%s/x gave host %q", scheme, c.host, h)
				}
			}
		})
	}
}

func TestPunycode(t *testing.T) {
	for in, want := range map[string]string{"bücher": "bcher-kva", "münchen": "mnchen-3ya", "例え": "r8jz45g", "ü": "tda", "пример": "e1afmkfd"} {
		got, ok := punyEncode(in)
		if !ok || got != want {
			t.Errorf("encode %q: %q", in, got)
		}
		back, ok := punyDecode(want)
		if !ok || back != in {
			t.Errorf("decode %q: %q", want, back)
		}
	}
	for _, bad := range []string{"é", "a-!", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"} {
		if _, ok := punyDecode(bad); ok {
			t.Errorf("decode %q passed", bad)
		}
	}
}

func TestLinkFixture(t *testing.T) {
	var cases []struct {
		Text  string `json:"text"`
		Links []Link `json:"links"`
	}
	fixture(t, "comment-links.json", &cases)
	if len(cases) < 15 {
		t.Fatalf("%d cases", len(cases))
	}
	for _, c := range cases {
		got := ParseLinks(c.Text)
		if len(got) == 0 && len(c.Links) == 0 {
			continue
		}
		if !reflect.DeepEqual(got, c.Links) {
			t.Errorf("%q: got %+v, want %+v", c.Text, got, c.Links)
		}
	}
}
