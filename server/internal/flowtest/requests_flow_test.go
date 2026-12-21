package flowtest_test

import (
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// friends records that each account accepted the other (wire §8), so a
// test about something else is not about requests.
func (e *env) friends(people ...*person) {
	e.t.Helper()
	for _, a := range people {
		for _, c := range people {
			if a != c {
				e.exec(`INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, a.account, c.account, e.clock.Now())
			}
		}
	}
}

// chat is a conversation as a test sees it.
type chat struct {
	e       *env
	id      ids.ID
	version uint64
	hash    [32]byte
	people  []*person
	tokens  map[*person]string // one token per person, to read device lists
}

// send posts a bundle from the person's device (its token) to every
// member's live devices and returns the answer.
func (c *chat) send(from *person, token string, class, notify uint8, edit ...func(*draft)) resp {
	c.e.t.Helper()
	var to []target
	for _, p := range c.people {
		to = append(to, c.e.targets(token, p.account)...)
	}
	d := c.e.newDraft(from.account, c.id, c.version, c.hash, class, notify, to)
	for _, f := range edit {
		f(d)
	}
	return c.e.call("POST", "/v1/bundles", token, d.wire())
}

// say sends a message and returns its seq.
func (c *chat) say(from *person, token string, notify uint8) int64 {
	c.e.t.Helper()
	r := c.e.want(c.send(from, token, protocol.ClassMessage, notify), 200, "")
	return int64(r.Body["seq"].(float64))
}

func (e *env) dmChat(a *person, ad *device, b *person) *chat {
	id, hash := e.dm(a, ad, b)
	return &chat{e: e, id: id, version: 1, hash: hash, people: []*person{a, b}}
}

// group creates a group by its first person's device.
func (e *env) group(ad *device, people ...*person) (*chat, resp) {
	e.t.Helper()
	conv := ids.NewV4()
	list := []protocol.Member{admin(people[0].account)}
	for _, p := range people[1:] {
		list = append(list, member(p.account))
	}
	body, hash := e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpCreate,
		ActorAccount: people[0].account, Members: members(list...)})
	r := e.call("POST", "/v1/conversations/"+conv.String()+"/commits", ad.token, body)
	return &chat{e: e, id: conv, version: 1, hash: hash, people: people}, r
}

// kinds lists the kinds of the queue rows after a number.
func (e *env) kinds(token string, after int) []string {
	e.t.Helper()
	var out []string
	for _, r := range rowsOf(e.queue(token, after)) {
		out = append(out, r["kind"].(string))
	}
	return out
}

func (e *env) lastRow(token string) map[string]any {
	e.t.Helper()
	rows := rowsOf(e.queue(token, 0))
	if len(rows) == 0 {
		e.t.Fatal("empty queue")
	}
	return rows[len(rows)-1]
}

// stateOf reads the caller's own state in GET /v1/conversations.
func (e *env) stateOf(token string, conv ids.ID) string {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/conversations", token, nil), 200, "")
	for _, raw := range r.Body["conversations"].([]any) {
		c := raw.(map[string]any)
		if c["id"] == conv.String() {
			return c["state"].(string)
		}
	}
	return ""
}

func (e *env) unread(token string) (badge float64, byConv map[string]map[string]any) {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/unread", token, nil), 200, "")
	byConv = map[string]map[string]any{}
	for _, raw := range r.Body["conversations"].([]any) {
		c := raw.(map[string]any)
		byConv[c["id"].(string)] = c
	}
	return r.Body["badge"].(float64), byConv
}

// Wire §10: typing is relayed neither to nor from a member whose
// conversation is still a request; after the accept it is, both ways.
func TestTypingInRequests(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatalf("before the accept: %s", s)
	}
	path := "/v1/conversations/" + c.id.String()
	typing := func(tok string, to ids.ID) {
		t.Helper()
		e.clock.Advance(4 * time.Second)
		e.want(e.call("POST", path+"/typing", tok, map[string]any{"membership_version": c.version,
			"envelopes": []any{map[string]any{"device_id": to, "prekey_id": b(make([]byte, 16)), "class": "ephemeral",
				"enc": b(make([]byte, 32)), "ct": b(make([]byte, 528))}}}), 202, "")
	}
	as := e.open(atok, int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, ad.id)), true)
	as.want("meta")
	bs := e.open(btok, int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, bd.id)), true)
	bs.want("meta")
	typing(atok, bd.id)
	bs.quiet(150 * time.Millisecond)
	typing(btok, ad.id)
	as.quiet(150 * time.Millisecond)

	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	as.want("row") // request_accepted
	typing(atok, bd.id)
	bs.want("typing")
	typing(btok, ad.id)
	as.want("typing")
}

// Wire §8: the DM request lifecycle: one pending message, accept, reply
// accepts, delete by generation, a new generation with a fresh allowance.
func TestDMRequests(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	c := e.dmChat(ana, ad, ben)
	path := "/v1/conversations/" + c.id.String()
	// The DM is a request for Ben from its creation, generation 1 (add-friends-redesign §3.2:
	// a phone that reads it before the first message lists it as one).
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatalf("before any message: %s", s)
	}
	r = e.want(e.call("GET", path, btok, nil), 200, "")
	if r.Body["generation"] != float64(1) {
		t.Fatalf("generation %v", r.Body["generation"])
	}

	// Ana's first message is the request's one message.
	first := c.say(ana, atok, protocol.NotifyNormal)
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatalf("after the first message: %s", s)
	}
	if s := e.stateOf(atok, c.id); s != "accepted" {
		t.Fatalf("the sender's own state: %s", s)
	}
	// Both of Ben's devices: the commit, then the envelope.
	for _, tok := range []string{btok, b2.token} {
		rows := rowsOf(e.queue(tok, 0))
		n := len(rows)
		cm, env := rows[n-2], rows[n-1]
		if cm["kind"] != "commit" || cm["conversation_id"] != c.id.String() || env["kind"] != "envelope" || env["seq"] != float64(first) {
			t.Fatalf("%v\n%v", cm, env)
		}
	}
	// A request never counts.
	if badge, _ := e.unread(btok); badge != 0 {
		t.Fatalf("a request counted: badge %v", badge)
	}
	// One pending message: a second is refused and writes nothing.
	seqBefore := e.count(`SELECT last_seq FROM conversations WHERE id = $1`, c.id)
	e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal), 403, "request_pending")
	if e.count(`SELECT last_seq FROM conversations WHERE id = $1`, c.id) != seqBefore {
		t.Fatal("a refused bundle took a seq")
	}
	// Control and self bundles are not limited by the request.
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone), 200, "")

	// Delete with a stale generation changes nothing; group-only shapes.
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 2}), 204, "")
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatalf("a stale generation deleted the request: %s", s)
	}
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{}), 400, "malformed")
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 0}), 400, "malformed")
	// The current generation: deleted; envelope rows void, structural stay.
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 1}), 204, "")
	if s := e.stateOf(btok, c.id); s != "deleted" {
		t.Fatalf("after delete: %s", s)
	}
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'envelope'`, ben.account); n != 0 {
		t.Fatalf("%d envelope rows left", n)
	}
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'void'`, ben.account); n != 4 {
		t.Fatalf("%d void rows, want 4", n)
	}
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'commit'`, ben.account); n != 2 {
		t.Fatalf("%d commit rows left, want 2", n)
	}
	// The other device learns; the deleting one does not get its own row.
	if last := e.lastRow(b2.token); last["kind"] != "conversation_state" || last["state"] != "deleted" || last["generation"] != float64(1) {
		t.Fatalf("%v", last)
	}
	if last := e.lastRow(btok); last["kind"] == "conversation_state" && last["state"] == "deleted" {
		t.Fatal("the deleting device got its own state row")
	}
	// A delayed retry with the old generation deletes nothing later on.
	// A later message is a new request, generation 2, with a new allowance.
	c.say(ana, atok, protocol.NotifyNormal)
	r = e.want(e.call("GET", path, btok, nil), 200, "")
	if e.stateOf(btok, c.id) != "request" || r.Body["generation"] != float64(2) {
		t.Fatalf("new request: %v", r.Body)
	}
	e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal), 403, "request_pending")
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 1}), 204, "")
	if s := e.stateOf(btok, c.id); s != "request" {
		t.Fatalf("an old generation deleted the new request: %s", s)
	}

	// Accept: 204, the sender's devices get request_accepted, Ben's other
	// device the state; safe to repeat.
	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("after accept: %s", s)
	}
	if last := e.lastRow(atok); last["kind"] != "request_accepted" || last["account_id"] != ben.account.String() || last["conversation_id"] != c.id.String() {
		t.Fatalf("%v", last)
	}
	if last := e.lastRow(b2.token); last["kind"] != "conversation_state" || last["state"] != "accepted" {
		t.Fatalf("%v", last)
	}
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1 AND q.kind = 'request_accepted'`, ana.account); n != 1 {
		t.Fatalf("%d request_accepted rows", n)
	}
	// Accepted: messages flow and count.
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ana, atok, protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 2 {
		t.Fatalf("badge %v", badge)
	}
	// A request cannot be deleted once accepted.
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 2}), 204, "")
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("an accepted conversation was deleted: %s", s)
	}
	// Non-members: the conversation does not exist.
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.want(e.call("POST", path+"/accept", ctok, nil), 404, "not_found")
	e.want(e.call("DELETE", path+"/request", ctok, map[string]any{"generation": 1}), 404, "not_found")
	e.want(e.call("POST", "/v1/conversations/x/accept", btok, nil), 404, "not_found")
}

// Review M17: a DM request its recipient deleted three times is not started
// again. The sender's next message is answered as usual, reaches none of the
// recipient's devices and starts no request; the recipient writing first
// opens the conversation again both ways.
func TestDeletedRequestsStopRestarting(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	path := "/v1/conversations/" + c.id.String()
	// Ana's envelopes on Ben's devices.
	envelopes := func() int {
		return e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id)
			WHERE d.account_id = $1 AND q.kind = 'envelope' AND q.sender_account = $2`, ben.account, ana.account)
	}
	for g := 1; g <= 3; g++ {
		c.say(ana, atok, protocol.NotifyNormal)
		r := e.want(e.call("GET", path, btok, nil), 200, "")
		if e.stateOf(btok, c.id) != "request" || r.Body["generation"] != float64(g) {
			t.Fatalf("request %d: %v", g, r.Body)
		}
		e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": g}), 204, "")
	}
	// The fourth: Ana is answered as before; Ben gets nothing and no request.
	c.say(ana, atok, protocol.NotifyNormal)
	if s := e.stateOf(btok, c.id); s != "deleted" {
		t.Fatalf("a fourth request started: %s", s)
	}
	if n := envelopes(); n != 0 {
		t.Fatalf("%d envelope rows reached Ben", n)
	}
	if r := e.want(e.call("GET", path, btok, nil), 200, ""); r.Body["generation"] != float64(3) {
		t.Fatalf("generation moved: %v", r.Body["generation"])
	}
	c.say(ana, atok, protocol.NotifyNormal)
	// Control bundles (edits, reactions, unknown kinds) stop too.
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone), 200, "")
	if n := envelopes(); n != 0 {
		t.Fatalf("%d envelope rows reached Ben", n)
	}
	// Ben writes first: the conversation is his again, and Ana's messages arrive.
	c.say(ben, btok, protocol.NotifyNormal)
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("after Ben wrote: %s", s)
	}
	c.say(ana, atok, protocol.NotifyNormal)
	if n := envelopes(); n != 1 {
		t.Fatalf("%d envelope rows after Ben wrote, want 1", n)
	}
}

