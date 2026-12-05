package httpx

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestCheckJSON(t *testing.T) {
	good := []string{
		`{}`, `[]`, `{"a":1}`, `{"a":{"a":1},"b":[{"a":1},{"a":2}]}`, `"x"`, `0`,
		`9007199254740991`, `{"a":null,"b":true,"c":"\ud83d\ude00"}`, ` {"a" : [1, 2] } `,
		`{"a":"\\u"}`, `{"":1}`,
	}
	for _, s := range good {
		if err := CheckJSON([]byte(s)); err != nil {
			t.Errorf("refused %s", s)
		}
	}
	bad := []string{
		``, ` `, `{`, `{"a":1,"a":2}`, `{"a":{"b":1,"b":1}}`, `[{"a":1,"a":1}]`,
		`{"a":1}{"b":2}`, `{"a":1} x`, `1 2`, `-1`, `1.5`, `1e3`, `1.0`, `9007199254740992`,
		`99999999999999999999`, `{"a":"\ud800"}`, `{"a":"\udc00\ud800"}`, `{"a":"\ud800x"}`,
		"{\"a\":\"\xff\"}", `{"a":01}`, `{a:1}`, `{"a":1,}`, `[1,]`, `nul`, `{"a"}`, `["a":1]`,
		strings.Repeat("[", 33) + strings.Repeat("]", 33),
	}
	for _, s := range bad {
		if err := CheckJSON([]byte(s)); err == nil {
			t.Errorf("accepted %q", s)
		}
	}
	if err := CheckJSON([]byte(strings.Repeat("[", 32) + strings.Repeat("]", 32))); err != nil {
		t.Error("refused depth 32")
	}
}

func TestCheckJSONFraction(t *testing.T) {
	if err := CheckJSON([]byte(`{"relevance-score":0.5,"n":1}`), "relevance-score"); err != nil {
		t.Error("refused an allowed fraction")
	}
	if err := CheckJSON([]byte(`{"relevance-score":0.5,"n":1.5}`), "relevance-score"); err == nil {
		t.Error("accepted a fraction in another member")
	}
	if err := CheckJSON([]byte(`[0.5]`), "relevance-score"); err == nil {
		t.Error("accepted a fraction outside an object")
	}
}

func TestDecodeJSONIgnoresUnknownMembers(t *testing.T) {
	var v struct {
		A int `json:"a"`
	}
	if err := DecodeJSON([]byte(`{"a":3,"zzz":[1,2]}`), &v); err != nil || v.A != 3 {
		t.Fatalf("%v %+v", err, v)
	}
	if err := DecodeJSON([]byte(`{"a":"x"}`), &v); err != ErrMalformed {
		t.Fatalf("type mismatch: %v", err)
	}
	if err := DecodeJSON([]byte(`{"a":1,"a":1}`), &v); err != ErrMalformed {
		t.Fatalf("duplicate: %v", err)
	}
}

// FuzzCheckJSON: whatever CheckJSON accepts, encoding/json accepts too, and
// decoding it into a generic value never yields a duplicate-free
// disagreement (re-encoding round-trips through CheckJSON).
func FuzzCheckJSON(f *testing.F) {
	for _, s := range []string{`{"a":1}`, `[1,2,{"b":"\ud83d\ude00"}]`, `{"a":1,"a":2}`, `"\ud800"`, `1e9`, `{"a":[{}]}`} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		if CheckJSON(data) != nil {
			return
		}
		if !json.Valid(data) {
			t.Fatalf("accepted invalid JSON %q", data)
		}
		var v any
		if err := json.Unmarshal(data, &v); err != nil {
			t.Fatalf("accepted undecodable JSON %q: %v", data, err)
		}
		out, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("re-encode: %v", err)
		}
		if err := CheckJSON(out); err != nil {
			t.Fatalf("re-encoded value refused: %q -> %q", data, out)
		}
	})
}
