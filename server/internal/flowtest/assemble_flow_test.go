package flowtest_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/ids"
)

// sendAll reserves object and sends it in parts of n bytes.
func (e *partsEnv) sendAll(object []byte, n int) string {
	e.t.Helper()
	id := e.reserveParts(object, "image")
	for from := 0; from < len(object); from += n {
		e.want(e.part(id, object, from, min(from+n, len(object))), 200, "")
	}
	return id
}

func (e *partsEnv) finalize(id string) resp {
	e.t.Helper()
	return e.call("POST", "/v1/attachments/"+id+"/finalize", e.atok, nil)
}

// opened downloads id as ben.
func (e *partsEnv) opened(id string) []byte {
	e.t.Helper()
	r := e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 200, "")
	b, err := e.bucket.Download(r.Body["url"].(string))
	if err != nil {
		e.t.Fatal(err)
	}
	return b
}

func (e *partsEnv) streams() int {
	n := 0
	for _, c := range e.bucket.CallLog() {
		if strings.HasPrefix(c, "put_stream ") {
			n++
		}
	}
	return n
}

// Wire §9 "Parts": once the last part is in, the server makes the object;
// finalize then answers as it does for a direct upload, and the parts go.
func TestAssemble(t *testing.T) {
	e := newPartsEnv(t)
	for _, size := range []int{1, 4 * kib, 4*kib + 1, 3<<20 + 77} {
		object := noise(size, uint64(size))
		id := e.sendAll(object, 512*kib)
		e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 503, "not_ready")
		e.want(e.finalize(id), 409, "idempotency_in_progress")
		e.run("assemble")
		r := e.want(e.finalize(id), 200, "")
		if r.Body["attachment_id"] != id || r.Body["size"] != float64(size) || r.Body["expires_at"] != float64(e.clock.Now().Add(30*24*time.Hour).UnixMilli()) || len(r.Body) != 3 {
			t.Fatalf("%v", r.Body)
		}
		if !bytes.Equal(e.opened(id), object) {
			t.Fatal("other bytes")
		}
		e.run("attachment_parts")
		if len(e.partObjects()) != 0 || e.count(`SELECT count(*) FROM attachment_parts`) != 0 {
			t.Fatalf("parts stayed: %v", e.partObjects())
		}
		// Afterwards: an answer that was lost, for the last part and the finalize.
		if r := e.want(e.part(id, object, 0, min(size, 4*kib)), 200, ""); r.Body["complete"] != true {
			t.Fatalf("%v", r.Body)
		}
		if r := e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 200, ""); r.Body["final"] != true || fmt.Sprint(r.Body["received"]) != fmt.Sprintf("[[0 %v]]", float64(size)) {
			t.Fatalf("%v", r.Body)
		}
		e.want(e.finalize(id), 200, "")
		if len(e.partObjects()) != 0 {
			t.Fatal("a late part was stored")
		}
	}
	// It ends as every attachment does.
	e.clock.Advance(30 * 24 * time.Hour)
	e.run("attachments")
	e.clock.Advance(24*time.Hour + time.Minute)
	e.run("attachments")
	if objects, _ := e.bucket.List(context.Background(), ""); len(objects) != 0 || e.count(`SELECT count(*) FROM attachments`) != 0 {
		t.Fatalf("left: %v", objects)
	}
}

// Parts that are each right and together not the reserved object: failed,
// and readable at no moment.
func TestAssembleWrongWhole(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 20)
	id := e.reserveParts(object, "image")
	object[40*kib] ^= 1
	e.want(e.part(id, object, 0, 32*kib), 200, "")
	e.want(e.part(id, object, 32*kib, 64*kib), 200, "")
	e.app.Devs.Bucket = &orderHook{Store: e.bucket, after: func() {
		if e.bucket.Has("final/" + id) {
			t.Error("the object was written")
		}
	}}
	e.run("assemble")
	e.app.Devs.Bucket = e.bucket
	if e.state(id) != "failed" {
		t.Fatal(e.state(id))
	}
	e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 410, "gone")
	e.want(e.finalize(id), 410, "gone")
	e.want(e.part(id, object, 0, 32*kib), 410, "gone")
	e.clock.Advance(2 * time.Minute)
	e.run("attachment_parts")
	e.run("attachments")
	e.nothingLeft(id)
}