// Review round 2 (M17's group leftover): an account that deleted three of
// someone's group requests is not added by them again ("Couldn't add
// @ben."), whatever the group; one it accepted still is.
func TestDeletedGroupRequestsStop(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	// Older accounts: 10 group creations a day, not 3.
	e.clock.Advance(8 * 24 * time.Hour)
	e.bindAlive(atok)
	e.bindAlive(btok)
	for i := 0; i < 3; i++ {
		g, r := e.group(ad, ana, ben)
		e.want(r, 200, "")
		if s := e.stateOf(btok, g.id); s != "request" {
			t.Fatalf("group %d: %s", i, s)
		}
		leave, _ := e.signCommit(bd, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpLeave,
			PredVersion: 1, PredHash: g.hash, ActorAccount: ben.account, Targets: []ids.ID{ben.account},
			Members: members(admin(ana.account))})
		e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", btok, leave), 200, "")
	}
	_, r := e.group(ad, ana, ben)
	e.want(r, 403, "not_allowed")
	// Another account's requests are not held back.
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	_, r = e.group(cd, cat, ben)
	e.want(r, 200, "")
	// A request from an account deleted since is left without counting it
	// (Codex round: nothing links to the deleted account).
	dan, dpk, dtok := e.signUp("dan")
	dd := dan.first(dtok)
	gd, r := e.group(dd, dan, ben)
	e.want(r, 200, "")
	e.passkeyReauth(dpk, dtok)
	e.want(e.call("POST", "/v1/account/delete", dtok, map[string]any{}), 200, "")
	leave, _ := e.signCommit(bd, &protocol.Commit{Conversation: gd.id, Kind: protocol.KindGroup, Op: protocol.OpLeave,
		PredVersion: 1, PredHash: gd.hash, ActorAccount: ben.account, Targets: []ids.ID{ben.account},
		Members: members(admin(dan.account))})
	e.want(e.call("POST", "/v1/conversations/"+gd.id.String()+"/commits", btok, leave), 200, "")
	if n := e.count(`SELECT count(*) FROM group_declines WHERE requester = $1`, dan.account); n != 0 {
		t.Fatalf("%d rows name a deleted account", n)
	}
	// Once Ben accepts Ana (he writes to her first), she can add him again.
	c := e.dmChat(ben, bd, ana)
	c.say(ben, btok, protocol.NotifyNormal)
	_, r = e.group(ad, ana, ben)
	e.want(r, 200, "")
}

