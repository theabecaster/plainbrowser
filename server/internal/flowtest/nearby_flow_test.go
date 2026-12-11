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

// homeLAN is a phone's hash of its subnet: 16 bytes, base64url.
const homeLAN, otherLAN = "aG9tZS1zdWJuZXQtMTIzNA", "b3RoZXItc3VibmV0LTk4Nw"

func (e *env) nearbyAround(addr, token, id string) resp {
	e.t.Helper()
	return e.nearbyAroundLAN(addr, homeLAN, token, id)
}

func (e *env) nearbyAroundLAN(addr, lan, token, id string) resp {
	e.t.Helper()
	return e.callFrom(addr, "POST", "/v1/nearby/around", token, map[string]any{"id": id, "lan": lan})
}

// TestNearbyAround: phones on the view behind one network address find each
// other without hearing a token (wire §8A "around"); another network, a
// block, a closed view, a stale ask or someone else's id never match, and the
// server keeps a keyed hash of the network, never the address.
func TestNearbyAround(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	const home, cafe = "203.0.113.7", "198.51.100.20"
	anaID, benID, catID, danID := nearbyID(), nearbyID(), nearbyID(), nearbyID()

	// Not on the view: refused, and nothing is kept.
	e.want(e.nearbyAround(home, atok, anaID), 403, "not_allowed")
	for _, p := range []struct{ tok, id string }{{atok, anaID}, {btok, benID}, {ctok, catID}, {dtok, danID}} {
		e.want(e.nearbyPublish(p.tok, p.id), 200, "")
	}
	// Someone else's id is not the caller's to ask with.
	e.want(e.nearbyAround(home, atok, benID), 403, "not_allowed")

	// Ana asks first: nobody else has asked from home yet.
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("Ana found %v before anyone else asked", got)
	}
	// Ben at home finds Ana; Cat at the café finds nobody; IPv6 in one /64 is one network.
	r := e.want(e.nearbyAround(home, btok, benID), 200, "")
	if !sameHandles(nearbyHandles(r), "ana") {
		t.Fatalf("Ben found %v, want ana", nearbyHandles(r))
	}
	p := r.Body["people"].([]any)[0].(map[string]any)
	if p["account_id"] != ana.account.String() || p["card"] != "c2VhbGVk" || p["id"] != anaID {
		t.Fatalf("answer %v", p)
	}
	if got := nearbyHandles(e.want(e.nearbyAround(cafe, ctok, catID), 200, "")); len(got) != 0 {
		t.Fatalf("Cat at the café found %v", got)
	}
	e.want(e.nearbyAround("2001:db8:1:2::10", dtok, danID), 200, "")
	e.want(e.nearbyAround("2001:db8:1:2:abcd::99", ctok, catID), 200, "")
	if got := nearbyHandles(e.want(e.nearbyAround("2001:db8:1:2::10", dtok, danID), 200, "")); !sameHandles(got, "cat") {
		t.Fatalf("Dan found %v in his /64, want cat", got)
	}
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); !sameHandles(got, "ben") {
		t.Fatalf("Ana found %v, want ben", got)
	}
	// Only a keyed hash is kept: no row holds the address.
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE network IS NOT NULL AND position('\xcb007107'::bytea in network) > 0`); n != 0 {
		t.Fatal("a row holds the raw address")
	}

	// Stale: Ben stops asking; after AroundFresh Ana no longer sees him.
	e.clock.Advance(16 * time.Second)
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("Ana still sees %v after Ben stopped asking", got)
	}
	e.want(e.nearbyAround(home, btok, benID), 200, "")

	// A block either way hides both.
	e.exec(`INSERT INTO blocks (blocker, blocked, at) VALUES ($1, $2, $3)`, ben.account, ana.account, e.clock.Now())
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("Ana sees %v though Ben blocked her", got)
	}
	e.exec(`DELETE FROM blocks`)
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); !sameHandles(got, "ben") {
		t.Fatalf("after the unblock %v", got)
	}

	// Ben closes the view: gone for Ana at once, and his row forgets the network.
	e.want(e.call("DELETE", "/v1/nearby/"+benID, btok, nil), 204, "")
	if got := nearbyHandles(e.want(e.nearbyAround(home, atok, anaID), 200, "")); len(got) != 0 {
		t.Fatalf("Ben closed the view but Ana sees %v", got)
	}
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE id = decode($1, 'base64') AND network IS NOT NULL`, b64std(benID)); n != 0 {
		t.Fatal("an ended row keeps its network")
	}
	// A rotation ends the old row's network too.
	anaNew := nearbyID()
	e.want(e.nearbyPublish(atok, anaNew), 200, "")
	e.want(e.nearbyAround(home, atok, anaID), 403, "not_allowed")
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE account_id = $1 AND ended AND network IS NOT NULL`, ana.account); n != 0 {
		t.Fatal("a rotated-out row keeps its network")
	}

	// Expired rows forget their network at the sweep.
	e.want(e.nearbyAround(cafe, atok, anaNew), 200, "")
	e.clock.Advance(11 * time.Minute)
	e.run("expire_nearby")
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE network IS NOT NULL`); n != 0 {
		t.Fatalf("%d expired rows keep a network", n)
	}

	// One public address is not one network: another home behind the same
	// carrier address (CGNAT) has another subnet, and never matches.
	cgnat := "100.64.9.9"
	r1, r2 := nearbyID(), nearbyID()
	e.want(e.nearbyPublish(btok, r1), 200, "")
	e.want(e.nearbyPublish(ctok, r2), 200, "")
	e.want(e.nearbyAroundLAN(cgnat, homeLAN, btok, r1), 200, "")
	if got := nearbyHandles(e.want(e.nearbyAroundLAN(cgnat, otherLAN, ctok, r2), 200, "")); len(got) != 0 {
		t.Fatalf("Cat in another home behind the same carrier address found %v", got)
	}
	if got := nearbyHandles(e.want(e.nearbyAroundLAN(cgnat, homeLAN, ctok, r2), 200, "")); !sameHandles(got, "ben") {
		t.Fatalf("same address and subnet: %v, want ben", got)
	}

	// Malformed, and the limit: 900 asks an hour.
	e.want(e.call("POST", "/v1/nearby/around", atok, map[string]any{"id": "c2hvcnQ", "lan": homeLAN}), 400, "malformed")
	e.want(e.call("POST", "/v1/nearby/around", atok, map[string]any{"id": anaNew}), 400, "malformed")
	e.want(e.call("POST", "/v1/nearby/around", "", map[string]any{"id": anaNew, "lan": homeLAN}), 401, "session_invalid")
	e.clock.Advance(time.Hour)
	last := nearbyID()
	e.want(e.nearbyPublish(atok, last), 200, "")
	for range 900 {
		e.want(e.nearbyAround(home, atok, last), 200, "")
	}
	e.want(e.nearbyAround(home, atok, last), 429, "rate_limited")
}

// b64std turns a base64url id into standard base64, for decode() in SQL.
func b64std(s string) string {
	raw, _ := base64.RawURLEncoding.DecodeString(s)
	return base64.StdEncoding.EncodeToString(raw)
}

// TestNearbyNetworkForgottenByAnyWriter: a row the old build ends during
// the deploy overlap (an UPDATE that knows nothing of the network columns)
// forgets its network too.
func TestNearbyNetworkForgottenByAnyWriter(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	id := nearbyID()
	e.want(e.nearbyPublish(atok, id), 200, "")
	e.want(e.nearbyAround("203.0.113.7", atok, id), 200, "")
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE network IS NOT NULL`); n != 1 {
		t.Fatalf("%d rows with a network, want 1", n)
	}
	// The old build's end, rotation and anonymization statements, as they were.
	e.exec(`UPDATE nearby_presence SET ended = true WHERE account_id = $1 AND NOT ended`, ana.account)
	if n := e.count(`SELECT count(*) FROM nearby_presence WHERE network IS NOT NULL OR network_at IS NOT NULL`); n != 0 {
		t.Fatal("an old build's end left the network")
	}
}
