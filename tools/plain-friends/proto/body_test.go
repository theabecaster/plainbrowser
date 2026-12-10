package proto

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/text/unicode/norm"
)

// One valid body of every kind and form the app sends (protocol §9), each
// member of which is read, and the members whose absence is not malformed.
func bodyBases(t *testing.T) []struct {
	name, body string
	optional   []string
} {
	const (
		id1 = `"01a23e59-d788-77ed-85e7-19a7d552df44"`
		id2 = `"01a23e59-d6f0-7a11-9c3e-5b2f8e4d1a07"`
		k32 = `"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"`
	)
	jpeg := `{"id":` + id1 + `,"key":` + k32 + `,"sha256":` + k32 + `,"size":10,"type":"image/jpeg","w":2,"h":3,"duration_ms":0,"expires_at":1799222400000,"thumb":"AAAA"}`
	mp4 := `{"id":` + id2 + `,"key":` + k32 + `,"sha256":` + k32 + `,"size":10,"type":"video/mp4","w":2,"h":3,"duration_ms":1000,"expires_at":1799222400000}`
	file := `{"id":` + id1 + `,"key":` + k32 + `,"sha256":` + k32 + `,"size":1234,"expires_at":1799222400000,"type":"application/pdf","name":"Q3 report.pdf"}`
	at := time.UnixMilli(1765000000000)
	client := NewV7(at)
	original := B64url.EncodeToString([]byte(`{"t":"text","text":"hi"}`))
	return []struct {
		name, body string
		optional   []string
	}{
		{"text", `{"t":"text","text":"hi @ana","mentions":[` + id1 + `]}`, []string{"mentions"}},
		{"card", `{"t":"card","url":"https://example.com/a","title":"T","caption":"C","author":"A","handle":"h","image":` + jpeg +
			`,"video":true,"duration_ms":5,"pages":2,"text":"look"}`,
			[]string{"title", "caption", "author", "handle", "image", "image.thumb", "image.duration_ms", "video", "duration_ms", "pages", "text"}},
		{"media", `{"t":"media","items":[` + jpeg + `,` + mp4 + `],"text":"cap"}`, []string{"text", "items.0.thumb", "items.0.duration_ms"}},
		{"file", `{"t":"file","file":` + file + `,"text":"numbers"}`, []string{"text"}},
		{"reaction", `{"t":"reaction","target":` + id1 + `,"target_author":` + id2 + `,"emoji":"👍","remove":false}`, nil},
		{"edit text", `{"t":"edit","target":` + id1 + `,"mode":"text","text":"fixed"}`, nil},
		{"edit card_data", `{"t":"edit","target":` + id1 + `,"mode":"card_data","url":"https://example.com/a","title":"T","image":` + jpeg + `,"pages":1}`,
			[]string{"title", "image", "image.thumb", "image.duration_ms", "pages"}},
		{"unsend", `{"t":"unsend","target":` + id1 + `,"target_seq":3,"previous":{"seq":2,"sender":` + id2 + `,"text":"before"}}`, []string{"previous"}},
		{"receipt", `{"t":"receipt","state":"read","targets":[` + id1 + `,` + id2 + `],"seq":41}`, []string{"seq"}},
		{"group_meta name", `{"t":"group_meta","commit":` + k32 + `,"name":"Climbing","of":17}`, []string{"of"}},
		{"group_meta photo", `{"t":"group_meta","commit":` + k32 + `,"photo":` + jpeg + `,"photo_hash":` + k32 + `,"of":4}`,
			[]string{"of", "photo.thumb", "photo.duration_ms"}},
		{"group_meta no_photo", `{"t":"group_meta","commit":` + k32 + `,"no_photo":true}`, nil},
		{"group_meta want_photo", `{"t":"group_meta","commit":` + k32 + `,"want_photo":true}`, nil},
		{"profile avatar", `{"t":"profile","name":"Ana","avatar":` + jpeg + `}`, []string{"avatar", "avatar.thumb", "avatar.duration_ms"}},
		{"profile no_avatar", `{"t":"profile","name":"Ana","no_avatar":true}`, []string{"no_avatar"}},
		{"resend_request", `{"t":"resend_request","targets":[` + id1 + `]}`, nil},
		{"resend", `{"t":"resend","original":{"client_id":"` + client.String() + `","sender_ts":` + strconv.FormatInt(at.UnixMilli(), 10) +
			`,"membership_version":3,"class":"message","notify":"normal","reply":{"client_id":` + id1 + `,"sender_account":` + id2 +
			`},"body_b64":"` + original + `"}}`, []string{"original.reply"}},
		{"sync delete_conversation", `{"t":"sync","op":"delete_conversation","conversation_id":` + id1 + `,"through_seq":9}`, nil},
		{"sync mark_unread", `{"t":"sync","op":"mark_unread","conversation_id":` + id1 + `,"unread":true}`, nil},
		{"sync prefs", `{"t":"sync","op":"prefs","read_receipts":false}`, nil},
		{"typing", `{"t":"typing","on":true}`, nil},
		{"unknown kind", `{"t":"countdown","n":1}`, []string{"n"}},
	}
}

