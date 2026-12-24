package flowtest_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/protocol"
)

// Wire §11 and moderation §8: mint limits, list, delete.
func TestInviteMintListDelete(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ana.first(atok)
	mint := func(tok string) resp {
		return e.idem("POST", "/v1/invites", tok, ids.NewV7(e.clock.Now()), map[string]any{})
	}
	// A member under 7 days old mints none.
	e.want(mint(atok), 409, "invite_limit")
	e.clock.Advance(7 * 24 * time.Hour)
	e.bindAlive(atok)
	r := e.want(mint(atok), 200, "")
	code := e.secret(r.Body["code"].(string))
	id := r.Body["id"].(string)
	raw, _ := enc.DecodeString(id)
	if len(r.Body) != 4 || len(code) != 12 || strings.Trim(code, "0123456789ABCDEFGHJKMNPQRSTVWXYZ") != "" || len(raw) != 16 ||
		r.Body["url"] != "https://plainbrowser.com/join#"+code || r.Body["expires_at"] != float64(e.clock.Now().Add(7*24*time.Hour).UnixMilli()) {
		t.Fatalf("%v", r.Body)
	}
	// The same key again: the same code, minted once.
	key := ids.NewV7(e.clock.Now())
	a := e.want(e.idem("POST", "/v1/invites", atok, key, map[string]any{}), 200, "")
	b2 := e.want(e.idem("POST", "/v1/invites", atok, key, map[string]any{}), 200, "")
	e.secret(a.Body["code"].(string))
	if a.Body["code"] != b2.Body["code"] {
		t.Fatal("a repeat minted another code")
	}
	third := e.want(mint(atok), 200, "")
	e.secret(third.Body["code"].(string))
	// 3 unused, unexpired at a time.
	e.want(mint(atok), 409, "invite_limit")
	// The list: by id, never the code.
	r = e.want(e.call("GET", "/v1/invites", atok, nil), 200, "")
	list := r.Body["invites"].([]any)
	if len(list) != 3 {
		t.Fatalf("%v", list)
	}
	for _, raw := range list {
		inv := raw.(map[string]any)
		if len(inv) != 3 || inv["state"] != "valid" || inv["id"] == nil || inv["expires_at"] == nil {
			t.Fatalf("%v", inv)
		}
	}
	// The code redeems; the list says used; a used code is not deleted.
	states := func() map[string]int {
		out := map[string]int{}
		r := e.want(e.call("GET", "/v1/invites", atok, nil), 200, "")
		for _, raw := range r.Body["invites"].([]any) {
			out[raw.(map[string]any)["state"].(string)]++
		}
		return out
	}
	e.exec(`UPDATE settings SET invite_gate = true`)
	_, _, r = e.passkeySignUp(code)
	e.want(r, 201, "")
	e.gateOff()
	if got := states(); got["used"] != 1 || got["valid"] != 2 {
		t.Fatalf("%v", got)
	}
	e.want(e.call("DELETE", "/v1/invites/"+id, atok, nil), 204, "")
	if n := e.count(`SELECT count(*) FROM invites WHERE inviter = $1 AND revoked_at IS NOT NULL`, ana.account); n != 0 {
		t.Fatal("a used code was revoked")
	}
	// Using one frees a slot of the 3 unused, but 3 were minted in these 7
	// days: no more until they pass.
	e.want(mint(atok), 409, "invite_limit")
	// Delete: the minter only; the code no longer redeems; it still counts
	// as minted.
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.want(e.call("DELETE", "/v1/invites/"+third.Body["id"].(string), btok, nil), 404, "not_found")
	e.want(e.call("DELETE", "/v1/invites/"+third.Body["id"].(string), atok, nil), 204, "")
	e.want(e.call("DELETE", "/v1/invites/"+third.Body["id"].(string), atok, nil), 204, "")
	e.want(e.call("DELETE", "/v1/invites/x", atok, nil), 404, "not_found")
	r = e.want(e.call("POST", "/v1/invites/preview", "", map[string]any{"code": third.Body["code"]}), 200, "")
	if r.Body["state"] != "expired" {
		t.Fatalf("a deleted code previews as %v", r.Body)
	}
	if r = e.want(e.call("GET", "/v1/invites", atok, nil), 200, ""); len(r.Body["invites"].([]any)) != 2 {
		t.Fatalf("%v", r.Body)
	}
	e.want(mint(atok), 409, "invite_limit")
	// After 7 days the window is empty again; expired codes say so.
	e.clock.Advance(7*24*time.Hour + time.Second)
	e.bindAlive(atok)
	if got := states(); got["used"] != 1 || got["expired"] != 1 || got["valid"] != 0 {
		t.Fatalf("%v", got)
	}
	fresh := e.want(mint(atok), 200, "")
	e.secret(fresh.Body["code"].(string))
	// An inviter on hold mints none; a moderator has no limit.
	e.mustOps("invite", "hold", "@ana")
	e.want(mint(atok), 409, "invite_limit")
	e.mustOps("invite", "release", "@ana")
	e.mustOps("moderators", "add", "@ana")
	for i := 0; i < 5; i++ {
		r := e.want(mint(atok), 200, "")
		e.secret(r.Body["code"].(string))
	}
	e.mustOps("moderators", "remove", "@ana")
	e.want(mint(atok), 409, "invite_limit")
	// No session, no key.
	e.want(e.call("POST", "/v1/invites", atok, map[string]any{}), 400, "malformed")
	e.want(e.call("GET", "/v1/invites", "", nil), 401, "session_invalid")
	// The owner's codes have no inviter and are printed once.
	out := e.mustOps("invite", "mint", "--count", "2")
	lines := strings.Fields(out)
	if len(lines) != 2 || len(lines[0]) != 14 || lines[0][4] != '-' {
		t.Fatalf("%q", out)
	}
	for _, l := range lines {
		e.secret(l)
		e.secret(strings.ReplaceAll(l, "-", ""))
	}
	e.exec(`UPDATE settings SET invite_gate = true`)
	_, _, r = e.passkeySignUp(lines[0])
	e.want(r, 201, "")
}

// header builds an envelope header H (protocol §8) and its signature.
func header(sender *person, sd *device, recipient ids.ID, conv ids.ID, at time.Time, body []byte) (h, sig []byte) {
	return headerOf(protocol.ClassMessage, protocol.NotifyNormal, sender, sd, recipient, conv, at, body)
}

// headerOf is header for another class and notify value.
func headerOf(class, notify uint8, sender *person, sd *device, recipient ids.ID, conv ids.ID, at time.Time, body []byte) (h, sig []byte) {
	client := ids.NewV7(at)
	h = []byte{1, class, notify}
	h = append(h, conv[:]...)
	h = binary.BigEndian.AppendUint64(h, 1)
	h = append(h, make([]byte, 32)...) // membership_hash
	h = append(h, sender.account[:]...)
	h = append(h, sd.id[:]...)
	h = append(h, recipient[:]...)
	h = append(h, make([]byte, 16)...) // recipient_device
	h = append(h, make([]byte, 16)...) // prekey_id
	h = append(h, client[:]...)
	h = binary.BigEndian.AppendUint64(h, uint64(at.UnixMilli()))
	h = append(h, 0)
	h = binary.BigEndian.AppendUint32(h, uint32(len(body)))
	sum := sha256.Sum256(body)
	h = append(h, sum[:]...)
	return h, ed25519.Sign(sd.key, append(append([]byte{17}, "plain.envelope.v1"...), h...))
}

// reportBody builds and signs a report by the reporter's device.
func reportBody(reporter *person, rd *device, conv ids.ID, category int, note string, reported []ids.ID, items []map[string]any, at time.Time) map[string]any {
	rep := devices.Report{ReportID: ids.NewV7(at), ConversationID: conv, Category: category, Reported: reported, CreatedAt: uint64(at.UnixMilli())}
	if note != "" {
		rep.Note = &note
	}
	for _, it := range items {
		hb, _ := enc.DecodeString(it["h"].(string))
		bb, _ := enc.DecodeString(it["body"].(string))
		sb, _ := enc.DecodeString(it["sig"].(string))
		rep.Items = append(rep.Items, devices.ReportItem{Role: it["role"].(string), H: hb, Body: bb, Sig: sb})
	}
	sig := ed25519.Sign(rd.key, rep.Manifest(reporter.account, rd.id))
	out := map[string]any{"report_id": rep.ReportID, "conversation_id": conv, "category": category, "reported_account_ids": reported,
		"items": items, "created_at": rep.CreatedAt, "manifest_sig": b(sig)}
	if note != "" {
		out["note"] = note
	}
	return out
}

func item(role string, h, body, sig []byte) map[string]any {
	return map[string]any{"role": role, "h": b(h), "body": b(body), "sig": b(sig)}
}

