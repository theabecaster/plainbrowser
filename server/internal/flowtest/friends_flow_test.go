package flowtest_test

import (
	"testing"

	"plainbrowser.com/server/internal/protocol"
)

// friendIDs reads GET /v1/friends for a token: the account ids, and each one's handle.
func (e *env) friendIDs(token string) map[string]string {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/friends", token, nil), 200, "")
	out := map[string]string{}
	for _, f := range r.Body["friends"].([]any) {
		m := f.(map[string]any)
		h, _ := m["handle"].(string)
		out[m["account_id"].(string)] = h
	}
	return out
}

// TestFriends: the account's friends are account data (wire §8 "Friends"): a DM whose two
// members accepted each other, whatever either phone did with the chat. A request not answered,
// a deleted request, a group and a deleted account are not.
func TestFriends(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dd := dan.first(dtok)
	eve, _, etok := e.signUp("eve")
	eve.first(etok)

	// Ana and Ben wrote to each other: friends both ways.
	ab := e.dmChat(ana, ad, ben)
	ab.say(ana, atok, protocol.NotifyNormal)
	ab.say(ben, btok, protocol.NotifyNormal)
	// Ana asked Cat, who has not answered: no friend either way.
	ac := e.dmChat(ana, ad, cat)
	ac.say(ana, atok, protocol.NotifyNormal)
	// Dan asked Eve, who deleted the request.
	de := e.dmChat(dan, dd, eve)
	de.say(dan, dtok, protocol.NotifyNormal)
	e.want(e.call("DELETE", "/v1/conversations/"+de.id.String()+"/request", etok, map[string]any{"generation": 1}), 204, "")
	// A group of Ana, Ben and Dan: a group makes nobody a friend.
	e.friends(ana, dan)
	_, r := e.group(ad, ana, ben, dan)
	e.want(r, 200, "")

	if got := e.friendIDs(atok); len(got) != 1 || got[ben.account.String()] != "ben" {
		t.Fatalf("ana's friends: %v", got)
	}
	if got := e.friendIDs(btok); len(got) != 1 || got[ana.account.String()] != "ana" {
		t.Fatalf("ben's friends: %v", got)
	}
	for name, tok := range map[string]string{"cat": ctok, "dan": dtok, "eve": etok} {
		if got := e.friendIDs(tok); len(got) != 0 {
			t.Fatalf("%s's friends: %v", name, got)
		}
	}
	// Cat answers: now friends.
	ac.say(cat, ctok, protocol.NotifyNormal)
	if got := e.friendIDs(ctok); len(got) != 1 || got[ana.account.String()] != "ana" {
		t.Fatalf("cat's friends after the reply: %v", got)
	}
	if got := e.friendIDs(atok); len(got) != 2 {
		t.Fatalf("ana's friends after Cat's reply: %v", got)
	}
	// A block leaves the friendship (the app's own block list hides the person).
	e.want(e.call("PUT", "/v1/blocks/"+ana.account.String(), btok, nil), 204, "")
	if got := e.friendIDs(btok); got[ana.account.String()] != "ana" {
		t.Fatalf("ben's friends after his block: %v", got)
	}
	// A deleted account is nobody's friend.
	e.exec(`UPDATE account_identity SET deleted_at = now() WHERE account_id = $1`, cat.account)
	if got := e.friendIDs(atok); len(got) != 1 || got[ben.account.String()] != "ben" {
		t.Fatalf("ana's friends after Cat's account went: %v", got)
	}
	// An unbound session has none to read.
	_, _, unbound := e.signUp("fay")
	e.want(e.call("GET", "/v1/friends", unbound, nil), 403, "device_required")
}