func decodeAny(t *testing.T, s string) any {
	d := json.NewDecoder(strings.NewReader(s))
	d.UseNumber()
	var v any
	if err := d.Decode(&v); err != nil {
		t.Fatal(s, err)
	}
	return v
}

// paths lists every member and array item, depth first, as dotted paths.
func paths(v any, prefix string, f func(path string, v any)) {
	switch v := v.(type) {
	case map[string]any:
		for k, m := range v {
			f(prefix+k, m)
			paths(m, prefix+k+".", f)
		}
	case []any:
		for i, m := range v {
			p := prefix + strconv.Itoa(i)
			f(p, m)
			paths(m, p+".", f)
		}
	}
}

// mutate returns base with op applied to the container of path's last part.
func mutate(t *testing.T, base, path string, op func(parent any, key string)) []byte {
	root := decodeAny(t, base)
	parts := strings.Split(path, ".")
	cur := root
	for _, p := range parts[:len(parts)-1] {
		switch c := cur.(type) {
		case map[string]any:
			cur = c[p]
		case []any:
			i, _ := strconv.Atoi(p)
			cur = c[i]
		}
	}
	op(cur, parts[len(parts)-1])
	b, err := json.Marshal(root)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func set(v any) func(any, string) {
	return func(parent any, key string) {
		switch c := parent.(type) {
		case map[string]any:
			c[key] = v
		case []any:
			i, _ := strconv.Atoi(key)
			c[i] = v
		}
	}
}

func isKey(path string) bool {
	parts := strings.Split(path, ".")
	_, err := strconv.Atoi(parts[len(parts)-1])
	return err != nil
}

func TestBodyBasesParse(t *testing.T) {
	for _, c := range bodyBases(t) {
		if _, err := ParseBody([]byte(c.body)); err != nil {
			t.Errorf("%s: %v", c.name, err)
		}
	}
}

// Gap 1: a null is never a member's value. Every member and item of every
// base is read, so null in any of them is malformed, as in the app (its
// readers take null as a wrong type; §9).
func TestBodyNullIsMalformed(t *testing.T) {
	for _, c := range bodyBases(t) {
		paths(decodeAny(t, c.body), "", func(p string, _ any) {
			if c.name == "unknown kind" && p != "t" {
				return // an unknown kind's members are not read
			}
			if _, err := ParseBody(mutate(t, c.body, p, set(nil))); err == nil {
				t.Errorf("%s: %s null parses", c.name, p)
			}
		})
	}
	// A null in a member the kind does not define is an unknown member.
	if _, err := ParseBody([]byte(`{"t":"text","text":"hi","remove":null,"file":null}`)); err != nil {
		t.Errorf("a null unknown member: %v", err)
	}
}

// Gap 2: member names match exactly. A name in another case is an unknown
// member: the body reads as if the member were absent, so a required one
// is malformed, and a case variant beside the real member changes nothing.
func TestBodyNamesAreExact(t *testing.T) {
	for _, c := range bodyBases(t) {
		optional := map[string]bool{}
		for _, p := range c.optional {
			optional[p] = true
		}
		want, _ := ParseBody([]byte(c.body))
		paths(decodeAny(t, c.body), "", func(p string, v any) {
			if !isKey(p) {
				return
			}
			parts := strings.Split(p, ".")
			last := parts[len(parts)-1]
			upper := mutate(t, c.body, p, func(parent any, key string) {
				m := parent.(map[string]any)
				m[strings.ToUpper(key)] = m[key]
				delete(m, key)
			})
			absent := mutate(t, c.body, p, func(parent any, key string) { delete(parent.(map[string]any), key) })
			gotU, errU := ParseBody(upper)
			gotA, errA := ParseBody(absent)
			if (errU == nil) != (errA == nil) || errU == nil && !reflect.DeepEqual(gotU, gotA) {
				t.Errorf("%s: %s in upper case reads unlike its absence", c.name, p)
			}
			if !optional[p] && errU == nil {
				t.Errorf("%s: %s as %s parses", c.name, p, strings.ToUpper(last))
			}
			// The exact member stands; a variant beside it is ignored.
			beside := mutate(t, c.body, p, func(parent any, key string) {
				parent.(map[string]any)[strings.ToUpper(key)] = "x"
			})
			if got, err := ParseBody(beside); err != nil || !reflect.DeepEqual(got, want) {
				t.Errorf("%s: %s beside %s changes the body (%v)", c.name, strings.ToUpper(last), p, err)
			}
		})
	}
}

// Gap 3: numbers are integers in 0 to 2^53 − 1, in any member, read or
// not (§9; the app refuses a body with any other number).
func TestBodyIntegerRange(t *testing.T) {
	for _, c := range bodyBases(t) {
		paths(decodeAny(t, c.body), "", func(p string, v any) {
			if _, isNumber := v.(json.Number); !isNumber {
				return
			}
			for _, big := range []string{"9007199254740992", "18446744073709551615", "18446744073709551616", "90071992547409910"} {
				if _, err := ParseBody(mutate(t, c.body, p, set(json.Number(big)))); err == nil {
					t.Errorf("%s: %s = %s parses", c.name, p, big)
				}
			}
			if p == "original.sender_ts" {
				return // must equal the client id's time
			}
			if _, err := ParseBody(mutate(t, c.body, p, set(json.Number("9007199254740991")))); err != nil {
				t.Errorf("%s: %s = 2^53 - 1: %v", c.name, p, err)
			}
		})
		for _, other := range []string{"9007199254740992", "-1", "-0", "1.0", "1e3"} {
			b := mutate(t, c.body, "zz", set(json.Number(other)))
			if _, err := ParseBody(b); err == nil {
				t.Errorf("%s: an unknown member %s parses", c.name, other)
			}
		}
		if _, err := ParseBody(mutate(t, c.body, "zz", set(json.Number("9007199254740991")))); err != nil {
			t.Errorf("%s: an unknown member 2^53 - 1: %v", c.name, err)
		}
	}
}

// The three cases of the review that asked for this parser, by name.
func TestBodyReviewCases(t *testing.T) {
	const ref = `{"id":"01a23e59-d788-77ed-85e7-19a7d552df44","key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8","sha256":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8","size":SIZE,"expires_at":1765000000000,"type":"application/pdf","name":"Plan.pdf"}`
	file := func(r, rest string) string { return `{"t":"file","file":` + r + rest + `}` }
	ok := strings.Replace(ref, "SIZE", "1234", 1)
	for name, body := range map[string]string{
		"caption null":     file(ok, `,"text":null`),
		"ID for id":        file(strings.Replace(ok, `"id"`, `"ID"`, 1), ""),
		"FILE for file":    strings.Replace(file(ok, ""), `"file":`, `"FILE":`, 1),
		"size 2^53":        file(strings.Replace(ref, "SIZE", "9007199254740992", 1), ""),
		"text null":        `{"t":"text","text":null}`,
		"t null":           `{"t":null}`,
		"T for t":          `{"T":"text","text":"hi"}`,
		"mention null":     `{"t":"text","text":"hi","mentions":[null]}`,
		"lone surrogate":   `{"t":"text","text":"\ud800"}`,
		"noncharacter":     `{"t":"text","text":"￾"}`,
		"duplicate member": `{"t":"text","text":"a","text":"b"}`,
		"leading zero":     `{"t":"text","text":"a","n":01}`,
	} {
		if _, err := ParseBody([]byte(body)); err == nil {
			t.Errorf("%s parses", name)
		}
	}
	// The exact t stands beside a case variant.
	b, err := ParseBody([]byte(`{"t":"text","T":"card","text":"hi","TEXT":null}`))
	if err != nil || b.T != "text" || *b.Text != "hi" {
		t.Errorf("t beside T: %+v %v", b, err)
	}
}

// The app's own body fixtures parse.
func TestBodyFixtures(t *testing.T) {
	files, _ := filepath.Glob(filepath.Join(fixtures, "body-*.json"))
	if len(files) == 0 {
		t.Fatal("no body fixtures")
	}
	for _, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := ParseBody(bytes.TrimSpace(raw)); err != nil {
			t.Errorf("%s: %v", filepath.Base(f), err)
		}
	}
}

