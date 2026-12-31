package flowtest_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/ids"
)

const kib = 1 << 10

// partsEnv is a DM between ana and ben, both accepted, and ana's uploads.
type partsEnv struct {
	*env
	conv       ids.ID
	ana        *person
	anaPK      *passkey
	atok, btok string
}

func newPartsEnv(t *testing.T) *partsEnv {
	t.Helper()
	e := newDeviceEnv(t)
	e.gateOff()
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	return &partsEnv{env: e, conv: e.dmChat(ana, ad, ben).id, ana: ana, anaPK: anaPK, atok: atok, btok: btok}
}

func stdB64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

// noise is n bytes that differ everywhere, so a misplaced part shows.
func noise(n int, seed uint64) []byte {
	out := make([]byte, n)
	r := rand.New(rand.NewPCG(seed, 1))
	for i := range out {
		out[i] = byte(r.Uint32())
	}
	return out
}

func (e *partsEnv) reserveParts(body []byte, kind string) string {
	e.t.Helper()
	bl := newBlob(e.conv, kind, 1, 0)
	sum := sha256.Sum256(body)
	bl.req["size"], bl.req["sha256"], bl.req["resumable"] = len(body), stdB64(sum[:]), true
	r := e.want(e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req), 200, "")
	return r.Body["attachment_id"].(string)
}

// put sends one part with a Content-Range of its own.
func (e *partsEnv) put(token, id, contentRange string, body []byte) resp {
	e.t.Helper()
	r, err := e.tryPut(token, id, contentRange, body)
	if err != nil {
		e.t.Fatal(err)
	}
	return r
}

func (e *partsEnv) tryPut(token, id, contentRange string, body []byte) (resp, error) {
	req, err := http.NewRequest("PUT", e.base+"/v1/attachments/"+id+"/parts", bytes.NewReader(body))
	if err != nil {
		return resp{}, err
	}
	req.Header.Set("Plain-Client", "ios/500/1")
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("Content-Range", contentRange)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return resp{}, err
	}
	defer res.Body.Close()
	out := resp{Status: res.StatusCode, Header: res.Header}
	return out, json.NewDecoder(res.Body).Decode(&out.Body)
}

func rangeOf(from, to, size int) string { return fmt.Sprintf("bytes %d-%d/%d", from, to-1, size) }

// part sends object[from:to].
func (e *partsEnv) part(id string, object []byte, from, to int) resp {
	e.t.Helper()
	return e.put(e.atok, id, rangeOf(from, to, len(object)), object[from:to])
}

// received is GET …/parts' ranges as text.
func (e *partsEnv) received(id string) string {
	e.t.Helper()
	return fmt.Sprint(e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 200, "").Body["received"])
}

func (e *partsEnv) giveUp(id string) resp {
	e.t.Helper()
	return e.call("DELETE", "/v1/attachments/"+id, e.atok, nil)
}

func (e *partsEnv) state(id string) string {
	e.t.Helper()
	return e.text(`SELECT state FROM attachments WHERE id = $1`, id)
}

func (e *partsEnv) partObjects() []bucket.Object {
	e.t.Helper()
	out, err := e.bucket.List(context.Background(), "parts/")
	if err != nil {
		e.t.Fatal(err)
	}
	return out
}