// Moderation §5 to §7: a report's receipt, the owner push and reminder,
// the review commands, the ban and its lifting, the pending case.
func TestReportsAndBan(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana") // the reported account
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben") // the reporter
	bd := ben.first(btok)
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.registerPush(otok, 0xd0, false)
	e.mustOps("moderators", "add", "@owner")
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	e.registerPush(atok, 0xa0, false)
	c.say(ben, btok, protocol.NotifyNormal)
	e.pushes()

	now := e.clock.Now()
	text := []byte(`{"t":"text","text":"See you at 8\u202e"}`)
	h1, s1 := header(ana, ad, ben.account, c.id, now.Add(-time.Minute), text)
	h2, s2 := header(ben, bd, ben.account, c.id, now.Add(-2*time.Minute), []byte(`{"t":"text","text":"context"}`))
	forged, _ := header(ana, ad, ben.account, c.id, now, []byte(`{"t":"text","text":"never said"}`))
	items := []map[string]any{
		item("chosen", h1, text, s1),
		item("context", h2, []byte(`{"t":"text","text":"context"}`), s2),
		item("context", forged, []byte(`{"t":"text","text":"never said"}`), s1), // a signature that does not match
	}
	body := reportBody(ben, bd, c.id, 2, "spam", []ids.ID{ana.account}, items, now)
	id := body["report_id"].(ids.ID)
	r := e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	if len(r.Body) != 2 || r.Body["report_id"] != id.String() || r.Body["status"] != "received" {
		t.Fatalf("%v", r.Body)
	}
	// The owner push: title Plain, body New report, collapse id report, no
	// mutable-content, the owner's own badge; nothing to the reported.
	p := e.onePush()
	alert := p.aps["alert"].(map[string]any)
	if alert["title"] != "Plain" || alert["body"] != "New report" || p.N.CollapseID != "report" || p.aps["mutable-content"] != nil ||
		p.p != nil || p.aps["badge"] != float64(0) || len(alert) != 2 {
		t.Fatalf("owner push: %s", p.N.Payload)
	}
	// The same report again: the stored answer, counted once. Another
	// report under the same id: report_conflict.
	e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	if n := e.count(`SELECT n FROM rate_counters WHERE account_id = $1 AND kind = 'report'`, ben.account); n != 1 {
		t.Fatalf("%d reports counted", n)
	}
	other := reportBody(ben, bd, c.id, 3, "", []ids.ID{ana.account}, items[:1], now)
	other["report_id"] = id
	// (re-sign under the same id)
	{
		rep := devices.Report{ReportID: id, ConversationID: c.id, Category: 3, Reported: []ids.ID{ana.account}, CreatedAt: uint64(now.UnixMilli()),
			Items: []devices.ReportItem{{Role: "chosen", H: h1, Body: text, Sig: s1}}}
		other["manifest_sig"] = b(ed25519.Sign(bd.key, rep.Manifest(ben.account, bd.id)))
	}
	e.want(e.call("POST", "/v1/reports", btok, other), 409, "report_conflict")
	// Refusals store nothing: a bad signature, shapes, the reporter itself.
	bad := reportBody(ben, bd, c.id, 2, "spam", []ids.ID{ana.account}, items, now)
	bad["category"] = 3
	e.want(e.call("POST", "/v1/reports", btok, bad), 400, "bad_signature")
	for _, edit := range []func(map[string]any){
		func(m map[string]any) { m["category"] = 6 },
		func(m map[string]any) { m["note"] = " spam" },
		func(m map[string]any) { m["note"] = "a\u202eb" },
		func(m map[string]any) { m["note"] = strings.Repeat("x", 281) },
		func(m map[string]any) { m["reported_account_ids"] = []ids.ID{} },
		func(m map[string]any) { m["reported_account_ids"] = []ids.ID{ben.account} },
		func(m map[string]any) { m["reported_account_ids"] = []ids.ID{ana.account, ana.account} },
		func(m map[string]any) { m["items"] = []any{} },
		func(m map[string]any) { m["items"] = []any{items[1]} }, // no chosen item
		func(m map[string]any) { m["report_id"] = ids.NewV4() },
		func(m map[string]any) { m["manifest_sig"] = b(make([]byte, 63)) },
	} {
		m := reportBody(ben, bd, c.id, 2, "spam", []ids.ID{ana.account}, items, now)
		edit(m)
		e.want(e.call("POST", "/v1/reports", btok, m), 400, "malformed")
	}
	if n := e.count(`SELECT count(*) FROM reports`); n != 1 {
		t.Fatalf("%d reports stored", n)
	}
	// 10 a day; at most one owner push per 10 minutes.
	for i := 0; i < 9; i++ {
		m := reportBody(ben, bd, c.id, 6-1, "", []ids.ID{ana.account}, items[:1], now.Add(time.Duration(i+1)*time.Millisecond))
		e.want(e.call("POST", "/v1/reports", btok, m), 202, "")
	}
	e.noPush()
	m := reportBody(ben, bd, c.id, 5, "", []ids.ID{ana.account}, items[:1], now.Add(time.Second))
	e.want(e.call("POST", "/v1/reports", btok, m), 429, "rate_limited")

	// reports list: category 1, then 2, then the rest; oldest first.
	out := e.mustOps("reports", "list")
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) != 12 || !strings.HasPrefix(lines[1], id.String()) || !strings.Contains(lines[1], "@ben") || !strings.Contains(lines[1], "@ana") ||
		lines[11] != "10 reports" {
		t.Fatalf("list:\n%s", out)
	}
	// reports show: verified items in sender_ts order with safe output; an
	// item that does not verify shows no text.
	out = e.mustOps("reports", "show", id.String())
	for _, want := range []string{"Selected by the reporter. Messages may be missing.", "Note: spam", "Reporter: @ben",
		`[chosen] @ana`, `See you at 8\u{202E}`, "[context] @ben", "    context", "[context] Could not be verified",
		"Reported: @ana", "banned: false", "reports naming it in the last 90 days: 10 open"} {
		if !strings.Contains(out, want) {
			t.Fatalf("show lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "never said") || strings.Contains(out, "\u202e") {
		t.Fatalf("show printed unverified or unsafe text:\n%s", out)
	}
	if strings.Index(out, "[context] @ben") > strings.Index(out, "[chosen] @ana") {
		t.Fatal("items are not in sender_ts order")
	}
	// The reminder: one "Report waiting" push per report still open after
	// 20 hours, at most once.
	e.clock.Advance(20 * time.Hour)
	e.run("report_reminder")
	e.bindAlive(otok)
	reminders := e.pushes()
	if len(reminders) != 10 { // the 10 open reports, one push each
		t.Fatalf("%d reminders", len(reminders))
	}
	for _, p := range reminders {
		if p.aps["alert"].(map[string]any)["body"] != "Report waiting" {
			t.Fatalf("%s", p.N.Payload)
		}
	}
	e.run("report_reminder")
	e.noPush()

	// Closing as banned is refused while nobody is banned. A ban needs a
	// rule and a report or a reason; a report that does not name the
	// account, or whose chosen items are not its messages, bans nobody.
	if _, err := e.ops("reports", "close", id.String(), "--outcome", "banned"); err == nil {
		t.Fatal("closed as banned with nobody banned")
	}
	for _, args := range [][]string{
		{"ban", "@ana"},
		{"ban", "@ana", "--rule", "2"},
		{"ban", "@ana", "--rule", "12", "--reason", "account"},
		{"ban", "@ana", "--rule", "2", "--report", id.String(), "--reason", "account"},
		{"ban", "@ben", "--rule", "2", "--report", id.String()},
		{"ban", "@nobody", "--rule", "2", "--reason", "account"},
	} {
		if _, err := e.ops(args...); err == nil {
			t.Fatalf("%v succeeded", args)
		}
	}
	if e.count(`SELECT count(*) FROM accounts WHERE banned_at IS NOT NULL`) != 0 || e.bucket.Has("banned/"+ana.account.String()+".json") {
		t.Fatal("a refused ban changed something")
	}
	// The bucket does not confirm: nothing changes.
	e.bucket.Fail = func(op, key string) error {
		if op == "put" {
			return context.DeadlineExceeded
		}
		return nil
	}
	if _, err := e.ops("ban", "@ana", "--rule", "2", "--report", id.String()); err == nil {
		t.Fatal("banned without the list object")
	}
	e.bucket.Fail = nil
	if e.count(`SELECT count(*) FROM accounts WHERE banned_at IS NOT NULL`) != 0 {
		t.Fatal("banned without the list object")
	}
	// The ban. Ana's stream closes; her pending pushes go; her session is
	// restricted; her inviter... (she has none); tombstones for her passkey.
	c.say(ben, btok, protocol.NotifyNormal)
	as := e.open(atok, int64(e.count(`SELECT last_q FROM device_queues WHERE device_id = $1`, ad.id)), true)
	as.want("meta")
	out = e.mustOps("ban", "@ana", "--rule", "2", "--report", id.String())
	if !strings.Contains(out, "banned (rule 2)") {
		t.Fatal(out)
	}
	as.want("revoked")
	e.noPush()
	raw, err := e.bucket.Get(context.Background(), "banned/"+ana.account.String()+".json")
	if err != nil {
		t.Fatal(err)
	}
	var obj map[string]any
	_ = json.Unmarshal(raw, &obj)
	if obj["v"] != float64(1) || obj["rule"] != float64(2) || obj["handle"] != "ana" || len(obj["tags"].([]any)) != 1 || obj["account_id"] != ana.account.String() {
		t.Fatalf("%s", raw)
	}
	if e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, ana.account) != 1 ||
		e.count(`SELECT count(*) FROM sanctions WHERE account_id = $1 AND kind = 'ban' AND rule = 2`, ana.account) != 1 ||
		e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND invite_hold AND ban_rule = 2`, ana.account) != 1 {
		t.Fatal("the ban is incomplete")
	}
	e.want(e.call("POST", "/v1/bundles", atok, map[string]any{}), 403, "account_banned")
	r = e.want(e.call("GET", "/v1/account/status", atok, nil), 200, "")
	if since, ok := r.Body["since"].(float64); r.Body["state"] != "banned" || r.Body["rule"] != float64(2) || !ok || int64(since) <= 0 || int64(since) > e.clock.Now().UnixMilli() {
		t.Fatalf("%v", r.Body)
	}
	// Idempotent; and the tombstone refuses the same passkey a new account.
	if out = e.mustOps("ban", "@ana", "--rule", "2", "--report", id.String()); !strings.Contains(out, "already banned") {
		t.Fatal(out)
	}
	// Now the report closes as banned; a hold keeps it past 90 days.
	e.mustOps("reports", "close", id.String(), "--outcome", "banned", "--note", "rule 2")
	e.mustOps("reports", "hold", id.String(), "on", "--reason", "lawyer")
	if out = e.mustOps("reports", "list"); !strings.Contains(out, "closed") || !strings.Contains(out, "hold") {
		t.Fatalf("a held report is not listed:\n%s", out)
	}
	if n := e.count(`SELECT count(*) FROM ops_log`); n != 5 { // moderators add, show, ban (the repeat changed nothing), close, hold
		t.Fatalf("%d ops_log rows", n)
	}
	if n := e.count(`SELECT count(*) FROM ops_log WHERE note LIKE '%See you%'`); n != 0 {
		t.Fatal("ops_log holds message text")
	}
	// status: counts, and the ban list against the database.
	out = e.mustOps("status")
	for _, want := range []string{"open reports 9", "held reports 1", "bans: 1 objects, 0 problems", "tick"} {
		if !strings.Contains(out, want) {
			t.Fatalf("status lacks %q:\n%s", want, out)
		}
	}
	_ = e.bucket.Put(context.Background(), "banned/"+ben.account.String()+".json", []byte(`{}`))
	if out = e.mustOps("status"); !strings.Contains(out, "banned/ object without a ban: "+ben.account.String()) {
		t.Fatalf("status missed a half-finished ban:\n%s", out)
	}
	_ = e.bucket.Delete(context.Background(), "banned/"+ben.account.String()+".json")
	// Retention: 90 days from receipt, except a report on hold; 7 days
	// after the hold is lifted.
	e.clock.Advance(91 * 24 * time.Hour)
	e.run("expire_reports")
	if n := e.count(`SELECT count(*) FROM reports`); n != 1 {
		t.Fatalf("%d reports after 90 days, want the held one", n)
	}
	e.mustOps("reports", "hold", id.String(), "off", "--reason", "released")
	e.run("expire_reports")
	if n := e.count(`SELECT count(*) FROM reports`); n != 1 {
		t.Fatal("a released report went before 7 days")
	}
	e.clock.Advance(7*24*time.Hour + time.Second)
	e.run("expire_reports")
	// The standing ban rests on it (mod-notices: report_holds), at most 180
	// days after the ban.
	if n := e.count(`SELECT count(*) FROM reports`); n != 1 {
		t.Fatal("a report a ban rests on went")
	}
	e.clock.Advance(83 * 24 * time.Hour)
	e.run("expire_mod_events")
	e.run("expire_reports")
	if n := e.count(`SELECT count(*) FROM reports`); n != 0 {
		t.Fatal("a released report stayed")
	}
	// Unban: the object, the ban and the tombstones go; the hold stays.
	e.mustOps("unban", ana.account.String())
	if e.bucket.Has("banned/"+ana.account.String()+".json") || e.count(`SELECT count(*) FROM tombstones`) != 0 ||
		e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL AND invite_hold`, ana.account) != 1 {
		t.Fatal("the unban is incomplete")
	}
	_ = anaPK
	// away and gate.
	e.mustOps("away", e.clock.Now().Add(time.Hour).Format(time.RFC3339))
	if e.count(`SELECT count(*) FROM settings WHERE away_until IS NOT NULL`) != 1 {
		t.Fatal("away not set")
	}
	e.mustOps("away", "off")
	e.exec(`UPDATE settings SET invite_gate = true`)
	e.mustOps("gate", "off")
	if e.count(`SELECT count(*) FROM settings WHERE NOT invite_gate AND away_until IS NULL`) != 1 {
		t.Fatal("gate or away")
	}
	if _, err := e.ops("nope"); err == nil {
		t.Fatal("an unknown command succeeded")
	}
}

