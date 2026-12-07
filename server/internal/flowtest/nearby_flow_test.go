package flowtest_test

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"sort"
	"strings"
	"testing"
	"time"
)

// nearbyToken is what one phone broadcasts: 16 random bytes. The server
// sees only SHA-256 of it (the client's domain prefix is not the server's
// business, so the test hashes the raw bytes).
func nearbyID() string {
	var t [16]byte
	_, _ = rand.Read(t[:])
	h := sha256.Sum256(t[:])
	return base64.RawURLEncoding.EncodeToString(h[:])
}

func (e *env) nearbyPublish(token, id string) resp {
	e.t.Helper()
	return e.call("PUT", "/v1/nearby", token, map[string]any{"id": id, "card": "c2VhbGVk"})
}

func (e *env) nearbyResolve(token string, ids ...string) resp {
	e.t.Helper()
	return e.call("POST", "/v1/nearby/resolve", token, map[string]any{"ids": ids})
}

// nearbyHandles is the handles a resolve answered, in its order.
func nearbyHandles(r resp) []string {
	var out []string
	people, _ := r.Body["people"].([]any)
	for _, p := range people {
		m, _ := p.(map[string]any)
		h, _ := m["handle"].(string)
		out = append(out, h)
	}
	sort.Strings(out)
	return out
}

func sameHandles(got []string, want ...string) bool {
	return strings.Join(got, ",") == strings.Join(want, ",")
}

// TestNearby: mutual presence, blocks, rotation, expiry, ids that can't be
// taken, and the shape of the answer (wire §8A).
func TestNearby(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)

	anaID, benID, catID := nearbyID(), nearbyID(), nearbyID()

	// Not on the view: no answers at all, whoever is around.
	e.want(e.nearbyPublish(btok, benID), 200, "")
	e.want(e.nearbyResolve(atok, benID), 403, "not_allowed")

	// Both on the view: Ana finds Ben, with his account and the card as sent.
	r := e.want(e.nearbyPublish(atok, anaID), 200, "")
	if got := int64(r.Body["expires_at"].(float64)); got != e.clock.Now().Add(10*time.Minute).UnixMilli() {
		t.Fatalf("expires_at %d", got)
	}
	r = e.want(e.nearbyResolve(atok, benID, nearbyID(), anaID), 200, "")
	if !sameHandles(nearbyHandles(r), "ben") {
		t.Fatalf("Ana found %v, want ben only (an unknown id and her own are left out)", nearbyHandles(r))
	}
	p := r.Body["people"].([]any)[0].(map[string]any)
	if p["account_id"] != ben.account.String() || p["card"] != "c2VhbGVk" || p["id"] != benID {
		t.Fatalf("answer %v", p)
	}

	// An id someone else holds can't be taken, live or ended.
	e.want(e.nearbyPublish(ctok, benID), 409, "exists")
	e.want(e.nearbyPublish(ctok, catID), 200, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benID, catID), 200, "")); !sameHandles(got, "ben", "cat") {
		t.Fatalf("Ana found %v, want Ben and Cat", got)
	}

	// A block either way hides both from each other.
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, cat.account, ana.account, e.clock.Now())
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, catID), 200, "")); len(got) != 0 {
		t.Fatalf("Ana sees %v though Cat blocked her", got)
	}
	if got := nearbyHandles(e.want(e.nearbyResolve(ctok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("Cat sees %v though she blocked Ana", got)
	}

	// Rotation: Ben's new token works and the old one stops at once.
	benNew := nearbyID()
	e.want(e.nearbyPublish(btok, benNew), 200, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benID, benNew), 200, "")); !sameHandles(got, "ben") {
		t.Fatalf("after rotation %v", got)
	}
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benID), 200, "")); len(got) != 0 {
		t.Fatalf("the old token still resolves: %v", got)
	}
	// The old id stays Ben's: nobody else may publish it.
	e.want(e.nearbyPublish(ctok, benID), 409, "exists")

	// Someone else's end changes nothing; Ben's own end of an old id leaves
	// his live one alone.
	e.want(e.call("DELETE", "/v1/nearby/"+benNew, atok, nil), 204, "")
	e.want(e.call("DELETE", "/v1/nearby/"+benID, btok, nil), 204, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benNew), 200, "")); !sameHandles(got, "ben") {
		t.Fatalf("an end of another id ended Ben's: %v", got)
	}
	e.want(e.call("DELETE", "/v1/nearby/c2hvcnQ", btok, nil), 400, "malformed")
	// Ben closes the view: he is gone for Ana, and he can't ask either.
	e.want(e.call("DELETE", "/v1/nearby/"+benNew, btok, nil), 204, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benNew), 200, "")); len(got) != 0 {
		t.Fatalf("Ben closed the view but resolves: %v", got)
	}
	e.want(e.nearbyResolve(btok, anaID), 403, "not_allowed")
	e.want(e.nearbyPublish(ctok, benNew), 409, "exists")

	// Ten minutes on, Ana's token is dead: she is not on the view any more.
	benLast := nearbyID()
	e.want(e.nearbyPublish(btok, benLast), 200, "")
	e.clock.Advance(10*time.Minute + time.Second)
	e.want(e.nearbyResolve(atok, benLast), 403, "not_allowed")
	anaNew := nearbyID()
	e.want(e.nearbyPublish(atok, anaNew), 200, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(atok, benLast), 200, "")); len(got) != 0 {
		t.Fatalf("an expired token resolves: %v", got)
	}

	// The sweep keeps an ended or expired row for an hour, then removes it.
	before := e.count(`SELECT count(*) FROM nearby_presence`)
	e.run("expire_nearby")
	if e.count(`SELECT count(*) FROM nearby_presence`) != before {
		t.Fatal("the sweep removed rows still inside the hour")
	}
	e.clock.Advance(2 * time.Hour)
	e.run("expire_nearby")
	if n := e.count(`SELECT count(*) FROM nearby_presence`); n != 0 {
		t.Fatalf("%d rows left after the sweep", n)
	}
}

