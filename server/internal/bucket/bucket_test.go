package bucket

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"maps"
	"strings"
	"sync"
	"testing"
	"time"
)

func newTestMemory() (*Memory, *testClock) {
	c := &testClock{t: time.Date(2026, 3, 1, 12, 0, 0, 0, time.UTC)}
	return NewMemory(c.Now), c
}

func TestMemoryHeadAndCopy(t *testing.T) {
	m, clock := newTestMemory()
	ctx := context.Background()
	if _, err := m.Head(ctx, "a"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("head missing: %v", err)
	}
	if err := m.Put(ctx, "a", []byte("hello")); err != nil {
		t.Fatal(err)
	}
	info, err := m.Head(ctx, "a")
	sum := sha256.Sum256([]byte("hello"))
	if err != nil || info.Size != 5 || !bytes.Equal(info.SHA256, sum[:]) || !info.LastModified.Equal(clock.Now()) {
		t.Fatalf("head %+v %v", info, err)
	}
	clock.Advance(time.Minute)
	if err := m.Copy(ctx, "a", "b/c"); err != nil {
		t.Fatal(err)
	}
	if got, _ := m.Get(ctx, "b/c"); string(got) != "hello" {
		t.Fatalf("copy body %q", got)
	}
	if info, _ := m.Head(ctx, "b/c"); !info.LastModified.Equal(clock.Now()) {
		t.Fatalf("copy LastModified %v", info.LastModified)
	}
	if err := m.Copy(ctx, "none", "d"); !errors.Is(err, ErrNotFound) || m.Has("d") {
		t.Fatalf("copy missing: %v", err)
	}
	if err := m.Copy(ctx, "a", "x//y"); err == nil {
		t.Fatal("bad dst key accepted")
	}
	want := []string{"head a", "put a", "head a", "copy a b/c", "get b/c", "head b/c", "copy none d"}
	if got := m.CallLog(); strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("calls %q", got)
	}
}