// Review N20: an edit is a control envelope (protocol §8), so its evidence
// verifies with class control: moderation sees the abusive edit, not only
// the harmless original, and a ban can rest on it. An edit under a message
// header, or a text under a control header, never verifies.
func TestReportEditedMessage(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.mustOps("moderators", "add", "@owner")
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)

	now := e.clock.Now()
	original := []byte(`{"t":"text","text":"See you at 8"}`)
	ho, so := header(ana, ad, ben.account, c.id, now.Add(-2*time.Minute), original)
	target := ids.NewV7(now.Add(-2 * time.Minute)) // the edit names the original's client id
	edit := []byte(`{"t":"edit","target":"` + target.String() + `","mode":"text","text":"an abusive edit"}`)
	he, se := headerOf(protocol.ClassControl, protocol.NotifyNone, ana, ad, ben.account, c.id, now.Add(-time.Minute), edit)
	wrongEdit, sw := header(ana, ad, ben.account, c.id, now.Add(-time.Minute+time.Millisecond), edit)
	asControl := []byte(`{"t":"text","text":"text in a control header"}`)
	hc, sc := headerOf(protocol.ClassControl, protocol.NotifyNone, ana, ad, ben.account, c.id, now.Add(-time.Minute+2*time.Millisecond), asControl)
	items := []map[string]any{
		item("chosen", ho, original, so),
		item("chosen", he, edit, se),
		item("context", wrongEdit, edit, sw),
		item("context", hc, asControl, sc),
	}
	body := reportBody(ben, bd, c.id, 2, "", []ids.ID{ana.account}, items, now)
	id := body["report_id"].(ids.ID)
	e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	out := e.mustOps("reports", "show", id.String())
	for _, want := range []string{"See you at 8", "Edit: an abusive edit"} {
		if !strings.Contains(out, want) {
			t.Fatalf("show lacks %q:\n%s", want, out)
		}
	}
	if strings.Count(out, "Edit: an abusive edit") != 1 || strings.Contains(out, "text in a control header") ||
		strings.Count(out, "Could not be verified") != 2 {
		t.Fatalf("a header of the wrong class verified:\n%s", out)
	}
	// A ban can rest on the edit alone.
	only := reportBody(ben, bd, c.id, 2, "", []ids.ID{ana.account}, []map[string]any{item("chosen", he, edit, se)}, now.Add(time.Millisecond))
	e.want(e.call("POST", "/v1/reports", btok, only), 202, "")
	if out := e.mustOps("ban", "@ana", "--rule", "2", "--report", only["report_id"].(ids.ID).String()); !strings.Contains(out, "banned (rule 2)") {
		t.Fatal(out)
	}
}

// Audit 2026-12-08: every kind a client can report verifies, each on its
// own as the chosen item, and can support a ban: text, card, media and file
// (class message) and edit (class control). A file once printed "Could not
// be verified" whatever its signature.
func TestReportEveryKind(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.mustOps("moderators", "add", "@owner")
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)

	ref := `"id":"018f2f6e-0000-7000-8000-000000000001","key":"` + strings.Repeat("A", 43) + `","sha256":"` + strings.Repeat("A", 43) + `","size":10,"expires_at":5`
	target := ids.NewV7(e.clock.Now().Add(-time.Hour))
	kinds := []struct {
		name  string
		class uint8
		body  string
		shows []string
	}{
		{"text", protocol.ClassMessage, `{"t":"text","text":"plain words"}`, []string{"plain words"}},
		{"card", protocol.ClassMessage, `{"t":"card","url":"https://example.com/a","title":"A title","text":"look"}`, []string{"title: A title", "look"}},
		{"media", protocol.ClassMessage, `{"t":"media","items":[{` + ref + `,"type":"image/jpeg","w":1,"h":1}],"text":"a caption"}`,
			[]string{"Attachment (not shown): media", "a caption"}},
		{"file", protocol.ClassMessage, `{"t":"file","file":{` + ref + `,"type":"application/pdf","name":"Q3 report.pdf"},"text":"numbers"}`,
			[]string{"Attachment (not shown): file application/pdf", "File name: Q3 report.pdf", "numbers"}},
		{"edit", protocol.ClassControl, `{"t":"edit","target":"` + target.String() + `","mode":"text","text":"edited words"}`, []string{"Edit: edited words"}},
	}
	for i, k := range kinds {
		now := e.clock.Now()
		body := []byte(k.body)
		notify := protocol.NotifyNormal
		if k.class == protocol.ClassControl {
			notify = protocol.NotifyNone
		}
		h, sig := headerOf(k.class, uint8(notify), ana, ad, ben.account, c.id, now.Add(-time.Duration(i+1)*time.Second), body)
		req := reportBody(ben, bd, c.id, 2, "", []ids.ID{ana.account}, []map[string]any{item("chosen", h, body, sig)}, now.Add(time.Duration(i)*time.Millisecond))
		id := req["report_id"].(ids.ID)
		e.want(e.call("POST", "/v1/reports", btok, req), 202, "")
		out := e.mustOps("reports", "show", id.String())
		if strings.Contains(out, "Could not be verified") {
			t.Fatalf("%s: did not verify:\n%s", k.name, out)
		}
		for _, want := range k.shows {
			if !strings.Contains(out, want) {
				t.Fatalf("%s: show lacks %q:\n%s", k.name, want, out)
			}
		}
	}
	// The file alone supports a ban.
	now := e.clock.Now()
	file := []byte(kinds[3].body)
	h, sig := header(ana, ad, ben.account, c.id, now.Add(-time.Minute), file)
	only := reportBody(ben, bd, c.id, 2, "", []ids.ID{ana.account}, []map[string]any{item("chosen", h, file, sig)}, now.Add(time.Second))
	e.want(e.call("POST", "/v1/reports", btok, only), 202, "")
	if out := e.mustOps("ban", "@ana", "--rule", "2", "--report", only["report_id"].(ids.ID).String()); !strings.Contains(out, "banned (rule 2)") {
		t.Fatal(out)
	}
}

