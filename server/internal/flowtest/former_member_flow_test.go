package flowtest_test

import (
	"reflect"
	"testing"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// alter posts a commit on the group's head by the device and moves the chat
// to it.
func (c *chat) alter(by *person, d *device, op uint8, targets []ids.ID, list ...protocol.Member) {
	c.e.t.Helper()
	body, hash := c.e.signCommit(d, &protocol.Commit{Conversation: c.id, Kind: protocol.KindGroup, Op: op, PredVersion: c.version,
		PredHash: c.hash, ActorAccount: by.account, Targets: targets, Members: members(list...)})
	c.e.want(c.e.call("POST", "/v1/conversations/"+c.id.String()+"/commits", d.token, body), 200, "")
	c.version, c.hash = c.version+1, hash
}

// read is GET /v1/conversations/{id}.
func (c *chat) read(token string) map[string]any {
	c.e.t.Helper()
	return c.e.want(c.e.call("GET", "/v1/conversations/"+c.id.String(), token, nil), 200, "").Body
}

// asOf is the whole answer a former member gets.
func (c *chat) asOf(p *person, role string, version, seq float64) map[string]any {
	return map[string]any{"id": c.id.String(), "kind": "group", "membership_version": version, "last_seq": seq,
		"members":     []any{map[string]any{"account_id": p.account.String(), "role": role, "state": "request"}},
		"muted_until": nil, "generation": nil}
}

func (e *env) wantRead(what string, got, want map[string]any) {
	e.t.Helper()
	if !reflect.DeepEqual(got, want) {
		e.t.Fatalf("%s:\n got %v\nwant %v", what, got, want)
	}
}

// Wire §5 "Former members": an account taken out reads the group as of the
// commit that took it out, with its own entry only, and nothing later.
func TestFormerMemberReadsConversation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		friend bool
		leaves bool
		state  string
	}{
		{"removed, added by a friend", true, false, "accepted"},
		{"left, added by a friend", true, true, "accepted"},
		{"removed, added by someone else", false, false, "request"},
		{"left, added by someone else", false, true, "request"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := newDeviceEnv(t)
			e.gateOff()
			ana, _, atok := e.signUp("ana")
			ad := ana.first(atok)
			ben, _, btok := e.signUp("ben")
			bd := ben.first(btok)
			cat, _, ctok := e.signUp("cat")
			cat.first(ctok)
			dan, _, dtok := e.signUp("dan")
			dan.first(dtok)
			e.friends(ana, cat, dan)
			if tc.friend {
				e.friends(ana, ben)
			}
			g, r := e.group(ad, ana, cat)
			e.want(r, 200, "")
			path := "/v1/conversations/" + g.id.String()
			// Never a member yet: not even that it exists.
			e.want(e.call("GET", path, btok, nil), 404, "not_found")

			g.alter(ana, ad, protocol.OpAdd, []ids.ID{ben.account}, admin(ana.account), member(ben.account), member(cat.account)) // seq 2
			g.people = []*person{ana, ben, cat}
			if s := e.stateOf(btok, g.id); s != tc.state {
				t.Fatalf("while a member: %s, want %s", s, tc.state)
			}
			until := map[string]any{"until": nil}
			e.want(e.call("PUT", path+"/mute", btok, until), 204, "")
			g.say(ana, atok, protocol.NotifyNormal) // seq 3
			if ms := g.read(btok)["members"].([]any); len(ms) != 3 {
				t.Fatalf("a member's own read: %v", ms)
			}
			if tc.leaves {
				g.alter(ben, bd, protocol.OpLeave, []ids.ID{ben.account}, admin(ana.account), member(cat.account)) // seq 4
			} else {
				g.alter(ana, ad, protocol.OpRemove, []ids.ID{ben.account}, admin(ana.account), member(cat.account)) // seq 4
			}
			g.people = []*person{ana, cat}
			want := g.asOf(ben, "member", 3, 4)
			e.wantRead("right after", g.read(btok), want)

			// The group goes on: messages, a new member, new roles. The answer stays.
			g.say(ana, atok, protocol.NotifyNormal)
			g.alter(ana, ad, protocol.OpAdd, []ids.ID{dan.account}, admin(ana.account), member(cat.account), member(dan.account))
			g.alter(ana, ad, protocol.OpPromote, []ids.ID{cat.account}, admin(ana.account), admin(cat.account), member(dan.account))
			e.wantRead("after later changes", g.read(btok), want)
			r = e.want(e.call("GET", path+"/commits", btok, nil), 200, "")
			cs := r.Body["commits"].([]any)
			if r.Body["membership_version"] != want["membership_version"] || cs[len(cs)-1].(map[string]any)["seq"] != want["last_seq"] {
				t.Fatalf("the commits it reads end elsewhere: %v", r.Body)
			}

			// It is still out everywhere else, and present members read as before.
			if s := e.stateOf(btok, g.id); s != "" {
				t.Fatalf("listed as %s", s)
			}
			e.want(e.call("PUT", path+"/mute", btok, until), 404, "not_found")
			e.want(e.call("POST", path+"/accept", btok, nil), 404, "not_found")
			if now := g.read(ctok); now["membership_version"] != float64(5) || now["last_seq"] != float64(7) || len(now["members"].([]any)) != 3 {
				t.Fatalf("a present member's read: %v", now)
			}

			// Added again: a member's answer once more.
			g.alter(ana, ad, protocol.OpAdd, []ids.ID{ben.account}, admin(ana.account), member(ben.account), admin(cat.account), member(dan.account))
			if now := g.read(btok); now["membership_version"] != float64(6) || len(now["members"].([]any)) != 4 {
				t.Fatalf("added again: %v", now)
			}
		})
	}
}