func TestMemoryPresignPutUpload(t *testing.T) {
	m, clock := newTestMemory()
	body := []byte("ciphertext")
	sum := sha256.Sum256(body)
	u, headers, err := m.PresignPut("att/x y", int64(len(body)), sum[:], time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(u, "memory://put/att%2Fx%20y?") || len(headers) != 2 || headers["Content-Length"] != "10" ||
		headers["x-amz-checksum-sha256"] == "" {
		t.Fatalf("url %q headers %v", u, headers)
	}
	headers["Content-Length"] = "10" // the caller's copy is its own
	other := maps.Clone(headers)
	other["Extra"] = "1"
	wrong := bytes.Clone(body)
	wrong[0] ^= 1
	for name, try := range map[string]func() error{
		"unknown url":    func() error { return m.Upload(u+"x", headers, body) },
		"wrong length":   func() error { return m.Upload(u, headers, append(bytes.Clone(body), 'x')) },
		"wrong checksum": func() error { return m.Upload(u, headers, wrong) },
		"extra header":   func() error { return m.Upload(u, other, body) },
		"missing header": func() error { return m.Upload(u, map[string]string{"Content-Length": "10"}, body) },
	} {
		if err := try(); err == nil {
			t.Fatalf("%s accepted", name)
		}
		if m.Has("att/x y") {
			t.Fatalf("%s stored the object", name)
		}
	}
	if err := m.Upload(u, headers, body); err != nil {
		t.Fatal(err)
	}
	if got, _ := m.Get(context.Background(), "att/x y"); !bytes.Equal(got, body) {
		t.Fatalf("stored %q", got)
	}
	clock.Advance(time.Minute + time.Millisecond)
	if err := m.Delete(context.Background(), "att/x y"); err != nil {
		t.Fatal(err)
	}
	if err := m.Upload(u, headers, body); err == nil || m.Has("att/x y") {
		t.Fatalf("expired upload: %v", err)
	}
}

func TestMemoryPresignGetDownload(t *testing.T) {
	m, clock := newTestMemory()
	ctx := context.Background()
	if err := m.Put(ctx, "f/a+b", []byte("data")); err != nil {
		t.Fatal(err)
	}
	u, err := m.PresignGet("f/a+b", time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(u, "memory://get/f%2Fa%2Bb?expires=") {
		t.Fatalf("url %q", u)
	}
	if got, err := m.Download(u); err != nil || string(got) != "data" {
		t.Fatalf("download %q %v", got, err)
	}
	missing, _ := m.PresignGet("f/none", time.Minute)
	if _, err := m.Download(missing); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing: %v", err)
	}
	if _, err := m.Download("https://example.com/f"); err == nil {
		t.Fatal("foreign URL accepted")
	}
	clock.Advance(time.Minute + time.Millisecond)
	if _, err := m.Download(u); err == nil || errors.Is(err, ErrNotFound) {
		t.Fatalf("expired: %v", err)
	}
}

func TestMemoryPresignArguments(t *testing.T) {
	m, _ := newTestMemory()
	sum := make([]byte, 32)
	if _, _, err := m.PresignPut("k", -1, sum, time.Minute); err == nil {
		t.Error("negative size")
	}
	if _, _, err := m.PresignPut("k", 1, sum[:5], time.Minute); err == nil {
		t.Error("short sha")
	}
	if _, _, err := m.PresignPut("k", 1, sum, 0); err == nil {
		t.Error("zero expiry")
	}
	if _, _, err := m.PresignPut("", 1, sum, time.Minute); err == nil {
		t.Error("empty key")
	}
	if _, err := m.PresignGet("k", 8*24*time.Hour); err == nil {
		t.Error("eight days")
	}
}

func TestMemoryNewCallsHonourHooks(t *testing.T) {
	m, _ := newTestMemory()
	ctx := context.Background()
	if err := m.Put(ctx, "src", []byte("x")); err != nil {
		t.Fatal(err)
	}
	down := errors.New("down")
	var ops []string
	m.Fail = func(op, key string) error { ops = append(ops, op+" "+key); return down }
	sum := make([]byte, 32)
	if _, err := m.Head(ctx, "src"); !errors.Is(err, down) {
		t.Fatalf("head: %v", err)
	}
	if err := m.Copy(ctx, "src", "dst"); !errors.Is(err, down) || m.Has("dst") {
		t.Fatalf("copy: %v", err)
	}
	if _, _, err := m.PresignPut("k", 1, sum, time.Minute); !errors.Is(err, down) {
		t.Fatalf("presign_put: %v", err)
	}
	if _, err := m.PresignGet("k", time.Minute); !errors.Is(err, down) {
		t.Fatalf("presign_get: %v", err)
	}
	if got := strings.Join(ops, "|"); got != "head src|copy src dst|presign_put k|presign_get k" {
		t.Fatalf("Fail saw %q", got)
	}
	m.Fail = nil

	lost := errors.New("answer lost")
	m.FailAfter = func(op, key string) error { return lost }
	if err := m.Copy(ctx, "src", "dst"); !errors.Is(err, lost) || !m.Has("dst") {
		t.Fatalf("copy FailAfter: %v (copy must land)", err)
	}
	if _, err := m.Head(ctx, "src"); !errors.Is(err, lost) {
		t.Fatalf("head FailAfter: %v", err)
	}
	if _, _, err := m.PresignPut("k", 1, sum, time.Minute); !errors.Is(err, lost) {
		t.Fatalf("presign_put FailAfter: %v", err)
	}
	if _, err := m.PresignGet("k", time.Minute); !errors.Is(err, lost) {
		t.Fatalf("presign_get FailAfter: %v", err)
	}
	m.FailAfter = nil

	ctxDone, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := m.Head(ctxDone, "src"); !errors.Is(err, context.Canceled) {
		t.Fatalf("head ctx: %v", err)
	}
	if err := m.Copy(ctxDone, "src", "z"); !errors.Is(err, context.Canceled) {
		t.Fatalf("copy ctx: %v", err)
	}
}

func TestMemoryConcurrent(t *testing.T) {
	m, _ := newTestMemory()
	ctx := context.Background()
	body := []byte("b")
	sum := sha256.Sum256(body)
	var wg sync.WaitGroup
	for i := range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			key := "k/" + string(rune('a'+i))
			_ = m.Put(ctx, key, body)
			_, _ = m.Head(ctx, key)
			_ = m.Copy(ctx, key, key+"2")
			u, h, _ := m.PresignPut(key+"3", 1, sum[:], time.Minute)
			_ = m.Upload(u, h, body)
			g, _ := m.PresignGet(key, time.Minute)
			_, _ = m.Download(g)
			_, _ = m.List(ctx, "k/")
		}()
	}
	wg.Wait()
	if objs, _ := m.List(ctx, "k/"); len(objs) != 24 {
		t.Fatalf("%d objects", len(objs))
	}
}

func TestMemoryPutStream(t *testing.T) {
	m, _ := newTestMemory()
	ctx := context.Background()
	body := []byte("the whole object")
	sum := sha256.Sum256(body)
	size := int64(len(body))
	if err := m.PutStream(ctx, "k", size, sum[:], bytes.NewReader(body)); err != nil {
		t.Fatal(err)
	}
	if got, _ := m.Get(ctx, "k"); !bytes.Equal(got, body) {
		t.Fatalf("%q", got)
	}
	for _, r := range []string{"the whole objecT", "the whole objec", "the whole object!"} {
		if err := m.PutStream(ctx, "bad", size, sum[:], strings.NewReader(r)); err == nil || m.Has("bad") {
			t.Errorf("%q: %v", r, err)
		}
	}
	lost := errors.New("answer lost")
	m.FailAfter = func(op, key string) error { return lost }
	if err := m.PutStream(ctx, "l", size, sum[:], bytes.NewReader(body)); !errors.Is(err, lost) || !m.Has("l") {
		t.Fatalf("%v", err)
	}
}