// Review round 2: a used invite keeps no link to a deleted account. The
// invitee's deletion clears used_by; the inviter's takes its invites.
func TestDeletionClearsInviteLinks(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, apk, atok := e.signUp("ana")
	ana.first(atok)
	e.clock.Advance(7 * 24 * time.Hour)
	e.bindAlive(atok)
	mint := func() string {
		r := e.want(e.idem("POST", "/v1/invites", atok, ids.NewV7(e.clock.Now()), map[string]any{}), 200, "")
		return e.secret(r.Body["code"].(string))
	}
	e.gateOn()
	first, second := mint(), mint()
	ben, _ := e.appleSignUp(subA, first)
	e.setHandle(ben, "ben")
	cat, _ := e.appleSignUp(subB, second)
	e.setHandle(cat, "cat")
	benID := e.accountID(ben)
	if e.count(`SELECT count(*) FROM invites WHERE inviter = $1 AND used_by = $2`, ana.account, benID) != 1 {
		t.Fatal("the redemption was not recorded")
	}
	// Ben deletes his account: the invite he used forgets him.
	e.appleReauth(subA, ben)
	e.want(e.call("POST", "/v1/account/delete", ben, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM invites WHERE used_by = $1`, benID) != 0 {
		t.Fatal("a used invite still names its deleted invitee")
	}
	// Ana deletes hers: every invite she minted goes, used or not.
	e.passkeyReauth(apk, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if e.count(`SELECT count(*) FROM invites WHERE inviter = $1`, ana.account) != 0 {
		t.Fatal("a deleted inviter's used invites stayed")
	}
}

// Moderation 7.5: an account that deletes itself while an open report
// names it leaves a pending case; a ban turns it into tombstones.
func TestPendingCase(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	now := e.clock.Now()
	text := []byte(`{"t":"text","text":"bad"}`)
	h1, s1 := header(ana, ad, ben.account, c.id, now, text)
	body := reportBody(ben, bd, c.id, 3, "", []ids.ID{ana.account}, []map[string]any{item("chosen", h1, text, s1)}, now)
	e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	id := body["report_id"].(ids.ID)
	e.passkeyReauth(anaPK, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	// The handle only as its keyed hash (review round 2), never the text.
	m := hmac.New(sha256.New, e.cfg.TombstoneKey)
	m.Write([]byte("plain-case-handle-v1\x00ana"))
	handleTag := m.Sum(nil)
	if n := e.count(`SELECT count(*) FROM pending_cases WHERE account_id = $1 AND handle IS NULL AND handle_tag = $2 AND cardinality(tags) = 1`, ana.account, handleTag); n != 1 {
		t.Fatal("no pending case, or its handle is kept as text")
	}
	// A case an older build wrote with the handle's text (the deploy
	// overlap): the daily job hashes it.
	e.exec(`UPDATE pending_cases SET handle = 'ana', handle_tag = NULL WHERE account_id = $1`, ana.account)
	// The daily job keeps it while an open report names the account.
	e.run("expire_reports")
	if n := e.count(`SELECT count(*) FROM pending_cases WHERE handle IS NULL AND handle_tag = $1`, handleTag); n != 1 {
		t.Fatal("the job left a case's handle as text")
	}
	if e.count(`SELECT count(*) FROM pending_cases`) != 1 {
		t.Fatal("the job removed a case an open report names")
	}
	// A deleted account needs --report; the item still verifies from the
	// kept list history, and the ban proceeds with the case's tags.
	if _, err := e.ops("ban", ana.account.String(), "--rule", "3", "--reason", "account"); err == nil {
		t.Fatal("a deleted account was banned without a report")
	}
	out := e.mustOps("reports", "show", id.String())
	if !strings.Contains(out, "[chosen] deleted account") || !strings.Contains(out, "    bad") {
		t.Fatalf("%s", out)
	}
	e.mustOps("ban", ana.account.String(), "--rule", "3", "--report", id.String())
	if e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, ana.account) != 1 || e.count(`SELECT count(*) FROM pending_cases`) != 0 ||
		!e.bucket.Has("banned/"+ana.account.String()+".json") {
		t.Fatal("the ban of a deleted account is incomplete")
	}
	raw, _ := e.bucket.Get(context.Background(), "banned/"+ana.account.String()+".json")
	var obj map[string]any
	_ = json.Unmarshal(raw, &obj)
	if obj["handle"] != "" || obj["handle_tag"] != b(handleTag) {
		t.Fatalf("the ban object of a deleted account: %s", raw)
	}
	if out = e.mustOps("ban", ana.account.String(), "--rule", "3", "--report", id.String()); !strings.Contains(out, "already banned") {
		t.Fatal(out)
	}
	// A case with no open report goes with the job.
	e.exec(`INSERT INTO pending_cases (account_id, tags, created_at) VALUES ($1, '{}', $2)`, ids.NewV4(), now)
	e.run("expire_reports")
	if e.count(`SELECT count(*) FROM pending_cases`) != 0 {
		t.Fatal("a case nobody reports stayed")
	}
	// Unban works for a deleted account too.
	e.mustOps("unban", ana.account.String())
	if e.count(`SELECT count(*) FROM tombstones`) != 0 || e.bucket.Has("banned/"+ana.account.String()+".json") {
		t.Fatal("unban of a deleted account")
	}
}

// Operations 7.3 and 7.4: how the server knows its database, and the
// restore step.
func TestRestoreStep(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.friends(ana, ben, cat)
	c := e.dmChat(ana, ad, ben)
	e.registerPush(btok, 0xb0, false)
	c.say(ana, atok, protocol.NotifyNormal)
	c.say(ana, atok, protocol.NotifyNormal)
	ctx := context.Background()
	host := dbHost(t, e)
	if e.count(`SELECT count(*) FROM server_state WHERE restore_id IS NULL AND seq_floor = 0`) != 1 {
		t.Fatal("no server_state row on a new database")
	}
	// An ordinary restart changes nothing and serves.
	e.restart(nil)
	e.want(e.call("GET", "/v1/queue", btok, nil), 200, "")
	e.run("tick")

	// Another database host without the runbook's id: the listener stays
	// closed and readyz says db_changed. PLAIN_DB_MOVED accepts the name.
	e.exec(`UPDATE server_state SET db_host = 'elsewhere'`)
	e.restart(nil)
	if r := e.call("GET", "/v1/queue", btok, nil); r.Status != 503 {
		t.Fatalf("served a changed database: %d", r.Status)
	}
	ready := e.call("GET", "/readyz", "", nil)
	if ready.Status != 503 || !strings.Contains(mustJSON(ready.Body), "db_changed") {
		t.Fatalf("readyz %d %v", ready.Status, ready.Body)
	}
	e.restart(func(c *config.Config) { c.DBMoved = host })
	e.want(e.call("GET", "/v1/queue", btok, nil), 200, "")

	// What happened after the restore point, known only to the list: Cat
	// deleted her account, Ana was banned, and an unban of Ben (the
	// restored database still has him banned).
	_ = e.bucket.Put(ctx, "deleted/"+cat.account.String()+".json", []byte(`{"v":1,"account_id":"`+cat.account.String()+`","at":1,"token_hash":"`+b(make([]byte, 32))+`"}`))
	gone := ids.NewV4()
	_ = e.bucket.Put(ctx, "deleted/"+gone.String()+".json", []byte(`{"v":1,"account_id":"`+gone.String()+`","at":1,"token_hash":null}`))
	tag := make([]byte, 32)
	tag[0] = 9
	_ = e.bucket.Put(ctx, "banned/"+ana.account.String()+".json", []byte(`{"v":1,"account_id":"`+ana.account.String()+`","at":1700000000000,"rule":4,"handle":"ana","tags":["`+b(tag)+`"]}`))
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 1 WHERE id = $1`, ben.account, e.clock.Now())
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3)`, []byte("stale"), ben.account, e.clock.Now())
	seqBefore := e.count(`SELECT last_seq FROM conversations WHERE id = $1`, c.id)

	// A restore id that is not a UUID, or a database older than 34 days:
	// refused, nothing served, nothing changed.
	e.restart(func(c *config.Config) { c.RestoreID = "nope"; c.DBMoved = host })
	if r := e.call("GET", "/readyz", "", nil); !strings.Contains(mustJSON(r.Body), "restore_failed") {
		t.Fatalf("%v", r.Body)
	}
	rid := ids.NewV4()
	e.exec(`UPDATE server_state SET tick = $1`, e.clock.Now().Add(-35*24*time.Hour))
	e.restart(func(c *config.Config) { c.RestoreID = rid.String() })
	if r := e.call("GET", "/readyz", "", nil); !strings.Contains(mustJSON(r.Body), "restore_too_old") {
		t.Fatalf("%v", r.Body)
	}
	if e.count(`SELECT count(*) FROM sessions`) == 0 || e.count(`SELECT count(*) FROM restores`) != 0 {
		t.Fatal("a refused restore changed the database")
	}
	e.exec(`UPDATE server_state SET tick = $1`, e.clock.Now().Add(-33*24*time.Hour))

	// The restore step.
	e.restart(func(c *config.Config) { c.RestoreID = rid.String() })
	if r := e.call("GET", "/readyz", "", nil); r.Status != 200 {
		t.Fatalf("readyz after the restore step: %d %v", r.Status, r.Body)
	}
	// Bans: the objects are the truth.
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND ban_rule = 4 AND banned_at = $2 AND invite_hold`, ana.account, time.UnixMilli(1700000000000)) != 1 ||
		e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1 AND tag = $2`, ana.account, tag) != 1 ||
		e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL`, ben.account) != 1 ||
		e.count(`SELECT count(*) FROM tombstones`) != 1 {
		t.Fatal("bans do not equal the list")
	}
	// Deletions: no listed id has an account row; every object has its row.
	if e.count(`SELECT count(*) FROM accounts WHERE id = $1`, cat.account) != 0 ||
		e.count(`SELECT count(*) FROM deletion_list WHERE account_id = ANY($1)`, []ids.ID{cat.account, gone}) != 2 ||
		e.count(`SELECT count(*) FROM deletion_list WHERE account_id = $1 AND token_hash = $2`, cat.account, make([]byte, 32)) != 1 {
		t.Fatal("deletions do not equal the list")
	}
	// Everyone is signed out; nothing is delivered; no push token.
	for _, q := range []string{`sessions`, `auth_challenges`, `idempotency_keys`, `queue_rows`, `device_queues`, `push_jobs`, `push_rows`, `visible`} {
		if n := e.count(`SELECT count(*) FROM ` + q); n != 0 {
			t.Fatalf("%d rows left in %s", n, q)
		}
	}
	if e.count(`SELECT count(*) FROM devices WHERE signed_out_at IS NULL OR push_token IS NOT NULL`) != 0 ||
		e.count(`SELECT count(*) FROM prekeys WHERE retired_at IS NULL`) != 0 {
		t.Fatal("a device can still receive")
	}
	e.want(e.call("GET", "/v1/queue", btok, nil), 401, "session_invalid")
	// seq is raised: k = 1, the low 40 bits kept; recorded.
	if got := e.count(`SELECT last_seq FROM conversations WHERE id = $1`, c.id); got != 1<<40+seqBefore {
		t.Fatalf("last_seq %d, want %d", got, 1<<40+seqBefore)
	}
	if e.count(`SELECT count(*) FROM restores WHERE restore_id = $1 AND k = 1`, rid) != 1 ||
		e.count(`SELECT count(*) FROM server_state WHERE restore_id = $1 AND seq_floor = $2`, rid, int64(1)<<40) != 1 ||
		!e.bucket.Has("restores/"+rid.String()+".json") {
		t.Fatal("the restore is not recorded")
	}
	// The same id again is an ordinary start; a second restore counts 2.
	e.restart(func(c *config.Config) { c.RestoreID = rid.String() })
	if e.count(`SELECT count(*) FROM restores`) != 1 {
		t.Fatal("the restore step ran twice for one id")
	}
	rid2 := ids.NewV4()
	e.restart(func(c *config.Config) { c.RestoreID = rid2.String() })
	if got := e.count(`SELECT last_seq FROM conversations WHERE id = $1`, c.id); got != 2<<40+seqBefore {
		t.Fatalf("last_seq after a second restore: %d", got)
	}
	// A conversation created from now on starts at the floor.
	dan, _, dtok := e.signUp("dan")
	dd := dan.first(dtok)
	eve, _, etok := e.signUp("eve")
	eve.first(etok)
	conv := protocol.DMConversationID(dan.account, eve.account)
	cbody, _ := e.signCommit(dd, &protocol.Commit{Conversation: conv, Kind: protocol.KindDM, Op: protocol.OpCreate,
		ActorAccount: dan.account, Members: members(admin(dan.account), admin(eve.account))})
	r := e.want(e.call("POST", "/v1/conversations/"+conv.String()+"/commits", dtok, cbody), 200, "")
	if r.Body["seq"] != float64(2<<40+1) {
		t.Fatalf("a new conversation's first seq: %v", r.Body["seq"])
	}
	_ = bd
}