// Text limits count scalars after the app's sanitizing: controls stripped,
// U+007F kept, NFC.
func TestBodySanitize(t *testing.T) {
	if got := Sanitize("é‎\x7f\n"); got != "é\x7f\n" {
		t.Errorf("Sanitize: %q", got)
	}
	// 4,000 scalars after NFC, 8,000 before.
	if _, err := ParseBody([]byte(`{"t":"text","text":"` + strings.Repeat("é", 4000) + `"}`)); err != nil {
		t.Errorf("4,000 composed scalars: %v", err)
	}
	if _, err := ParseBody([]byte(`{"t":"text","text":"‎"}`)); err == nil {
		t.Error("a text of only a bidi control parses")
	}
}

// Round 1 of this lane's review: the readers below the JSON match the app's.
func TestBodyAppParity(t *testing.T) {
	const (
		id  = `"01a23e59-d788-77ed-85e7-19a7d552df44"`
		k32 = `"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"`
	)
	fileWith := func(name string) string {
		return `{"t":"file","file":{"id":` + id + `,"key":` + k32 + `,"sha256":` + k32 +
			`,"size":1,"expires_at":1,"type":"text/plain","name":"` + name + `"}}`
	}
	zero := ID{}
	v4 := NewV4()
	at := time.UnixMilli(1765000000000)
	resend := func(client ID, ts uint64) string {
		return `{"t":"resend","original":{"client_id":"` + client.String() + `","sender_ts":` + strconv.FormatUint(ts, 10) +
			`,"membership_version":1,"class":"message","notify":"normal","body_b64":"eyJ0IjoidGV4dCJ9"}}`
	}
	wrongVariant := NewV7(at)
	wrongVariant[8] &= 0x3f
	for name, body := range map[string]string{
		"id with hyphens moved":      `{"t":"reaction","target":"--000000-0000-0000-0000-000000000000","target_author":` + id + `,"emoji":"x","remove":false}`,
		"uppercase id":               `{"t":"reaction","target":"01A23E59-D788-77ED-85E7-19A7D552DF44","target_author":` + id + `,"emoji":"x","remove":false}`,
		"id in a list":               `{"t":"receipt","state":"read","targets":["--000000-0000-0000-0000-000000000000"]}`,
		"key with a line break":      `{"t":"group_meta","commit":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGx\nwdHh8","name":"x"}`,
		"key padded":                 `{"t":"group_meta","commit":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=","name":"x"}`,
		"key not canonical":          `{"t":"group_meta","commit":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh9","name":"x"}`,
		"resend zero client id":      resend(zero, 0),
		"resend v4 client id":        resend(v4, V7Millis(v4)),
		"resend wrong variant":       resend(wrongVariant, V7Millis(wrongVariant)),
		"file name starts with ZWSP": fileWith(`​Plan.pdf`),
		"file name ends with NBSP":   fileWith(`Plan.pdf `),
		"card with no host":          `{"t":"card","url":"https:///a"}`,
		"card with only a port":      `{"t":"card","url":"https://:443/a"}`,
		"card with only user info":   `{"t":"card","url":"https://me@/a"}`,
		"card over http":             `{"t":"card","url":"http://example.com/a"}`,
	} {
		if _, err := ParseBody([]byte(body)); err == nil {
			t.Errorf("%s parses", name)
		}
	}
	for name, body := range map[string]string{
		"resend v7":                     resend(NewV7(at), uint64(at.UnixMilli())),
		"card with a stray %":           `{"t":"card","url":"https://example.com/%"}`,
		"card with a port":              `{"t":"card","url":"https://example.com:8443/a?b#c"}`,
		"card with an IPv6 host":        `{"t":"card","url":"https://[::1]/a"}`,
		"card with an empty IP literal": `{"t":"card","url":"https://[]/"}`,
		"card with user info":           `{"t":"card","url":"https://me:pw@example.com:443/a"}`,
		"card with an escaped host":     `{"t":"card","url":"https://ex%41mple.com/"}`,
		// Swift returns at the name, or the avatar, and never reads the rest.
		"name beside no_photo null":         `{"t":"group_meta","commit":` + k32 + `,"name":"x","no_photo":null}`,
		"no_photo beside want_photo null":   `{"t":"group_meta","commit":` + k32 + `,"no_photo":true,"want_photo":null}`,
		"want_photo beside photo_hash null": `{"t":"group_meta","commit":` + k32 + `,"want_photo":true,"photo_hash":null}`,
		"edit text beside card members":     `{"t":"edit","target":` + id + `,"mode":"text","text":"x","url":null}`,
		"file name with an inner ZWSP":      fileWith(`Plan​.pdf`),
	} {
		if _, err := ParseBody([]byte(body)); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	avatar := `{"id":` + id + `,"key":` + k32 + `,"sha256":` + k32 + `,"size":1,"type":"image/png","w":1,"h":1,"expires_at":1}`
	if _, err := ParseBody([]byte(`{"t":"profile","name":"Ana","avatar":` + avatar + `,"no_avatar":null}`)); err != nil {
		t.Errorf("avatar beside no_avatar null: %v", err)
	}
}

// NFC as Foundation computes it: no Stream-Safe U+034F after 30
// nonstarters, and the same result as x/text everywhere else.
func TestBodyNFC(t *testing.T) {
	for _, s := range []string{"é", "ệ", "각", "ୋ", "á́b", "Å", "Q3 report.pdf",
		"ȩ́", "̈́", "ḍ̇", "日本語", "👍🏽", "́x"} {
		if got, want := nfcFull(s), norm.NFC.String(s); got != want {
			t.Errorf("nfcFull(%+q) = %+q, want %+q", s, got, want)
		}
	}
	// c, 40 acutes, a cedilla: the cedilla sorts first, c composes with it
	// and then with one acute; 39 acutes stay. x/text alone would insert
	// U+034F and compose differently.
	got := Sanitize("c" + strings.Repeat("́", 40) + "̧")
	if want := "ḉ" + strings.Repeat("́", 39); got != want {
		t.Errorf("long run: %+q", got)
	}
	// "x" and 3,999 acutes is 4,000 scalars: a valid text.
	if _, err := ParseBody([]byte(`{"t":"text","text":"x` + strings.Repeat("́", 3999) + `"}`)); err != nil {
		t.Errorf("x and 3,999 acutes: %v", err)
	}
	if got := Sanitize("a͏́"); got != "a͏́" {
		t.Errorf("a user's U+034F: %+q", got)
	}
}