// Wire §8: a reply accepts, with the request_accepted row.
func TestReplyAccepts(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ben, btok, protocol.NotifyNormal) // Ben replies
	if s := e.stateOf(btok, c.id); s != "accepted" {
		t.Fatalf("after the reply: %s", s)
	}
	rows := rowsOf(e.queue(atok, 0))
	n := len(rows)
	if rows[n-2]["kind"] != "request_accepted" || rows[n-1]["kind"] != "envelope" {
		t.Fatalf("%v %v", rows[n-2]["kind"], rows[n-1]["kind"])
	}
	// Ana accepted Ben by creating the DM, so his message is no request.
	if s := e.stateOf(atok, c.id); s != "accepted" {
		t.Fatalf("ana: %s", s)
	}
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ana, atok, protocol.NotifyNormal)
}

// Wire §8: group requests: a member added by someone it has not accepted
// is a request; at most 5; accept ends it; blocks refuse an add.
func TestGroupRequests(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	var groups []*chat
	var makers []*person
	var makerTokens []string
	var makerDevs []*device
	for i := 0; i < 6; i++ {
		p, _, tok := e.signUp("maker" + itoa(int64(i)))
		d := p.first(tok)
		makerDevs = append(makerDevs, d)
		g, r := e.group(d, p, ben)
		if i < 5 {
			e.want(r, 200, "")
			if s := e.stateOf(btok, g.id); s != "request" {
				t.Fatalf("group %d: %s", i, s)
			}
		} else {
			// The sixth request is refused: "Couldn't add @ben."
			e.want(r, 403, "not_allowed")
			if n := e.count(`SELECT count(*) FROM conversations WHERE id = $1`, g.id); n != 0 {
				t.Fatal("a refused create left a conversation")
			}
		}
		groups, makers, makerTokens = append(groups, g), append(makers, p), append(makerTokens, tok)
	}
	// The member list shows the state; the member is in the chain.
	r := e.want(e.call("GET", "/v1/conversations/"+groups[0].id.String(), makerTokens[0], nil), 200, "")
	for _, raw := range r.Body["members"].([]any) {
		m := raw.(map[string]any)
		want := "accepted"
		if m["account_id"] == ben.account.String() {
			want = "request"
		}
		if m["state"] != want {
			t.Fatalf("%v", m)
		}
	}
	// Rows queue without counting.
	groups[0].say(makers[0], makerTokens[0], protocol.NotifyPing)
	if badge, _ := e.unread(btok); badge != 0 {
		t.Fatalf("a group request counted: %v", badge)
	}
	// Accept ends one: the sixth maker can now add Ben, and a maker Ben
	// accepted adds him to another group as accepted at once.
	e.want(e.call("POST", "/v1/conversations/"+groups[0].id.String()+"/accept", btok, nil), 204, "")
	if s := e.stateOf(btok, groups[0].id); s != "accepted" {
		t.Fatal(s)
	}
	groups[0].say(makers[0], makerTokens[0], protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("after accept: badge %v", badge)
	}
	g, r := e.group(makerDevs[0], makers[0], ben)
	e.want(r, 200, "")
	if s := e.stateOf(btok, g.id); s != "accepted" {
		t.Fatalf("a group from an accepted account: %s", s)
	}
	// A group request is deleted with a leave commit; the slot frees.
	leave, _ := e.signCommit(bd, &protocol.Commit{Conversation: groups[1].id, Kind: protocol.KindGroup, Op: protocol.OpLeave,
		PredVersion: 1, PredHash: groups[1].hash, ActorAccount: ben.account, Targets: []ids.ID{ben.account},
		Members: members(admin(makers[1].account))})
	e.want(e.call("POST", "/v1/conversations/"+groups[1].id.String()+"/commits", btok, leave), 200, "")
	if n := e.count(`SELECT count(*) FROM conversation_members WHERE account_id = $1 AND state = 'request'`, ben.account); n != 3 {
		t.Fatalf("%d requests", n)
	}
	// Blocks: an add that names an account that blocked the actor, or that
	// the actor blocked, is refused either way.
	e.want(e.call("PUT", "/v1/blocks/"+makers[5].account.String(), btok, nil), 204, "")
	_, r = e.group(makerDevs[5], makers[5], ben)
	e.want(r, 403, "not_allowed")
	_, r = e.group(bd, ben, makers[5])
	e.want(r, 403, "not_allowed")
	e.want(e.call("DELETE", "/v1/blocks/"+makers[5].account.String(), btok, nil), 204, "")
	_, r = e.group(makerDevs[5], makers[5], ben)
	e.want(r, 200, "")
}