// dbHost is the host name in the test database's URL.
func dbHost(t *testing.T, e *env) string {
	t.Helper()
	return e.app.Pool.Config().ConnConfig.Host
}

// ban-notes: the count of ban rows with a note, then one line per free-text
// note, read in one read-only transaction that writes nothing anywhere.
func TestBanNotes(t *testing.T) {
	e := newEnv(t)
	now := e.clock.Now()
	const acc = "00000000-0000-7000-8000-000000000001"
	e.exec(`INSERT INTO ops_log (at, command, account_id, rule, note) VALUES
		($1, 'ban', $2::uuid, 3, 'spam ring'),
		($1, 'ban', NULL, NULL, $3),
		($1, 'ban', $2::uuid, 3, 'account'),
		($1, 'ban', $2::uuid, 3, 'comments'),
		($1, 'ban', $2::uuid, 3, NULL),
		($1, 'unban', $2::uuid, NULL, 'free words'),
		($1, 'comments host off', NULL, NULL, 'x')`,
		now, acc, "line one\nline two")
	var spam, lines2 int64
	if err := e.app.Pool.QueryRow(context.Background(), `SELECT
		(SELECT id FROM ops_log WHERE note = 'spam ring'), (SELECT id FROM ops_log WHERE note LIKE 'line one%')`).Scan(&spam, &lines2); err != nil {
		t.Fatal(err)
	}
	at := now.UTC().Format(time.RFC3339)
	want := "ban notes: 4 ban rows with a note, 2 of them free text (not account or comments)\n" +
		fmt.Sprintf("  %d  %s  %s  rule 3  \"spam ring\"\n", spam, at, acc) +
		fmt.Sprintf("  %d  %s  -  rule -  \"line one\\nline two\"\n", lines2, at)

	// Any bucket call fails the command, and is counted.
	var bucketCalls atomic.Int32
	e.bucket.Fail = func(op, key string) error {
		bucketCalls.Add(1)
		return errors.New("ban-notes touched the bucket")
	}
	defer func() { e.bucket.Fail = nil }()
	state := func() string {
		var s string
		if err := e.app.Pool.QueryRow(context.Background(), `SELECT count(*)::text || ':' ||
			coalesce(md5(jsonb_agg(to_jsonb(l) ORDER BY l.id)::text), '') FROM ops_log l`).Scan(&s); err != nil {
			t.Fatal(err)
		}
		return s
	}
	before := state()
	if out := e.mustOps("ban-notes"); out != want {
		t.Fatalf("output:\n%s\nwant:\n%s", out, want)
	}
	// With --database (another database, read only): the same answer.
	var roOut bytes.Buffer
	ro := &ops.Env{Pool: e.app.Pool, Bucket: e.bucket, Clock: e.clock, Auth: e.app.Auth, Out: &roOut, Warn: io.Discard, ReadOnly: true, ServerEnv: "prod"}
	if err := ro.Run(context.Background(), []string{"ban-notes"}); err != nil || roOut.String() != want {
		t.Fatalf("read-only ban-notes: %v\n%s", err, roOut.String())
	}
	if after := state(); after != before {
		t.Fatalf("ops_log changed: %s -> %s", before, after)
	}

	// It takes no argument and no flag.
	for _, args := range [][]string{{"ban-notes", "--json"}, {"ban-notes", "extra"}, {"ban-notes", "--limit", "1"}, {"ban-notes", "--silent"}} {
		if out, err := e.ops(args...); err == nil {
			t.Fatalf("%v was accepted:\n%s", args, out)
		}
	}
	if after := state(); after != before {
		t.Fatal("a refused ban-notes wrote")
	}

	e.exec(`DELETE FROM ops_log WHERE command = 'ban' AND note IS NOT NULL`)
	before = state()
	if out := e.mustOps("ban-notes"); out != "ban notes: 0 ban rows with a note, 0 of them free text (not account or comments)\n" {
		t.Fatalf("empty output: %q", out)
	}
	if after := state(); after != before {
		t.Fatal("ban-notes with no notes wrote")
	}
	// No run, refused ones included, touched the bucket.
	if n := bucketCalls.Load(); n != 0 {
		t.Fatalf("%d bucket calls", n)
	}
}

