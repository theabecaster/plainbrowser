package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func TestPartsServer(t *testing.T) {
	for _, s := range []string{"https://api.dev.plainbrowser.com", "https://API.dev.plainbrowser.com/", "http://127.0.0.1:18080", "http://localhost:18080", "http://[::1]:18080"} {
		if _, err := partsServer(s); err != nil {
			t.Errorf("%s is refused", s)
		}
	}
	for _, s := range []string{"https://api.plainbrowser.com", "https://plainbrowser.com", "https://API.plainbrowser.com:443", "https://api.plainbrowser.com.",
		"http://api.dev.plainbrowser.com", "https://api.dev.plainbrowser.com:8443", "https://api.dev.plainbrowser.com.example.com",
		"http://127.0.0.1:1@api.plainbrowser.com", "https://api.dev.plainbrowser.com@api.plainbrowser.com", "https://example.com",
		"http://localhost.example.com", "http://10.0.0.5:8080", "https://127.0.0.1:18080", "https://api.dev.plainbrowser.com/x", "", "api.dev.plainbrowser.com"} {
		if got, err := partsServer(s); err == nil {
			t.Errorf("%s is taken as %s", s, got)
		}
		dir := filepath.Join(t.TempDir(), "state")
		var out bytes.Buffer
		if code := partsRun([]string{"-server", s, "-state", dir, "all"}, &out); code != 2 || !strings.HasPrefix(out.String(), "refused:") {
			t.Errorf("%s: exit %d, %s", s, code, out.String())
		}
		if _, err := os.Stat(dir); err == nil {
			t.Errorf("%s: a refused run left a state", s)
		}
	}
}

// The session goes to the server under test only, and nothing at all to
// another host of Plain, whatever address an answer names.
func TestPartsGuard(t *testing.T) {
	var n atomic.Int64
	sent := 0
	g := partsGuard{host: partsDevHost, n: &n, next: roundTripFunc(func(*http.Request) (*http.Response, error) {
		sent++
		return &http.Response{StatusCode: 200, Body: http.NoBody}, nil
	})}
	for _, c := range []struct {
		url  string
		auth bool
		ok   bool
	}{
		{"https://api.dev.plainbrowser.com/v1/account", true, true},
		{"https://bucket.example.com/final/x", false, true},
		{"http://127.0.0.1:3900/b/final/x", false, true},
		{"https://bucket.example.com/final/x", true, false},
		{"http://bucket.example.com/final/x", false, false},
		{"https://api.plainbrowser.com/v1/account", false, false},
		{"https://plainbrowser.com./", false, false},
	} {
		req, _ := http.NewRequest("GET", c.url, nil)
		if c.auth {
			req.Header.Set("Authorization", "Bearer x")
		}
		before := sent
		if _, err := g.RoundTrip(req); (err == nil) != c.ok || (sent > before) != c.ok {
			t.Errorf("%s (session %v): %v", c.url, c.auth, err)
		}
	}
}

func TestPartsErrorsHideAddresses(t *testing.T) {
	signed := "https://bucket.example.com/final/x?X-Amz-Signature=abc"
	err := fmt.Errorf("download: %w", &url.Error{Op: "Get", URL: signed, Err: errors.New("dial")})
	if got := clean(err); got != "download: no answer" {
		t.Error(got)
	}
	if got := clean(fmt.Errorf("a part: %w", &api.Error{Status: 503, Code: "unavailable", RetryAfter: 5 * time.Second})); got != "a part: 503 unavailable, Retry-After 5" {
		t.Error(got)
	}
}

