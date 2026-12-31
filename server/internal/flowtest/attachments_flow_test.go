package flowtest_test

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// text reads one string from the database.
func (e *env) text(sql string, args ...any) string {
	e.t.Helper()
	var s string
	if err := e.app.Pool.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		e.t.Fatalf("%s: %v", sql, err)
	}
	return s
}

// blob is a test attachment body with its reserve request.
type blob struct {
	body []byte
	req  map[string]any
}

func newBlob(conv ids.ID, kind string, n int, fill byte) blob {
	body := make([]byte, n)
	for i := range body {
		body[i] = fill
	}
	sum := sha256.Sum256(body)
	return blob{body: body, req: map[string]any{"conversation_id": conv, "size": n, "kind": kind,
		"sha256": base64.StdEncoding.EncodeToString(sum[:])}}
}

// reserve reserves and returns the answer, the upload URL and its headers.
func (e *env) reserve(token string, bl blob) (r resp, url string, headers map[string]string) {
	e.t.Helper()
	r = e.idem("POST", "/v1/attachments", token, ids.NewV7(e.clock.Now()), bl.req)
	if r.Status != 200 {
		return r, "", nil
	}
	up := r.Body["upload"].(map[string]any)
	headers = map[string]string{}
	for k, v := range up["headers"].(map[string]any) {
		headers[k] = v.(string)
	}
	return r, up["url"].(string), headers
}

// Wire §9: reserve, upload, finalize, download; every refusal; the fenced
// finalize.
func TestAttachments(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	e.friends(ana, ben, cat)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")

	// Reserve: the fixture's shape.
	bl := newBlob(g.id, "image", 4096, 7)
	key := ids.NewV7(e.clock.Now())
	r = e.want(e.idem("POST", "/v1/attachments", atok, key, bl.req), 200, "")
	up := r.Body["upload"].(map[string]any)
	id := r.Body["attachment_id"].(string)
	headers := up["headers"].(map[string]any)
	if len(r.Body) != 2 || len(up) != 4 || up["method"] != "PUT" || up["expires_at"] != float64(e.clock.Now().Add(5*time.Minute).UnixMilli()) ||
		len(headers) != 2 || headers["Content-Length"] != "4096" || headers["x-amz-checksum-sha256"] != bl.req["sha256"] {
		t.Fatalf("%v", r.Body)
	}
	url := e.secret(up["url"].(string))
	staging := e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id)
	if len(staging) != len("staging/")+32 || staging[:8] != "staging/" {
		t.Fatalf("staging key %q", staging)
	}
	// The same key again: the stored answer; the quota counted once.
	again := e.want(e.idem("POST", "/v1/attachments", atok, key, bl.req), 200, "")
	if again.Body["attachment_id"] != id || e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, ana.account) != 1 ||
		e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, ana.account) != 4096 {
		t.Fatalf("%v", again.Body)
	}
	fin := "/v1/attachments/" + id + "/finalize"
	get := "/v1/attachments/" + id
	// Before the upload: not_uploaded, and never final: gone for readers.
	e.want(e.call("POST", fin, atok, nil), 409, "not_uploaded")
	e.want(e.call("GET", get, btok, nil), 410, "gone")
	// Only the reserving account and device finalize; to others it does
	// not exist.
	e.want(e.call("POST", fin, btok, nil), 404, "not_found")
	a2, r := ana.enroll(anaPK)
	e.want(r, 200, "")
	e.want(e.call("POST", fin, a2.token, nil), 404, "not_found")
	e.want(e.call("POST", "/v1/attachments/x/finalize", atok, nil), 404, "not_found")
	// The upload: storage refuses any other body.
	hs := map[string]string{"Content-Length": "4096", "x-amz-checksum-sha256": bl.req["sha256"].(string)}
	if err := e.bucket.Upload(url, hs, make([]byte, 4096)); err == nil {
		t.Fatal("storage took a body with another checksum")
	}
	if err := e.bucket.Upload(url, hs, bl.body[:100]); err == nil {
		t.Fatal("storage took a body with another length")
	}
	if err := e.bucket.Upload(url, hs, bl.body); err != nil {
		t.Fatal(err)
	}
	// Finalize at once after not_uploaded (the attempt was given up).
	r = e.want(e.call("POST", fin, atok, nil), 200, "")
	expires := float64(e.clock.Now().Add(30 * 24 * time.Hour).UnixMilli())
	if len(r.Body) != 3 || r.Body["attachment_id"] != id || r.Body["size"] != float64(4096) || r.Body["expires_at"] != expires {
		t.Fatalf("%v", r.Body)
	}
	if e.bucket.Has(staging) || !e.bucket.Has("final/"+id) {
		t.Fatal("staging not deleted or final missing")
	}
	// Safe to repeat: the stored result, even a day later.
	e.clock.Advance(24 * time.Hour)
	r = e.want(e.call("POST", fin, atok, nil), 200, "")
	if r.Body["expires_at"] != expires {
		t.Fatalf("a repeat moved expires_at: %v", r.Body)
	}
	// Download: members; the URL lives 5 minutes; expires_at is finalize's.
	r = e.want(e.call("GET", get, btok, nil), 200, "")
	if len(r.Body) != 3 || r.Body["expires_at"] != expires || r.Body["url_expires_at"] != float64(e.clock.Now().Add(5*time.Minute).UnixMilli()) {
		t.Fatalf("%v", r.Body)
	}
	body, err := e.bucket.Download(e.secret(r.Body["url"].(string)))
	if err != nil || string(body) != string(bl.body) {
		t.Fatalf("download: %v", err)
	}
	e.clock.Advance(6 * time.Minute)
	if _, err := e.bucket.Download(r.Body["url"].(string)); err == nil {
		t.Fatal("a download URL outlived 5 minutes")
	}
	e.want(e.call("GET", get, dtok, nil), 404, "not_found") // never a member
	e.want(e.call("GET", "/v1/attachments/"+ids.NewV4().String(), btok, nil), 404, "not_found")
	e.want(e.call("GET", "/v1/attachments/x", btok, nil), 404, "not_found")

	// A member removed after the finalize keeps what was shared before; one
	// added later reads it too; one removed before a later finalize does not.
	remove, h2 := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpRemove, PredVersion: 1,
		PredHash: g.hash, ActorAccount: ana.account, Targets: []ids.ID{cat.account},
		Members: members(admin(ana.account), member(ben.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, remove), 200, "")
	e.want(e.call("GET", get, ctok, nil), 200, "")
	e.clock.Advance(time.Second)
	later := newBlob(g.id, "video", 10, 9)
	r2, url2, hs2 := e.reserve(atok, later)
	e.want(r2, 200, "")
	if err := e.bucket.Upload(url2, hs2, later.body); err != nil {
		t.Fatal(err)
	}
	id2 := r2.Body["attachment_id"].(string)
	e.want(e.call("POST", "/v1/attachments/"+id2+"/finalize", atok, nil), 200, "")
	e.want(e.call("GET", "/v1/attachments/"+id2, ctok, nil), 404, "not_found")
	e.friends(ana, dan)
	add, _ := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpAdd, PredVersion: 2,
		PredHash: h2, ActorAccount: ana.account, Targets: []ids.ID{dan.account},
		Members: members(admin(ana.account), member(ben.account), member(dan.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, add), 200, "")
	e.want(e.call("GET", get, dtok, nil), 200, "")
	// A removed member cannot reserve.
	r, _, _ = e.reserve(ctok, newBlob(g.id, "image", 10, 1))
	e.want(r, 403, "not_member")

	// Past 30 days: gone, whether or not the job has run.
	e.clock.Set(time.UnixMilli(int64(expires)))
	e.bindAlive(btok)
	e.bindAlive(atok)
	e.want(e.call("GET", get, btok, nil), 410, "gone")
	e.want(e.call("POST", fin, atok, nil), 410, "gone")
}