// reconcile_bans: the database is the truth about banned/ objects outside a
// restore. A stale PUT or DELETE that lands after a later ban or unban (an
// attempt that stalled after its fence) is put right where the database
// records the ban; a deleted account without tombstones, whose object may be
// its ban's only record, is never touched.
func TestBanObjectsReconcile(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ctx := context.Background()
	ana, _, _ := e.signUp("ana")
	key := func(id ids.ID) string { return "banned/" + id.String() + ".json" }
	get := func(id ids.ID) []byte {
		t.Helper()
		raw, err := e.bucket.Get(ctx, key(id))
		if err != nil {
			t.Fatalf("object %s: %v", id, err)
		}
		return raw
	}
	type object struct {
		V         int      `json:"v"`
		AccountID string   `json:"account_id"`
		At        int64    `json:"at"`
		Rule      int      `json:"rule"`
		Handle    string   `json:"handle"`
		Tags      []string `json:"tags"`
	}
	decode := func(raw []byte) (o object) {
		t.Helper()
		if err := json.Unmarshal(raw, &o); err != nil {
			t.Fatal(err)
		}
		return o
	}
	encode := func(o object) []byte {
		if o.Tags == nil {
			o.Tags = []string{}
		}
		raw, _ := json.Marshal(o)
		return raw
	}
	bannedAt := func() int64 {
		t.Helper()
		var at time.Time
		if err := e.app.Pool.QueryRow(ctx, `SELECT banned_at FROM accounts WHERE id = $1`, ana.account).Scan(&at); err != nil {
			t.Fatal(err)
		}
		return at.UnixMilli()
	}
	// The ban record the job must never change: sanctions, tombstones, bans.
	record := func() string {
		t.Helper()
		var s string
		if err := e.app.Pool.QueryRow(ctx, `SELECT coalesce(md5((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM sanctions x)::text), '') || ':' ||
			coalesce(md5((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.tag) FROM tombstones t)::text), '') || ':' ||
			coalesce(md5((SELECT jsonb_agg(jsonb_build_array(a.id, a.banned_at, a.ban_rule) ORDER BY a.id) FROM accounts a)::text), '')`).Scan(&s); err != nil {
			t.Fatal(err)
		}
		return s
	}
	// changes runs the job and returns the bucket writes it made.
	changes := func() []string {
		t.Helper()
		e.bucket.Calls = nil
		e.run("reconcile_bans")
		var out []string
		for _, c := range e.bucket.Calls {
			if strings.HasPrefix(c, "put ") || strings.HasPrefix(c, "delete ") {
				out = append(out, c)
			}
		}
		return out
	}
	// A ban again names the last ban decision's revision (--rev).
	reban := func(rule string) {
		t.Helper()
		var h struct {
			BanRev int `json:"ban_rev"`
		}
		if err := json.Unmarshal([]byte(e.mustOps("account", "history", ana.account.String(), "--json")), &h); err != nil {
			t.Fatal(err)
		}
		e.mustOps("ban", "@ana", "--rule", rule, "--reason", "account", "--rev", fmt.Sprint(h.BanRev))
	}

	// 1. A stale PUT after an unban: the object goes, the database stays.
	e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	old := get(ana.account)
	e.mustOps("unban", ana.account.String())
	_ = e.bucket.Put(ctx, key(ana.account), old)
	before := record()
	if c := changes(); len(c) != 1 || c[0] != "delete "+key(ana.account) || e.bucket.Has(key(ana.account)) || record() != before {
		t.Fatalf("a stale object after an unban: %v", c)
	}

	// 2. A stale DELETE after a ban: the object comes back from the database.
	e.clock.Advance(time.Minute)
	reban("3")
	want := get(ana.account)
	_ = e.bucket.Delete(ctx, key(ana.account))
	if c := changes(); len(c) != 1 || !bytes.Equal(get(ana.account), want) {
		t.Fatalf("rewritten object %s, want %s (%v)", get(ana.account), want, c)
	}
	if o := decode(want); o.At != bannedAt() || o.Rule != 3 || o.Handle != "ana" {
		t.Fatalf("the ban's object %+v, banned_at %d", o, bannedAt())
	}

	// 3. A stale PUT of an earlier ban: the standing ban's time and rule win,
	// each on its own.
	for _, wrong := range []func(*object){func(o *object) { o.Rule = 9 }, func(o *object) { o.At-- }} {
		o := decode(want)
		wrong(&o)
		_ = e.bucket.Put(ctx, key(ana.account), encode(o))
		if c := changes(); len(c) != 1 || !bytes.Equal(get(ana.account), want) {
			t.Fatalf("an object off by one field stayed: %s (%v)", get(ana.account), c)
		}
	}
	e.mustOps("unban", ana.account.String())
	e.clock.Advance(time.Minute)
	reban("5")
	_ = e.bucket.Put(ctx, key(ana.account), want)
	if c := changes(); len(c) != 1 {
		t.Fatalf("an earlier ban's object: %v", c)
	}
	if o := decode(get(ana.account)); o.At != bannedAt() || o.Rule != 5 {
		t.Fatalf("object %+v after a stale earlier ban, banned_at %d", o, bannedAt())
	}

	// 4. A correct object is left alone: no bucket write at all.
	if c := changes(); len(c) != 0 {
		t.Fatalf("a correct object was written: %v", c)
	}
	// A restore brought back a tombstone whose method the account lost: the
	// object must keep its tag (the next restore rebuilds the tombstones
	// from it), so it is written with it, and the method tags stay.
	extra := bytes.Repeat([]byte{0x3C}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now())`, extra, ana.account)
	methods := decode(get(ana.account)).Tags
	if c := changes(); len(c) != 1 {
		t.Fatalf("an object without a tombstone's tag: %v", c)
	}
	if o := decode(get(ana.account)); !slices.Contains(o.Tags, b(extra)) || len(o.Tags) != len(methods)+1 || o.Rule != 5 {
		t.Fatalf("object %+v after a restored tombstone", o)
	}
	if c := changes(); len(c) != 0 {
		t.Fatalf("the repaired object was written again: %v", c)
	}

	// 5. Deleted accounts (no accounts row), built in SQL.
	t1, t2 := e.clock.Now().Add(-2*time.Hour), e.clock.Now().Add(-time.Hour)
	obj := func(id ids.ID, at time.Time, rule int) []byte {
		return encode(object{V: 1, AccountID: id.String(), At: at.UnixMilli(), Rule: rule})
	}
	sanction := func(id ids.ID, kind string, rule any, at time.Time) {
		e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, $2, $3, $4)`, id, kind, rule, at)
	}
	newID := func() ids.ID { e.clock.Advance(time.Millisecond); return ids.NewV7(e.clock.Now()) }
	kept := map[ids.ID][]byte{}
	keep := func(id ids.ID, raw []byte) { _ = e.bucket.Put(ctx, key(id), raw); kept[id] = raw }
	// a. Banned, then unbanned, the ban's object back: the database cannot
	// tell it from a standing ban's only record (times run out of order, a
	// restore records no unban), so it stays.
	unbanned := newID()
	sanction(unbanned, "ban", 2, t1)
	sanction(unbanned, "unban", nil, t2)
	keep(unbanned, obj(unbanned, t1, 2))
	// b. A ban with no method to tag: its object stays.
	zeroTag := newID()
	sanction(zeroTag, "ban", 6, t1)
	keep(zeroTag, obj(zeroTag, t1, 6))
	// c. No record but the object (its sanction aged out): it stays.
	onlyObject := newID()
	keep(onlyObject, obj(onlyObject, t1, 7))
	// d. An object newer than the latest unban (as after a restore): it stays.
	restored := newID()
	sanction(restored, "unban", nil, t1)
	keep(restored, obj(restored, t2, 8))
	// e. An unban in the same millisecond as the object's ban: it stays.
	sameMS := newID()
	sanction(sameMS, "ban", 2, t1)
	sanction(sameMS, "unban", nil, t1)
	keep(sameMS, obj(sameMS, t1, 2))
	// f. Times out of order: an unban inserted first with the later time, then
	// a ban whose time was read before it (it waited for the lock). The ban
	// ran last and stands: its object stays.
	inverted := newID()
	sanction(inverted, "unban", nil, t2)
	sanction(inverted, "ban", 3, t1)
	keep(inverted, obj(inverted, t1, 3))
	// g. An object that does not parse: it stays.
	garbled := newID()
	sanction(garbled, "unban", nil, t2)
	keep(garbled, []byte(`{"v":1,`))
	// h. Tombstones and a ban, the object lost: written from the database,
	// from the ban sanction inserted last (its time was read earlier).
	tag := bytes.Repeat([]byte{0x5A}, 32)
	stoned := newID()
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3)`, tag, stoned, t1)
	sanction(stoned, "ban", 9, t2)
	sanction(stoned, "ban", 4, t1)
	// i. Tombstones and no sanction (a restore records none for a deleted
	// account), no object: written from the tombstones, rule 0, their time.
	unrecorded := newID()
	unrecordedTag := bytes.Repeat([]byte{0x6B}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3)`, unrecordedTag, unrecorded, t1)
	// k. An object that lacks one of the tombstones' tags (a stalled earlier
	// ban's PUT): the tag is added, everything else it holds is kept.
	partial := newID()
	tagA, tagB := bytes.Repeat([]byte{0x11}, 32), bytes.Repeat([]byte{0x22}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $3, $4), ($2, $3, $4)`, tagA, tagB, partial, t1)
	sanction(partial, "ban", 7, t2)
	_ = e.bucket.Put(ctx, key(partial), encode(object{V: 1, AccountID: partial.String(), At: t1.UnixMilli(), Rule: 3, Handle: "kept", Tags: []string{b(tagA)}}))
	// j. A ban sanction alone, no tombstones, the object lost (or an unban of
	// a missing object that recorded nothing): never written.
	lost := newID()
	sanction(lost, "ban", 5, t1)
	before = record()
	e.run("reconcile_bans")
	for id, raw := range kept {
		if !e.bucket.Has(key(id)) || !bytes.Equal(get(id), raw) {
			t.Fatalf("a deleted account's object that may be its only record changed: %s", id)
		}
	}
	if o := decode(get(stoned)); o.At != t1.UnixMilli() || o.Rule != 4 || o.Handle != "" || len(o.Tags) != 1 || o.Tags[0] != b(tag) {
		t.Fatalf("rebuilt object %+v", o)
	}
	if o := decode(get(unrecorded)); o.At != t1.UnixMilli() || o.Rule != 0 || len(o.Tags) != 1 || o.Tags[0] != b(unrecordedTag) {
		t.Fatalf("object of a ban with no sanction %+v", o)
	}
	if o := decode(get(partial)); o.At != t1.UnixMilli() || o.Rule != 3 || o.Handle != "kept" || len(o.Tags) != 2 ||
		!slices.Contains(o.Tags, b(tagA)) || !slices.Contains(o.Tags, b(tagB)) {
		t.Fatalf("object missing a tag, after: %+v", o)
	}
	if e.bucket.Has(key(lost)) {
		t.Fatal("an object was made up for a deleted account with no tombstones")
	}
	if record() != before {
		t.Fatal("the reconcile changed the database")
	}
	// The zero-tag ban's lost object is not made up from its sanction either.
	_ = e.bucket.Delete(ctx, key(zeroTag))
	if e.run("reconcile_bans"); e.bucket.Has(key(zeroTag)) {
		t.Fatal("a zero-tag ban's object was written from a sanction")
	}

	// 6. The bucket down, for a listing, a read and a delete: the run fails
	// and nothing changes; the next run finishes the work.
	e.mustOps("unban", ana.account.String())
	stale := encode(object{V: 1, AccountID: ana.account.String(), At: 1, Rule: 5})
	_ = e.bucket.Put(ctx, key(ana.account), stale)
	before = record()
	for _, op := range []string{"list", "get", "delete"} {
		e.bucket.Fail = func(o, k string) error {
			if o == op {
				return errors.New("bucket down")
			}
			return nil
		}
		err := e.app.Jobs.RunNow(ctx, "reconcile_bans")
		e.bucket.Fail = nil
		if err == nil || !bytes.Equal(get(ana.account), stale) || record() != before {
			t.Fatalf("a run with %s failing: %v", op, err)
		}
	}
	// Reads that keep failing end the run after three.
	for i := 0; i < 3; i++ {
		id := newID()
		e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, $3)`, bytes.Repeat([]byte{byte(0x70 + i)}, 32), id, t1)
		_ = e.bucket.Put(ctx, key(id), obj(id, t1, 1))
	}
	e.bucket.Calls = nil
	e.bucket.Fail = func(o, k string) error {
		if o == "get" {
			return errors.New("bucket down")
		}
		return nil
	}
	err := e.app.Jobs.RunNow(ctx, "reconcile_bans")
	e.bucket.Fail = nil
	gets := 0
	for _, c := range e.bucket.Calls {
		if strings.HasPrefix(c, "get ") {
			gets++
		}
	}
	if err == nil || gets != 3 {
		t.Fatalf("a failing bucket: %d reads, %v", gets, err)
	}
	e.run("reconcile_bans")
	if e.bucket.Has(key(ana.account)) {
		t.Fatal("the next run did not finish the work")
	}
}