// Many runs at once make each object once.
func TestAssembleAtOnce(t *testing.T) {
	e := newPartsEnv(t)
	var list []string
	var objects [][]byte
	for i := range 6 {
		object := noise(128*kib+i, uint64(30+i))
		objects, list = append(objects, object), append(list, e.sendAll(object, 32*kib))
	}
	var wg sync.WaitGroup
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := e.app.Devs.Assemble(context.Background()); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if e.streams() != len(list) {
		t.Fatalf("%d writes for %d objects", e.streams(), len(list))
	}
	for i, id := range list {
		if !bytes.Equal(e.opened(id), objects[i]) {
			t.Fatal("other bytes")
		}
	}
}

// An attempt that is taken for dead and is not: the next one finishes, and
// the first changes nothing when it comes back.
func TestAssembleFenced(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 40)
	id := e.sendAll(object, 32*kib)
	entered, release := make(chan struct{}), make(chan struct{})
	e.app.Devs.Bucket = &orderHook{Store: e.bucket, before: func() { close(entered); <-release }}
	first := make(chan error, 1)
	go func() { first <- e.app.Devs.Assemble(context.Background()) }()
	<-entered
	e.app.Devs.Bucket = e.bucket
	e.clock.Advance(2*time.Minute - time.Second)
	e.run("assemble")
	if e.state(id) != "finalizing" {
		t.Fatal("a second attempt ran beside the first")
	}
	e.clock.Advance(time.Second)
	e.run("assemble")
	at := e.text(`SELECT finalized_at::text FROM attachments WHERE id = $1`, id)
	e.clock.Advance(time.Minute)
	close(release)
	if err := <-first; err != nil {
		t.Fatal(err)
	}
	if e.state(id) != "final" || e.text(`SELECT finalized_at::text FROM attachments WHERE id = $1`, id) != at || !bytes.Equal(e.opened(id), object) {
		t.Fatal("the late attempt changed the result")
	}
}

// The upload ends, by age, Delete Account or give-up, before the object is
// written, after it, and with the process gone in between: nothing stays.
func TestAssembleAgainstTheEnd(t *testing.T) {
	ends := map[string]func(e *partsEnv, id string){
		"age": func(e *partsEnv, id string) {
			e.exec(`UPDATE attachments SET state = 'failed', failed_at = $2 WHERE id = $1`, id, e.clock.Now())
		},
		"delete account": func(e *partsEnv, id string) {
			e.passkeyReauth(e.anaPK, e.atok)
			e.want(e.call("POST", "/v1/account/delete", e.atok, map[string]any{}), 200, "")
		},
		"give up": func(e *partsEnv, id string) { e.want(e.giveUp(id), 204, "") },
	}
	for name, end := range ends {
		for _, when := range []string{"before the write", "after the write", "after the write, process gone", "end first", "assembled first"} {
			t.Run(name+" "+when, func(t *testing.T) {
				e := newPartsEnv(t)
				id := e.sendAll(noise(64*kib, 50), 32*kib)
				hook := &orderHook{Store: e.bucket}
				switch when {
				case "before the write":
					hook.before = func() { end(e, id) }
				case "after the write":
					hook.after = func() { end(e, id) }
				case "after the write, process gone":
					// What the dead process leaves: the attempt and the object.
					e.exec(`UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = $3 WHERE id = $1`, id, ids.NewV4(), e.clock.Now())
					end(e, id)
				case "end first":
					end(e, id)
				}
				e.app.Devs.Bucket = hook
				e.run("assemble")
				e.app.Devs.Bucket = e.bucket
				switch when {
				case "after the write, process gone":
					e.run("attachment_parts")
					e.run("attachments") // too early: the attempt may still write
					if err := e.bucket.Put(context.Background(), "final/"+id, []byte("x")); err != nil {
						t.Fatal(err)
					}
				case "assembled first":
					if e.state(id) != "final" {
						t.Fatal(e.state(id))
					}
					if name == "give up" { // too late: it is an attachment like any other
						e.want(e.giveUp(id), 409, "already_final")
						if len(e.opened(id)) != 64*kib {
							t.Fatal("the object went")
						}
						return
					}
					end(e, id)
				}
				if e.state(id) != "failed" {
					t.Fatal(e.state(id))
				}
				e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 410, "gone")
				e.clock.Advance(2 * time.Minute)
				e.run("attachment_parts")
				e.run("attachments")
				e.nothingLeft(id)
				e.clock.Advance(24*time.Hour + time.Minute)
				e.run("attachments")
				if e.count(`SELECT count(*) FROM attachments WHERE id = $1`, id) != 0 {
					t.Fatal("the row stayed")
				}
			})
		}
	}
}