// nothingLeft fails if the ended upload left a range or an object.
func (e *partsEnv) nothingLeft(id string) {
	e.t.Helper()
	if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1`, id); n != 0 || len(e.partObjects()) != 0 || e.bucket.Has("final/"+id) {
		e.t.Fatalf("left behind: %d ranges, objects %v, final %v", n, e.partObjects(), e.bucket.Has("final/"+id))
	}
}

// Wire §9 "Parts": the reserve's answer, parts in any order, twice, joined
// ranges, and the exact bytes in the bucket. No single part is logged.
func TestPartsArriveInAnyOrder(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(5*4*kib+100, 1)
	size := len(object)
	bl := newBlob(e.conv, "image", 1, 0)
	sum := sha256.Sum256(object)
	bl.req["size"], bl.req["sha256"], bl.req["resumable"] = size, stdB64(sum[:]), true
	key := ids.NewV7(e.clock.Now())
	r := e.want(e.idem("POST", "/v1/attachments", e.atok, key, bl.req), 200, "")
	id := r.Body["attachment_id"].(string)
	parts := r.Body["parts"].(map[string]any)
	if len(r.Body) != 3 || r.Body["expires_at"] != float64(e.clock.Now().Add(30*24*time.Hour).UnixMilli()) ||
		len(parts) != 3 || parts["unit"] != float64(4*kib) || parts["max"] != float64(1024*kib) || parts["ends_at"] != float64(e.clock.Now().Add(time.Hour).UnixMilli()) {
		t.Fatalf("%v", r.Body)
	}
	// A lost answer: the same reservation, counted once.
	again := e.want(e.idem("POST", "/v1/attachments", e.atok, key, bl.req), 200, "")
	if again.Body["attachment_id"] != id || e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account) != 1 ||
		e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account) != size {
		t.Fatalf("%v", again.Body)
	}
	if got := e.received(id); got != "[]" {
		t.Fatal(got)
	}
	logged := strings.Count(e.logs.String(), `"method":"PUT"`)
	steps := []struct {
		from, to int
		received string
	}{
		{8 * kib, 16 * kib, "[[8192 16384]]"},
		{20 * kib, size, "[[8192 16384] [20480 20580]]"},
		{0, 4 * kib, "[[0 4096] [8192 16384] [20480 20580]]"},
		{8 * kib, 16 * kib, "[[0 4096] [8192 16384] [20480 20580]]"}, // twice
		{4 * kib, 8 * kib, "[[0 16384] [20480 20580]]"},
	}
	for _, s := range steps {
		r := e.want(e.part(id, object, s.from, s.to), 200, "")
		if len(r.Body) != 2 || r.Body["complete"] != false {
			t.Fatalf("%v", r.Body)
		}
		if got := e.received(id); got != s.received {
			t.Fatalf("after %d-%d: %s, want %s", s.from, s.to, got, s.received)
		}
	}
	e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 503, "not_ready")
	e.want(e.call("POST", "/v1/attachments/"+id+"/finalize", e.atok, nil), 409, "not_uploaded")
	if r := e.want(e.part(id, object, 16*kib, 20*kib), 200, ""); r.Body["complete"] != true || r.Body["received_bytes"] != float64(size) {
		t.Fatalf("%v", r.Body)
	}
	if got := e.received(id); got != fmt.Sprintf("[[0 %d]]", size) {
		t.Fatal(got)
	}
	if n := strings.Count(e.logs.String(), `"method":"PUT"`); n != logged {
		t.Fatalf("%d parts were logged", n-logged)
	}
	// The bytes, from the bucket: 5 objects that make the whole.
	whole := make([]byte, size)
	objects := e.partObjects()
	if len(objects) != 5 {
		t.Fatalf("%v", objects)
	}
	for _, o := range objects {
		var at int
		if _, err := fmt.Sscanf(o.Key[strings.LastIndex(o.Key, "/")+1:], "%d-", &at); err != nil {
			t.Fatal(err)
		}
		b, _ := e.bucket.Get(context.Background(), o.Key)
		copy(whole[at:], b)
	}
	if !bytes.Equal(whole, object) {
		t.Fatal("the parts in the bucket are not the object")
	}
}

// Every range that does not fit, and every caller that is not the reserver.
func TestPartsRefusals(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(40*kib, 2)
	size := len(object)
	id := e.reserveParts(object, "image")
	e.want(e.part(id, object, 8*kib, 16*kib), 200, "")
	// Overlaps, and other bytes for a stored range: refused, nothing changes.
	other := slices.Clone(object)
	other[8*kib] ^= 1
	for _, c := range [][2]int{{8 * kib, 12 * kib}, {4 * kib, 12 * kib}, {12 * kib, 20 * kib}, {0, 40 * kib}, {4 * kib, 20 * kib}} {
		e.want(e.part(id, object, c[0], c[1]), 409, "part_conflict")
	}
	e.want(e.part(id, other, 8*kib, 16*kib), 409, "part_conflict")
	if e.received(id) != "[[8192 16384]]" || len(e.partObjects()) != 1 {
		t.Fatalf("%s %v", e.received(id), e.partObjects())
	}
	// Shape.
	for _, h := range []string{"", "bytes 0-4095", "bytes 0-4095/*", "bytes */40960", "bytes 0-4095/40961", "bytes 4095-0/40960", "bytes 100-4195/40960",
		"bytes 0-4094/40960", "bytes 36864-40960/40960", "bytes 40960-45055/40960", "bytes -1-4095/40960", "bytes 00-4095/40960",
		"items 0-4095/40960", "bytes 0-99999999999999999999/40960", "bytes 0-4095,8192-12287/40960"} {
		e.want(e.put(e.atok, id, h, object[:4*kib]), 400, "malformed")
	}
	// A body shorter or longer than its range.
	e.want(e.put(e.atok, id, rangeOf(16*kib, 20*kib, size), object[:4*kib-1]), 400, "malformed")
	e.want(e.put(e.atok, id, rangeOf(16*kib, 20*kib, size), object[:4*kib+1]), 400, "malformed")
	// Over the largest part.
	big := noise(3<<20, 3)
	bigID := e.reserveParts(big, "image")
	e.want(e.part(bigID, big, 0, 1<<20+4*kib), 400, "malformed")
	e.want(e.part(bigID, big, 0, 1<<20), 200, "")
	// Anyone else, a second device of the account included: it does not exist.
	a2, r := e.ana.enroll(e.anaPK)
	e.want(r, 200, "")
	for _, tok := range []string{e.btok, a2.token} {
		e.want(e.put(tok, id, rangeOf(16*kib, 20*kib, size), object[16*kib:20*kib]), 404, "not_found")
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", tok, nil), 404, "not_found")
	}
	e.want(e.put(e.atok, ids.NewV4().String(), rangeOf(0, 4*kib, size), object[:4*kib]), 404, "not_found")
	e.want(e.put(e.atok, "x", rangeOf(0, 4*kib, size), object[:4*kib]), 404, "not_found")
	e.want(e.put("bad", id, rangeOf(0, 4*kib, size), object[:4*kib]), 401, "session_invalid")
	// A direct upload takes no parts.
	r, _, _ = e.reserve(e.atok, newBlob(e.conv, "image", 4*kib, 1))
	e.want(r, 200, "")
	direct := r.Body["attachment_id"].(string)
	e.want(e.put(e.atok, direct, rangeOf(0, 4*kib, 4*kib), object[:4*kib]), 404, "not_found")
	e.want(e.call("GET", "/v1/attachments/"+direct+"/parts", e.atok, nil), 404, "not_found")
}

// The grid keeps the number of parts bounded, and every gap can be filled.
func TestPartsGrid(t *testing.T) {
	e := newPartsEnv(t)
	for _, c := range []struct{ size, unit, max int }{
		{1, 4 * kib, 1024 * kib}, {8 << 20, 4 * kib, 1024 * kib}, {8<<20 + 1, 8 * kib, 1024 * kib},
		{25 << 20, 16 * kib, 1024 * kib}, {100 << 20, 52 * kib, 19 * 52 * kib},
	} {
		bl := newBlob(e.conv, "video", 1, 0)
		bl.req["size"], bl.req["resumable"] = c.size, true
		p := e.want(e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req), 200, "").Body["parts"].(map[string]any)
		if p["unit"] != float64(c.unit) || p["max"] != float64(c.max) || (c.size+c.unit-1)/c.unit > 2048 {
			t.Errorf("%d: %v", c.size, p)
		}
	}
	// The smallest object is one short part.
	one := []byte{7}
	id := e.reserveParts(one, "image")
	if r := e.want(e.part(id, one, 0, 1), 200, ""); r.Body["complete"] != true {
		t.Fatalf("%v", r.Body)
	}
}

// A connection cut in the middle of a body leaves no claim and no object,
// and the same part can go again at once, in another size too.
func TestPartCutInTheMiddle(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 4)
	id := e.reserveParts(object, "image")
	conn, err := net.Dial("tcp", strings.TrimPrefix(e.base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprintf(conn, "PUT /v1/attachments/%s/parts HTTP/1.1\r\nHost: x\r\nPlain-Client: ios/500/1\r\nAuthorization: Bearer %s\r\n"+
		"Content-Type: application/octet-stream\r\nContent-Range: %s\r\nContent-Length: %d\r\n\r\n", id, e.atok, rangeOf(0, 32*kib, len(object)), 32*kib)
	if _, err := conn.Write(object[:20*kib]); err != nil {
		t.Fatal(err)
	}
	_ = conn.(*net.TCPConn).CloseWrite()
	_, _ = io.Copy(io.Discard, conn) // until the server has answered or hung up
	_ = conn.Close()
	if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1`, id); n != 0 || len(e.partObjects()) != 0 {
		t.Fatalf("a cut part left %d claims and %v", n, e.partObjects())
	}
	e.want(e.part(id, object, 0, 16*kib), 200, "")
	e.want(e.part(id, object, 16*kib, 64*kib), 200, "")
}

