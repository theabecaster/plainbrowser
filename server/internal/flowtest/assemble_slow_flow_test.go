package flowtest_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

// stored puts an upload there whose parts of n bytes are all in, without
// the requests that bring them.
func (e *partsEnv) stored(object []byte, n int) string {
	e.t.Helper()
	id, whole := ids.NewV4(), sha256.Sum256(object)
	var starts, lengths []int64
	var sums [][]byte
	for at := 0; at < len(object); at += n {
		part := object[at:min(at+n, len(object))]
		sum := sha256.Sum256(part)
		if err := e.bucket.Put(context.Background(), fmt.Sprintf("parts/%s/%d-%x", id, at, sum), part); err != nil {
			e.t.Fatal(err)
		}
		starts, lengths, sums = append(starts, int64(at)), append(lengths, int64(len(part))), append(sums, sum[:])
	}
	now := e.clock.Now()
	e.exec(`INSERT INTO attachments (id, account_id, device_id, conversation_id, kind, size, sha256, staging_key, state, reserved_at, parts_unit, parts_bytes, last_part_at, ends_at)
		SELECT $1, $2, (SELECT device_id FROM device_queues WHERE account_id = $2), $3, 'image', $4, $5, $6, 'reserved', $7, 4096, $4, $7, $7::timestamptz + interval '7 days'`,
		id, e.ana.account, e.conv, int64(len(object)), whole[:], "staging/"+id.String(), now)
	e.exec(`INSERT INTO attachment_parts (attachment_id, start, length, sha256, claim, claimed_at, stored_at)
		SELECT $1, s, l, h, $1, $5, $5 FROM unnest($2::bigint[], $3::bigint[], $4::bytea[]) AS u (s, l, h)`, id, starts, lengths, sums, now)
	return id.String()
}

// slowStore is Memory with a step before each read of a part. It counts the
// reads at once.
type slowStore struct {
	bucket.Store
	read      func(ctx context.Context, key string) error
	now, most atomic.Int64
}

func (s *slowStore) Get(ctx context.Context, key string) ([]byte, error) {
	n := s.now.Add(1)
	defer s.now.Add(-1)
	for m := s.most.Load(); n > m && !s.most.CompareAndSwap(m, n); m = s.most.Load() {
	}
	if err := s.read(ctx, key); err != nil {
		return nil, err
	}
	return s.Store.Get(ctx, key)
}

func pause(d time.Duration) func(context.Context, string) error {
	return func(ctx context.Context, _ string) error {
		select {
		case <-time.After(d):
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// overHTTP serves store to the real S3 client.
func overHTTP(t *testing.T, store bucket.Store) bucket.Store {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key := strings.TrimPrefix(r.URL.Path, "/plain-test/")
		var err error
		switch r.Method {
		case "GET":
			var body []byte
			if body, err = store.Get(r.Context(), key); err == nil {
				w.Header().Set("Content-Length", strconv.Itoa(len(body)))
				_, _ = w.Write(body)
			}
		case "PUT":
			sum, _ := base64.StdEncoding.DecodeString(r.Header.Get("x-amz-checksum-sha256"))
			err = store.PutStream(r.Context(), key, r.ContentLength, sum, r.Body)
		case "HEAD":
			var info bucket.Info
			if info, err = store.Head(r.Context(), key); err == nil {
				w.Header().Set("Content-Length", strconv.FormatInt(info.Size, 10))
				w.Header().Set("x-amz-checksum-sha256", base64.StdEncoding.EncodeToString(info.SHA256))
			}
		}
		if errors.Is(err, bucket.ErrNotFound) {
			w.WriteHeader(404)
		} else if err != nil {
			w.WriteHeader(500)
		}
	}))
	t.Cleanup(srv.Close)
	s3, err := bucket.NewS3(bucket.S3Config{Endpoint: srv.URL, Region: "auto", Bucket: "plain-test", AccessKey: "k", SecretKey: "s", PathStyle: true})
	if err != nil {
		t.Fatal(err)
	}
	return s3
}

// 2,048 parts from a store that takes 300 ms a read, one upload and three at
// once. The lease is far shorter than the attempts: they last because they move.
func TestAssembleSlowStore(t *testing.T) {
	for _, c := range []struct {
		uploads int
		within  time.Duration
	}{{1, 20 * time.Second}, {3, 40 * time.Second}} {
		t.Run(strconv.Itoa(c.uploads), func(t *testing.T) {
			e := newPartsEnv(t)
			var list []string
			var objects [][]byte
			for i := range c.uploads {
				objects = append(objects, noise(2048*4*kib, uint64(200+i)))
				list = append(list, e.stored(objects[i], 4*kib))
			}
			store := &slowStore{Store: e.bucket, read: pause(300 * time.Millisecond)}
			e.app.Devs.Bucket = overHTTP(t, store)
			e.app.Devs.Assembly = devices.AssemblyTimes{Lease: 4 * time.Second, Renew: 500 * time.Millisecond}
			began := time.Now()
			e.run("assemble")
			took := time.Since(began)
			e.app.Devs.Bucket = e.bucket
			for i, id := range list {
				if e.state(id) != "final" || !bytes.Equal(e.opened(id), objects[i]) {
					t.Fatal(e.state(id))
				}
			}
			t.Logf("%d uploads: %v, at most %d reads at once", c.uploads, took.Round(100*time.Millisecond), store.most.Load())
			if e.streams() != c.uploads || took > c.within {
				t.Fatalf("%d writes in %v", e.streams(), took)
			}
		})
	}
}