// A stop in the middle gives the attempt back at once; a crash after 2
// minutes. Either way nothing half-written is readable.
func TestAssembleCutOff(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 60)
	id := e.sendAll(object, 32*kib)
	ctx, stop := context.WithCancel(context.Background())
	e.app.Devs.Bucket = &orderHook{Store: e.bucket, before: stop}
	if err := e.app.Devs.Assemble(ctx); err == nil {
		t.Fatal("no error")
	}
	e.app.Devs.Bucket = e.bucket
	if e.bucket.Has("final/" + id) {
		t.Fatal("written after the stop")
	}
	e.want(e.call("GET", "/v1/attachments/"+id, e.btok, nil), 503, "not_ready")
	e.run("assemble")
	if !bytes.Equal(e.opened(id), object) {
		t.Fatal("other bytes")
	}

	id = e.sendAll(object, 32*kib)
	e.exec(`UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = $3 WHERE id = $1`, id, ids.NewV4(), e.clock.Now())
	e.run("assemble")
	if e.state(id) != "finalizing" {
		t.Fatal(e.state(id))
	}
	e.clock.Advance(2 * time.Minute)
	e.run("assemble")
	if !bytes.Equal(e.opened(id), object) {
		t.Fatal("other bytes")
	}
}

// The bucket fails: once a run is tried, the others go on, the next run
// tries again. A write whose answer is lost is written again.
func TestAssembleBucketFailure(t *testing.T) {
	e := newPartsEnv(t)
	for _, op := range []string{"get", "put_stream", "head"} {
		for _, after := range []bool{false, true} {
			object, other := noise(64*kib, 70), noise(32*kib, 71)
			id, fine := e.sendAll(object, 32*kib), e.sendAll(other, 32*kib)
			prefix := "parts/" + strings.TrimPrefix(e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id), "staging/")
			tries := map[string]int{} // by key
			fail := func(o, key string) error {
				if o == op && (key == "final/"+id || strings.HasPrefix(key, prefix)) {
					tries[key]++
					return errors.New("bucket down")
				}
				return nil
			}
			if after && op != "get" {
				e.bucket.FailAfter = fail
			} else {
				e.bucket.Fail = fail
			}
			if err := e.app.Jobs.RunNow(context.Background(), "assemble"); err == nil {
				t.Fatalf("%s: passed", op)
			}
			e.bucket.Fail, e.bucket.FailAfter = nil, nil
			// A part is read twice at most, the object written and asked for once.
			most := 1
			if op == "get" {
				most = 2
			}
			if e.state(id) != "finalizing" || e.state(fine) != "final" || len(tries) == 0 {
				t.Fatalf("%s: %s %s, %v", op, e.state(id), e.state(fine), tries)
			}
			for key, n := range tries {
				if n > most {
					t.Fatalf("%s %s: %d times", op, key, n)
				}
			}
			e.run("assemble")
			if !bytes.Equal(e.opened(id), object) {
				t.Fatal("other bytes")
			}
			e.clock.Advance(24 * time.Hour)
			e.bindAlive(e.atok)
			e.bindAlive(e.btok)
		}
	}
}