// A session that ends while a body arrives stores nothing.
func TestPartSessionEndsMeanwhile(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(16*kib, 11)
	id := e.reserveParts(object, "image")
	e.limitsOn() // its count shows that the request is past its first checks
	body, w := io.Pipe()
	req, _ := http.NewRequest("PUT", e.base+"/v1/attachments/"+id+"/parts", body)
	req.ContentLength = 16 * kib
	req.Header = http.Header{"Plain-Client": {"ios/500/1"}, "Authorization": {"Bearer " + e.atok}, "Content-Type": {"application/octet-stream"},
		"Content-Range": {rangeOf(0, 16*kib, len(object))}}
	status := make(chan int, 1)
	go func() {
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			status <- 0
			return
		}
		res.Body.Close()
		status <- res.StatusCode
	}()
	if _, err := w.Write(object[:8*kib]); err != nil {
		t.Fatal(err)
	}
	e.eventually(func() bool {
		return e.count(`SELECT coalesce(max(n), 0) FROM rate_limits WHERE bucket = 'attachment_parts'`) > 0
	})
	e.exec(`DELETE FROM sessions WHERE account_id = $1`, e.ana.account)
	_, _ = w.Write(object[8*kib:])
	w.Close()
	if got := <-status; got != 401 {
		t.Fatalf("%d", got)
	}
	if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1`, id); n != 0 || len(e.partObjects()) != 0 {
		t.Fatalf("%d claims, %v", n, e.partObjects())
	}
}

// The caller hangs up once its whole body arrived: the part is stored all
// the same.
func TestPartStoredWithoutItsCaller(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 5)
	id := e.reserveParts(object, "image")
	writing, release := make(chan struct{}), make(chan struct{})
	e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(ctx context.Context, _ []byte) error {
		close(writing)
		<-release
		return ctx.Err()
	}}
	ctx, cancel := context.WithCancel(context.Background())
	req, _ := http.NewRequestWithContext(ctx, "PUT", e.base+"/v1/attachments/"+id+"/parts", bytes.NewReader(object[:32*kib]))
	req.Header = http.Header{"Plain-Client": {"ios/500/1"}, "Authorization": {"Bearer " + e.atok}, "Content-Type": {"application/octet-stream"},
		"Content-Range": {rangeOf(0, 32*kib, len(object))}}
	done := make(chan error, 1)
	go func() {
		_, err := http.DefaultClient.Do(req)
		done <- err
	}()
	<-writing
	cancel()
	if err := <-done; err == nil {
		t.Fatal("the caller got an answer")
	}
	// Meanwhile the range is taken: for the same bytes and for others.
	e.app.Devs.Bucket = e.bucket
	e.want(e.part(id, object, 0, 32*kib), 409, "idempotency_in_progress")
	e.want(e.part(id, object, 0, 16*kib), 409, "idempotency_in_progress")
	if got := e.received(id); got != "[]" {
		t.Fatal(got)
	}
	close(release)
	e.eventually(func() bool { return e.received(id) == "[[0 32768]]" })
	e.want(e.part(id, object, 0, 32*kib), 200, "")
}

// partHook runs onPut before a Put reaches the store.
type partHook struct {
	bucket.Store
	onPut func(ctx context.Context, body []byte) error
}

func (h *partHook) Put(ctx context.Context, key string, body []byte) error {
	if err := h.onPut(ctx, body); err != nil {
		return err
	}
	return h.Store.Put(ctx, key, body)
}

func (e *partsEnv) eventually(ok func() bool) {
	e.t.Helper()
	for range 500 {
		if ok() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	e.t.Fatal("still not so after 5 s")
}

// A process that ends between the claim and the note of it: the range is
// free again after 2 minutes, for parts of another size too, and what the
// lost request wrote goes with the upload.
func TestPartClaimLeftByACrash(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 6)
	id := e.reserveParts(object, "image")
	e.exec(`INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at) VALUES ($1, 0, 32768, '\x01', $2, $3)`,
		id, ids.NewV4(), e.clock.Now())
	prefix := "parts/" + strings.TrimPrefix(e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id), "staging/") + "/"
	if err := e.bucket.Put(context.Background(), prefix+"0-01", object[:32*kib]); err != nil {
		t.Fatal(err)
	}
	if got := e.received(id); got != "[]" {
		t.Fatalf("a claim shows as received: %s", got)
	}
	e.want(e.part(id, object, 0, 16*kib), 409, "idempotency_in_progress")
	e.want(e.part(id, object, 32*kib, 64*kib), 200, "") // beside it
	e.clock.Advance(2 * time.Minute)
	e.want(e.part(id, object, 0, 16*kib), 200, "")
	if r := e.want(e.part(id, object, 16*kib, 32*kib), 200, ""); r.Body["complete"] != true {
		t.Fatalf("%v", r.Body)
	}
	e.exec(`UPDATE attachments SET state = 'failed', failed_at = $2 WHERE id = $1`, id, e.clock.Now())
	e.run("attachment_parts")
	e.nothingLeft(id)
}

// The bucket refuses a part, or takes it without an answer: no claim stays,
// and the same part goes again at once.
func TestPartBucketFailure(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(8*kib, 7)
	id := e.reserveParts(object, "image")
	fail := func(op, key string) error {
		if op == "put" {
			return errors.New("bucket down")
		}
		return nil
	}
	e.bucket.Fail = fail
	e.want(e.part(id, object, 0, 4*kib), 500, "internal")
	e.bucket.Fail, e.bucket.FailAfter = nil, fail
	e.want(e.part(id, object, 0, 4*kib), 500, "internal")
	e.bucket.FailAfter = nil
	if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1`, id); n != 0 || e.received(id) != "[]" {
		t.Fatalf("%d claims", n)
	}
	e.want(e.part(id, object, 0, 8*kib), 200, "")
}

