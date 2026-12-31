package flowtest_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"os"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// target is a device to seal to, with its current prekey id.
type target struct {
	account ids.ID
	device  ids.ID
	prekey  ids.ID
}

// targets reads an account's non-dormant devices and current prekeys.
func (e *env) targets(token string, account ids.ID) []target {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/accounts/"+account.String()+"/devices", token, nil), 200, "")
	var out []target
	for _, raw := range r.Body["devices"].([]any) {
		d := raw.(map[string]any)
		if d["dormant"] == true {
			continue
		}
		pkBytes, _ := enc.DecodeString(d["prekeys"].([]any)[0].(map[string]any)["pk"].(string))
		pk, err := protocol.ParsePrekey(pkBytes)
		if err != nil {
			e.t.Fatal(err)
		}
		id, _ := ids.Parse(d["device_id"].(string))
		out = append(out, target{account: account, device: id, prekey: pk.ID()})
	}
	return out
}

// draft is a bundle under construction.
type draft struct {
	protocol.Bundle
	retract *uint64
}

// newDraft seals (random bytes stand for ciphertext) one envelope per
// target: class for other accounts' devices, self for the sender's own.
func (e *env) newDraft(sender ids.ID, conv ids.ID, version uint64, hash [32]byte, class, notify uint8, to []target) *draft {
	d := &draft{}
	d.ClientID, d.Conversation, d.MembershipVersion, d.MembershipHash = ids.NewV7(e.clock.Now()), conv, version, hash
	for _, t := range to {
		env := protocol.Envelope{Device: t.device, Prekey: t.prekey, Class: class, Notify: notify, CT: make([]byte, 528)}
		if t.account == sender && class == protocol.ClassMessage {
			env.Class, env.Notify = protocol.ClassSelf, protocol.NotifyNone
		}
		_, _ = rand.Read(env.CT)
		_, _ = rand.Read(env.Enc[:])
		d.Envelopes = append(d.Envelopes, env)
	}
	return d
}

var (
	classNames  = map[uint8]string{1: "message", 2: "control", 3: "self", 4: "ephemeral"}
	notifyNames = map[uint8]string{0: "none", 1: "normal", 2: "quiet", 3: "ping", 4: "retract"}
)

// wire renders the draft with its real hash.
func (d *draft) wire() map[string]any {
	d.RetractSeq = 0
	if d.retract != nil {
		d.RetractSeq = *d.retract
	}
	d.Canonical()
	h := d.Hash()
	envs := []any{}
	for _, e := range d.Envelopes {
		envs = append(envs, map[string]any{"device_id": e.Device, "prekey_id": b(e.Prekey[:]), "class": classNames[e.Class],
			"notify": notifyNames[e.Notify], "enc": b(e.Enc[:]), "ct": b(e.CT)})
	}
	excluded := []any{}
	for _, x := range d.Excluded {
		excluded = append(excluded, x)
	}
	return map[string]any{"client_id": d.ClientID, "conversation_id": d.Conversation, "membership_version": d.MembershipVersion,
		"membership_hash": b(d.MembershipHash[:]), "excluded": excluded, "retract_seq": d.retract, "hash": b(h[:]), "envelopes": envs}
}

// commit signs a commit by the device.
func (e *env) signCommit(d *device, k *protocol.Commit) (map[string]any, [32]byte) {
	k.ActorDevice = d.id
	k.IssuedAt = uint64(e.clock.Now().UnixMilli())
	k.NewVersion = k.PredVersion + 1
	c := k.Encode()
	sig := ed25519.Sign(d.key, c)
	return map[string]any{"commit": b(c), "sig": b(sig)}, protocol.CommitHash(c, sig)
}

func members(list ...protocol.Member) []protocol.Member {
	for i := 1; i < len(list); i++ {
		for j := i; j > 0 && string(list[j-1].Account[:]) > string(list[j].Account[:]); j-- {
			list[j-1], list[j] = list[j], list[j-1]
		}
	}
	return list
}

func admin(a ids.ID) protocol.Member  { return protocol.Member{Account: a, Role: protocol.RoleAdmin} }
func member(a ids.ID) protocol.Member { return protocol.Member{Account: a, Role: protocol.RoleMember} }

