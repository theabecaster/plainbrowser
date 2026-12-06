package flowtest_test

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

// profileBlob is an opaque blob of n bytes as the app seals it: version 1
// first, the rest filled with fill.
func profileBlob(n int, fill byte) []byte {
	out := bytes.Repeat([]byte{fill}, n)
	out[0] = 1
	return out
}

// Wire §4A: one sealed blob per account, ordered by revision.
func TestAccountProfile(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	tok, _ := e.appleSignIn(subA)

	// No session: refused. An unbound, pending account may read and write its own.
	e.want(e.call("GET", "/v1/account/profile", "", nil), 401, "session_invalid")
	r := e.want(e.call("GET", "/v1/account/profile", tok, nil), 200, "")
	if r.Body["revision"] != float64(0) || r.Body["blob"] != nil || r.Body["updated_at"] != nil {
		t.Fatalf("none stored: %v", r.Body)
	}
	if r.Header.Get("Cache-Control") != "no-store" {
		t.Error("the answer may be cached")
	}
	one := profileBlob(1024, 0xA1)
	r = e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 0, "blob": b(one)}), 200, "")
	if r.Body["revision"] != float64(1) {
		t.Fatalf("first write: %v", r.Body)
	}
	r = e.want(e.call("GET", "/v1/account/profile", tok, nil), 200, "")
	if r.Body["revision"] != float64(1) || r.str("blob") != b(one) || r.Body["updated_at"] == nil {
		t.Fatalf("read back: %v", r.Body)
	}

	// A repeat of the write that made revision 1 answers it again; another blob on the old
	// base is a conflict naming the current revision.
	e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 0, "blob": b(one)}), 200, "")
	two := profileBlob(2048, 0xB2)
	r = e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 0, "blob": b(two)}), 409, "revision_conflict")
	if r.Body["revision"] != float64(1) {
		t.Fatalf("conflict detail: %v", r.Body)
	}
	e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 5, "blob": b(two)}), 409, "revision_conflict")
	r = e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 1, "blob": b(two)}), 200, "")
	if r.Body["revision"] != float64(2) {
		t.Fatalf("second write: %v", r.Body)
	}

	// Malformed: no base, no blob, a negative or fractional base, padding, a blob too short, too
	// long or of another version.
	for name, body := range map[string]any{
		"no base":   map[string]any{"blob": b(two)},
		"no blob":   map[string]any{"base": 2},
		"negative":  map[string]any{"base": -1, "blob": b(two)},
		"fraction":  map[string]any{"base": 1.5, "blob": b(two)},
		"padding":   map[string]any{"base": 2, "blob": b(two) + "="},
		"short":     map[string]any{"base": 2, "blob": b(profileBlob(44, 1))},
		"long":      map[string]any{"base": 2, "blob": b(profileBlob(163841, 1))},
		"version 2": map[string]any{"base": 2, "blob": b(append([]byte{2}, profileBlob(100, 1)[1:]...))},
		"string":    map[string]any{"base": "2", "blob": b(two)},
	} {
		if got := e.call("PUT", "/v1/account/profile", tok, body); got.Status != 400 || got.code() != "bad_request" {
			t.Errorf("%s: %d %q", name, got.Status, got.code())
		}
	}
	// The largest blob fits; a body over 256 KiB is too large.
	e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 2, "blob": b(profileBlob(163840, 0xC3))}), 200, "")
	e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 3, "blob": b(two), "pad": strings.Repeat("x", 256<<10)}), 413, "too_large")

	// Another account sees none of it; a bound session of the same account reads it.
	other, _ := e.appleSignIn(subB)
	r = e.want(e.call("GET", "/v1/account/profile", other, nil), 200, "")
	if r.Body["revision"] != float64(0) {
		t.Fatalf("another account's profile: %v", r.Body)
	}
	e.setHandle(tok, "ana")
	e.bind(tok)
	if r = e.want(e.call("GET", "/v1/account/profile", tok, nil), 200, ""); r.Body["revision"] != float64(3) {
		t.Fatalf("bound read: %v", r.Body)
	}

	// A banned account reaches neither.
	e.exec(`UPDATE accounts SET banned_at = now(), ban_rule = 1 WHERE id = $1`, e.accountID(other))
	e.want(e.call("GET", "/v1/account/profile", other, nil), 403, "account_banned")
	e.want(e.call("PUT", "/v1/account/profile", other, map[string]any{"base": 0, "blob": b(one)}), 403, "account_banned")

	// Deleted with the account (auth §8 step 3).
	acct := e.accountID(tok)
	e.appleReauth(subA, tok)
	e.want(e.call("POST", "/v1/account/delete", tok, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM account_profiles WHERE account_id = $1`, acct); n != 0 {
		t.Fatalf("the profile outlived its account: %d rows", n)
	}
}

// Auth §11: 30 writes and 120 reads an hour per account.
func TestAccountProfileLimits(t *testing.T) {
	e := newEnv(t)
	e.gateOff()
	e.limitsOn()
	tok, _ := e.appleSignIn(subA)
	blob := b(profileBlob(64, 7))
	for i := 0; i < 30; i++ {
		e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": i, "blob": blob}), 200, "")
		blob = b(profileBlob(64+i+1, 7))
	}
	r := e.want(e.call("PUT", "/v1/account/profile", tok, map[string]any{"base": 30, "blob": blob}), 429, "rate_limited")
	if r.Body["retry_after_s"] == nil {
		t.Fatalf("no retry_after_s: %v", r.Body)
	}
	for i := 0; i < 120; i++ {
		e.want(e.call("GET", "/v1/account/profile", tok, nil), 200, "")
	}
	e.want(e.call("GET", "/v1/account/profile", tok, nil), 429, "rate_limited")
}

// Wire §4A: a profile write tells the account's other devices with a `profile` event (review
// round 2, N9), never the writer's own stream; a repeated write tells no one.
func TestAccountProfileEvent(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, tok := e.signUp("ana")
	a1 := ana.first(tok)
	a2, r := ana.enroll(pk)
	e.want(r, 200, "")
	s1 := e.open(a1.token, 0, false)
	s1.want("meta")
	s1.want("row") // a2's device_list
	s2 := e.open(a2.token, 0, false)
	s2.want("meta")

	one := profileBlob(256, 0xA1)
	if r := e.want(e.call("PUT", "/v1/account/profile", a1.token, map[string]any{"base": 0, "blob": b(one)}), 200, ""); r.Body["revision"] != float64(1) {
		t.Fatalf("first: %v", r.Body)
	}
	if ev := s2.want("profile"); ev.json(t)["revision"] != float64(1) {
		t.Fatalf("event: %v", ev.json(t))
	}
	s1.quiet(300 * time.Millisecond)
	// The same write again (a lost answer): the revision it made, and no second event.
	e.want(e.call("PUT", "/v1/account/profile", a1.token, map[string]any{"base": 0, "blob": b(one)}), 200, "")
	s2.quiet(300 * time.Millisecond)
	// The other phone renames: the first hears it.
	e.want(e.call("PUT", "/v1/account/profile", a2.token, map[string]any{"base": 1, "blob": b(profileBlob(256, 0xA2))}), 200, "")
	if ev := s1.want("profile"); ev.json(t)["revision"] != float64(2) {
		t.Fatalf("event to the first: %v", ev.json(t))
	}
	s2.quiet(300 * time.Millisecond)
	// A conflict tells no one.
	e.want(e.call("PUT", "/v1/account/profile", a1.token, map[string]any{"base": 1, "blob": b(profileBlob(256, 0xA3))}), 409, "revision_conflict")
	s2.quiet(300 * time.Millisecond)
}
