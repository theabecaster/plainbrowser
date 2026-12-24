package claims

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// fakeDNS is a resolver over HTTP whose answer the test sets.
type fakeDNS struct {
	t      *testing.T
	mu     sync.Mutex
	srv    *httptest.Server
	calls  atomic.Int32
	status int
	ctype  string
	body   func(query []byte) []byte
	hang   bool
	got    [][]byte
}

func newFake(t *testing.T) *fakeDNS {
	f := &fakeDNS{t: t, status: 200, ctype: "application/dns-message"}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.calls.Add(1)
		q, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.got = append(f.got, q)
		status, ctype, body, hang := f.status, f.ctype, f.body, f.hang
		f.mu.Unlock()
		if r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/dns-message" {
			w.WriteHeader(400)
			return
		}
		if hang {
			<-r.Context().Done()
			return
		}
		w.Header().Set("Content-Type", ctype)
		w.WriteHeader(status)
		if body != nil {
			_, _ = w.Write(body(q))
		}
	}))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeDNS) resolver() Resolver { return DoH{URL: f.srv.URL, Client: f.srv.Client()} }

// txtAnswer answers the question in q with TXT values at its own name.
func txtAnswer(t *testing.T, values ...string) func([]byte) []byte {
	return func(q []byte) []byte {
		var p dnsmessage.Parser
		if _, err := p.Start(q); err != nil {
			t.Error(err)
			return nil
		}
		qu, err := p.Question()
		if err != nil {
			t.Error(err)
			return nil
		}
		var rs []rr
		for _, v := range values {
			rs = append(rs, rr{name: strings.TrimSuffix(qu.Name.String(), "."), txt: []string{v}})
		}
		return answer(t, strings.TrimSuffix(qu.Name.String(), "."), dnsmessage.Header{}, rs...)
	}
}

func checker(fs ...*fakeDNS) *Checker {
	rs := make([]Resolver, len(fs))
	for i, f := range fs {
		rs[i] = f.resolver()
	}
	return &Checker{Resolvers: rs, Now: time.Now}
}

var testValue = "plain-site=" + strings.Repeat("m", 32)

// R1: three POSTs of the same question, side by side.
func TestCheckAsksAllThree(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	for _, f := range []*fakeDNS{a, b, c} {
		f.body = txtAnswer(t, testValue)
	}
	l := checker(a, b, c).Check(context.Background(), "nytimes.com")
	if v := l.Verdict(testValue); v != There {
		t.Fatalf("verdict %s", v)
	}
	if a.calls.Load() != 1 || b.calls.Load() != 1 || c.calls.Load() != 1 {
		t.Fatal("not one request each")
	}
	if string(a.got[0]) != string(b.got[0]) || string(b.got[0]) != string(c.got[0]) {
		t.Fatal("different questions")
	}
	if got := l.Values(); len(got) != 1 || got[0] != testValue {
		t.Fatalf("values %v", got)
	}
	if l.Problem(testValue) != "" {
		t.Fatal("a problem with the record there")
	}
}

// R2: a hanging resolver is broken after 3 s; the check ends by 4 s.
func TestCheckHangingResolver(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	a.body, b.body = txtAnswer(t, testValue), txtAnswer(t, testValue)
	c.hang = true
	start := time.Now()
	l := checker(a, b, c).Check(context.Background(), "nytimes.com")
	took := time.Since(start)
	if took > checkTimeout+500*time.Millisecond {
		t.Fatalf("took %v", took)
	}
	if l.Results[2].Kind != Broken || l.Verdict(testValue) != There {
		t.Fatalf("results %+v", l.Results)
	}
}

// R3: a 429 is broken, and that resolver rests for 10 minutes.
func TestCheckBusyBacksOff(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	a.body, b.body = txtAnswer(t, testValue), txtAnswer(t, testValue)
	c.status = http.StatusTooManyRequests
	now := time.Date(2026, 12, 10, 0, 0, 0, 0, time.UTC)
	ch := checker(a, b, c)
	ch.Now = func() time.Time { return now }
	ch.Check(context.Background(), "nytimes.com")
	now = now.Add(9 * time.Minute)
	l := ch.Check(context.Background(), "nytimes.com")
	if c.calls.Load() != 1 || l.Results[2].Kind != Broken {
		t.Fatalf("asked %d times during back-off", c.calls.Load())
	}
	now = now.Add(2 * time.Minute)
	c.status = 200
	c.body = txtAnswer(t, testValue)
	l = ch.Check(context.Background(), "nytimes.com")
	if c.calls.Load() != 2 || l.Results[2].For(testValue) != Found {
		t.Fatal("not asked again after 10 minutes")
	}
}

// R4, R5: another status, another content type, a body over 16 KB.
func TestCheckBadAnswers(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	a.status = 500
	b.ctype = "text/html"
	b.body = txtAnswer(t, testValue)
	c.body = func([]byte) []byte { return make([]byte, maxBody+1) }
	l := checker(a, b, c).Check(context.Background(), "nytimes.com")
	for i, r := range l.Results {
		if r.Kind != Broken {
			t.Errorf("resolver %d: %s", i, r.Kind)
		}
	}
	if l.Verdict(testValue) != Unknown || l.Problem(testValue) != "unreadable" {
		t.Fatalf("verdict %s problem %s", l.Verdict(testValue), l.Problem(testValue))
	}
}

// R6: one liar among three.
func TestCheckOneLiar(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	a.body = txtAnswer(t, testValue)
	b.body, c.body = txtAnswer(t), txtAnswer(t)
	l := checker(a, b, c).Check(context.Background(), "nytimes.com")
	if v := l.Verdict(testValue); v != Gone {
		t.Fatalf("verdict %s", v)
	}
	if len(l.Values()) != 0 {
		t.Fatal("a value found by one resolver counted")
	}
}

// R7: a cancelled context.
func TestCheckCancelled(t *testing.T) {
	a, b, c := newFake(t), newFake(t), newFake(t)
	for _, f := range []*fakeDNS{a, b, c} {
		f.hang = true
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	l := checker(a, b, c).Check(ctx, "nytimes.com")
	for _, r := range l.Results {
		if r.Kind != Broken {
			t.Fatal("not broken")
		}
	}
}

// S33's diagnoses, from the answers alone.
func TestProblems(t *testing.T) {
	other := "plain-site=" + strings.Repeat("q", 32)
	alias := func([]byte) []byte {
		return answer(t, "_plain.nytimes.com", dnsmessage.Header{}, rr{name: "_plain.nytimes.com", typ: dnsmessage.TypeCNAME, cname: "x.example.net"})
	}
	nx := func([]byte) []byte {
		return answer(t, "_plain.nytimes.com", dnsmessage.Header{RCode: dnsmessage.RCodeNameError})
	}
	cases := []struct {
		bodies []func([]byte) []byte
		want   string
	}{
		{[]func([]byte) []byte{txtAnswer(t, other), txtAnswer(t, other), nx}, "wrong_value"},
		{[]func([]byte) []byte{alias, alias, nx}, "alias"},
		{[]func([]byte) []byte{nx, nx, nx}, "none_yet"},
	}
	for _, c := range cases {
		fs := []*fakeDNS{newFake(t), newFake(t), newFake(t)}
		for i, f := range fs {
			f.body = c.bodies[i]
		}
		l := checker(fs...).Check(context.Background(), "nytimes.com")
		if got := l.Problem(testValue); got != c.want {
			t.Errorf("got %q, want %q", got, c.want)
		}
	}
}