// A ban's object always holds the account's standing tombstone tags: a
// restore rebuilds the tombstones from the objects, so a tag left out of one
// is lost at the next restore. Two writers used to leave them out: the repair
// of a live ban's missing object (rewriteBanObject, from the sign-in methods
// only) and the ban of a deleted account through its pending case (the
// case's tags only).
func TestBanKeepsStandingTombstones(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ctx := context.Background()
	tagsOf := func(id ids.ID) []string {
		t.Helper()
		raw, err := e.bucket.Get(ctx, "banned/"+id.String()+".json")
		if err != nil {
			t.Fatal(err)
		}
		var o struct {
			Tags []string `json:"tags"`
		}
		if err := json.Unmarshal(raw, &o); err != nil {
			t.Fatal(err)
		}
		return o.Tags
	}

	// 1. A live ban whose tombstones hold a tag its methods no longer do (a
	// restore brought the tombstone back without the method); its object is
	// lost; the same ban again writes it with that tag.
	cy, _, _ := e.signUp("cyrus")
	e.mustOps("ban", "@cyrus", "--rule", "3", "--reason", "account")
	methods := tagsOf(cy.account)
	restored := bytes.Repeat([]byte{0x4D}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now())`, restored, cy.account)
	_ = e.bucket.Delete(ctx, "banned/"+cy.account.String()+".json")
	if out := e.mustOps("ban", "@cyrus", "--rule", "3", "--reason", "account"); !strings.Contains(out, "already banned") {
		t.Fatal(out)
	}
	if got := tagsOf(cy.account); !slices.Contains(got, b(restored)) || len(got) != len(methods)+1 {
		t.Fatalf("the rewritten object's tags %v, want the methods' %v and the restored tombstone's", got, methods)
	}

	// 2. A deleted account with a standing tombstone the pending case does not
	// hold (the case keeps only the methods it had at Delete Account): the ban
	// through the case writes both.
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	now := e.clock.Now()
	text := []byte(`{"t":"text","text":"bad"}`)
	h1, s1 := header(ana, ad, ben.account, c.id, now, text)
	body := reportBody(ben, bd, c.id, 3, "", []ids.ID{ana.account}, []map[string]any{item("chosen", h1, text, s1)}, now)
	e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	id := body["report_id"].(ids.ID)
	e.passkeyReauth(anaPK, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	var caseTags [][]byte
	if err := e.app.Pool.QueryRow(ctx, `SELECT tags FROM pending_cases WHERE account_id = $1`, ana.account).Scan(&caseTags); err != nil || len(caseTags) != 1 {
		t.Fatalf("setup: the pending case's tags %d: %v", len(caseTags), err)
	}
	standing := bytes.Repeat([]byte{0x5E}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now())`, standing, ana.account)
	e.mustOps("ban", ana.account.String(), "--rule", "3", "--report", id.String())
	if got := tagsOf(ana.account); len(got) != 2 || !slices.Contains(got, b(standing)) || !slices.Contains(got, b(caseTags[0])) {
		t.Fatalf("the deleted account's ban object tags %v, want the case's and the standing tombstone's", got)
	}
	if e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, ana.account) != 2 {
		t.Fatal("a tombstone went")
	}
}

// Two banned accounts whose addresses share one canonical form share its
// tombstone tag, and each ban owns its own row of it: lifting one ban, before
// or after a restore step, leaves the other's block standing, and the shared
// address still cannot sign up (feedback.md, "one tombstone tag shared by two
// banned accounts").
func TestSharedTombstoneTag(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ctx := context.Background()
	shared := tagFor(tombstoneKey, "email", []byte("analee@gmail.com"))
	owners := func() []ids.ID {
		t.Helper()
		rows, err := e.app.Pool.Query(ctx, `SELECT account_id FROM tombstones WHERE tag = $1 ORDER BY account_id`, shared)
		if err != nil {
			t.Fatal(err)
		}
		list, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
		if err != nil {
			t.Fatal(err)
		}
		return list
	}
	objectHolds := func(id ids.ID) bool {
		t.Helper()
		raw, err := e.bucket.Get(ctx, "banned/"+id.String()+".json")
		if err != nil {
			t.Fatal(err)
		}
		var o struct {
			Tags []string `json:"tags"`
		}
		if err := json.Unmarshal(raw, &o); err != nil {
			t.Fatal(err)
		}
		return slices.Contains(o.Tags, b(shared))
	}
	// Two accounts, each made before either ban, by addresses with one
	// canonical form; banned one after the other.
	pair := func(n int) (first, second ids.ID) {
		t.Helper()
		e.clock.Advance(time.Minute)
		a := e.emailSignIn(fmt.Sprintf("ana.lee+%d@gmail.com", n), 201)
		e.setHandle(a, fmt.Sprintf("ana%d", n))
		c := e.emailSignIn(fmt.Sprintf("analee+%d0@gmail.com", n), 201)
		e.setHandle(c, fmt.Sprintf("lee%d", n))
		first, second = e.accountID(a), e.accountID(c)
		e.mustOps("ban", first.String(), "--rule", "3", "--reason", "account")
		e.mustOps("ban", second.String(), "--rule", "3", "--reason", "account")
		if got := owners(); len(got) != 2 || !objectHolds(first) || !objectHolds(second) {
			t.Errorf("after both bans the shared tag's rows %v; both objects hold it: %v %v", got, objectHolds(first), objectHolds(second))
		}
		return first, second
	}
	refused := func(when string) {
		t.Helper()
		e.clock.Advance(time.Minute)
		e.want(e.call("POST", "/v1/auth/email/start", "", map[string]any{"email": "analee@gmail.com"}), 204, "")
		t.Log(when)
		e.want(e.call("POST", "/v1/auth/email/finish", "", map[string]any{"email": "analee@gmail.com", "code": e.lastCode("analee@gmail.com")}), 403, "account_banned")
	}

	// 1. No restore: lifting the first ban leaves the second's row.
	first, second := pair(1)
	e.mustOps("unban", first.String())
	if got := owners(); len(got) != 1 || got[0] != second {
		t.Errorf("after the first unban the shared tag's rows %v, want the second ban's %v", got, second)
	}
	refused("one ban lifted")
	e.mustOps("unban", second.String())
	if got := owners(); len(got) != 0 {
		t.Fatalf("after both unbans the shared tag's rows %v", got)
	}

	// 2. A restore step rebuilds both bans' rows from their objects (the
	// restored database lacks them, and each object holds one more tag than
	// the methods give, which only the restore writes); lifting either then
	// leaves the other's.
	first, second = pair(2)
	extra := bytes.Repeat([]byte{0x6E}, 32)
	for _, id := range []ids.ID{first, second} {
		key := "banned/" + id.String() + ".json"
		raw, err := e.bucket.Get(ctx, key)
		if err != nil {
			t.Fatal(err)
		}
		var o map[string]any
		if err := json.Unmarshal(raw, &o); err != nil {
			t.Fatal(err)
		}
		o["tags"] = append(o["tags"].([]any), b(extra))
		if err := e.bucket.Put(ctx, key, []byte(mustJSON(o))); err != nil {
			t.Fatal(err)
		}
	}
	e.exec(`DELETE FROM tombstones WHERE account_id = ANY($1)`, []ids.ID{first, second})
	e.restart(func(c *config.Config) { c.RestoreID = ids.NewV4().String() })
	if r := e.call("GET", "/readyz", "", nil); r.Status != 200 {
		t.Fatalf("readyz after the restore step: %d %v", r.Status, r.Body)
	}
	both := []ids.ID{first, second}
	slices.SortFunc(both, func(x, y ids.ID) int { return bytes.Compare(x[:], y[:]) })
	if got := owners(); !slices.Equal(got, both) ||
		e.count(`SELECT count(*) FROM tombstones WHERE tag = $1 AND account_id = ANY($2)`, extra, both) != 2 {
		t.Fatalf("after the restore the shared tag's rows %v, want both bans' %v, and each object's own tag", got, both)
	}
	for _, lift := range []ids.ID{first, second} {
		stays := first
		if lift == first {
			stays = second
		}
		e.mustOps("unban", lift.String())
		if got := owners(); len(got) != 1 || got[0] != stays {
			t.Fatalf("after the unban of %v the shared tag's rows %v, want %v's", lift, got, stays)
		}
		refused("one ban lifted after the restore")
		e.mustOps("ban", lift.String(), "--rule", "3", "--reason", "account")
		if got := owners(); len(got) != 2 {
			t.Fatalf("banned again: the shared tag's rows %v", got)
		}
	}
	e.mustOps("unban", first.String())
	e.mustOps("unban", second.String())

	// 3. A row the tag-only key lost before 0044 (the second ban's), and the
	// first ban already lifted: reconcile_bans writes the second's row again
	// from its methods, and the address is refused again.
	first, second = pair(3)
	e.exec(`DELETE FROM tombstones WHERE tag = $1 AND account_id = $2`, shared, second)
	e.mustOps("unban", first.String())
	if got := owners(); len(got) != 0 {
		t.Fatalf("setup: the shared tag's rows %v", got)
	}
	e.run("reconcile_bans")
	if got := owners(); len(got) != 1 || got[0] != second {
		t.Fatalf("after reconcile_bans the shared tag's rows %v, want the standing ban's %v", got, second)
	}
	refused("the lost row written again")
	stones := e.count(`SELECT count(*) FROM tombstones`)
	e.run("reconcile_bans")
	if e.count(`SELECT count(*) FROM tombstones`) != stones {
		t.Fatal("a second run of reconcile_bans changed the tombstones")
	}

	// 4. A deleted account's tombstones are left as they are, even where its
	// object holds a tag they lack: the object may be a stale one of an
	// earlier ban. An unbanned account's methods get none.
	e.mustOps("unban", second.String())
	gone := ids.NewV4()
	kept := bytes.Repeat([]byte{0x7A}, 32)
	e.exec(`INSERT INTO tombstones (tag, account_id, created_at) VALUES ($1, $2, now())`, kept, gone)
	_ = e.bucket.Put(ctx, "banned/"+gone.String()+".json", []byte(`{"v":1,"account_id":"`+gone.String()+`","at":1700000000000,"rule":3,"tags":["`+b(kept)+`","`+b(shared)+`"]}`))
	e.run("reconcile_bans")
	if got := owners(); len(got) != 0 || e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, gone) != 1 ||
		e.count(`SELECT count(*) FROM tombstones WHERE account_id = ANY($1)`, []ids.ID{first, second}) != 0 {
		t.Fatalf("reconcile_bans changed a deleted account's tombstones or an unbanned one's: shared tag %v", got)
	}
	// status shows the deleted ban's object tag its rows lack, for the owner.
	if out, _ := e.ops("status"); !strings.Contains(out, "deleted ban's object holds 1 tags its tombstones lack: "+gone.String()) {
		t.Fatalf("status does not show the deleted ban's missing tag:\n%s", out)
	}
	e.exec(`DELETE FROM tombstones WHERE account_id = $1`, gone)
	_ = e.bucket.Delete(ctx, "banned/"+gone.String()+".json")

	// 5. A standing ban's repair writes only that account's own methods' tags:
	// a tag its object holds that no method of it gives gets no row.
	first, second = pair(5)
	foreign := bytes.Repeat([]byte{0x5F}, 32)
	key := "banned/" + first.String() + ".json"
	raw, err := e.bucket.Get(ctx, key)
	if err != nil {
		t.Fatal(err)
	}
	var o map[string]any
	if err := json.Unmarshal(raw, &o); err != nil {
		t.Fatal(err)
	}
	o["tags"] = append(o["tags"].([]any), b(foreign))
	if err := e.bucket.Put(ctx, key, []byte(mustJSON(o))); err != nil {
		t.Fatal(err)
	}
	own := e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, first)
	e.exec(`DELETE FROM tombstones WHERE tag = $1 AND account_id = $2`, shared, first)
	e.run("reconcile_bans")
	if e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, first) != own ||
		e.count(`SELECT count(*) FROM tombstones WHERE tag = $1`, foreign) != 0 || len(owners()) != 2 {
		t.Fatalf("the repair of a standing ban: %d rows (want its %d method tags), %d of a tag no method gives",
			e.count(`SELECT count(*) FROM tombstones WHERE account_id = $1`, first), own, e.count(`SELECT count(*) FROM tombstones WHERE tag = $1`, foreign))
	}
}