// A slow body is slow on the wire, and a cut one never arrives whole.
func TestPartsSlowAndCutBodies(t *testing.T) {
	type seen struct {
		first, last time.Duration
		n           int
		err         error
	}
	got := make(chan seen, 8)
	var parts atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Other programs on the machine may look at a port that opens: only a part counts.
		if r.Method != http.MethodPut || r.URL.Path != "/v1/attachments/"+(proto.ID{}).String()+"/parts" {
			http.NotFound(w, r)
			return
		}
		parts.Add(1)
		start, s := time.Now(), seen{}
		b := make([]byte, 4096)
		for {
			n, err := r.Body.Read(b)
			if n > 0 && s.n == 0 {
				s.first = time.Since(start)
			}
			s.n += n
			if err != nil {
				s.last = time.Since(start)
				if err != io.EOF {
					s.err = err
				}
				break
			}
		}
		got <- s
		w.Write([]byte("{}"))
	}))
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "http://")
	var n atomic.Int64
	c := &api.Client{Base: srv.URL, HTTP: partsClient(host, &n, 64)}
	body := make([]byte, 640)
	if _, err := c.PutPart(context.Background(), proto.ID{}, "", &slowBody{ctx: context.Background(), b: body, n: 64, pause: 50 * time.Millisecond}, 640); err != nil {
		t.Fatal(err)
	}
	if s := <-got; s.n != 640 || s.last-s.first < 300*time.Millisecond {
		t.Errorf("slow: %+v", s)
	}
	if _, err := c.PutPart(context.Background(), proto.ID{}, "", newCutBody(body[:320]), 640); err == nil {
		t.Error("a cut body was answered")
	}
	if s := <-got; s.err == nil || s.n < 256 || s.n > 320 {
		t.Errorf("cut: %+v", s)
	}
	if parts.Load() != 2 || n.Load() != 2 {
		t.Errorf("%d parts arrived of %d sent, not 2", parts.Load(), n.Load())
	}
}

func TestPartsHourLimit(t *testing.T) {
	var out bytes.Buffer
	p := &partsCheck{times: 1, out: &out, note: partsNote{Hour: map[string]map[int64]int{}}}
	for i, name := range []string{"one", "two"} {
		p.who[i] = &Friend{st: &State{Name: name}}
	}
	ran := 0
	s := partsStep{"f", "", 1, fixed(2100), func(*partsCheck, context.Context) error { ran++; return errors.New("ran") }}
	p.note.Hour["two"] = map[int64]int{hourNow(): 301, hourNow() + 1: 301}
	if err := p.step(context.Background(), s); err == nil || ran != 0 {
		t.Errorf("a step past the limit ran: %v", err)
	}
	p.note.Hour["two"] = map[int64]int{hourNow() - 1: 2400}
	p.path = filepath.Join(t.TempDir(), "note")
	if p.step(context.Background(), s); ran != 1 {
		t.Error("an hour that is over still counts")
	}
}