// TestNearbyRefusals: malformed bodies and the per-account limits.
func TestNearbyRefusals(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)

	e.want(e.call("PUT", "/v1/nearby", atok, map[string]any{"id": "c2hvcnQ", "card": "c2VhbGVk"}), 400, "malformed")
	e.want(e.call("PUT", "/v1/nearby", atok, map[string]any{"id": nearbyID(), "card": ""}), 400, "malformed")
	big := base64.RawURLEncoding.EncodeToString(make([]byte, 513))
	e.want(e.call("PUT", "/v1/nearby", atok, map[string]any{"id": nearbyID(), "card": big}), 400, "malformed")
	e.want(e.nearbyPublish(atok, nearbyID()), 200, "")
	var many []string
	for range 17 {
		many = append(many, nearbyID())
	}
	e.want(e.nearbyResolve(atok, many...), 400, "malformed")
	e.want(e.nearbyResolve(atok), 400, "malformed")
	e.want(e.nearbyResolve(atok, "bm90LWFuLWlk"), 400, "malformed")

	// No session: nothing.
	e.want(e.nearbyResolve("", nearbyID()), 401, "session_invalid")

	// 60 publishes an hour (one was above).
	for range 59 {
		e.want(e.nearbyPublish(atok, nearbyID()), 200, "")
	}
	e.want(e.nearbyPublish(atok, nearbyID()), 429, "rate_limited")

	// 600 ids resolved an hour: 37 full asks of 16 is 592, the next 16 is over.
	e.clock.Advance(time.Hour)
	e.want(e.nearbyPublish(atok, nearbyID()), 200, "")
	for range 37 {
		e.want(e.nearbyResolve(atok, many[:16]...), 200, "")
	}
	e.want(e.nearbyResolve(atok, many[:16]...), 429, "rate_limited")
	e.want(e.nearbyResolve(atok, many[:8]...), 200, "")
}

// TestNearbyAccountDeleted: Delete Account ends the account's tokens and
// clears their account and card; the id stays reserved until the sweep.
func TestNearbyAccountDeleted(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, pk, atok := e.signUp("ana")
	ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	anaID, benID := nearbyID(), nearbyID()
	e.want(e.nearbyPublish(atok, anaID), 200, "")
	e.want(e.nearbyPublish(btok, benID), 200, "")
	if got := nearbyHandles(e.want(e.nearbyResolve(btok, anaID), 200, "")); !sameHandles(got, "ana") {
		t.Fatalf("before: %v", got)
	}
	e.passkeyReauth(pk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE account_id = $1`, ana.account); n != 0 {
		t.Fatalf("%d rows still name the deleted account", n)
	}
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE ended AND card = '\x00'::bytea`); n != 1 {
		t.Fatalf("%d anonymized rows, want 1", n)
	}
	if got := nearbyHandles(e.want(e.nearbyResolve(btok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("after: %v", got)
	}
	e.want(e.nearbyPublish(btok, anaID), 409, "exists")
}