// However many runs there are, the process makes at most 128 reads at once,
// and 64 for one upload.
func TestAssembleReadsAtOnce(t *testing.T) {
	e := newPartsEnv(t)
	store := &slowStore{Store: e.bucket, read: pause(20 * time.Millisecond)}
	e.app.Devs.Bucket = store
	e.stored(noise(1024*kib, 210), 4*kib)
	e.run("assemble")
	if n := store.most.Load(); n != 64 {
		t.Fatalf("%d reads at once for one upload", n)
	}
	store.most.Store(0)
	for i := range 6 {
		e.stored(noise(1024*kib, uint64(211+i)), 4*kib)
	}
	var wg sync.WaitGroup
	for range 3 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := e.app.Devs.Assemble(context.Background()); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if n := store.most.Load(); n <= 64 || n > 128 {
		t.Fatalf("%d reads at once", n)
	}
}

// One run makes many objects, one after another.
func TestAssembleManyInOneRun(t *testing.T) {
	e := newPartsEnv(t)
	var list []string
	for i := range 9 {
		list = append(list, e.stored(noise(16*kib, uint64(280+i)), 4*kib))
	}
	done := make(chan error, 1)
	go func() { done <- e.app.Devs.Assemble(context.Background()) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the run stands still")
	}
	for _, id := range list {
		if e.state(id) != "final" {
			t.Fatal(e.state(id))
		}
	}
}

