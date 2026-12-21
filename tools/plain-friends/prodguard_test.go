package main

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"testing"
)

// No test may talk to Plain's production server: every HTTP request in this
// package's tests goes through prodGuard, which refuses a production host,
// and the run fails if any test tried (2026-12-11: a test started a bot on
// the default server URL). Every client here uses http.DefaultTransport.

var errProduction = errors.New("a test tried to reach Plain's production server")

// prodHits counts the refused requests of the whole run.
var prodHits atomic.Int64

// prodGuard refuses production hosts and counts each refusal in hits.
type prodGuard struct {
	next http.RoundTripper
	hits *atomic.Int64
}

// productionHost reports whether host (with or without a port) is Plain's
// production server or site: plainbrowser.com and its subdomains, except the
// dev server.
func productionHost(host string) bool {
	h := strings.ToLower(strings.TrimSuffix(host, "."))
	if i := strings.LastIndex(h, ":"); i >= 0 && !strings.Contains(h[i:], "]") {
		h = h[:i]
	}
	h = strings.TrimSuffix(h, ".")
	if h == "api.dev.plainbrowser.com" || strings.HasSuffix(h, ".dev.plainbrowser.com") {
		return false
	}
	return h == "plainbrowser.com" || strings.HasSuffix(h, ".plainbrowser.com")
}

func (g prodGuard) RoundTrip(r *http.Request) (*http.Response, error) {
	if productionHost(r.URL.Host) {
		g.hits.Add(1)
		return nil, fmt.Errorf("%w: %s", errProduction, r.URL.Host)
	}
	return g.next.RoundTrip(r)
}

func TestMain(m *testing.M) {
	http.DefaultTransport = prodGuard{next: http.DefaultTransport, hits: &prodHits}
	code := m.Run()
	if n := prodHits.Load(); n > 0 {
		fmt.Fprintf(os.Stderr, "FAIL: %d request(s) from a test to Plain's production server (prodguard_test.go)\n", n)
		code = 1
	}
	os.Exit(code)
}

// The guard knows the production hosts, and refuses them before any byte
// leaves.
func TestProductionHostIsRefused(t *testing.T) {
	for host, want := range map[string]bool{
		"api.plainbrowser.com": true, "API.plainbrowser.com:443": true, "plainbrowser.com": true, "api.plainbrowser.com.": true,
		"api.dev.plainbrowser.com": false, "127.0.0.1:9": false, "localhost": false, "plainbrowser.com.evil.test": false,
	} {
		if got := productionHost(host); got != want {
			t.Errorf("productionHost(%q) = %v", host, got)
		}
	}
	var hits atomic.Int64
	g := prodGuard{hits: &hits, next: roundTripFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("the request went through")
		return nil, nil
	})}
	req, _ := http.NewRequest("GET", "https://api.plainbrowser.com/v1/health", nil)
	if _, err := g.RoundTrip(req); !errors.Is(err, errProduction) || hits.Load() != 1 {
		t.Fatalf("not refused: %v", err)
	}
	if _, ok := http.DefaultTransport.(prodGuard); !ok {
		t.Fatal("the default transport is not guarded")
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