// Many requests for one place at once, with the same bytes, other bytes and
// other lengths: one part wins, and the bucket holds what it said.
func TestPartsRace(t *testing.T) {
	e := newPartsEnv(t)
	for round := range 8 {
		object := noise(64*kib, uint64(100+round))
		id := e.reserveParts(object, "image")
		var wg sync.WaitGroup
		type won struct {
			to   int
			body []byte
		}
		wins := make(chan won, 8)
		for i := range 8 {
			to := []int{4, 8, 16, 32}[i%4] * kib
			body := slices.Clone(object[:to])
			if i >= 4 {
				body[0] ^= 1
			}
			wg.Add(1)
			go func() {
				defer wg.Done()
				for {
					r, err := e.tryPut(e.atok, id, rangeOf(0, to, len(object)), body)
					switch {
					case err != nil:
						t.Error(err)
					case r.Status == 429: // four at once for an account
						time.Sleep(time.Millisecond)
						continue
					case r.Status == 200:
						wins <- won{to, body}
					case r.Status != 409:
						t.Errorf("%d %v", r.Status, r.Body)
					}
					return
				}
			}()
		}
		wg.Wait()
		close(wins)
		first, any := <-wins
		if !any || len(wins) != 0 {
			t.Fatalf("%d more winners, any %v", len(wins), any)
		}
		if got := e.received(id); got != fmt.Sprintf("[[0 %d]]", first.to) {
			t.Fatal(got)
		}
		sum := sha256.Sum256(first.body)
		if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1 AND sha256 = $2 AND length = $3 AND stored_at IS NOT NULL`, id, sum[:], first.to); n != 1 {
			t.Fatal("the row is not the winner's")
		}
		if e.count(`SELECT parts_bytes FROM attachments WHERE id = $1`, id) != first.to {
			t.Fatal("bytes counted twice")
		}
		e.exec(`UPDATE attachments SET state = 'failed', failed_at = $2 WHERE id = $1`, id, e.clock.Now())
		e.run("attachment_parts")
		e.nothingLeft(id)
	}
}

// The bounds: unfinished uploads and their bytes per account, requests per
// hour, bodies at once. A refused reserve counts nothing.
func TestPartsLimits(t *testing.T) {
	e := newPartsEnv(t)
	try := func(size int, resumable bool) resp {
		bl := newBlob(e.conv, "video", 1, 0)
		bl.req["size"], bl.req["resumable"] = size, resumable
		return e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req)
	}
	for range 5 {
		e.want(try(100<<20, true), 200, "")
	}
	r := e.want(try(12<<20+1, true), 429, "quota")
	if r.Header.Get("Retry-After") != "3600" || e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account) != 5 {
		t.Fatalf("%v", r.Header)
	}
	e.want(try(12<<20, true), 200, "")
	e.want(try(100<<20, false), 200, "") // a direct upload is not held back
	e.exec(`UPDATE attachments SET size = 1`)
	for range 44 {
		e.want(try(1, true), 200, "")
	}
	e.want(try(1, true), 429, "quota")

	// Four bodies at once.
	object := noise(64*kib, 8)
	e.exec(`UPDATE attachments SET state = 'failed', failed_at = $1`, e.clock.Now())
	id := e.reserveParts(object, "image")
	writing, release := make(chan struct{}, 4), make(chan struct{})
	e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(context.Context, []byte) error {
		writing <- struct{}{}
		<-release
		return nil
	}}
	var wg sync.WaitGroup
	for i := range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if r, err := e.tryPut(e.atok, id, rangeOf(i*4*kib, (i+1)*4*kib, len(object)), object[i*4*kib:(i+1)*4*kib]); err != nil || r.Status != 200 {
				t.Errorf("%v %v", r, err)
			}
		}()
	}
	for range 4 {
		<-writing
	}
	e.want(e.part(id, object, 16*kib, 20*kib), 429, "rate_limited")
	close(release)
	wg.Wait()
	e.app.Devs.Bucket = e.bucket
	e.want(e.part(id, object, 16*kib, 20*kib), 200, "")

	// 2,400 requests an hour, repeats included.
	e.limitsOn()
	e.want(e.part(id, object, 16*kib, 20*kib), 200, "")
	e.exec(`UPDATE rate_limits SET n = 2400 WHERE bucket = 'attachment_parts'`)
	e.want(e.part(id, object, 16*kib, 20*kib), 429, "rate_limited")
	e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 429, "rate_limited")
}

// An upload that ends, by age, Delete Account or give-up, takes no part, not one
// on its way either, and leaves nothing.
func TestPartsEnd(t *testing.T) {
	for _, how := range []string{"age", "delete account", "give up"} {
		for _, when := range []string{"before the write", "after the write"} {
			t.Run(how+" "+when, func(t *testing.T) {
				e := newPartsEnv(t)
				object := noise(64*kib, 9)
				id := e.reserveParts(object, "image")
				e.want(e.part(id, object, 0, 16*kib), 200, "")
				used := e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account)
				end := func() {
					switch how {
					case "age":
						e.exec(`UPDATE attachments SET state = 'failed', failed_at = $2 WHERE id = $1`, id, e.clock.Now())
						return
					case "give up":
						e.want(e.giveUp(id), 204, "")
						return
					}
					e.passkeyReauth(e.anaPK, e.atok)
					e.want(e.call("POST", "/v1/account/delete", e.atok, map[string]any{}), 200, "")
				}
				hook := &orderHook{Store: e.bucket}
				if when == "before the write" {
					hook.before = end
				} else {
					hook.after = end
				}
				e.app.Devs.Bucket = hook
				e.want(e.part(id, object, 16*kib, 32*kib), 410, "gone")
				e.app.Devs.Bucket = e.bucket
				if len(e.partObjects()) != 1 {
					t.Fatalf("the late part stayed: %v", e.partObjects())
				}
				e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 410, "gone")
				e.run("attachment_parts")
				e.run("attachments")
				e.nothingLeft(id)
				if how != "delete account" {
					if n := e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account); n != used {
						t.Fatalf("the quota moved from %d to %d", used, n)
					}
				}
				e.clock.Advance(24*time.Hour + time.Minute)
				e.run("attachments")
				if n := e.count(`SELECT count(*) FROM attachments WHERE id = $1`, id); n != 0 {
					t.Fatal("the row stayed")
				}
			})
		}
	}
}

// orderHook runs a step right before or right after a write lands.
type orderHook struct {
	bucket.Store
	before, after func()
}

func (h *orderHook) PutStream(ctx context.Context, key string, size int64, sum []byte, body io.Reader) error {
	if h.before != nil {
		h.before()
	}
	err := h.Store.PutStream(ctx, key, size, sum, body)
	if h.after != nil {
		h.after()
	}
	return err
}

func (h *orderHook) Put(ctx context.Context, key string, body []byte) error {
	if h.before != nil {
		h.before()
	}
	err := h.Store.Put(ctx, key, body)
	if h.after != nil {
		h.after()
	}
	return err
}

// The cleanup: the row waits for its objects, a failing bucket is tried
// again and shows in readyz, an upload that stored a part keeps its quota,
// one that never did gives it back, and the sweep goes by age alone.
func TestPartsCleanup(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	object := noise(64*kib, 10)
	sent, unsent := e.reserveParts(object, "image"), e.reserveParts(object, "image")
	e.want(e.part(sent, object, 0, 16*kib), 200, "")
	n, used := e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account), e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account)
	e.exec(`UPDATE attachments SET reserved_at = reserved_at - interval '30 days', ends_at = $1`, e.clock.Now())
	e.exec(`UPDATE upload_counters SET day = day - 30`)
	e.want(e.part(sent, object, 16*kib, 32*kib), 410, "gone")
	e.want(e.call("GET", "/v1/attachments/"+sent+"/parts", e.atok, nil), 410, "gone")
	e.run("attachments")
	if e.state(sent) != "failed" || e.state(unsent) != "failed" {
		t.Fatalf("%s %s", e.state(sent), e.state(unsent))
	}
	if n2, b2 := e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account), e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account); n2 != n-1 || b2 != used-len(object) {
		t.Fatalf("quota %d/%d, was %d/%d", n2, b2, n, used)
	}
	e.bucket.Fail = func(op, key string) error {
		if op == "delete" && strings.HasPrefix(key, "parts/") {
			return context.DeadlineExceeded
		}
		return nil
	}
	if err := e.app.Jobs.RunNow(ctx, "attachment_parts"); err == nil {
		t.Fatal("a failed delete passed for done")
	}
	e.clock.Advance(25 * time.Hour)
	e.bindAlive(e.atok)
	e.run("attachments")
	if e.count(`SELECT count(*) FROM attachments WHERE id = $1`, sent) != 1 {
		t.Fatal("the row went before its objects")
	}
	if codes := e.app.Devs.ObjectsCheck()(ctx); len(codes) != 1 {
		t.Fatalf("%v", codes)
	}
	e.bucket.Fail = nil
	e.run("attachment_parts")
	e.run("attachments")
	e.nothingLeft(sent)
	if codes := e.app.Devs.ObjectsCheck()(ctx); len(codes) != 0 {
		t.Fatalf("%v", codes)
	}
	e.clock.Advance(24*time.Hour + time.Minute)
	e.run("attachments")
	if e.count(`SELECT count(*) FROM attachments`) != 0 {
		t.Fatal("rows stayed")
	}
	// An object no row knows.
	if err := e.bucket.Put(ctx, "parts/lost/0-01", object); err != nil {
		t.Fatal(err)
	}
	e.clock.Advance(8*24*time.Hour - time.Second)
	e.run("sweep")
	if len(e.partObjects()) != 1 {
		t.Fatal("swept too early")
	}
	e.clock.Advance(2 * time.Second)
	e.run("sweep")
	if len(e.partObjects()) != 0 {
		t.Fatal("not swept")
	}
}

// An upload with an eighth in lives as long as parts come, for 7 days at
// most; a day without a new part ends it, a repeated one does not count. A
// whole one waits for no part.
func TestPartsLife(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(256*kib, 12)
	day := 24 * time.Hour
	pass := func(d time.Duration) {
		e.clock.Advance(d)
		e.bindAlive(e.atok)
		e.bindAlive(e.btok)
		e.run("attachments")
	}
	idle, busy, whole, repeats := e.reserveParts(object, "image"), e.reserveParts(object, "image"), e.reserveParts(object, "image"), e.reserveParts(object, "image")
	direct, _, _ := e.reserve(e.atok, newBlob(e.conv, "image", 4*kib, 1))
	e.want(direct, 200, "")
	e.want(e.part(whole, object, 0, len(object)), 200, "")
	for _, id := range []string{idle, busy, repeats} {
		e.want(e.part(id, object, 0, 32*kib), 200, "")
	}
	pass(time.Hour + time.Second)
	if e.state(direct.Body["attachment_id"].(string)) != "failed" || e.state(idle) != "reserved" {
		t.Fatal("a direct upload ends after an hour, one with parts does not")
	}
	pass(22 * time.Hour)
	e.want(e.part(busy, object, 32*kib, 36*kib), 200, "")
	e.want(e.part(repeats, object, 0, 32*kib), 200, "")
	pass(time.Hour)
	if e.state(idle) != "failed" || e.state(repeats) != "failed" || e.state(busy) != "reserved" || e.state(whole) != "reserved" {
		t.Fatalf("%s %s %s %s", e.state(idle), e.state(repeats), e.state(busy), e.state(whole))
	}
	for i := 1; i < 7; i++ {
		e.want(e.part(busy, object, (8+i)*4*kib, (9+i)*4*kib), 200, "")
		pass(day - time.Hour)
	}
	if e.state(busy) != "reserved" || e.state(whole) != "reserved" {
		t.Fatalf("%s %s", e.state(busy), e.state(whole))
	}
	pass(6 * time.Hour)
	if e.state(busy) != "failed" || e.state(whole) != "failed" {
		t.Fatalf("after 7 days: %s %s", e.state(busy), e.state(whole))
	}
	e.want(e.part(busy, object, 100*kib, 104*kib), 410, "gone")
	e.run("attachment_parts")
	e.run("attachments")
	for _, id := range []string{idle, busy, whole, repeats} {
		e.nothingLeft(id)
	}
}

// An upload earns its day: an hour from the reserve, then from each part, a
// day once an eighth or 1 MiB is in. The client is told the very moment, the
// routes hold to it at once, and the cleanup never comes before it.
func TestPartsEarnTheirLife(t *testing.T) {
	mib := 1024 * kib
	for _, c := range []struct {
		name         string
		size, stored int
		life         time.Duration
	}{
		{"nothing", 256 * kib, 0, time.Hour},
		{"nothing of five bytes", 5, 0, time.Hour},
		{"under an eighth", 256 * kib, 28 * kib, time.Hour},
		{"an eighth", 256 * kib, 32 * kib, 24 * time.Hour},
		{"under 1 MiB", 16 * mib, mib - 8*kib, time.Hour},
		{"1 MiB", 16 * mib, mib, 24 * time.Hour},
	} {
		t.Run(c.name, func(t *testing.T) {
			e := newPartsEnv(t)
			object := noise(c.size, 15)
			id := e.reserveParts(object, "image")
			used := e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account)
			if c.stored > 0 { // late, so that the end counts from the part
				e.clock.Advance(59 * time.Minute)
				e.want(e.part(id, object, 0, c.stored), 200, "")
			}
			end := e.clock.Now().Add(c.life)
			status := func() resp { return e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil) }
			if r := e.want(status(), 200, ""); r.Body["ends_at"] != float64(end.UnixMilli()) {
				t.Fatalf("told %v, want %d", r.Body["ends_at"], end.UnixMilli())
			}
			e.clock.Advance(c.life - time.Second)
			e.bindAlive(e.atok)
			e.run("attachments")
			e.want(status(), 200, "")
			e.clock.Advance(time.Second)
			e.want(status(), 410, "gone")
			e.want(e.part(id, object, 0, min(c.size, 8*kib)), 410, "gone")
			e.want(e.finalize(id), 410, "gone")
			if e.state(id) != "reserved" {
				t.Fatal("the cleanup ran: this proves nothing")
			}
			e.clock.Advance(time.Second)
			e.run("attachments")
			if e.state(id) != "failed" {
				t.Fatal(e.state(id))
			}
			if c.stored == 0 {
				used = 0
			}
			if left := e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account); left != used {
				t.Fatalf("quota %d, want %d", left, used)
			}
			e.run("attachment_parts")
			e.run("attachments")
			e.nothingLeft(id)
		})
	}
}

// Reserves nobody feeds give the storage budget and the account's places back
// after an hour.
func TestPartsUnfedGiveRoomBack(t *testing.T) {
	e := newPartsEnv(t)
	try := func(size int) resp {
		bl := newBlob(e.conv, "image", 1, 0)
		bl.req["size"], bl.req["resumable"] = size, true
		return e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req)
	}
	pass := func() {
		e.clock.Advance(time.Hour + time.Second)
		e.bindAlive(e.atok)
		e.run("attachments")
		e.run("attachment_parts")
		e.run("attachments")
	}
	e.app.Devs.StorageBudget = 100 * kib
	e.want(try(64*kib), 200, "")
	e.want(try(64*kib), 429, "quota")
	pass()
	e.want(try(64*kib), 200, "")
	pass()
	for range 50 {
		e.want(try(1), 200, "")
	}
	e.want(try(1), 429, "quota")
	pass()
	e.want(try(1), 200, "")
}

// The first part against the first hour's end: stored a second before, it
// carries the upload on, also when the cleanup runs past the end before that
// is committed; one whose write or wait for the row passes the end is not kept.
func TestFirstPartAtTheEnd(t *testing.T) {
	object := noise(64*kib, 96)
	for _, how := range []string{"in time", "cleanup beside it", "in the write", "in the wait"} {
		t.Run(how, func(t *testing.T) {
			e := newPartsEnv(t)
			id := e.reserveParts(object, "image")
			first := func() resp {
				r, _ := e.tryPut(e.atok, id, rangeOf(0, 4*kib, len(object)), object[:4*kib])
				return r
			}
			e.clock.Advance(time.Hour - time.Second)
			var r resp
			switch how {
			case "in the wait":
				r = e.lateRow(id, time.Second, first)
			case "cleanup beside it":
				ctx, now := context.Background(), e.clock.Now()
				tx, err := e.app.Pool.Begin(ctx)
				if err != nil {
					t.Fatal(err)
				}
				defer tx.Rollback(ctx)
				if _, err := tx.Exec(ctx, `UPDATE attachments SET parts_bytes = 4096, last_part_at = $2 WHERE id = $1`, id, now); err != nil {
					t.Fatal(err)
				}
				e.clock.Advance(2 * time.Second)
				e.run("attachments")
				if err := tx.Commit(ctx); err != nil {
					t.Fatal(err)
				}
				e.run("attachments")
				if e.state(id) != "reserved" {
					t.Fatal(e.state(id))
				}
				return
			default:
				e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(context.Context, []byte) error {
					if how == "in the write" {
						e.clock.Advance(time.Second)
					}
					return nil
				}}
				r = first()
				e.app.Devs.Bucket = e.bucket
			}
			if how == "in time" {
				if r.Status != 200 {
					t.Fatalf("%d %v", r.Status, r.Body)
				}
				e.clock.Advance(time.Hour - time.Second)
				e.bindAlive(e.atok)
				e.run("attachments")
				e.want(e.part(id, object, 4*kib, 8*kib), 200, "")
				return
			}
			if r.Status != 410 || e.count(`SELECT parts_bytes FROM attachments WHERE id = $1`, id) != 0 || len(e.partObjects()) != 0 {
				t.Fatalf("%d %v, objects %v", r.Status, r.Body, e.partObjects())
			}
			e.clock.Advance(time.Second)
			e.run("attachments")
			if e.state(id) != "failed" {
				t.Fatal(e.state(id))
			}
		})
	}
}

// Wire §9 "Parts": who may give up what, and what it gives back.
func TestPartsGiveUp(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 13)
	used := func() (int, int) {
		return e.count(`SELECT n FROM upload_counters WHERE account_id = $1`, e.ana.account), e.count(`SELECT bytes FROM upload_counters WHERE account_id = $1`, e.ana.account)
	}
	untouched, begun := e.reserveParts(object, "image"), e.reserveParts(object, "image")
	e.want(e.part(begun, object, 0, 32*kib), 200, "")
	a2, r := e.ana.enroll(e.anaPK)
	e.want(r, 200, "")
	for _, tok := range []string{e.btok, a2.token} {
		e.want(e.call("DELETE", "/v1/attachments/"+begun, tok, nil), 404, "not_found")
	}
	e.want(e.call("DELETE", "/v1/attachments/x", e.atok, nil), 404, "not_found")
	direct, _, _ := e.reserve(e.atok, newBlob(e.conv, "image", 4*kib, 1))
	e.want(direct, 200, "")
	e.want(e.giveUp(direct.Body["attachment_id"].(string)), 404, "not_found")
	n, b := used()
	for range 3 { // again: the same answer, counted once
		e.want(e.giveUp(untouched), 204, "")
		e.want(e.giveUp(begun), 204, "")
	}
	if n2, b2 := used(); n2 != n || b2 != b-len(object) {
		t.Fatalf("quota %d/%d, was %d/%d", n2, b2, n, b)
	}
	e.want(e.call("GET", "/v1/attachments/"+begun, e.btok, nil), 410, "gone")
	e.want(e.call("GET", "/v1/attachments/"+begun+"/parts", e.atok, nil), 410, "gone")
	e.run("attachment_parts")
	e.run("attachments")
	e.nothingLeft(begun)
	// The cleanup gives nothing back a second time.
	e.clock.Advance(2 * time.Hour)
	e.exec(`UPDATE attachments SET counted = false WHERE id = $1`, direct.Body["attachment_id"])
	e.run("attachments")
	if n2, b2 := used(); n2 != n || b2 != b-len(object) {
		t.Fatalf("quota %d/%d after the cleanup", n2, b2)
	}
	// The day's count holds against reserving and giving up in turn.
	e.exec(`UPDATE upload_counters SET n = 199`)
	e.want(e.giveUp(e.reserveParts(object, "image")), 204, "")
	bl := newBlob(e.conv, "image", 1, 0)
	bl.req["resumable"] = true
	e.want(e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req), 429, "quota")
}

// A given-up upload counts in the storage budget until its parts are gone,
// and one the account may have open is free at once.
func TestPartsStorage(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 14)
	e.app.Devs.StorageBudget = 100 * kib
	id := e.reserveParts(object, "image")
	e.want(e.part(id, object, 0, 32*kib), 200, "")
	e.want(e.giveUp(id), 204, "")
	bl := newBlob(e.conv, "image", 1, 0)
	bl.req["size"], bl.req["resumable"] = 64*kib, true
	try := func() resp {
		return e.idem("POST", "/v1/attachments", e.atok, ids.NewV7(e.clock.Now()), bl.req)
	}
	e.run("attachments")
	e.want(try(), 429, "quota")
	e.run("attachment_parts")
	e.run("attachments")
	e.want(try(), 200, "")
}

// uploader is an account with an upload of its own, the row written as a
// reserve does.
type uploader struct{ token, id string }

func (e *partsEnv) uploaders(n int, object []byte) []uploader {
	e.t.Helper()
	sum := sha256.Sum256(object)
	out := make([]uploader, n)
	for i := range out {
		p, _, tok := e.signUp(fmt.Sprintf("up%d", i))
		p.first(tok)
		id := ids.NewV4()
		e.exec(`INSERT INTO attachments (id, account_id, device_id, conversation_id, kind, size, sha256, staging_key, state, reserved_at, parts_unit, ends_at)
			SELECT $1, $2, device_id, $3, 'image', $4, $5, 'staging/' || $1::uuid::text, 'reserved', $6, 4096, $7 FROM device_queues WHERE account_id = $2`,
			id, p.account, e.conv, len(object), sum[:], e.clock.Now(), e.clock.Now().Add(24*time.Hour))
		out[i] = uploader{tok, id.String()}
	}
	return out
}

// Eighty small parts from twenty accounts, all half sent, refuse nobody: not
// each other and not another account's.
func TestSlowSmallPartsBlockNobody(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 90)
	mine := e.reserveParts(object, "image")
	e.limitsOn()
	var wg sync.WaitGroup
	var pipes []*io.PipeWriter
	list := e.uploaders(20, object)
	for _, u := range list {
		for i := range 4 {
			from := i * 4 * kib
			body, w := io.Pipe()
			req, _ := http.NewRequest("PUT", e.base+"/v1/attachments/"+u.id+"/parts", body)
			req.ContentLength = 4 * kib
			req.Header = http.Header{"Plain-Client": {"ios/500/1"}, "Authorization": {"Bearer " + u.token}, "Content-Type": {"application/octet-stream"},
				"Content-Range": {rangeOf(from, from+4*kib, len(object))}}
			wg.Add(1)
			go func() {
				defer wg.Done()
				res, err := http.DefaultClient.Do(req)
				if err != nil {
					t.Error(err)
					return
				}
				res.Body.Close()
				if res.StatusCode != 200 {
					t.Errorf("a slow part: %d", res.StatusCode)
				}
			}()
			if _, err := w.Write(object[from : from+2*kib]); err != nil {
				t.Fatal(err)
			}
			pipes = append(pipes, w)
		}
	}
	e.eventually(func() bool {
		return e.count(`SELECT coalesce(sum(n), 0) FROM rate_limits WHERE bucket = 'attachment_parts'`) == 80
	})
	// Bodies on their way hold no connection: 80 of them, and a pool of 16.
	e.eventually(func() bool { return e.app.Pool.Stat().AcquiredConns() == 0 })
	e.want(e.part(mine, object, 0, 32*kib), 200, "")
	for i, w := range pipes {
		from := i % 4 * 4 * kib
		_, _ = w.Write(object[from+2*kib : from+4*kib])
		w.Close()
	}
	wg.Wait()
	for _, u := range list {
		if n := e.count(`SELECT parts_bytes FROM attachments WHERE id = $1`, u.id); n != 16*kib {
			t.Fatalf("%d bytes arrived", n)
		}
	}
}

// Large parts past the budget are refused with a time to come back, small
// ones still pass, and once the others are through so does the large one.
func TestLargePartsPastTheBudget(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(4<<20, 91)
	mine := e.reserveParts(object, "image")
	const large = 1 << 20
	writing, hold := make(chan struct{}, 64), make(chan struct{})
	release := sync.OnceFunc(func() { close(hold) })
	defer release() // no failure leaves a handler waiting
	var puts atomic.Int32
	e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(_ context.Context, body []byte) error {
		if len(body) == large && puts.Add(1) <= 48 { // one too many is answered, not held
			writing <- struct{}{}
			<-hold
		}
		return nil
	}}
	var wg sync.WaitGroup
	for _, u := range e.uploaders(12, object) { // 48 MiB: all that large parts may hold
		for i := range 4 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if r, err := e.tryPut(u.token, u.id, rangeOf(i*large, (i+1)*large, len(object)), object[i*large:(i+1)*large]); err != nil || r.Status != 200 {
					t.Errorf("%v %v", r, err)
				}
			}()
		}
	}
	late := time.After(20 * time.Second)
	for n := range 48 {
		select {
		case <-writing:
		case <-late:
			t.Fatalf("%d large parts at once, want 48", n)
		}
	}
	r := e.want(e.part(mine, object, 0, large), 503, "unavailable")
	if r.Header.Get("Retry-After") != "5" || r.Body["retry_after_s"] != float64(5) {
		t.Fatalf("%v %v", r.Header, r.Body)
	}
	e.want(e.part(mine, object, large, large+4*kib), 200, "")
	release()
	wg.Wait()
	e.want(e.part(mine, object, 0, large), 200, "")
}

// lateRow holds the upload's row while send runs, until send waits for it,
// and lets the clock pass the upload's end before it lets go.
func (e *partsEnv) lateRow(id string, by time.Duration, send func() resp) resp {
	e.t.Helper()
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM attachments WHERE id = $1 FOR UPDATE`, id); err != nil {
		e.t.Fatal(err)
	}
	answer := make(chan resp, 1)
	go func() { answer <- send() }()
	e.eventually(func() bool {
		return e.count(`SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'`) == 1
	})
	e.clock.Advance(by)
	if err := tx.Commit(ctx); err != nil {
		e.t.Fatal(err)
	}
	return <-answer
}

