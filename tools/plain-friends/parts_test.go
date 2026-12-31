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
	got := make(chan seen, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