// dm creates the DM of two enrolled people.
func (e *env) dm(a *person, ad *device, bb *person) (ids.ID, [32]byte) {
	e.t.Helper()
	conv := protocol.DMConversationID(a.account, bb.account)
	body, hash := e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: a.account, Members: members(admin(a.account), admin(bb.account))})
	r := e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", ad.token, body), 200, "")
	if r.Body["seq"] != float64(1) || r.Body["membership_version"] != float64(1) || r.Body["bundle_seq"] != nil || r.Body["duplicate"] != false {
		e.t.Fatalf("%v", r.Body)
	}
	return conv, hash
}

// Wire §5: a DM, a message bundle, and every refusal in order.
func TestBundles(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, benPK, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	e.friends(ana, ben, cat)
	conv, hash := e.dm(ana, ad, ben)

	// Both members' devices got the commit row.
	for _, tok := range []string{atok, btok} {
		rows := rowsOf(e.queue(tok, 0))
		if len(rows) != 1 || rows[0]["kind"] != "commit" || rows[0]["seq"] != float64(1) || rows[0]["conversation_id"] != conv.String() {
			t.Fatalf("%v", rows)
		}
	}
	// The create again: the same commit is a duplicate; another commit for
	// the same id is 409 exists with the first commit.
	body, _ := e.signCommit(bd, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: ben.account, Members: members(admin(ana.account), admin(ben.account))})
	r := e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", btok, body), 409, "exists")
	if r.Body["commit"] == nil || r.Body["sig"] == nil {
		t.Fatalf("exists without the commit: %v", r.Body)
	}
	// A DM id that is not the DM id of its two members; a commit by a
	// device that is not the caller's.
	wrong := ids.NewV4()
	body, _ = e.signCommit(ad, &protocol.Commit{Conversation: wrong, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: ana.account, Members: members(admin(ana.account), admin(cat.account))})
	e.want(e.call("POST", "/v1/conversations/"+wrong.String()+"/commits", atok, body), 400, "malformed")
	conv2 := protocol.DMConversationID(ana.account, cat.account)
	body, _ = e.signCommit(cd, &protocol.Commit{Conversation: conv2, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: ana.account, Members: members(admin(ana.account), admin(cat.account))})
	e.want(e.call("POST", "/v1/conversations/"+conv2.String()+"/commits", atok, body), 403, "forbidden")

	to := append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	send := func(d *draft, token string) resp { return e.call("POST", "/v1/bundles", token, d.wire()) }
	msg := func() *draft {
		return e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyNormal, to)
	}

	// Accepted: seq 2, one envelope row per device.
	first := msg()
	r = e.want(send(first, atok), 200, "")
	if r.Body["seq"] != float64(2) || r.Body["duplicate"] != false || r.Body["accepted_at"] != float64(e.clock.Now().UnixMilli()) {
		t.Fatalf("%v", r.Body)
	}
	rows := rowsOf(e.queue(btok, 1))
	if len(rows) != 1 {
		t.Fatalf("%d rows", len(rows))
	}
	row := rows[0]
	var sent protocol.Envelope
	for _, env := range first.Envelopes {
		if env.Device == bd.id {
			sent = env
		}
	}
	for k, want := range map[string]any{"kind": "envelope", "q": float64(2), "seq": float64(2), "conversation_id": conv.String(),
		"sender_account": ana.account.String(), "sender_device": ad.id.String(), "client_id": first.ClientID.String(),
		"class": "message", "notify": "normal", "retract_seq": nil, "prekey_id": b(sent.Prekey[:]), "enc": b(sent.Enc[:]), "ct": b(sent.CT),
		"at": float64(e.clock.Now().UnixMilli())} {
		if row[k] != want {
			t.Errorf("row %s = %v, want %v", k, row[k], want)
		}
	}
	if own := rowsOf(e.queue(atok, 1)); len(own) != 1 || own[0]["class"] != "self" {
		t.Fatalf("the sender's own device: %v", own)
	}
	// 4. The same bundle again: the first answer, duplicate, nothing new.
	r = e.want(send(first, atok), 200, "")
	if r.Body["seq"] != float64(2) || r.Body["duplicate"] != true || e.count(`SELECT count(*) FROM queue_rows WHERE kind = 'envelope'`) != 2 {
		t.Fatalf("%v", r.Body)
	}
	// The same client id with another hash: id_reused with the first seq.
	other := msg()
	other.ClientID = first.ClientID
	r = e.want(send(other, atok), 409, "id_reused")
	if r.Body["seq"] != float64(2) {
		t.Fatalf("%v", r.Body)
	}

	refused := func(name string, d *draft, token string, status int, code string) resp {
		t.Helper()
		before := e.count(`SELECT count(*) FROM queue_rows`) + e.count(`SELECT count(*) FROM sent_bundles`)
		r := send(d, token)
		if r.Status != status || r.code() != code {
			t.Fatalf("%s: %d %q, want %d %q (%v)", name, r.Status, r.code(), status, code, r.Body)
		}
		if e.count(`SELECT count(*) FROM queue_rows`)+e.count(`SELECT count(*) FROM sent_bundles`) != before {
			t.Fatalf("%s: a refusal wrote something", name)
		}
		return r
	}
	// 1. Shape.
	d := msg()
	d.Envelopes[0].CT = make([]byte, 500)
	refused("ct length", d, atok, 400, "bad_length")
	d = msg()
	d.Envelopes[0].CT = make([]byte, protocol.ResendCT)
	refused("32784 in a message bundle", d, atok, 400, "bad_length")
	d = msg()
	for i := range d.Envelopes {
		if d.Envelopes[i].Class == protocol.ClassMessage {
			d.Envelopes[i].Notify = protocol.NotifyRetract
		}
	}
	refused("message with retract", d, atok, 400, "bad_class_notify")
	d = msg()
	d.Envelopes = append(d.Envelopes, d.Envelopes[0])
	refused("two envelopes for one device", d, atok, 400, "malformed")
	d = msg()
	d.Envelopes = nil
	refused("no envelopes", d, atok, 400, "malformed")
	// 2. The hash.
	w := msg().wire()
	w["membership_version"] = 2
	e.want(e.call("POST", "/v1/bundles", atok, w), 400, "hash_mismatch")
	// 3. The client id's time.
	d = msg()
	d.ClientID = ids.NewV7(e.clock.Now().Add(11 * time.Minute))
	refused("client id ahead", d, atok, 400, "clock_ahead")
	d = msg()
	d.ClientID = ids.NewV7(e.clock.Now().Add(-31 * 24 * time.Hour))
	refused("client id 31 days old", d, atok, 410, "expired")
	d = msg()
	d.ClientID = ids.NewV4()
	refused("client id not a UUIDv7", d, atok, 400, "malformed")
	// 6. The conversation, membership, the head.
	d = msg()
	d.Conversation = ids.NewV4()
	refused("unknown conversation", d, atok, 404, "not_found")
	refused("not a member", msg(), ctok, 403, "not_member")
	d = msg()
	d.MembershipVersion = 2
	r = refused("a version above the head", d, atok, 409, "membership_stale")
	if r.Body["membership_version"] != float64(1) || len(r.Body["commits"].([]any)) != 1 {
		t.Fatalf("membership_stale: %v", r.Body)
	}
	d = msg()
	d.MembershipHash[0] ^= 1
	refused("another membership hash", d, atok, 409, "membership_stale")
	// 7. Audience.
	d = msg()
	d.Envelopes = d.Envelopes[:1] // ana's own device only
	d.Envelopes[0].Class, d.Envelopes[0].Notify = protocol.ClassMessage, protocol.NotifyNormal
	r = refused("a required device is missing", d, atok, 409, "devices_changed")
	accounts := r.Body["accounts"].([]any)
	if len(accounts) != 1 {
		t.Fatalf("devices_changed names %d accounts", len(accounts))
	}
	entry := accounts[0].(map[string]any)
	if entry["list"].(map[string]any)["dl"] == nil || len(entry["devices"].([]any)) != 1 {
		t.Fatalf("%v", entry)
	}
	d = msg()
	d.Excluded = []ids.ID{ana.account}
	refused("the sender excluded", d, atok, 409, "devices_changed")
	d = msg()
	d.Excluded = []ids.ID{cat.account}
	refused("a non-member excluded", d, atok, 409, "devices_changed")
	d = msg()
	d.Envelopes = append(d.Envelopes, protocol.Envelope{Device: cd.id, Prekey: e.targets(ctok, cat.account)[0].prekey,
		Class: protocol.ClassMessage, Notify: protocol.NotifyNormal, CT: make([]byte, 528)})
	refused("a device of a non-member", d, atok, 409, "devices_changed")
	// Excluding the other member: only the sender's own devices.
	d = e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyNormal, e.targets(atok, ana.account))
	d.Excluded = []ids.ID{ben.account}
	e.want(send(d, atok), 200, "")
	// 8. Prekeys.
	d = msg()
	d.Envelopes[0].Prekey[0] ^= 1
	staleDevice := d.Envelopes[0].Device.String() // before wire() sorts the envelopes
	r = refused("an unknown prekey", d, atok, 409, "prekey_stale")
	stale := r.Body["devices"].([]any)
	if len(stale) != 1 || stale[0].(map[string]any)["device_id"] != staleDevice || len(stale[0].(map[string]any)["prekeys"].([]any)) != 2 {
		t.Fatalf("prekey_stale: %v", r.Body)
	}
	// 9. retract_seq.
	ctl := func(notify uint8, retract uint64) *draft {
		d := e.newDraft(ana.account, conv, 1, hash, protocol.ClassControl, notify, e.targets(atok, ben.account))
		if retract != 0 {
			d.retract = &retract
		}
		return d
	}
	refused("retract without retract_seq", ctl(protocol.NotifyRetract, 0), atok, 400, "malformed")
	refused("retract of a commit's seq", ctl(protocol.NotifyRetract, 1), atok, 400, "bad_retract")
	refused("retract of a seq never sent", ctl(protocol.NotifyRetract, 99), atok, 400, "bad_retract")
	ben2 := e.newDraft(ben.account, conv, 1, hash, protocol.ClassControl, protocol.NotifyRetract, e.targets(btok, ana.account))
	two := uint64(2)
	ben2.retract = &two
	refused("retract of another account's message", ben2, btok, 400, "bad_retract")
	r = e.want(send(ctl(protocol.NotifyRetract, 2), atok), 200, "")
	last := rowsOf(e.queue(btok, 2))
	if n := len(last); n != 1 || last[0]["notify"] != "retract" || last[0]["retract_seq"] != float64(2) || last[0]["class"] != "control" {
		t.Fatalf("%v", last)
	}
	// A control bundle may address any subset of member devices; a single
	// envelope may be the resend size.
	big := ctl(protocol.NotifyNone, 0)
	big.Envelopes[0].CT = make([]byte, protocol.ResendCT)
	e.want(send(big, atok), 200, "")
	// A self bundle goes to the sender's own devices only.
	self := e.newDraft(ana.account, conv, 1, hash, protocol.ClassSelf, protocol.NotifyNone, e.targets(atok, ben.account))
	refused("self to another account", self, atok, 409, "devices_changed")
	// After 24 hours the message can no longer be retracted.
	e.clock.Advance(25 * time.Hour)
	refused("retract after 24 hours", ctl(protocol.NotifyRetract, 2), atok, 400, "bad_retract")

	// Ben adds a device: a bundle sealed to the old set is devices_changed;
	// sealed to the new set it reaches both.
	bd2, r := ben.enroll(benPK)
	e.want(r, 200, "")
	r = refused("ben has a new device", msg(), atok, 409, "devices_changed")
	if got := r.Body["accounts"].([]any)[0].(map[string]any); got["account_id"] != ben.account.String() || len(got["devices"].([]any)) != 2 {
		t.Fatalf("%v", got)
	}
	to = append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	e.want(send(msg(), atok), 200, "")
	if rows := rowsOf(e.queue(bd2.token, 0)); len(rows) != 2 || rows[0]["kind"] != "commit" || rows[1]["kind"] != "envelope" {
		t.Fatalf("the new device should get the head commit, then the envelope: %v", rows)
	}
	// Ben's first device signs out: dormant, never sealed to.
	e.want(e.call("POST", "/v1/auth/sign-out", btok, map[string]any{}), 204, "")
	refused("sealed to a dormant device", msg(), atok, 409, "devices_changed")
	to = append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	if len(to) != 2 {
		t.Fatalf("%d targets", len(to))
	}
	e.want(send(msg(), atok), 200, "")

	// 10. 30 message bundles a minute per account.
	e.clock.Set(time.Date(2026, 12, 6, 9, 0, 1, 0, time.UTC))
	for i := 0; i < 30; i++ {
		e.want(send(msg(), atok), 200, "")
	}
	refused("the 31st message in a minute", msg(), atok, 429, "rate_limited")
	e.clock.Advance(time.Minute)
	e.want(send(msg(), atok), 200, "")
}