// An upload that ends while its last part is on the way stays ended: the
// part is refused, leaves nothing, and is never "complete".
func TestPartUnderWayAtTheEnd(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 94)
	ending := func() string {
		id := e.reserveParts(object, "image")
		e.want(e.part(id, object, 0, 32*kib), 200, "")
		e.exec(`UPDATE attachments SET ends_at = $2 WHERE id = $1`, id, e.clock.Now().Add(10*time.Second))
		return id
	}
	ended := func(id string, objects int) {
		t.Helper()
		if n := e.count(`SELECT count(*) FROM attachment_parts WHERE attachment_id = $1`, id); n != 1 {
			t.Fatalf("%d ranges", n)
		}
		if n := e.count(`SELECT parts_bytes FROM attachments WHERE id = $1`, id); n != 32*kib || len(e.partObjects()) != objects {
			t.Fatalf("%d bytes, objects %v", n, e.partObjects())
		}
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 410, "gone")
	}
	id := ending()
	e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(context.Context, []byte) error {
		e.clock.Advance(10 * time.Second)
		return nil
	}}
	e.want(e.part(id, object, 32*kib, 64*kib), 410, "gone")
	ended(id, 1)
	// Ended while it waited for the row: it is not even written.
	e.app.Devs.Bucket = e.bucket
	id = ending()
	var puts atomic.Int32
	e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(context.Context, []byte) error { puts.Add(1); return nil }}
	r := e.lateRow(id, 10*time.Second, func() resp {
		r, _ := e.tryPut(e.atok, id, rangeOf(32*kib, 64*kib, len(object)), object[32*kib:])
		return r
	})
	if r.Status != 410 || puts.Load() != 0 {
		t.Fatalf("%d after %d writes", r.Status, puts.Load())
	}
	ended(id, 2)
}