// A stored part the bucket lost, or holds with other bytes, is a gap again:
// the sender sends it once more.
func TestAssembleLostPart(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	for _, how := range []string{"missing", "other bytes"} {
		object := noise(96*kib, 80)
		id := e.sendAll(object, 32*kib)
		var key string
		for _, o := range e.partObjects() {
			if strings.Contains(o.Key, "/32768-") {
				key = o.Key
			}
		}
		if how == "missing" {
			_ = e.bucket.Delete(ctx, key)
		} else {
			_ = e.bucket.Put(ctx, key, make([]byte, 32*kib))
		}
		e.run("assemble")
		if e.bucket.Has("final/"+id) || e.received(id) != "[[0 32768] [65536 98304]]" {
			t.Fatalf("%s: %s", how, e.received(id))
		}
		e.want(e.finalize(id), 409, "not_uploaded")
		e.want(e.part(id, object, 32*kib, 64*kib), 200, "")
		e.run("assemble")
		if !bytes.Equal(e.opened(id), object) {
			t.Fatal("other bytes")
		}
		e.run("attachment_parts")
	}
}

// partsStore answers the S3 client's calls for one upload without holding
// it: a part's bytes come from its start, the object is only hashed.
type partsStore struct {
	t       *testing.T
	size    int64
	written atomic.Int64
	sum     []byte
	base    uint64
	live    atomic.Uint64
}

func generate(w io.Writer, start, n int64) {
	var seed [32]byte
	copy(seed[:], strconv.FormatInt(start, 10))
	src := rand.NewChaCha8(seed)
	buf := make([]byte, 16*kib)
	for n > 0 {
		b := buf[:min(n, int64(len(buf)))]
		_, _ = src.Read(b)
		if _, err := w.Write(b); err != nil {
			return
		}
		n -= int64(len(b))
	}
}

func heapNow() uint64 {
	var m runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&m)
	return m.HeapAlloc
}

func (p *partsStore) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case "GET":
		name := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		start, _ := strconv.ParseInt(name[:strings.Index(name, "-")], 10, 64)
		n, _ := strconv.ParseInt(p.t.Name()[strings.LastIndex(p.t.Name(), "_")+1:], 10, 64)
		n = min(n, p.size-start)
		w.Header().Set("Content-Length", strconv.FormatInt(n, 10))
		generate(w, start, n)
	case "PUT":
		h, buf := sha256.New(), make([]byte, 32*kib)
		var n, next int64
		for {
			m, err := r.Body.Read(buf)
			h.Write(buf[:m])
			if n += int64(m); n >= next {
				next += 4 << 20
				if now := heapNow(); now > p.base {
					p.live.Store(max(p.live.Load(), now-p.base))
				}
			}
			if err != nil {
				break
			}
		}
		p.sum = h.Sum(nil)
		p.written.Store(n)
	case "HEAD":
		w.Header().Set("Content-Length", strconv.FormatInt(p.written.Load(), 10))
	}
}