// Wire §5 "Former members": the state says `request` whatever the account
// accepted, and stays when an account that added it is gone; the role is its
// last.
func TestFormerMemberStateAndRole(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	e.friends(ana, cat)

	// In it from its creation, by someone he has not accepted.
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	g.alter(ana, ad, protocol.OpPromote, []ids.ID{cat.account}, admin(ana.account), member(ben.account), admin(cat.account))
	g.alter(ana, ad, protocol.OpRemove, []ids.ID{ben.account}, admin(ana.account), admin(cat.account))
	want := g.asOf(ben, "member", 3, 3)
	e.wantRead("a request, removed", g.read(btok), want)

	// He accepts another group of Ana's, and with it Ana: nothing changes here.
	h, r := e.group(ad, ana, ben)
	e.want(r, 200, "")
	e.want(e.call("POST", "/v1/conversations/"+h.id.String()+"/accept", btok, nil), 204, "")
	e.wantRead("after accepting her elsewhere", g.read(btok), want)
	h.alter(ana, ad, protocol.OpRemove, []ids.ID{ben.account}, admin(ana.account))
	e.wantRead("accepted, removed", h.read(btok), h.asOf(ben, "member", 2, 2))

	// Added again and made an admin; he leaves.
	g.alter(cat, cd, protocol.OpAdd, []ids.ID{ben.account}, admin(ana.account), member(ben.account), admin(cat.account))
	g.alter(cat, cd, protocol.OpPromote, []ids.ID{ben.account}, admin(ana.account), admin(ben.account), admin(cat.account))
	g.alter(ben, bd, protocol.OpLeave, []ids.ID{ben.account}, admin(ana.account), admin(cat.account))
	want = g.asOf(ben, "admin", 6, 6)
	e.wantRead("an admin who left", g.read(btok), want)

	// His own group, left.
	own, r := e.group(bd, ben, cat)
	e.want(r, 200, "")
	own.alter(ben, bd, protocol.OpLeave, []ids.ID{ben.account}, admin(cat.account))
	e.wantRead("his own group", own.read(btok), own.asOf(ben, "admin", 2, 2))

	// Ana's account goes: the answer does not tell.
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	e.wantRead("after she deleted her account", g.read(btok), want)
	e.wantRead("and in her own group", h.read(btok), h.asOf(ben, "member", 2, 2))
}