// The ping cap: 3 a minute per sender per conversation; the rest become
// normal on the row.
func TestPingCap(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	conv, hash := e.dm(ana, ad, ben)
	to := append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	e.clock.Set(time.Date(2026, 12, 6, 9, 0, 1, 0, time.UTC))
	for i := 0; i < 4; i++ {
		d := e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyPing, to)
		e.want(e.call("POST", "/v1/bundles", atok, d.wire()), 200, "")
	}
	rows := rowsOf(e.queue(btok, 1))
	got := ""
	for _, r := range rows {
		got += r["notify"].(string) + " "
	}
	if got != "ping ping ping normal " {
		t.Fatalf("notify values: %s", got)
	}
}

// The hourly ping cap (group mentions): 10 pinging messages a clock hour per sender per
// conversation; a message the minute cap lowered does not count toward the hour.
func TestPingHourCap(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	conv, hash := e.dm(ana, ad, ben)
	to := append(e.targets(atok, ana.account), e.targets(atok, ben.account)...)
	e.clock.Set(time.Date(2026, 12, 6, 9, 0, 1, 0, time.UTC))
	got := []string{}
	send := func() {
		d := e.newDraft(ana.account, conv, 1, hash, protocol.ClassMessage, protocol.NotifyPing, to)
		e.want(e.call("POST", "/v1/bundles", atok, d.wire()), 200, "")
	}
	// Four in the first minute: three pings, one lowered by the minute (not counted for the hour).
	for i := 0; i < 4; i++ {
		send()
	}
	// Then three a minute: the hour lets 7 more through (10 in all), the rest are normal.
	for m := 1; m <= 4; m++ {
		e.clock.Set(time.Date(2026, 12, 6, 9, m, 1, 0, time.UTC))
		for i := 0; i < 3; i++ {
			send()
		}
	}
	for _, r := range rowsOf(e.queue(btok, 1)) {
		got = append(got, r["notify"].(string))
	}
	pings := 0
	for _, n := range got {
		if n == "ping" {
			pings++
		}
	}
	if len(got) != 16 || pings != 10 || got[3] != "normal" || got[15] != "normal" {
		t.Fatalf("notify values: %v", got)
	}
	// The next clock hour starts again.
	e.clock.Set(time.Date(2026, 12, 6, 10, 0, 1, 0, time.UTC))
	send()
	rows := rowsOf(e.queue(btok, 1))
	if last := rows[len(rows)-1]["notify"].(string); last != "ping" {
		t.Fatalf("the next hour: %s", last)
	}
}