// While bytes move the row says so, and no second attempt starts, however
// long the first one takes.
func TestAssembleRenewed(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(256*4*kib, 220)
	id := e.stored(object, 4*kib)
	store := &slowStore{Store: e.bucket, read: pause(400 * time.Millisecond)}
	e.app.Devs.Bucket = store
	e.app.Devs.Assembly.Renew = 20 * time.Millisecond
	first := make(chan error, 1)
	go func() { first <- e.app.Devs.Assemble(context.Background()) }()
	deadline := time.Now().Add(20 * time.Second)
	for e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND state = 'finalizing'`, id) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("no attempt")
		}
		time.Sleep(5 * time.Millisecond)
	}
	e.clock.Advance(3 * time.Minute)
	for e.count(`SELECT count(*) FROM attachments WHERE id = $1 AND state = 'finalizing' AND attempt_at = $2`, id, e.clock.Now()) == 0 {
		if time.Now().After(deadline) || e.state(id) == "final" {
			t.Fatal("not renewed")
		}
		time.Sleep(5 * time.Millisecond)
	}
	if err := e.app.Devs.Assemble(context.Background()); err != nil {
		t.Fatal(err)
	}
	if e.state(id) != "finalizing" {
		t.Fatal("the second run did not leave the upload alone")
	}
	if err := <-first; err != nil {
		t.Fatal(err)
	}
	if e.streams() != 1 || !bytes.Equal(e.opened(id), object) {
		t.Fatalf("%d writes", e.streams())
	}
}

// An attempt whose upload ends, or is another attempt's, stops at its next
// renewal, writes nothing and changes nothing.
func TestAssembleLostLease(t *testing.T) {
	for name, take := range map[string]func(e *partsEnv, id string){
		"ended": func(e *partsEnv, id string) { e.want(e.giveUp(id), 204, "") },
		"another attempt": func(e *partsEnv, id string) {
			e.exec(`UPDATE attachments SET attempt = $2 WHERE id = $1`, id, ids.NewV4())
		},
	} {
		t.Run(name, func(t *testing.T) {
			e := newPartsEnv(t)
			id := e.stored(noise(256*4*kib, 230), 4*kib)
			var once sync.Once
			var row string
			const line = `SELECT state || ' ' || attempt || ' ' || attempt_at FROM attachments WHERE id = $1`
			// Nothing after the first 64 parts comes unless the attempt is stopped.
			var reads atomic.Int64
			e.app.Devs.Bucket = &slowStore{Store: e.bucket, read: func(ctx context.Context, _ string) error {
				if reads.Add(1) <= 64 {
					return nil
				}
				once.Do(func() { take(e, id); row = e.text(line, id) })
				<-ctx.Done()
				return ctx.Err()
			}}
			e.app.Devs.Assembly.Renew = 200 * time.Millisecond
			began := time.Now()
			e.run("assemble")
			if took := time.Since(began); took > 20*time.Second {
				t.Fatalf("stopped after %v", took)
			}
			if got := e.text(line, id); got != row || e.bucket.Has("final/"+id) {
				t.Fatalf("%s, was %s", got, row)
			}
		})
	}
}

// putStalls takes the body and never answers.
type putStalls struct{ bucket.Store }

func (p putStalls) PutStream(ctx context.Context, _ string, _ int64, _ []byte, body io.Reader) error {
	_, _ = io.Copy(io.Discard, body)
	<-ctx.Done()
	return ctx.Err()
}

// A store that stands still, at the first read, in the middle or at the
// write's answer: the attempt ends with its lease, the other upload is not
// held up, and the next run makes the object.
func TestAssembleStandsStill(t *testing.T) {
	for _, when := range []string{"first read", "in the middle", "answer"} {
		t.Run(when, func(t *testing.T) {
			e := newPartsEnv(t)
			object, other := noise(256*4*kib, 240), noise(256*4*kib, 241)
			id := e.stored(object, 4*kib)
			var fine string
			if when != "answer" {
				fine = e.stored(other, 4*kib)
			}
			var reads atomic.Int64
			e.app.Devs.Bucket = &slowStore{Store: e.bucket, read: func(ctx context.Context, key string) error {
				if strings.HasPrefix(key, "parts/"+id) && (when == "first read" || when == "in the middle" && reads.Add(1) > 100) {
					<-ctx.Done()
					return ctx.Err()
				}
				return nil
			}}
			if when == "answer" {
				e.app.Devs.Bucket = putStalls{e.bucket}
			}
			e.app.Devs.Assembly = devices.AssemblyTimes{Lease: 2 * time.Second, Renew: 100 * time.Millisecond}
			began := time.Now()
			if err := e.app.Jobs.RunNow(context.Background(), "assemble"); err == nil {
				t.Fatal("passed")
			}
			if took := time.Since(began); took < 2*time.Second || took > 10*time.Second {
				t.Fatalf("ended after %v", took)
			}
			if e.state(id) != "finalizing" || e.bucket.Has("final/"+id) || fine != "" && e.state(fine) != "final" {
				t.Fatal(e.state(id))
			}
			e.app.Devs.Bucket = e.bucket
			e.run("assemble")
			if !bytes.Equal(e.opened(id), object) {
				t.Fatal("other bytes")
			}
		})
	}
}

// An attempt that moves and never comes to its end stops at the upper limit.
func TestAssembleLimit(t *testing.T) {
	e := newPartsEnv(t)
	id := e.stored(noise(2048*4*kib, 250), 4*kib)
	e.app.Devs.Bucket = &slowStore{Store: e.bucket, read: pause(500 * time.Millisecond)}
	e.app.Devs.Assembly = devices.AssemblyTimes{Lease: 1500 * time.Millisecond, Renew: 100 * time.Millisecond, Limit: 4 * time.Second}
	began := time.Now()
	if err := e.app.Jobs.RunNow(context.Background(), "assemble"); err == nil {
		t.Fatal("passed")
	}
	if took := time.Since(began); took < 4*time.Second || took > 9*time.Second {
		t.Fatalf("ended after %v", took)
	}
	if e.state(id) != "finalizing" || e.bucket.Has("final/"+id) {
		t.Fatal(e.state(id))
	}
}

// One read that fails does not cost the attempt.
func TestAssembleReadAgain(t *testing.T) {
	e := newPartsEnv(t)
	object := noise(256*4*kib, 260)
	id := e.stored(object, 4*kib)
	var reads atomic.Int64
	e.app.Devs.Bucket = &slowStore{Store: e.bucket, read: func(context.Context, string) error {
		if reads.Add(1) == 100 {
			return errors.New("bucket: 503")
		}
		return nil
	}}
	e.run("assemble")
	if e.state(id) != "final" || !bytes.Equal(e.opened(id), object) {
		t.Fatal(e.state(id))
	}
}

// An upload that becomes whole while a slow one is under way does not wait
// for that one's end.
func TestAssembleBesideASlowOne(t *testing.T) {
	e := newPartsEnv(t)
	slow := e.stored(noise(64*kib, 270), 4*kib)
	release := make(chan struct{})
	e.app.Devs.Bucket = &slowStore{Store: e.bucket, read: func(ctx context.Context, key string) error {
		if strings.HasPrefix(key, "parts/"+slow) {
			<-release
		}
		return nil
	}}
	done := make(chan error, 1)
	go func() { done <- e.app.Devs.Assemble(context.Background()) }()
	time.Sleep(500 * time.Millisecond) // the other assembler has found nothing by now
	late := e.stored(noise(64*kib, 271), 4*kib)
	deadline := time.Now().Add(10 * time.Second)
	for e.state(late) != "final" && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	got := e.state(late)
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if got != "final" || e.state(slow) != "final" {
		t.Fatalf("%s beside the slow one, %s", got, e.state(slow))
	}
}