// Wire §8: a block stops content both ways, voids what is queued, is
// mirrored to the blocker's other devices, and the blocked side's sends
// succeed.
func TestBlocks(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	bd := ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	c := e.dmChat(ana, ad, ben)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	c.say(ana, atok, protocol.NotifyNormal)
	g.say(ana, atok, protocol.NotifyNormal)
	g.say(cat, ctok, protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 3 {
		t.Fatalf("badge %v", badge)
	}
	blocks := "/v1/blocks/" + ana.account.String()
	e.want(e.call("PUT", blocks, btok, nil), 204, "")
	e.want(e.call("PUT", blocks, btok, nil), 204, "") // safe to repeat
	r = e.want(e.call("GET", "/v1/blocks", btok, nil), 200, "")
	if list := r.Body["accounts"].([]any); len(list) != 1 || list[0] != ana.account.String() || r.Body["restores"] != float64(0) {
		t.Fatalf("%v", r.Body)
	}
	// The list says how many restores the database had (operations 7.5): the app puts its own
	// blocks back only when that moved since it last read the list.
	e.exec(`INSERT INTO restores (restore_id, at, tick_before, k) VALUES ($1, now(), now(), 2)`, ids.NewV4())
	if r := e.want(e.call("GET", "/v1/blocks", btok, nil), 200, ""); r.Body["restores"] != float64(2) {
		t.Fatalf("restores: %v", r.Body)
	}
	if r := e.want(e.call("GET", "/v1/blocks", atok, nil), 200, ""); len(r.Body["accounts"].([]any)) != 0 {
		t.Fatal("the blocked side sees a block")
	}
	// Ana's queued envelopes to Ben are void in both of his queues; Cat's
	// stay; commits stay. Ben's counting rows for Ana are gone.
	for _, tok := range []string{btok, b2.token} {
		var envs, voids, commits int
		for _, row := range rowsOf(e.queue(tok, 0)) {
			switch row["kind"] {
			case "envelope":
				envs++
				if row["sender_account"] != cat.account.String() {
					t.Fatalf("an envelope from the blocked account stayed: %v", row)
				}
			case "void":
				voids++
				if len(row) != 3 { // kind, q, at
					t.Fatalf("a void row carries members: %v", row)
				}
			case "commit":
				commits++
			}
		}
		if envs != 1 || voids != 2 || commits != 2 {
			t.Fatalf("%d envelopes, %d voids, %d commits", envs, voids, commits)
		}
	}
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("badge after the block: %v", badge)
	}
	// Mirrored to Ben's other device only.
	if last := e.lastRow(b2.token); last["kind"] != "block" || last["account_id"] != ana.account.String() || last["blocked"] != true {
		t.Fatalf("%v", last)
	}
	if last := e.lastRow(btok); last["kind"] == "block" {
		t.Fatal("the blocking device got its own block row")
	}
	// The blocked side is not told: its sends succeed, nothing reaches Ben.
	before := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1`, ben.account)
	c.say(ana, atok, protocol.NotifyPing)
	g.say(ana, atok, protocol.NotifyNormal)
	after := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1`, ben.account)
	if after != before {
		t.Fatalf("%d rows reached the blocker", after-before)
	}
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("a blocked sender counted: %v", badge)
	}
	// Cat still got Ana's group message; and the block works the other
	// way: Ben's content does not reach Ana, but reaches Cat.
	if last := e.lastRow(ctok); last["kind"] != "envelope" || last["sender_account"] != ana.account.String() {
		t.Fatalf("%v", last)
	}
	anaBefore := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1`, ana.account)
	g.say(ben, btok, protocol.NotifyNormal)
	if n := e.count(`SELECT count(*) FROM queue_rows q JOIN devices d USING (device_id) WHERE d.account_id = $1`, ana.account); n != anaBefore {
		t.Fatal("the blocker's content reached the blocked account")
	}
	if last := e.lastRow(ctok); last["sender_account"] != ben.account.String() {
		t.Fatalf("%v", last)
	}
	// Structural rows still flow: a commit reaches both.
	promote, h2 := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpPromote, PredVersion: 1,
		PredHash: g.hash, ActorAccount: ana.account, Targets: []ids.ID{ben.account},
		Members: members(admin(ana.account), admin(ben.account), member(cat.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, promote), 200, "")
	g.version, g.hash = 2, h2
	if last := e.lastRow(btok); last["kind"] != "commit" {
		t.Fatalf("a commit did not reach the blocker: %v", last)
	}
	// Typing between blocked accounts is dropped at fan-out.
	bs := e.open(btok, int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, bd.id)), true)
	bs.want("meta")
	typing := func(tok string) {
		t.Helper()
		e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/typing", tok, map[string]any{"membership_version": 2,
			"envelopes": []any{map[string]any{"device_id": bd.id, "prekey_id": b(make([]byte, 16)), "class": "ephemeral",
				"enc": b(make([]byte, 32)), "ct": b(make([]byte, 528))}}}), 202, "")
	}
	typing(atok)
	bs.quiet(150 * time.Millisecond)
	typing(ctok)
	bs.want("typing")

	// Unblock: mirrored, and content flows again.
	e.want(e.call("DELETE", blocks, btok, nil), 204, "")
	e.want(e.call("DELETE", blocks, btok, nil), 204, "")
	if last := e.lastRow(b2.token); last["kind"] != "block" || last["blocked"] != false {
		t.Fatalf("%v", last)
	}
	c.say(ana, atok, protocol.NotifyNormal)
	if last := e.lastRow(btok); last["kind"] != "envelope" || last["sender_account"] != ana.account.String() {
		t.Fatalf("%v", last)
	}
	// Refusals.
	e.want(e.call("PUT", "/v1/blocks/"+ben.account.String(), btok, nil), 400, "malformed")
	e.want(e.call("PUT", "/v1/blocks/"+ids.NewV4().String(), btok, nil), 404, "not_found")
	e.want(e.call("PUT", "/v1/blocks/x", btok, nil), 404, "not_found")
	_, _, utok := e.signUp("dan")
	e.want(e.call("GET", "/v1/blocks", utok, nil), 403, "device_required")
}

// Wire §7 and the notifications spec's precedence table: what counts, read
// positions, mute, retract.
func TestUnreadReadAndMute(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	ben.first(btok)
	b2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	c := e.dmChat(ana, ad, ben)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	dm, grp := c.id.String(), g.id.String()

	// 12 messages; reading 10 of 12 counts 2 (partial read).
	var seqs []int64
	for i := 0; i < 12; i++ {
		seqs = append(seqs, c.say(ana, atok, protocol.NotifyNormal))
	}
	badge, by := e.unread(btok)
	if badge != 12 || by[dm]["unread"] != float64(12) || by[dm]["pings"] != float64(0) || by[dm]["read_seq"] != float64(0) ||
		by[dm]["last_seq"] != float64(seqs[11]) || len(by[dm]) != 5 {
		t.Fatalf("%v %v", badge, by)
	}
	// Sending does not move the read position, and own messages never count.
	if badge, _ := e.unread(atok); badge != 0 {
		t.Fatalf("the sender's badge: %v", badge)
	}
	bs2 := e.open(b2.token, int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, b2.id)), true)
	bs2.want("meta")
	read := func(tok string, conv string, seq int64) resp {
		return e.call("POST", "/v1/conversations/"+conv+"/read", tok, map[string]any{"seq": seq})
	}
	r = e.want(read(btok, dm, seqs[9]), 200, "")
	if r.Body["seq"] != float64(seqs[9]) {
		t.Fatalf("%v", r.Body)
	}
	if badge, by := e.unread(btok); badge != 2 || by[dm]["read_seq"] != float64(seqs[9]) {
		t.Fatalf("after reading 10 of 12: %v %v", badge, by)
	}
	// The account's other stream gets the read event; the reader's does not.
	if ev := bs2.want("read"); ev.Data != `{"conversation_id":"`+dm+`","seq":`+itoa(seqs[9])+`}` {
		t.Fatalf("%+v", ev)
	}
	// A stale read (8 after 10) is ignored: the answer is account_read.
	r = e.want(read(b2.token, dm, seqs[7]), 200, "")
	if r.Body["seq"] != float64(seqs[9]) {
		t.Fatalf("a stale read moved account_read: %v", r.Body)
	}
	bs2.quiet(100 * time.Millisecond)
	if badge, _ := e.unread(btok); badge != 2 {
		t.Fatalf("after a stale read: %v", badge)
	}
	// Per device the maximum is kept apart.
	if n := e.count(`SELECT seq FROM device_reads WHERE device_id = $1`, b2.id); int64(n) != seqs[7] {
		t.Fatalf("device read %d", n)
	}
	// Above last_seq: bad_seq. Shapes.
	e.want(read(btok, dm, seqs[11]+1), 400, "bad_seq")
	e.want(e.call("POST", "/v1/conversations/"+dm+"/read", btok, map[string]any{}), 400, "malformed")
	e.want(e.call("POST", "/v1/conversations/"+dm+"/read", btok, map[string]any{"seq": -1}), 400, "malformed")
	e.want(read(ctok, dm, 1), 404, "not_found")
	e.want(read(btok, dm, seqs[11]), 200, "")
	if badge, by := e.unread(btok); badge != 0 || len(by) != 0 {
		t.Fatalf("all read: %v %v", badge, by)
	}
	// With nothing unread the account's read position still comes, in reads,
	// for a device that was away while another read.
	reads := e.want(e.call("GET", "/v1/unread", btok, nil), 200, "").Body["reads"].([]any)
	found := false
	for _, raw := range reads {
		r := raw.(map[string]any)
		if r["id"] == dm {
			found = r["seq"] == float64(seqs[11])
		}
	}
	if !found {
		t.Fatalf("reads lack the DM's position: %v", reads)
	}
	// Someone with no read here has no entry.
	if reads := e.want(e.call("GET", "/v1/unread", ctok, nil), 200, "").Body["reads"].([]any); len(reads) != 0 {
		t.Fatalf("an outsider's reads: %v", reads)
	}

	// Notify values (wire §13): ping counts as a ping; quiet and none do
	// not count; control never counts.
	c.say(ana, atok, protocol.NotifyPing)
	c.say(ana, atok, protocol.NotifyQuiet)
	c.say(ana, atok, protocol.NotifyNone)
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone), 200, "")
	if badge, by := e.unread(btok); badge != 1 || by[dm]["pings"] != float64(1) {
		t.Fatalf("%v %v", badge, by)
	}
	// Retract: the unsend deletes that seq's counting row for everyone;
	// a retract of a seq with no rows changes nothing.
	target := c.say(ana, atok, protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 2 {
		t.Fatal(badge)
	}
	unsend := func() resp {
		u := uint64(target)
		return c.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &u })
	}
	e.want(unsend(), 200, "")
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("after the unsend: %v", badge)
	}
	e.want(unsend(), 200, "")
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("after a second unsend: %v", badge)
	}

	// Mute. DM muted: nothing counts, not even a ping. Group muted: only a
	// ping counts.
	mute := func(tok, conv string, body any) resp {
		return e.call("PUT", "/v1/conversations/"+conv+"/mute", tok, body)
	}
	until := e.clock.Now().Add(time.Hour).UnixMilli()
	e.want(mute(btok, dm, map[string]any{"until": until}), 204, "")
	if last := e.lastRow(b2.token); last["kind"] != "conversation_state" || last["muted_until"] != float64(until) || last["state"] != "accepted" {
		t.Fatalf("%v", last)
	}
	e.want(mute(btok, grp, map[string]any{"until": nil}), 204, "") // always
	r = e.want(e.call("GET", "/v1/conversations/"+grp, btok, nil), 200, "")
	if r.Body["muted_until"] != float64(9007199254740991) {
		t.Fatalf("always: %v", r.Body["muted_until"])
	}
	c.say(ana, atok, protocol.NotifyPing)
	c.say(ana, atok, protocol.NotifyNormal)
	g.say(ana, atok, protocol.NotifyNormal)
	g.say(cat, ctok, protocol.NotifyQuiet)
	if badge, _ := e.unread(btok); badge != 1 {
		t.Fatalf("muted conversations counted: %v", badge)
	}
	g.say(cat, ctok, protocol.NotifyPing)
	badge, by = e.unread(btok)
	if badge != 2 || by[grp]["unread"] != float64(1) || by[grp]["pings"] != float64(1) {
		t.Fatalf("a ping in a muted group: %v %v", badge, by)
	}
	// Cat is not muted: Ana's and nobody else's counted for her.
	if badge, _ := e.unread(ctok); badge != 1 {
		t.Fatalf("cat: %v", badge)
	}
	// Mute ends at its time; the next message is evaluated unmuted. A later
	// mute or unmute does not change rows already written.
	e.clock.Advance(time.Hour)
	c.say(ana, atok, protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 3 {
		t.Fatalf("after the mute ended: %v", badge)
	}
	e.want(e.call("DELETE", "/v1/conversations/"+grp+"/mute", btok, nil), 204, "")
	if last := e.lastRow(b2.token); last["kind"] != "conversation_state" || last["muted_until"] != nil {
		t.Fatalf("%v", last)
	}
	if badge, _ := e.unread(btok); badge != 3 {
		t.Fatalf("unmute changed the count: %v", badge)
	}
	g.say(ana, atok, protocol.NotifyNormal)
	if badge, _ := e.unread(btok); badge != 4 {
		t.Fatal(badge)
	}
	// Shapes.
	e.want(mute(btok, dm, map[string]any{}), 400, "malformed")
	e.want(mute(btok, dm, map[string]any{"until": 0}), 400, "malformed")
	e.want(mute(btok, dm, map[string]any{"until": "x"}), 400, "malformed")
	e.want(mute(ctok, dm, map[string]any{"until": nil}), 404, "not_found")
	// Visible: a 15-second signal per device.
	e.want(e.call("POST", "/v1/conversations/"+dm+"/visible", btok, nil), 204, "")
	e.want(e.call("POST", "/v1/conversations/"+dm+"/visible", btok, nil), 204, "")
	e.want(e.call("POST", "/v1/conversations/"+dm+"/visible", ctok, nil), 404, "not_found")
	if n := e.count(`SELECT count(*) FROM visible WHERE account_id = $1 AND expires_at = $2`, ben.account, e.clock.Now().Add(15*time.Second)); n != 1 {
		t.Fatalf("%d visible rows", n)
	}
	e.clock.Advance(16 * time.Second)
	e.run("expire_push")
	if n := e.count(`SELECT count(*) FROM visible`); n != 0 {
		t.Fatal("visible not expired")
	}
	// Counting rows go after 30 days.
	e.clock.Advance(31 * 24 * time.Hour)
	e.run("expire_keys")
	if n := e.count(`SELECT count(*) FROM unread_items`); n != 0 {
		t.Fatalf("%d counting rows after 30 days", n)
	}
}

// Moderation 4.1: new requests a day (20 for an account under 7 days old),
// groups created (3) and members added (30); a refusal writes nothing.
func TestRequestAndGroupLimits(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	var people []*person
	for i := 0; i < 21; i++ {
		p, _, tok := e.signUp("person" + itoa(int64(i)))
		p.first(tok)
		people = append(people, p)
	}
	// 20 new DMs with people who have not accepted Ana (each a request from its creation,
	// add-friends-redesign §3.2); the 21st waits for tomorrow and writes nothing.
	for i, p := range people[:20] {
		c := e.dmChat(ana, ad, p)
		if i%10 == 9 {
			e.clock.Advance(time.Minute) // 30 message bundles a minute
		}
		e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal), 200, "")
	}
	last := people[20]
	conv := protocol.DMConversationID(ana.account, last.account)
	body, _ := e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: ana.account, Members: members(admin(ana.account), admin(last.account))})
	r := e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", ad.token, body), 429, "rate_limited")
	if r.Body["retry_after_s"] == nil || r.Header.Get("Retry-After") == "" {
		t.Fatalf("%v", r.Body)
	}
	if e.count(`SELECT count(*) FROM conversations WHERE id = $1`, conv) != 0 {
		t.Fatal("a refused request wrote something")
	}
	// An account older than 7 days gets 50.
	e.exec(`UPDATE accounts SET created_at = $2 WHERE id = $1`, ana.account, e.clock.Now().Add(-8*24*time.Hour))
	c := e.dmChat(ana, ad, last)
	e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal), 200, "")

	// Groups created: 3 a day for a new account. Friends, so no request.
	bob, _, btok := e.signUp("bob")
	bd := bob.first(btok)
	e.friends(append([]*person{bob}, people...)...)
	for i := 0; i < 3; i++ {
		_, r := e.group(bd, bob, people[i])
		e.want(r, 200, "")
	}
	g, r := e.group(bd, bob, people[3])
	e.want(r, 429, "rate_limited")
	if n := e.count(`SELECT count(*) FROM conversations WHERE id = $1`, g.id); n != 0 {
		t.Fatal("a refused create left a conversation")
	}
	// Members added: 30 a day for a new account, 100 for an older one
	// (Ana); the count is the number of accounts the commit adds.
	e.exec(`INSERT INTO rate_counters (account_id, kind, window_start, n) VALUES ($1, 'group_add', $2, 99)`,
		ana.account, e.clock.Now().Truncate(24*time.Hour))
	_, r = e.group(ad, ana, people[0], people[1])
	e.want(r, 429, "rate_limited")
	_, r = e.group(ad, ana, people[0])
	e.want(r, 200, "")
	// A group add of someone who has not accepted the actor is a new
	// request too: Ana is at 21 of 50.
	if n := e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'new_request'`, ana.account); n != 22 {
		t.Fatalf("%d new requests counted, want 22", n)
	}
}