// Protocol §10 through the endpoints: a group's create, add, remove and
// leave, the commit rows, staleness and idempotency.
func TestGroupCommits(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	conv := ids.NewV4()
	path := "/v1/conversations/" + conv.String() + "/commits"

	create, h1 := e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpCreate,
		ActorAccount: ana.account, Members: members(admin(ana.account), member(ben.account))})
	// With a companion control bundle at the new version (a group_meta).
	meta := e.newDraft(ana.account, conv, 1, h1, protocol.ClassControl, protocol.NotifyNone,
		append(e.targets(atok, ana.account), e.targets(atok, ben.account)...))
	create["bundle"] = meta.wire()
	r := e.want(e.call("POST", path, atok, create), 200, "")
	if r.Body["seq"] != float64(1) || r.Body["bundle_seq"] != float64(2) || r.Body["membership_version"] != float64(1) {
		t.Fatalf("%v", r.Body)
	}
	if rows := rowsOf(e.queue(btok, 0)); len(rows) != 2 || rows[0]["kind"] != "commit" || rows[1]["kind"] != "envelope" || rows[1]["seq"] != float64(2) {
		t.Fatalf("%v", rows)
	}
	// The same commit and companion again: the first result, duplicate.
	r = e.want(e.call("POST", path, atok, create), 200, "")
	if r.Body["duplicate"] != true || r.Body["seq"] != float64(1) || r.Body["bundle_seq"] != float64(2) {
		t.Fatalf("%v", r.Body)
	}
	// The same commit without its companion: idempotency_conflict.
	bare := map[string]any{"commit": create["commit"], "sig": create["sig"]}
	e.want(e.call("POST", path, atok, bare), 409, "idempotency_conflict")
	// A member cannot add; the table is the server's too.
	add := func(d *device, actor ids.ID, pred uint64, predHash [32]byte) (map[string]any, [32]byte) {
		return e.signCommit(d, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpAdd, PredVersion: pred,
			PredHash: predHash, ActorAccount: actor, Targets: []ids.ID{cat.account},
			Members: members(admin(ana.account), member(ben.account), member(cat.account))})
	}
	body, _ := add(bd, ben.account, 1, h1)
	e.want(e.call("POST", path, btok, body), 400, "malformed")
	// An account that does not exist cannot be added.
	ghost := ids.NewV4()
	body, _ = e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpAdd, PredVersion: 1,
		PredHash: h1, ActorAccount: ana.account, Targets: []ids.ID{ghost},
		Members: members(admin(ana.account), member(ben.account), member(ghost))})
	e.want(e.call("POST", path, atok, body), 404, "not_found")
	// A bad signature; an old issued_at.
	body, _ = add(ad, ana.account, 1, h1)
	body["sig"] = b(make([]byte, 64))
	e.want(e.call("POST", path, atok, body), 400, "bad_signature")
	// Add cat.
	body, h2 := add(ad, ana.account, 1, h1)
	r = e.want(e.call("POST", path, atok, body), 200, "")
	if r.Body["seq"] != float64(3) || r.Body["membership_version"] != float64(2) {
		t.Fatalf("%v", r.Body)
	}
	if rows := rowsOf(e.queue(ctok, 0)); len(rows) != 1 || rows[0]["kind"] != "commit" || rows[0]["seq"] != float64(3) {
		t.Fatalf("the added member's commit row: %v", rows)
	}
	// A commit against the old head: membership_stale with what it missed.
	body, _ = e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpPromote, PredVersion: 1,
		PredHash: h1, ActorAccount: ana.account, Targets: []ids.ID{ben.account},
		Members: members(admin(ana.account), admin(ben.account))})
	r = e.want(e.call("POST", path, atok, body), 409, "membership_stale")
	if r.Body["membership_version"] != float64(2) || len(r.Body["commits"].([]any)) != 1 ||
		r.Body["commits"].([]any)[0].(map[string]any)["seq"] != float64(3) {
		t.Fatalf("%v", r.Body)
	}
	// A bundle at the old version is stale too.
	old := e.newDraft(ana.account, conv, 1, h1, protocol.ClassMessage, protocol.NotifyNormal,
		append(e.targets(atok, ana.account), e.targets(atok, ben.account)...))
	e.want(e.call("POST", "/v1/bundles", atok, old.wire()), 409, "membership_stale")
	// Remove ben: ben's device still gets the commit row, then nothing.
	body, h3 := e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpRemove, PredVersion: 2,
		PredHash: h2, ActorAccount: ana.account, Targets: []ids.ID{ben.account},
		Members: members(admin(ana.account), member(cat.account))})
	e.want(e.call("POST", path, atok, body), 200, "")
	rows := rowsOf(e.queue(btok, 2))
	if len(rows) != 2 || rows[1]["kind"] != "commit" || rows[1]["seq"] != float64(4) {
		t.Fatalf("the removed member's rows: %v", rows)
	}
	// It reads the conversation as of its removal (former_member_flow_test.go).
	e.want(e.call("GET", "/v1/conversations/"+conv.String(), btok, nil), 200, "")
	// The removed member still reads the chain through its removal, and no
	// further; it gets no commits from commit errors.
	r = e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits", btok, nil), 200, "")
	if cs := r.Body["commits"].([]any); len(cs) != 3 || r.Body["membership_version"] != float64(3) {
		t.Fatalf("a removed member's chain: %v", r.Body)
	}
	body, _ = e.signCommit(bd, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpLeave, PredVersion: 1,
		PredHash: h1, ActorAccount: ben.account, Targets: []ids.ID{ben.account}, Members: members(admin(ana.account))})
	e.want(e.call("POST", path, btok, body), 404, "not_found")
	// The only admin leaves: the lowest remaining id becomes admin.
	body, _ = e.signCommit(ad, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpLeave, PredVersion: 3,
		PredHash: h3, ActorAccount: ana.account, Targets: []ids.ID{ana.account}, Members: members(admin(cat.account))})
	e.want(e.call("POST", path, atok, body), 200, "")
	// Reads.
	r = e.want(e.call("GET", "/v1/conversations/"+conv.String(), ctok, nil), 200, "")
	ms := r.Body["members"].([]any)
	if r.Body["kind"] != "group" || r.Body["membership_version"] != float64(4) || r.Body["last_seq"] != float64(5) || len(ms) != 1 ||
		ms[0].(map[string]any)["role"] != "admin" || ms[0].(map[string]any)["state"] != "accepted" {
		t.Fatalf("%v", r.Body)
	}
	r = e.want(e.call("GET", "/v1/conversations", ctok, nil), 200, "")
	if list := r.Body["conversations"].([]any); len(list) != 1 || list[0].(map[string]any)["id"] != conv.String() {
		t.Fatalf("%v", r.Body)
	}
	r = e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits?after=1&through=3", ctok, nil), 200, "")
	if cs := r.Body["commits"].([]any); len(cs) != 2 || cs[0].(map[string]any)["seq"] != float64(3) || r.Body["membership_version"] != float64(4) {
		t.Fatalf("%v", r.Body)
	}
	e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits?limit=101", ctok, nil), 400, "malformed")
	// A version number past the limit counts as the limit: the answer ends at
	// the version the account may read. Anything else is refused as before.
	for _, n := range []string{"4", "9007199254740991", "9007199254740992", "9223372036854775807", "9223372036854775808",
		"18446744073709551615", "100000000000000000000000000000"} {
		at := "/v1/conversations/" + conv.String() + "/commits?through=" + n
		r = e.want(e.call("GET", at+"&after=1", ctok, nil), 200, "")
		if cs := r.Body["commits"].([]any); len(cs) != 3 || r.Body["membership_version"] != float64(4) {
			t.Fatalf("through=%s: %v", n, r.Body)
		}
		r = e.want(e.call("GET", at+"&after=4&limit=100", ctok, nil), 200, "")
		if cs := r.Body["commits"].([]any); len(cs) != 0 {
			t.Fatalf("through=%s after the newest version: %v", n, r.Body)
		}
		r = e.want(e.call("GET", at, btok, nil), 200, "")
		if cs := r.Body["commits"].([]any); len(cs) != 3 || r.Body["membership_version"] != float64(3) {
			t.Fatalf("through=%s for a removed member: %v", n, r.Body)
		}
	}
	for _, q := range []string{"through=-1", "through=-9223372036854775809", "through=%2B4", "through=+4", "through=%20", "through=4%20",
		"through=x", "through=04", "through=09007199254740992", "through=4.0", "through=1e3", "through=0x10",
		"through=100000000000000000000x", "through=%D9%A4",
		"after=9007199254740992", "after=18446744073709551615", "after=-1", "limit=9007199254740992", "limit=0"} {
		e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits?"+q, ctok, nil), 400, "malformed")
	}
	r = e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits", btok, nil), 200, "")
	if cs := r.Body["commits"].([]any); len(cs) != 3 {
		t.Fatalf("a removed member reads %d commits after later ones", len(cs))
	}
	// An account that was never a member learns nothing, not even exists.
	dan, _, dtok := e.signUp("dan")
	dd := dan.first(dtok)
	body, _ = e.signCommit(dd, &protocol.Commit{Conversation: conv, Kind: protocol.KindGroup, Op: protocol.OpCreate,
		ActorAccount: dan.account, Members: members(admin(dan.account))})
	e.want(e.call("POST", path, dtok, body), 404, "not_found")
	e.want(e.call("GET", "/v1/conversations/"+conv.String()+"/commits", dtok, nil), 404, "not_found")
	e.want(e.call("GET", "/v1/conversations/"+conv.String(), dtok, nil), 404, "not_found")
}