// partsFriends saves the state of invented friends, as a friend does.
func partsFriends(t *testing.T, names ...string) string {
	t.Helper()
	dir := t.TempDir()
	for _, n := range names {
		st, err := loadState(dir, n)
		if err != nil {
			t.Fatal(err)
		}
		st.AccountID, st.DeviceID, st.AccountKeySeed, st.DeviceKeySeed = proto.NewV4(), proto.NewV4(), seed(), seed()
		st.Session, st.Bound = "invented", true
		if err := st.save(); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func files(t *testing.T, dir string) string {
	t.Helper()
	list, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	out := ""
	for _, e := range list {
		b, _ := os.ReadFile(filepath.Join(dir, e.Name()))
		out += fmt.Sprintf("%s %x\n", e.Name(), b)
	}
	return out
}

// What is refused is refused before anything is sent or written.
func TestPartsAsRefusals(t *testing.T) {
	var hits atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { hits.Add(1); w.WriteHeader(500) }))
	defer srv.Close()
	dir := partsFriends(t, "moss", "fern", "halted")
	st, err := loadState(dir, "halted")
	if err != nil {
		t.Fatal(err)
	}
	st.Halted = "ack_ahead"
	if err := st.save(); err != nil {
		t.Fatal(err)
	}
	before := files(t, dir)
	run := func(what string, args ...string) {
		t.Helper()
		for _, last := range []string{"all", "cleanup"} {
			var out bytes.Buffer
			if code := partsRun(append(args, last), &out); code != 2 || !strings.HasPrefix(out.String(), "refused:") {
				t.Errorf("%s, %s: exit %d, %s", what, last, code, out.String())
			}
		}
		if after := files(t, dir); after != before {
			t.Errorf("%s: the state directory changed", what)
		}
	}
	run("dev without -as", "-state", dir)
	for _, as := range []string{"moss,moss", "moss", "moss,fern,ivy", "moss,", "../moss,fern", "Moss,fern", "moss, fern"} {
		run("-as "+as, "-as", as, "-state", dir)
		run("-as "+as, "-as", as, "-state", dir, "-server", srv.URL)
	}
	run("a local server and the default state", "-as", "moss,fern", "-server", srv.URL)
	run("no saved state", "-as", "moss,ivy", "-state", dir, "-server", srv.URL)
	run("halted", "-as", "halted,moss", "-state", dir, "-server", srv.URL)
	beat := func(state string, age time.Duration, pid int) {
		t.Helper()
		b := fmt.Sprintf(`{"updated": %q, "pid": %d, "state": %q}`, time.Now().Add(-age).UTC().Format(time.RFC3339Nano), pid, state)
		if err := os.WriteFile(filepath.Join(dir, "fern.heartbeat.json"), []byte(b), 0o644); err != nil {
			t.Fatal(err)
		}
		before = files(t, dir)
	}
	args := []string{"-as", "moss,fern", "-state", dir, "-server", srv.URL}
	beat("connected", time.Minute, 0)
	run("a fresh heartbeat", args...)
	beat("signing in", time.Hour, os.Getpid())
	run("an old heartbeat of a live process", args...)
	if n := hits.Load(); n != 0 {
		t.Errorf("%d requests were sent", n)
	}
	for _, c := range []struct {
		state string
		age   time.Duration
		pid   int
	}{{"stopped", 0, os.Getpid()}, {"connected", time.Hour, 0}} {
		beat(c.state, c.age, c.pid)
		var out bytes.Buffer
		n := hits.Load()
		if code := partsRun(append(args, "a"), &out); code != 1 || hits.Load() == n {
			t.Errorf("%+v: exit %d, %s", c, code, out.String())
		}
	}
}

// A friend that starts beside a run: the next save is refused and leaves the
// file as the friend has it.
func TestPartsAsSaveBesideAFriend(t *testing.T) {
	dir := partsFriends(t, "moss", "fern")
	p := &partsCheck{out: io.Discard}
	if err := p.open("http://127.0.0.1:1", dir, []string{"moss", "fern"}); err != nil {
		t.Fatal(err)
	}
	st := p.who[0].st
	for i := range 2 { // the guard stays in place after a save
		st.LastQ = int64(5 + i)
		if err := st.save(); err != nil {
			t.Fatal(err)
		}
	}
	got, err := loadState(dir, "moss")
	if err != nil || got.LastQ != 6 {
		t.Fatalf("not saved: %v", err)
	}
	b := fmt.Sprintf(`{"updated": %q, "state": "signing in"}`, time.Now().UTC().Format(time.RFC3339Nano))
	if err := os.WriteFile(filepath.Join(dir, "fern.heartbeat.json"), []byte(b), 0o644); err != nil {
		t.Fatal(err)
	}
	before := files(t, dir)
	st.LastQ = 9
	var no partsRefusal
	if err := st.save(); !errors.As(err, &no) || files(t, dir) != before {
		t.Errorf("saved beside a friend: %v", err)
	}
	if err := p.step(context.Background(), partsSteps[0]); !errors.As(err, &no) {
		t.Errorf("a step ran beside a friend: %v", err)
	}
}