// App Review audit A11 (guideline 1.2): while a DM is a request, its sender
// has one message bundle and at most two control bundles (the profile that
// goes with the message, and one more): an edit, a profile or a group_meta
// is something the person asked sees. A later one is request_pending, as a
// second message is. A retract always goes. The accept ends the gate.
func TestRequestControlGate(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, apk, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	seq := c.say(ana, atok, protocol.NotifyNormal)
	e.want(c.send(ana, atok, protocol.ClassMessage, protocol.NotifyNormal), 403, "request_pending")
	control := func() resp { return c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone) }
	e.want(control(), 200, "")
	e.want(control(), 200, "")
	e.want(control(), 403, "request_pending")
	e.want(control(), 403, "request_pending")
	// The refusals counted nothing.
	if n := e.count(`SELECT n FROM request_controls WHERE conversation_id = $1 AND sender = $2`, c.id, ana.account); n != 2 {
		t.Fatalf("%d control bundles counted", n)
	}
	// retract_seq on a bundle that does not say retract is no unsend (review r1).
	retract := uint64(seq)
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyNone, func(d *draft) { d.retract = &retract }), 403, "request_pending")
	// The sender may still take its message back.
	e.want(c.send(ana, atok, protocol.ClassControl, protocol.NotifyRetract, func(d *draft) { d.retract = &retract }), 200, "")
	// The person asked is not gated: a control bundle of theirs goes.
	e.want(c.send(ben, btok, protocol.ClassControl, protocol.NotifyNone), 200, "")
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/accept", btok, nil), 204, "")
	e.want(control(), 200, "")
	e.want(control(), 200, "")
	// Delete Account takes its rows.
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if n := e.count(`SELECT count(*) FROM request_controls WHERE sender = $1`, ana.account); n != 0 {
		t.Fatalf("%d request_controls rows after Delete Account", n)
	}
}