// Golden: docs/messages-fixtures/bundle-request.json through POST
// /v1/bundles gives bundle-response.json's shape and queue-row.json's row.
func TestBundleFixtureEndToEnd(t *testing.T) {
	read := func(name string) map[string]any {
		raw, err := os.ReadFile("../../../docs/messages-fixtures/" + name)
		if err != nil {
			t.Fatal(err)
		}
		var v map[string]any
		if err := json.Unmarshal(raw, &v); err != nil {
			t.Fatal(err)
		}
		return v
	}
	req, wantRow, wantAnswer := read("bundle-request.json"), read("queue-row.json"), read("bundle-response.json")
	keys := req["_keys"].(map[string]any)
	delete(req, "_keys")
	id := func(s any) ids.ID {
		v, err := ids.Parse(s.(string))
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	ana, ben := id(keys["ana_account"]), id(keys["ben_account"])
	anaPhone, benPhone := id(keys["ana_phone_device_id"]), id(keys["ben_phone_device_id"])
	conv := id(req["conversation_id"])
	hash, _ := enc.DecodeString(req["membership_hash"].(string))
	at := time.UnixMilli(int64(wantRow["at"].(float64)))

	e := newDeviceEnv(t)
	e.gateOff()
	e.clock.Set(at)
	// Ben accepted Ana: the fixture's message is no request (wire §8).
	e.exec(`INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3)`, ben, ana, at)
	// The fixture fixes every id, so its state is placed in the tables: two
	// accounts, a device each with the prekey the envelope names, the DM at
	// version 1 with seq 41, Ben's queue at 17.
	_, _, tok := e.signUp("ana")
	old := e.accountID(tok)
	e.exec(`ALTER TABLE passkeys DROP CONSTRAINT passkeys_account_id_fkey`)
	e.exec(`ALTER TABLE sessions DROP CONSTRAINT sessions_account_id_fkey`)
	for _, table := range []string{"passkeys", "sessions", "handles"} {
		e.exec(`UPDATE `+table+` SET account_id = $2 WHERE account_id = $1`, old, ana)
	}
	e.exec(`UPDATE accounts SET id = $2 WHERE id = $1`, old, ana)
	e.exec(`UPDATE sessions SET device_id = $2, expires_at = $3 WHERE account_id = $1`, ana, anaPhone, at.Add(90*24*time.Hour))
	for _, d := range []struct {
		account, device ids.ID
		lastQ           int
	}{{ana, anaPhone, 0}, {ben, benPhone, 17}} {
		e.exec(`INSERT INTO account_identity (account_id, account_key, list_version, list_hash) VALUES ($1, $2, 1, $2)`, d.account, make([]byte, 32))
		e.exec(`INSERT INTO devices (device_id, account_id, device_key, added_in) VALUES ($1, $2, $3, 1)`, d.device, d.account, make([]byte, 32))
		e.exec(`INSERT INTO device_queues (device_id, account_id, last_q) VALUES ($1, $2, $3)`, d.device, d.account, d.lastQ)
		e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role) SELECT $1, $2, 'admin' WHERE false`, conv, d.account)
	}
	e.exec(`INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at) VALUES ($1, 'dm', 1, $2, 41, $3)`, conv, hash, at)
	for _, raw := range req["envelopes"].([]any) {
		env := raw.(map[string]any)
		dev := id(env["device_id"])
		account := ana
		if dev == benPhone {
			account = ben
		}
		pk, _ := enc.DecodeString(env["prekey_id"].(string))
		e.exec(`INSERT INTO prekeys (device_id, prekey_id, account_id, pk, sig, not_before, not_after) VALUES ($1, $2, $3, ''::bytea, ''::bytea, $4, $5)`,
			dev, pk, account, at.Add(-time.Hour).UnixMilli(), at.Add(time.Hour).UnixMilli())
		e.exec(`INSERT INTO conversation_members (conversation_id, account_id, role) VALUES ($1, $2, 'admin')`, conv, account)
	}

	r := e.want(e.call("POST", "/v1/bundles", tok, req), 200, "")
	for k, want := range wantAnswer {
		if r.Body[k] != want {
			t.Errorf("answer %s = %v, want %v", k, r.Body[k], want)
		}
	}
	// Ben's row is queue-row.json, member for member.
	var kind string
	var q int64
	if err := e.app.Pool.QueryRow(t.Context(), `SELECT kind, q FROM queue_rows WHERE device_id = $1`, benPhone).Scan(&kind, &q); err != nil {
		t.Fatal(err)
	}
	page, ok, err := e.app.Devs.ReadQueue(t.Context(), benPhone, 0, 10, 0)
	if err != nil || !ok || len(page.Rows) != 1 {
		t.Fatalf("%v %v %d", err, ok, len(page.Rows))
	}
	var got map[string]any
	_ = json.Unmarshal(page.Rows[0], &got)
	if len(got) != len(wantRow) {
		t.Errorf("row has %d members, fixture %d", len(got), len(wantRow))
	}
	for k, want := range wantRow {
		if got[k] != want {
			t.Errorf("row %s = %v, want %v", k, got[k], want)
		}
	}
	// And the duplicate answer.
	r = e.want(e.call("POST", "/v1/bundles", tok, req), 200, "")
	for k, want := range read("bundle-duplicate.json") {
		if r.Body[k] != want {
			t.Errorf("duplicate %s = %v, want %v", k, r.Body[k], want)
		}
	}
}
