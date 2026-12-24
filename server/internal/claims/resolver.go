package claims

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Step 2: the resolver client and one check (§2.5). The server only ever
// connects to the three fixed resolver URLs; a check never follows a
// redirect, never uses a proxy from the environment and never sends a
// cookie or an account.

// The fixed numbers of §9.1 (L14 to L16).
const (
	requestTimeout = 3 * time.Second
	checkTimeout   = 4 * time.Second
	maxBody        = 16 << 10
	busyBackoff    = 10 * time.Minute
)

// DefaultURLs are the three public resolvers (§2.5), read in their own
// docs on 2026-12-09.
var DefaultURLs = []string{
	"https://cloudflare-dns.com/dns-query",
	"https://dns.google/dns-query",
	"https://dns10.quad9.net/dns-query",
}

// Resolver asks one resolver one wire-format question.
type Resolver interface {
	Ask(ctx context.Context, query []byte) ([]byte, error)
}

// errBusy is a resolver's 429: it is not asked again for 10 minutes.
var errBusy = errors.New("claims: resolver busy")

// DoH is RFC 8484 over POST.
type DoH struct {
	URL    string
	Client *http.Client
}

// NewDoH returns a client for url with the transport rules of §2.5.
func NewDoH(url string) DoH {
	return DoH{URL: url, Client: &http.Client{
		Timeout: requestTimeout,
		Transport: &http.Transport{
			Proxy:               nil, // never a proxy from the environment
			ForceAttemptHTTP2:   true,
			MaxIdleConnsPerHost: 4,
			IdleConnTimeout:     90 * time.Second,
			TLSHandshakeTimeout: requestTimeout,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// Ask posts the question and returns the answer's bytes.
func (d DoH) Ask(ctx context.Context, query []byte) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, d.URL, bytes.NewReader(query))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	req.Header.Set("User-Agent", "plain-site-claims/1")
	resp, err := d.Client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusTooManyRequests {
		return nil, errBusy
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("claims: resolver status %d", resp.StatusCode)
	}
	if mt, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type")); err != nil || mt != "application/dns-message" {
		return nil, errors.New("claims: resolver content type")
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, err
	}
	if len(b) > maxBody {
		return nil, errors.New("claims: resolver answer too large")
	}
	return b, nil
}

// Lookup is one check's three answers, in the resolvers' order.
type Lookup struct {
	Results []Result
}

// Verdict is §2.5's majority for one value.
func (l Lookup) Verdict(value string) Verdict {
	kinds := make([]Kind, len(l.Results))
	for i, r := range l.Results {
		kinds[i] = r.For(value)
	}
	return Decide(kinds)
}

// Values are the values at least two resolvers returned: the only claims
// a check can confirm (§2.5, "one lookup per host").
func (l Lookup) Values() []string {
	n := map[string]int{}
	for _, r := range l.Results {
		if r.Kind != Absent {
			continue
		}
		seen := map[string]bool{}
		for _, v := range r.Values {
			if !seen[v] {
				seen[v] = true
				n[v]++
			}
		}
	}
	var out []string
	for v, c := range n {
		if c >= 2 && ValidValue(v) {
			out = append(out, v)
		}
	}
	return out
}

// Problem is the claim screen's diagnosis (§4.4) for value.
func (l Lookup) Problem(value string) string {
	broken, alias, other := 0, 0, 0
	for _, r := range l.Results {
		switch r.For(value) {
		case Found:
			continue
		case Broken:
			broken++
		case Alias:
			alias++
		case Absent:
			if len(r.Values) > 0 {
				other++
			}
		}
	}
	switch {
	case l.Verdict(value) == There:
		return ""
	case alias >= 2:
		return "alias"
	case other >= 2:
		return "wrong_value"
	case broken >= 2:
		return "unreadable"
	}
	return "none_yet"
}

// Detail is the log's line for a lookup: each answer as one word for
// value and the AD bit. Never a record's value.
func (l Lookup) Detail(value string) string {
	parts := make([]string, len(l.Results))
	for i, r := range l.Results {
		ad := "0"
		if r.AD {
			ad = "1"
		}
		parts[i] = r.For(value).String() + "/" + ad
	}
	return strings.Join(parts, " ")
}

// Checker runs checks against its resolvers.
type Checker struct {
	Resolvers []Resolver
	Now       func() time.Time

	mu   sync.Mutex
	busy map[int]time.Time // resolver index: not asked until then
}

// NewChecker returns a checker over the three public resolvers.
func NewChecker(now func() time.Time) *Checker {
	rs := make([]Resolver, len(DefaultURLs))
	for i, u := range DefaultURLs {
		rs[i] = NewDoH(u)
	}
	return &Checker{Resolvers: rs, Now: now}
}

// Check asks every resolver for TXT at host's record name, side by side,
// and returns within 4 seconds. A resolver that fails, times out or is
// backing off answers Broken.
func (c *Checker) Check(ctx context.Context, host string) Lookup {
	name := RecordName(host)
	out := Lookup{Results: make([]Result, len(c.Resolvers))}
	query, err := Query(name)
	if err != nil {
		return out // every answer Broken
	}
	ctx, cancel := context.WithTimeout(ctx, checkTimeout)
	defer cancel()
	var wg sync.WaitGroup
	for i, r := range c.Resolvers {
		if c.backingOff(i) {
			continue
		}
		wg.Add(1)
		go func(i int, r Resolver) {
			defer wg.Done()
			rctx, rcancel := context.WithTimeout(ctx, requestTimeout)
			defer rcancel()
			msg, err := r.Ask(rctx, query)
			if errors.Is(err, errBusy) {
				c.backOff(i)
			}
			if err != nil {
				return
			}
			out.Results[i] = Classify(msg, name)
		}(i, r)
	}
	wg.Wait()
	return out
}

func (c *Checker) backingOff(i int) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	until, ok := c.busy[i]
	return ok && c.Now().Before(until)
}

func (c *Checker) backOff(i int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.busy == nil {
		c.busy = map[int]time.Time{}
	}
	c.busy[i] = c.Now().Add(busyBackoff)
}