// releasedAppDownload is what apps 1.0 and 1.1.0 make of an answer to
// GET /v1/attachments/{id} (MessagesEngine+Media.swift, `load`): a 5xx or 429
// is asked again on releasedAppLadder, 410 ends the photo for good.
func releasedAppDownload(status int) string {
	switch {
	case status == 200:
		return "load"
	case status >= 500 || status == 429:
		return "retry"
	case status == 410:
		return "expired"
	}
	return "failed"
}

// releasedAppLadder is messagesTransferRetries of 1.0 and 1.1.0.
var releasedAppLadder = []time.Duration{2 * time.Second, 10 * time.Second, 30 * time.Second, 2 * time.Minute, 10 * time.Minute}

// Wire §9 "Download": while an upload in parts can still finish the answer is
// 503 not_ready, which the released apps ask again after; 410 comes only once
// it cannot finish. A direct upload is 410 until it is final.
func TestAttachmentNotReady(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	e.friends(ana, ben, cat)
	g, r := e.group(ad, ana, ben, cat)
	e.want(r, 200, "")
	p := &partsEnv{env: e, conv: g.id, ana: ana, anaPK: anaPK, atok: atok, btok: btok}
	object := noise(8*kib, 1)
	id := p.reserveParts(object, "image")
	get := "/v1/attachments/" + id
	notReady := func(token string) {
		t.Helper()
		r := e.want(e.call("GET", get, token, nil), 503, "not_ready")
		if r.Header.Get("Retry-After") != "10" || r.Body["retry_after_s"] != float64(10) {
			t.Fatalf("%v %v", r.Header, r.Body)
		}
	}
	// Members, the sender too; to anyone else it does not exist.
	notReady(btok)
	notReady(atok)
	e.want(e.call("GET", get, dtok, nil), 404, "not_found")
	remove, _ := e.signCommit(ad, &protocol.Commit{Conversation: g.id, Kind: protocol.KindGroup, Op: protocol.OpRemove, PredVersion: 1,
		PredHash: g.hash, ActorAccount: ana.account, Targets: []ids.ID{cat.account},
		Members: members(admin(ana.account), member(ben.account))})
	e.want(e.call("POST", "/v1/conversations/"+g.id.String()+"/commits", atok, remove), 200, "")
	e.want(e.call("GET", get, ctok, nil), 404, "not_found")

	// A reader that keeps asking raises no alarm and hides none: it is
	// counted neither as a request nor as a failure.
	total0, failed0 := e.app.Stats.Last10Min(e.clock.Now())
	for range 120 {
		e.want(e.call("GET", get, btok, nil), 503, "not_ready")
	}
	if total, failed := e.app.Stats.Last10Min(e.clock.Now()); total != total0 || failed != failed0 {
		t.Fatalf("%d failed of %d requests, before %d of %d", failed, total, failed0, total0)
	}

	// A direct upload beside it, reserved and finalizing: gone, at no moment
	// "ask again".
	bl := newBlob(g.id, "image", 64, 1)
	r, url, hs := e.reserve(atok, bl)
	e.want(r, 200, "")
	direct := "/v1/attachments/" + r.Body["attachment_id"].(string)
	gone := func() {
		t.Helper()
		for _, token := range []string{atok, btok} {
			if r := e.want(e.call("GET", direct, token, nil), 410, "gone"); r.Header.Get("Retry-After") != "" || r.Body["retry_after_s"] != nil {
				t.Fatalf("%v %v", r.Header, r.Body)
			}
		}
	}
	gone()
	e.want(e.call("POST", direct+"/finalize", atok, nil), 409, "not_uploaded")
	gone()
	if err := e.bucket.Upload(url, hs, bl.body); err != nil {
		t.Fatal(err)
	}
	gone()
	e.want(e.call("POST", direct+"/finalize", atok, nil), 200, "")
	e.want(e.call("GET", direct, btok, nil), 200, "")

	// The released app: retries, and has the photo at the first try after
	// the parts are together.
	for i, wait := range releasedAppLadder {
		if i == 2 {
			e.want(p.part(id, object, 0, 4*kib), 200, "")
		}
		if i == 4 {
			e.want(p.part(id, object, 4*kib, 8*kib), 200, "")
			notReady(btok) // all in, not together
			e.run("assemble")
		}
		got, want := releasedAppDownload(e.call("GET", get, btok, nil).Status), "retry"
		if i == 4 {
			want = "load"
		}
		if got != want {
			t.Fatalf("try %d: %s, want %s", i, got, want)
		}
		e.clock.Advance(wait)
	}

	// Abandoned: 410 once the job has failed the row, never before.
	get = "/v1/attachments/" + p.reserveParts(object, "image")
	e.clock.Advance(59 * time.Minute)
	e.run("attachments")
	notReady(btok)
	e.clock.Advance(2 * time.Minute)
	e.run("attachments")
	if got := releasedAppDownload(e.want(e.call("GET", get, btok, nil), 410, "gone").Status); got != "expired" {
		t.Fatal(got)
	}
	// A deleted account's upload can never finish.
	get = "/v1/attachments/" + p.reserveParts(object, "image")
	notReady(btok)
	e.passkeyReauth(anaPK, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	e.want(e.call("GET", get, btok, nil), 410, "gone")
}

// Wire §8, §9 (owner, 2026-12-07): a DM request's one message may carry its
// link card's picture. One card_image per request generation, before the
// message; every other attachment in a request stays refused, and a blocked
// pair gets nothing.
func TestRequestCardImage(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	path := "/v1/conversations/" + c.id.String()
	pictures := func() int {
		return e.count(`SELECT count(*) FROM attachments WHERE conversation_id = $1 AND request_generation IS NOT NULL`, c.id)
	}

	// Not a card picture: refused, and counted nowhere.
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "image", 10, 1).req), 403, "request_pending")
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "video", 10, 1).req), 403, "request_pending")
	// Over the card_image size class: malformed, as anywhere.
	over := newBlob(c.id, "card_image", 10, 1)
	over.req["size"] = 25<<20 + 1
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), over.req), 400, "malformed")
	if n := e.count(`SELECT count(*) FROM upload_counters WHERE account_id = $1`, ana.account); n != 0 {
		t.Fatalf("a refusal counted: %d", n)
	}

	// The card's picture: once, for generation 1, within the day quota.
	pic := newBlob(c.id, "card_image", 2048, 3)
	r, url, hs := e.reserve(atok, pic)
	e.want(r, 200, "")
	id := r.Body["attachment_id"].(string)
	if g := e.count(`SELECT request_generation FROM attachments WHERE id = $1`, id); g != 1 {
		t.Fatalf("generation %d", g)
	}
	if n := e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, ana.account); n != 1 {
		t.Fatalf("quota counted %d", n)
	}
	if err := e.bucket.Upload(e.secret(url), hs, pic.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 200, "")
	// A second card picture for the same request: refused.
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 2).req), 403, "request_pending")
	// The recipient fetches it before accepting; it can't attach anything itself.
	e.secret(e.want(e.call("GET", "/v1/attachments/"+id, btok, nil), 200, "").Body["url"].(string))
	e.want(e.idem("POST", "/v1/attachments", btok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 1).req), 403, "request_pending")

	// The message goes; after it, nothing more.
	c.say(ana, atok, protocol.NotifyNormal)
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 4).req), 403, "request_pending")
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "image", 10, 4).req), 403, "request_pending")

	// Deleted: the next message is a new request, generation 2, with its own one picture.
	e.want(e.call("DELETE", path+"/request", btok, map[string]any{"generation": 1}), 204, "")
	r = e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 5).req), 200, "")
	if g := e.count(`SELECT request_generation FROM attachments WHERE id = $1`, r.Body["attachment_id"]); g != 2 {
		t.Fatalf("generation %d", g)
	}
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 6).req), 403, "request_pending")
	if pictures() != 2 {
		t.Fatalf("%d request pictures", pictures())
	}

	// Accepted: attachments as anywhere, and none of them is a request's.
	c.say(ana, atok, protocol.NotifyNormal)
	e.want(e.call("POST", path+"/accept", btok, nil), 204, "")
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "card_image", 10, 7).req), 200, "")
	e.want(e.idem("POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()), newBlob(c.id, "image", 10, 7).req), 200, "")
	if pictures() != 2 {
		t.Fatalf("%d request pictures", pictures())
	}

	// A blocked pair: no picture either way, as before.
	cat, _, ctok := e.signUp("cat")
	cd := cat.first(ctok)
	dan, _, dtok := e.signUp("dan")
	dan.first(dtok)
	d := e.dmChat(cat, cd, dan)
	e.want(e.call("PUT", "/v1/blocks/"+cat.account.String(), dtok, nil), 204, "")
	e.want(e.idem("POST", "/v1/attachments", ctok, ids.NewV7(e.clock.Now()), newBlob(d.id, "card_image", 10, 1).req), 403, "request_pending")
	e.want(e.call("DELETE", "/v1/blocks/"+cat.account.String(), dtok, nil), 204, "")
	e.want(e.call("PUT", "/v1/blocks/"+dan.account.String(), ctok, nil), 204, "")
	e.want(e.idem("POST", "/v1/attachments", ctok, ids.NewV7(e.clock.Now()), newBlob(d.id, "card_image", 10, 1).req), 403, "request_pending")
}

// Wire §9: reserve's checks, the request rule and the day quota.
func TestAttachmentReserveRefusals(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	c := e.dmChat(ana, ad, ben)
	try := func(tok string, bl blob, edit func(map[string]any)) resp {
		t.Helper()
		if edit != nil {
			edit(bl.req)
		}
		r, _, _ := e.reserve(tok, bl)
		return r
	}
	// A DM the other side has not accepted is, or would be, a request: no
	// attachments for its sender, before and after the first message. The
	// recipient cannot attach either until it accepts.
	e.want(try(atok, newBlob(c.id, "image", 10, 1), nil), 403, "request_pending")
	c.say(ana, atok, protocol.NotifyNormal)
	e.want(try(atok, newBlob(c.id, "image", 10, 1), nil), 403, "request_pending")
	e.want(try(btok, newBlob(c.id, "image", 10, 1), nil), 403, "request_pending")
	e.want(e.call("POST", "/v1/conversations/"+c.id.String()+"/accept", btok, nil), 204, "")
	e.want(try(atok, newBlob(c.id, "image", 10, 1), nil), 200, "")
	e.want(try(btok, newBlob(c.id, "image", 10, 1), nil), 200, "")

	set := func(k string, v any) func(map[string]any) { return func(m map[string]any) { m[k] = v } }
	e.want(try(atok, newBlob(c.id, "image", 10, 1), set("size", 25<<20+1)), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "card_image", 10, 1), set("size", 25<<20+1)), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "image", 10, 1), set("size", 25<<20)), 200, "")
	e.want(try(atok, newBlob(c.id, "video", 10, 1), set("size", 100<<20)), 200, "")
	e.want(try(atok, newBlob(c.id, "video", 10, 1), set("size", 100<<20+1)), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "image", 10, 1), set("size", 0)), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "file", 10, 1), nil), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "image", 10, 1), set("sha256", "AAAA")), 400, "malformed")
	e.want(try(atok, newBlob(c.id, "image", 10, 1), set("sha256", b(make([]byte, 32)))), 400, "malformed") // base64url, not standard
	e.want(try(atok, newBlob(ids.NewV4(), "image", 10, 1), nil), 404, "not_found")
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
	e.want(try(ctok, newBlob(c.id, "image", 10, 1), nil), 403, "not_member")
	e.want(e.call("POST", "/v1/attachments", atok, newBlob(c.id, "image", 10, 1).req), 400, "malformed") // no Idempotency-Key
	// A refusal counts nothing.
	bytes := e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, ana.account)
	if bytes != 10+25<<20+100<<20 {
		t.Fatalf("counted %d bytes", bytes)
	}

	// The day quota: 1 GiB and 200 reservations, counted at reserve.
	day := e.clock.Now().Truncate(24 * time.Hour)
	e.exec(`UPDATE upload_counters SET bytes = $2, n = 5 WHERE account_id = $1`, ana.account, int64(1<<30-10))
	e.want(try(atok, newBlob(c.id, "image", 10, 1), nil), 200, "")
	r := e.want(try(atok, newBlob(c.id, "image", 1, 1), nil), 429, "quota")
	wait := int(day.Add(24*time.Hour).Sub(e.clock.Now())/time.Second) + 1
	if r.Body["retry_after_s"] != float64(wait) || r.Header.Get("Retry-After") != itoa(int64(wait)) {
		t.Fatalf("%v, want %d", r.Body, wait)
	}
	e.exec(`UPDATE upload_counters SET bytes = 0, n = 199 WHERE account_id = $1`, ana.account)
	e.want(try(atok, newBlob(c.id, "image", 1, 1), nil), 200, "")
	e.want(try(atok, newBlob(c.id, "image", 1, 1), nil), 429, "quota")
	e.want(try(btok, newBlob(c.id, "image", 1, 1), nil), 200, "") // the quota is per account
	// The next UTC day starts again.
	e.clock.Set(day.Add(24 * time.Hour))
	e.want(try(atok, newBlob(c.id, "image", 1, 1), nil), 200, "")
}