// The largest file, through the real S3 client: what the assembly holds at
// once stays under 8 MiB, both ends of its connections included.
func TestAssembleMemory(t *testing.T) {
	const size = 100 << 20
	for _, n := range []int64{19 * 52 * kib, 52 * kib, 64 * kib} {
		t.Run(fmt.Sprintf("parts_of_%d", n), func(t *testing.T) {
			e := newPartsEnv(t)
			id := ids.NewV4()
			whole := sha256.New()
			var starts, lengths []int64
			var sums [][]byte
			for at := int64(0); at < size; at += n {
				length := min(n, size-at)
				part := sha256.New()
				generate(io.MultiWriter(whole, part), at, length)
				starts, lengths, sums = append(starts, at), append(lengths, length), append(sums, part.Sum(nil))
			}
			e.exec(`INSERT INTO attachments (id, account_id, device_id, conversation_id, kind, size, sha256, staging_key, state, reserved_at, parts_unit, parts_bytes, last_part_at, ends_at)
				SELECT $1, $2, $1, $3, 'video', $4, $5, 'staging/m', 'reserved', $6, 53248, $4, $6, $6::timestamptz + interval '1 hour'`, id, e.ana.account, e.conv, int64(size), whole.Sum(nil), e.clock.Now())
			e.exec(`INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at, stored_at)
				SELECT $1, s, l, h, $1, $5, $5 FROM unnest($2::bigint[], $3::bigint[], $4::bytea[]) AS u (s, l, h)`, id, starts, lengths, sums, e.clock.Now())
			store := &partsStore{t: t, size: size}
			srv := httptest.NewServer(store)
			defer srv.Close()
			s3, err := bucket.NewS3(bucket.S3Config{Endpoint: srv.URL, Region: "auto", Bucket: "plain-test", AccessKey: "k", SecretKey: "s", PathStyle: true})
			if err != nil {
				t.Fatal(err)
			}
			e.app.Devs.Bucket = s3
			store.base = heapNow()
			began := time.Now()
			if err := e.app.Devs.Assemble(context.Background()); err != nil {
				t.Fatal(err)
			}
			if e.state(id.String()) != "final" || store.written.Load() != size || !bytes.Equal(store.sum, whole.Sum(nil)) {
				t.Fatalf("%s, %d bytes", e.state(id.String()), store.written.Load())
			}
			t.Logf("%d parts: at most %.1f MiB held, %v", len(starts), float64(store.live.Load())/(1<<20), time.Since(began).Round(time.Millisecond))
			if store.live.Load() > 8<<20 {
				t.Fatal("over 8 MiB")
			}
		})
	}
}

// sumless is a store that reports no SHA-256.
type sumless struct{ bucket.Store }

func (s sumless) Head(ctx context.Context, key string) (bucket.Info, error) {
	info, err := s.Store.Head(ctx, key)
	info.SHA256 = nil
	return info, err
}

// A process that died after it wrote the object and before it said so: the
// retry takes the object as it is, also when a part is gone by then. Without
// the store's SHA-256, or with another object there, it is made again.
func TestAssembleAfterACrashPastTheWrite(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	object := noise(64*kib, 120)
	crashed := func(there []byte) string {
		id := e.sendAll(object, 32*kib)
		if err := e.bucket.Put(ctx, "final/"+id, there); err != nil {
			t.Fatal(err)
		}
		e.exec(`UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = $3 WHERE id = $1`, id, ids.NewV4(), e.clock.Now())
		e.clock.Advance(2 * time.Minute)
		return id
	}
	id := crashed(object)
	for _, o := range e.partObjects() {
		_ = e.bucket.Delete(ctx, o.Key)
	}
	e.run("assemble")
	if e.state(id) != "final" || e.streams() != 0 || !bytes.Equal(e.opened(id), object) {
		t.Fatalf("%s after %d writes", e.state(id), e.streams())
	}
	id = crashed(object)
	e.app.Devs.Bucket = sumless{e.bucket}
	e.run("assemble")
	e.app.Devs.Bucket = e.bucket
	if e.state(id) != "final" || e.streams() != 1 {
		t.Fatalf("%s after %d writes", e.state(id), e.streams())
	}
	id = crashed(noise(64*kib, 121))
	e.run("assemble")
	if e.state(id) != "final" || e.streams() != 2 || !bytes.Equal(e.opened(id), object) {
		t.Fatalf("%s after %d writes", e.state(id), e.streams())
	}
}

// No assembly starts at or after the upload's end, before any cleanup ran,
// and every answer says it is gone. One that runs then finishes.
func TestAssembleNotAfterTheEnd(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(64*kib, 122)
	gone := func(id string) {
		t.Helper()
		e.want(e.call("GET", "/v1/attachments/"+id+"/parts", e.atok, nil), 410, "gone")
		e.want(e.part(id, object, 0, 32*kib), 410, "gone")
		e.want(e.finalize(id), 410, "gone")
	}
	late, tried, running := e.sendAll(object, 32*kib), e.sendAll(object, 32*kib), e.sendAll(object, 32*kib)
	e.exec(`UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = NULL WHERE id = $1`, tried, ids.NewV4())
	e.exec(`UPDATE attachments SET ends_at = $2 WHERE id = ANY($1::uuid[])`, []string{late, tried}, e.clock.Now())
	e.app.Devs.Bucket = &orderHook{Store: e.bucket, before: func() {
		e.exec(`UPDATE attachments SET ends_at = $2 WHERE id = $1`, running, e.clock.Now())
		e.want(e.finalize(running), 409, "idempotency_in_progress")
		if got := e.received(running); got != "[[0 65536]]" {
			t.Error(got)
		}
	}}
	e.run("assemble")
	e.app.Devs.Bucket = e.bucket
	if e.state(running) != "final" || !bytes.Equal(e.opened(running), object) {
		t.Fatal(e.state(running))
	}
	for _, id := range []string{late, tried} {
		if e.state(id) == "final" || e.bucket.Has("final/"+id) {
			t.Fatal("assembled after its end")
		}
		gone(id)
	}
}