// A question between the last part's two writes, to the ranges and to the
// row, answers from before both.
func TestPartsProgressIsOneSnapshot(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	object := noise(64*kib, 92)
	id := e.reserveParts(object, "image")
	e.want(e.part(id, object, 0, 32*kib), 200, "")
	last := sha256.Sum256(object[32*kib:])
	e.exec(`INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at) VALUES ($1, 32768, 32768, $2, $3, $4)`,
		id, last[:], ids.NewV4(), e.clock.Now())
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx)
	do := func(sql string, args ...any) {
		t.Helper()
		if _, err := tx.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	// The lock holds the question between its reads until the part is in.
	do(`LOCK TABLE attachment_parts IN ACCESS EXCLUSIVE MODE`)
	do(`UPDATE attachment_parts SET stored_at = $2 WHERE attachment_id = $1 AND start = 32768`, id, e.clock.Now())
	do(`UPDATE attachments SET parts_bytes = size WHERE id = $1`, id)
	answer := make(chan resp, 1)
	go func() { answer <- e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil) }()
	e.eventually(func() bool {
		return e.count(`SELECT count(*) FROM pg_locks WHERE NOT granted AND relation = 'attachment_parts'::regclass`) == 1
	})
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if r := <-answer; r.Body["complete"] != false || fmt.Sprint(r.Body["received"]) != "[[0 32768]]" {
		t.Fatalf("%v", r.Body)
	}
	if r := e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 200, ""); r.Body["complete"] != true || fmt.Sprint(r.Body["received"]) != "[[0 65536]]" {
		t.Fatalf("%v", r.Body)
	}
}