// report-gaps (2026-12-20): a person from People Nearby is reported by what
// their row showed, with no message; a group's new name or photo is
// reported by its own signed envelope. Both go the way every report goes:
// the same limit, queue and owner push.
func TestReportProfileAndGroupMeta(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	bd := ben.first(btok)
	own, _, otok := e.signUp("owner")
	own.first(otok)
	e.registerPush(otok, 0xd0, false)
	e.mustOps("moderators", "add", "@owner")

	// A stranger nearby: no conversation (the nil id), no item.
	now := e.clock.Now()
	profileReport := func(handle, name string, at time.Time, items []map[string]any) map[string]any {
		rep := devices.Report{ReportID: ids.NewV7(at), Category: 4, Reported: []ids.ID{ana.account}, CreatedAt: uint64(at.UnixMilli()),
			Profile: &devices.ReportProfile{Handle: handle, Name: name}}
		for _, it := range items {
			hb, _ := enc.DecodeString(it["h"].(string))
			bb, _ := enc.DecodeString(it["body"].(string))
			sb, _ := enc.DecodeString(it["sig"].(string))
			rep.Items = append(rep.Items, devices.ReportItem{Role: it["role"].(string), H: hb, Body: bb, Sig: sb})
		}
		if items == nil {
			items = []map[string]any{}
		}
		return map[string]any{"report_id": rep.ReportID, "conversation_id": rep.ConversationID, "category": 4,
			"reported_account_ids": rep.Reported, "items": items, "profile": map[string]any{"handle": handle, "name": name},
			"created_at": rep.CreatedAt, "manifest_sig": b(ed25519.Sign(bd.key, rep.Manifest(ben.account, bd.id)))}
	}
	body := profileReport("ana", "Ana \u202eFake", now, nil)
	id := body["report_id"].(ids.ID)
	e.want(e.call("POST", "/v1/reports", btok, body), 202, "")
	if p := e.onePush(); p.aps["alert"].(map[string]any)["body"] != "New report" {
		t.Fatalf("owner push: %s", p.N.Payload)
	}
	out := e.mustOps("reports", "show", id.String())
	for _, want := range []string{"[chosen] @ana", "Profile shown in People Nearby", "Username: @ana (the account's handle)",
		`Name: Ana \u{202E}Fake (as the reporter saw it)`} {
		if !strings.Contains(out, want) {
			t.Fatalf("show lacks %q:\n%s", want, out)
		}
	}
	var shown map[string]any
	if err := json.Unmarshal([]byte(e.mustOps("reports", "show", id.String(), "--json")), &shown); err != nil {
		t.Fatal(err)
	}
	if p, _ := shown["profile"].(map[string]any); p == nil || p["handle"] != "ana" || p["handle_matches"] != true {
		t.Fatalf("json profile: %v", shown["profile"])
	}
	// A profile is the reporter's word: it never supports a ban.
	if _, err := e.ops("ban", "@ana", "--rule", "4", "--report", id.String()); err == nil {
		t.Fatal("a ban rested on a profile")
	}
	// Signed: a profile changed after signing is refused; so are a second
	// account, a handle out of shape, and the old manifest.
	tampered := profileReport("ana", "Ana", now.Add(time.Millisecond), nil)
	tampered["profile"] = map[string]any{"handle": "ana", "name": "Someone"}
	e.want(e.call("POST", "/v1/reports", btok, tampered), 400, "bad_signature")
	for _, edit := range []func(map[string]any){
		func(m map[string]any) { m["profile"] = map[string]any{"handle": "@ana", "name": ""} },
		func(m map[string]any) {
			two := []ids.ID{ana.account, own.account}
			slices.SortFunc(two, func(a, b ids.ID) int { return bytes.Compare(a[:], b[:]) })
			m["reported_account_ids"] = two
		},
		func(m map[string]any) { delete(m, "profile") },
	} {
		m := profileReport("ana", "", now.Add(2*time.Millisecond), nil)
		edit(m)
		e.want(e.call("POST", "/v1/reports", btok, m), 400, "malformed")
	}

	// A group's new name, reported by the envelope that said it. The commit
	// is the envelope's own membership hash (zero in this header).
	zero := strings.Repeat("A", 43)
	rename := []byte(`{"t":"group_meta","commit":"` + zero + `","name":"A rude name"}`)
	group := ids.NewV7(now)
	hr, sr := headerOf(protocol.ClassControl, protocol.NotifyNone, ana, ad, ben.account, group, now.Add(-time.Minute), rename)
	ref := `{"id":"018f2f6e-0000-7000-8000-000000000001","key":"` + zero + `","sha256":"` + zero + `","size":10,"type":"image/jpeg","w":1,"h":1,"expires_at":5}`
	photo := []byte(`{"t":"group_meta","commit":"` + zero + `","photo":` + ref + `,"photo_hash":"` + zero + `"}`)
	hp, sp := headerOf(protocol.ClassControl, protocol.NotifyNone, ana, ad, ben.account, group, now.Add(-time.Minute+time.Millisecond), photo)
	// Another commit than the envelope's: never shown.
	wrong := []byte(`{"t":"group_meta","commit":"` + strings.Repeat("B", 43) + `","name":"never shown"}`)
	hw, sw := headerOf(protocol.ClassControl, protocol.NotifyNone, ana, ad, ben.account, group, now.Add(-time.Minute+2*time.Millisecond), wrong)
	// A name in a message-class header: never shown either.
	hm, sm := header(ana, ad, ben.account, group, now.Add(-time.Minute+3*time.Millisecond), rename)
	items := []map[string]any{item("chosen", hr, rename, sr), item("chosen", hp, photo, sp), item("context", hw, wrong, sw), item("context", hm, rename, sm)}
	meta := reportBody(ben, bd, group, 2, "", []ids.ID{ana.account}, items, now.Add(3*time.Millisecond))
	e.want(e.call("POST", "/v1/reports", btok, meta), 202, "")
	out = e.mustOps("reports", "show", meta["report_id"].(ids.ID).String())
	if !strings.Contains(out, "Group name: A rude name") || !strings.Contains(out, "Attachment (not shown): group photo") ||
		strings.Contains(out, "never shown") || strings.Count(out, "Could not be verified") != 2 || strings.Count(out, "A rude name") != 1 {
		t.Fatalf("group_meta show:\n%s", out)
	}
	// The rename alone supports a ban: it is the member's own signed act.
	only := reportBody(ben, bd, group, 2, "", []ids.ID{ana.account}, items[:1], now.Add(4*time.Millisecond))
	e.want(e.call("POST", "/v1/reports", btok, only), 202, "")
	if out := e.mustOps("ban", "@ana", "--rule", "2", "--report", only["report_id"].(ids.ID).String()); !strings.Contains(out, "banned (rule 2)") {
		t.Fatal(out)
	}
}