// askedClock says when it is asked for the time.
type askedClock struct {
	*clock.Fake
	asked chan struct{}
}

func (c *askedClock) Now() time.Time {
	select {
	case c.asked <- struct{}{}:
	default:
	}
	return c.Fake.Now()
}

// An upload that ends while the claim waits for a connection is not
// assembled: the claim reads the time once it has one.
func TestAssembleClaimWaitsForAConnection(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	id := e.sendAll(noise(64*kib, 124), 32*kib)
	e.exec(`UPDATE attachments SET ends_at = $2 WHERE id = $1`, id, e.clock.Now().Add(10*time.Second))
	var held []*pgxpool.Conn
	letGo := func() {
		for _, c := range held {
			c.Release()
		}
		held = nil
	}
	defer letGo()
	for range e.app.Pool.Config().MaxConns {
		take, cancel := context.WithTimeout(ctx, 20*time.Second)
		c, err := e.app.Pool.Acquire(take)
		cancel()
		if err != nil {
			t.Fatal(err)
		}
		held = append(held, c)
	}
	asked := &askedClock{Fake: e.clock, asked: make(chan struct{}, 1)}
	e.app.Devs.Clock = asked
	done := make(chan error, 1)
	go func() { done <- e.app.Devs.Assemble(ctx) }()
	select {
	case <-asked.asked:
		t.Error("the time was read before the connection was there")
	case <-time.After(300 * time.Millisecond):
	}
	e.clock.Advance(10 * time.Second)
	letGo()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if e.state(id) != "reserved" || e.bucket.Has("final/"+id) {
		t.Fatalf("assembled after its end: %s", e.state(id))
	}
}

// The only part is lost by the bucket: it once arrived, so giving up and
// ending leave the day quota as it is, and the sender gets a day to send it
// again.
func TestAssembleLostOnlyPart(t *testing.T) {
	e := newPartsEnv(t)
	ctx := context.Background()
	object := noise(32*kib, 123)
	quota := func() string {
		return e.text(`SELECT n || '/' || bytes FROM upload_counters WHERE account_id = $1`, e.ana.account)
	}
	lose := func() string {
		id := e.sendAll(object, 32*kib)
		for _, o := range e.partObjects() {
			_ = e.bucket.Delete(ctx, o.Key)
		}
		e.run("assemble")
		if e.received(id) != "[]" {
			t.Fatal(e.received(id))
		}
		return id
	}
	id := lose()
	used := quota()
	e.exec(`UPDATE attachments SET ends_at = $2, reserved_at = $2::timestamptz - interval '2 hours' WHERE id = $1`, id, e.clock.Now())
	e.run("attachments")
	if e.state(id) != "failed" || quota() != used {
		t.Fatalf("%s, quota %s, was %s", e.state(id), quota(), used)
	}
	id = lose()
	used = quota()
	e.want(e.giveUp(id), 204, "")
	if quota() != used {
		t.Fatalf("quota %s, was %s", quota(), used)
	}
	// Whole for two days before the loss shows: not idle at that moment.
	id = e.sendAll(object, 32*kib)
	e.clock.Advance(48 * time.Hour)
	e.bindAlive(e.atok)
	for _, o := range e.partObjects() {
		_ = e.bucket.Delete(ctx, o.Key)
	}
	e.run("assemble")
	e.run("attachments")
	e.want(e.part(id, object, 0, 32*kib), 200, "")
}