// Wire §9 "Finalize" and operations §8: the fenced attempt, a wrong
// object, a lost answer, and the cleanup and sweep jobs.
func TestAttachmentFinalizeAndCleanup(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	ctx := context.Background()
	make1 := func(fill byte) (id, staging, url string, hs map[string]string, bl blob) {
		t.Helper()
		bl = newBlob(c.id, "image", 64, fill)
		r, url, hs := e.reserve(atok, bl)
		e.want(r, 200, "")
		id = r.Body["attachment_id"].(string)
		return id, e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id), url, hs, bl
	}
	state := func(id string) string { return e.text(`SELECT state FROM attachments WHERE id = $1`, id) }

	// Two finalizes at once: the younger attempt holds the row for 2 minutes.
	id, staging, url, hs, bl := make1(1)
	if err := e.bucket.Upload(url, hs, bl.body); err != nil {
		t.Fatal(err)
	}
	e.exec(`UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = $3 WHERE id = $1`, id, ids.NewV4(), e.clock.Now())
	r := e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 409, "idempotency_in_progress")
	if r.Header.Get("Retry-After") != "1" {
		t.Fatalf("%v", r.Header)
	}
	e.clock.Advance(2*time.Minute - time.Second)
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 409, "idempotency_in_progress")
	e.clock.Advance(time.Second)
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 200, "")

	// A lost answer: the final object is already there and matches; no
	// second copy is needed even with the staging object gone.
	id, staging, url, hs, bl = make1(2)
	if err := e.bucket.Put(ctx, "final/"+id, bl.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 200, "")

	// A wrong object in staging: failed, staging deleted, then gone.
	id, staging, _, _, _ = make1(3)
	if err := e.bucket.Put(ctx, staging, []byte("something else")); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 422, "checksum_mismatch")
	if state(id) != "failed" || e.bucket.Has(staging) {
		t.Fatalf("after a mismatch: %s, staging %v", state(id), e.bucket.Has(staging))
	}
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 410, "gone")
	e.want(e.call("GET", "/v1/attachments/"+id, btok, nil), 410, "gone")
	// Same size, other bytes.
	id, staging, _, _, _ = make1(4)
	_ = e.bucket.Put(ctx, staging, make([]byte, 64))
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 422, "checksum_mismatch")
	// The copy fails: the row stays finalizing and a later attempt succeeds.
	id, staging, url, hs, bl = make1(5)
	_ = e.bucket.Upload(url, hs, bl.body)
	e.bucket.Fail = func(op, key string) error {
		if op == "copy" {
			return context.DeadlineExceeded
		}
		return nil
	}
	r = e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil)
	if r.Status < 500 || state(id) != "finalizing" {
		t.Fatalf("%d %s", r.Status, state(id))
	}
	e.bucket.Fail = nil
	e.clock.Advance(2 * time.Minute)
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 200, "")
	done := id

	// The attachments job. A reservation never finalized fails after 1
	// hour and leaves its upload counter, once; its objects go; the row
	// goes 24 hours later.
	counted := func() (int, int) {
		return e.count(`SELECT coalesce(sum(n), 0) FROM upload_counters WHERE account_id = $1`, ana.account),
			e.count(`SELECT coalesce(sum(bytes), 0) FROM upload_counters WHERE account_id = $1`, ana.account)
	}
	id, staging, url, hs, bl = make1(6)
	_ = e.bucket.Upload(url, hs, bl.body)
	n0, b0 := counted()
	e.clock.Advance(59 * time.Minute)
	e.run("attachments")
	if state(id) != "reserved" {
		t.Fatal("failed before 1 hour")
	}
	e.clock.Advance(2 * time.Minute)
	e.run("attachments")
	n1, b1 := counted()
	if state(id) != "failed" || n1 != n0-1 || b1 != b0-64 || e.bucket.Has(staging) {
		t.Fatalf("%s %d %d staging %v", state(id), n0-n1, b0-b1, e.bucket.Has(staging))
	}
	e.run("attachments")
	if n2, b2 := counted(); n2 != n1 || b2 != b1 {
		t.Fatal("the reservation left its counter twice")
	}
	if e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NOT NULL`, id) != 1 {
		t.Fatal("objects not marked gone")
	}
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 410, "gone")
	e.clock.Advance(24*time.Hour + time.Minute)
	e.bindAlive(atok)
	e.run("attachments")
	if e.count(`SELECT count(*) FROM attachments WHERE id = $1`, id) != 0 {
		t.Fatal("the row stayed after 24 hours")
	}
	// A bucket that fails keeps the row for the next pass; readyz says
	// objects after an hour.
	id, staging, url, hs, bl = make1(7)
	_ = e.bucket.Upload(url, hs, bl.body)
	e.clock.Advance(61 * time.Minute)
	e.bucket.Fail = func(op, key string) error {
		if op == "delete" {
			return context.DeadlineExceeded
		}
		return nil
	}
	e.run("attachments")
	if state(id) != "failed" || e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NULL`, id) != 1 || !e.bucket.Has(staging) {
		t.Fatal("a failed delete marked the objects gone")
	}
	e.clock.Advance(61 * time.Minute)
	if codes := e.app.Devs.ObjectsCheck()(ctx); len(codes) != 1 || codes[0] != "objects" {
		t.Fatalf("%v", codes)
	}
	e.bucket.Fail = nil
	e.run("attachments")
	if e.bucket.Has(staging) || len(e.app.Devs.ObjectsCheck()(ctx)) != 0 {
		t.Fatal("the next pass did not clean up")
	}
	// Expiry: a final row 30 days after finalize is failed and its object
	// deleted.
	if !e.bucket.Has("final/" + done) {
		t.Fatal("the final object is missing")
	}
	e.clock.Advance(30 * 24 * time.Hour)
	e.run("attachments")
	if state(done) != "failed" || e.bucket.Has("final/"+done) {
		t.Fatalf("%s, object %v", state(done), e.bucket.Has("final/"+done))
	}

	// The sweep: by LastModified only. An orphan final object goes after 31
	// days, a staging one after 1 day; a live final row spares its object.
	e.bindAlive(atok)
	_ = e.bucket.Put(ctx, "final/"+ids.NewV4().String(), []byte("orphan"))
	_ = e.bucket.Put(ctx, "final/not-an-id", []byte("orphan"))
	_ = e.bucket.Put(ctx, "staging/orphan", []byte("orphan"))
	_ = e.bucket.Put(ctx, "banned/x.json", []byte("{}"))
	id, _, url, hs, bl = make1(8)
	_ = e.bucket.Upload(url, hs, bl.body)
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", atok, nil), 200, "")
	e.clock.Advance(25 * time.Hour)
	e.run("sweep")
	if e.bucket.Has("staging/orphan") {
		t.Fatal("a day-old staging object stayed")
	}
	e.clock.Advance(31 * 24 * time.Hour)
	// The row would have expired by now; keep it live to prove a row
	// spares its object.
	e.exec(`UPDATE attachments SET expires_at = $2 WHERE id = $1`, id, e.clock.Now().Add(time.Hour))
	e.run("sweep")
	objects, _ := e.bucket.List(ctx, "final/")
	if len(objects) != 1 || objects[0].Key != "final/"+id || !e.bucket.Has("banned/x.json") {
		t.Fatalf("after the sweep: %v", objects)
	}
	// Delete Account: its rows are failed and lose the account id.
	e.bindAlive(atok)
	rows := e.count(`SELECT count(*) FROM attachments WHERE account_id = $1`, ana.account)
	e.passkeyReauth(anaPK, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	if rows == 0 || e.count(`SELECT count(*) FROM attachments WHERE account_id IS NULL AND state = 'failed'`) != rows ||
		e.count(`SELECT count(*) FROM attachments WHERE account_id IS NOT NULL`) != 0 ||
		e.count(`SELECT count(*) FROM upload_counters WHERE account_id = $1`, ana.account) != 0 {
		t.Fatalf("after Delete Account: %d rows before", rows)
	}
	e.run("attachments")
	if objects, _ := e.bucket.List(ctx, "final/"); len(objects) != 0 {
		t.Fatalf("a deleted account's files stayed: %v", objects)
	}
}