// pageStore notes how many objects each page of a listing held, and what
// was left under the prefix when it came.
type pageStore struct {
	bucket.Store
	pages, left []int
}

func (s *pageStore) ListPages(ctx context.Context, prefix string, page func([]bucket.Object) error) error {
	return s.Store.ListPages(ctx, prefix, func(list []bucket.Object) error {
		all, err := s.Store.List(ctx, prefix)
		if err != nil {
			return err
		}
		s.pages, s.left = append(s.pages, len(list)), append(s.left, len(all))
		return page(list)
	})
}

// The sweep deletes page by page and never holds the whole listing.
func TestPartsSweepInPages(t *testing.T) {
	e := newPartsEnv(t)
	for i := range 2500 {
		if err := e.bucket.Put(context.Background(), fmt.Sprintf("parts/lost/%d-00", i), nil); err != nil {
			t.Fatal(err)
		}
	}
	e.clock.Advance(8*24*time.Hour + time.Second)
	store := &pageStore{Store: e.bucket}
	e.app.Devs.Bucket = store
	e.run("sweep")
	if fmt.Sprint(store.pages, store.left) != "[1000 1000 500] [2500 1500 500]" || len(e.partObjects()) != 0 {
		t.Fatalf("pages %v, left before each %v", store.pages, store.left)
	}
}

// A day without a part passes while one is on the way, in the bucket's write
// or in the wait for the row: it does not bring the upload back.
func TestPartUnderWayWhenIdleEnds(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 95)
	second := func(id string) resp {
		r, _ := e.tryPut(e.atok, id, rangeOf(16*kib, 32*kib, len(object)), object[16*kib:32*kib])
		return r
	}
	for _, inWrite := range []bool{true, false} {
		id := e.reserveParts(object, "image")
		e.want(e.part(id, object, 0, 16*kib), 200, "")
		e.exec(`UPDATE attachments SET last_part_at = $2 WHERE id = $1`, id, e.clock.Now().Add(10*time.Second-24*time.Hour))
		var r resp
		if inWrite {
			e.app.Devs.Bucket = &partHook{Store: e.bucket, onPut: func(context.Context, []byte) error {
				e.clock.Advance(10 * time.Second)
				return nil
			}}
			r = second(id)
			e.app.Devs.Bucket = e.bucket
		} else {
			r = e.lateRow(id, 10*time.Second, func() resp { return second(id) })
		}
		if r.Status != 410 {
			t.Fatalf("in the write %v: %d %v", inWrite, r.Status, r.Body)
		}
		if n := e.count(`SELECT parts_bytes FROM attachments WHERE id = $1`, id); n != 16*kib {
			t.Fatalf("in the write %v: %d bytes", inWrite, n)
		}
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 410, "gone")
		e.want(e.finalize(id), 410, "gone")
	}
	if n := len(e.partObjects()); n != 2 {
		t.Fatalf("%d objects, want the two first parts", n)
	}
}

// The end holds from its instant, before any cleanup has run: a part a day
// late does not bring the upload back.
func TestPartsEndBeforeTheJob(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 93)
	begun, wide := e.reserveParts(object, "image"), e.reserveParts(object, "image")
	e.want(e.part(begun, object, 0, 16*kib), 200, "")
	e.want(e.part(wide, object, 0, 16*kib), 200, "")
	e.clock.Advance(24*time.Hour - time.Second)
	e.bindAlive(e.atok)
	for _, id := range []string{begun, wide} {
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 200, "")
		e.want(e.finalize(id), 409, "not_uploaded")
	}
	e.clock.Advance(time.Second)
	for _, id := range []string{begun, wide} {
		e.want(e.part(id, object, 16*kib, 32*kib), 410, "gone")
		e.want(e.part(id, object, 0, 16*kib), 410, "gone")
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 410, "gone")
		e.want(e.finalize(id), 410, "gone")
		if e.state(id) != "reserved" {
			t.Fatal("the cleanup ran: this proves nothing")
		}
	}
	e.run("attachments")
	if e.state(begun) != "failed" || e.state(wide) != "failed" || len(e.partObjects()) != 2 {
		t.Fatalf("%s %s %v", e.state(begun), e.state(wide), e.partObjects())
	}
}