type hookBucket struct {
	bucket.Store
	onDelete func(ctx context.Context, key string) error
}

func (h *hookBucket) Delete(ctx context.Context, key string) error {
	if h.onDelete != nil {
		return h.onDelete(ctx, key)
	}
	return h.Store.Delete(ctx, key)
}

// Regression: attachment cleanup workers recover panics instead of crashing the
// process, leave affected rows eligible for retry, persist already-completed
// deletions when ctx is cancelled, and sweep final candidates in bounded chunks.
func TestAttachmentWorkersPanicAndCancellation(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	c := e.dmChat(ana, ad, ben)
	ctx := context.Background()

	make1 := func(fill byte) (id, staging, url string, hs map[string]string, bl blob) {
		t.Helper()
		bl = newBlob(c.id, "image", 64, fill)
		r, url, hs := e.reserve(atok, bl)
		e.want(r, 200, "")
		id = r.Body["attachment_id"].(string)
		return id, e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id), url, hs, bl
	}

	origBucket := e.app.Devs.Bucket
	defer func() { e.app.Devs.Bucket = origBucket }()

	// 1. Worker panic in RunAttachments step 3 (staging leftovers of final rows):
	// recovered, propagated to runner, and panicked row stays retryable.
	id1, st1, url1, hs1, bl1 := make1(1)
	if err := e.bucket.Upload(url1, hs1, bl1.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+id1+"/finalize", atok, nil), 200, "")
	if err := e.bucket.Put(ctx, st1, bl1.body); err != nil {
		t.Fatal(err)
	}
	e.exec(`UPDATE attachments SET staging_gone_at = NULL WHERE id = $1`, id1)

	e.app.Devs.Bucket = &hookBucket{
		Store: origBucket,
		onDelete: func(ctx context.Context, key string) error {
			if key == st1 {
				panic("boom-staging")
			}
			return origBucket.Delete(ctx, key)
		},
	}
	if err := e.app.Jobs.RunNow(ctx, "attachments"); err == nil || !strings.Contains(err.Error(), "panic") {
		t.Fatalf("step 3 panic: err = %v, want panic error", err)
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND staging_gone_at IS NULL`, id1); n != 1 {
		t.Fatalf("panicked staging row was marked gone")
	}
	e.app.Devs.Bucket = origBucket
	e.run("attachments")
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND staging_gone_at IS NOT NULL`, id1); n != 1 || e.bucket.Has(st1) {
		t.Fatalf("retry after step 3 panic did not clean up staging")
	}

	// 2. Worker panic in RunAttachments step 4 (failed rows objects):
	// recovered, propagated to runner, and panicked row stays retryable.
	id2, st2, url2, hs2, bl2 := make1(2)
	if err := e.bucket.Upload(url2, hs2, bl2.body); err != nil {
		t.Fatal(err)
	}
	e.exec(`UPDATE attachments SET state = 'failed', failed_at = $2, objects_gone_at = NULL WHERE id = $1`, id2, e.clock.Now())

	e.app.Devs.Bucket = &hookBucket{
		Store: origBucket,
		onDelete: func(ctx context.Context, key string) error {
			if key == st2 {
				panic("boom-failed")
			}
			return origBucket.Delete(ctx, key)
		},
	}
	if err := e.app.Jobs.RunNow(ctx, "attachments"); err == nil || !strings.Contains(err.Error(), "panic") {
		t.Fatalf("step 4 panic: err = %v, want panic error", err)
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NULL`, id2); n != 1 {
		t.Fatalf("panicked failed row was marked gone")
	}
	e.app.Devs.Bucket = origBucket
	e.run("attachments")
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NOT NULL`, id2); n != 1 || e.bucket.Has(st2) {
		t.Fatalf("retry after step 4 panic did not clean up failed objects")
	}

	// 3. Worker panic in Sweep (deleteKeys): recovered and propagated.
	orphan := "staging/panic-orphan"
	if err := e.bucket.Put(ctx, orphan, []byte("old")); err != nil {
		t.Fatal(err)
	}
	e.clock.Advance(25 * time.Hour)
	e.app.Devs.Bucket = &hookBucket{
		Store: origBucket,
		onDelete: func(ctx context.Context, key string) error {
			if key == orphan {
				panic("boom-sweep")
			}
			return origBucket.Delete(ctx, key)
		},
	}
	if err := e.app.Jobs.RunNow(ctx, "sweep"); err == nil || !strings.Contains(err.Error(), "panic") {
		t.Fatalf("sweep panic: err = %v, want panic error", err)
	}
	if !e.bucket.Has(orphan) {
		t.Fatalf("panicked sweep object disappeared")
	}
	e.app.Devs.Bucket = origBucket
	e.run("sweep")
	if e.bucket.Has(orphan) {
		t.Fatalf("retry after sweep panic did not delete orphan")
	}

	// 4. Cancellation partial-success bookkeeping in RunAttachments (step 3 & step 4):
	// items deleted before ctx cancellation still have their DB bookkeeping persisted.
	e.bindAlive(atok)
	s1, s1Key, s1URL, s1HS, s1BL := make1(3)
	if err := e.bucket.Upload(s1URL, s1HS, s1BL.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+s1+"/finalize", atok, nil), 200, "")
	s2, s2Key, s2URL, s2HS, s2BL := make1(4)
	if err := e.bucket.Upload(s2URL, s2HS, s2BL.body); err != nil {
		t.Fatal(err)
	}
	e.want(e.call("POST", "/v1/attachments/"+s2+"/finalize", atok, nil), 200, "")
	_ = e.bucket.Put(ctx, s1Key, s1BL.body)
	_ = e.bucket.Put(ctx, s2Key, s2BL.body)
	e.exec(`UPDATE attachments SET staging_gone_at = NULL WHERE id IN ($1, $2)`, s1, s2)

	cctx, cancel := context.WithCancel(ctx)
	s1Done := make(chan struct{})
	var s1Once sync.Once
	e.app.Devs.Bucket = &hookBucket{
		Store: origBucket,
		onDelete: func(dctx context.Context, key string) error {
			if key == s1Key {
				err := origBucket.Delete(dctx, key)
				s1Once.Do(func() {
					close(s1Done)
					cancel()
				})
				return err
			}
			if key == s2Key {
				<-s1Done
				<-dctx.Done()
				return dctx.Err()
			}
			return origBucket.Delete(dctx, key)
		},
	}
	if err := e.app.Devs.RunAttachments(cctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("step 3 cancel: err = %v, want context.Canceled", err)
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND staging_gone_at IS NOT NULL`, s1); n != 1 {
		t.Fatalf("completed staging delete bookkeeping was lost on cancel")
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND staging_gone_at IS NULL`, s2); n != 1 || !e.bucket.Has(s2Key) {
		t.Fatalf("cancelled staging row should remain pending for retry")
	}
	e.app.Devs.Bucket = origBucket
	e.run("attachments")

	// Step 4 cancellation bookkeeping (failed rows objects).
	f1, f1Key, f1URL, f1HS, f1BL := make1(5)
	if err := e.bucket.Upload(f1URL, f1HS, f1BL.body); err != nil {
		t.Fatal(err)
	}
	_ = e.bucket.Put(ctx, "final/"+f1, f1BL.body)
	f2, f2Key, f2URL, f2HS, f2BL := make1(6)
	if err := e.bucket.Upload(f2URL, f2HS, f2BL.body); err != nil {
		t.Fatal(err)
	}
	_ = e.bucket.Put(ctx, "final/"+f2, f2BL.body)
	e.exec(`UPDATE attachments SET state = 'failed', failed_at = $3, objects_gone_at = NULL WHERE id IN ($1, $2)`, f1, f2, e.clock.Now())

	cctx2, cancel2 := context.WithCancel(ctx)
	f1Done := make(chan struct{})
	var f1Once sync.Once
	e.app.Devs.Bucket = &hookBucket{
		Store: origBucket,
		onDelete: func(dctx context.Context, key string) error {
			switch key {
			case f1Key:
				return origBucket.Delete(dctx, key)
			case "final/" + f1:
				err := origBucket.Delete(dctx, key)
				f1Once.Do(func() {
					close(f1Done)
					cancel2()
				})
				return err
			case f2Key, "final/" + f2:
				<-f1Done
				<-dctx.Done()
				return dctx.Err()
			default:
				return origBucket.Delete(dctx, key)
			}
		},
	}
	if err := e.app.Devs.RunAttachments(cctx2); !errors.Is(err, context.Canceled) {
		t.Fatalf("step 4 cancel: err = %v, want context.Canceled", err)
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NOT NULL`, f1); n != 1 {
		t.Fatalf("completed failed-object delete bookkeeping was lost on cancel")
	}
	if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND objects_gone_at IS NULL`, f2); n != 1 {
		t.Fatalf("cancelled failed row should remain pending for retry")
	}
	e.app.Devs.Bucket = origBucket
	e.run("attachments")

	// 5. Sweep final candidates across multiple 500-item chunks, sparing live rows.
	for i := 0; i < 520; i++ {
		if err := e.bucket.Put(ctx, "final/"+ids.NewV4().String(), []byte("x")); err != nil {
			t.Fatal(err)
		}
	}
	e.clock.Advance(32 * 24 * time.Hour)
	// Keep s1 live while s2/id1 expire so only s1 survives across chunks.
	e.exec(`UPDATE attachments SET expires_at = $2 WHERE id = $1`, s1, e.clock.Now().Add(time.Hour))
	e.exec(`UPDATE attachments SET expires_at = $3 WHERE id IN ($1, $2)`, id1, s2, e.clock.Now().Add(-time.Hour))
	e.run("sweep")
	remaining, err := e.bucket.List(ctx, "final/")
	if err != nil {
		t.Fatal(err)
	}
	if len(remaining) != 1 || remaining[0].Key != "final/"+s1 {
		t.Fatalf("after chunked sweep: got %d objects (%v), want only final/%s", len(remaining), remaining, s1)
	}
}
