package assist

import (
	"context"
	"database/sql"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

const seedPath = "../../../docs/research/team-friend-help-seed.txt"

func seedHelp(t testing.TB) *Help {
	t.Helper()
	h, err := LoadSeedFile(seedPath, 2612091530)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func openDB(t testing.TB) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", "file:"+filepath.Join(t.TempDir(), "bot.db")+"?_pragma=busy_timeout(5000)&_pragma=journal_mode(wal)")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

type clock struct {
	mu sync.Mutex
	t  time.Time
}

// newClock starts at noon UTC tomorrow: no test crosses a day or month by
// accident, and every deadline the service derives from it is still ahead of
// the wall clock that contexts use.
func newClock() *clock {
	y, m, d := time.Now().UTC().AddDate(0, 0, 1).Date()
	return &clock{t: time.Date(y, m, d, 12, 0, 0, 0, time.UTC)}
}

func (c *clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *clock) Add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

// fakeAnswerer answers with the first article's place, records requests and
// tracks how many calls run at once.
type fakeAnswerer struct {
	delay   time.Duration
	reply   func(Request) (Reply, error)
	calls   atomic.Int32
	running atomic.Int32
	peak    atomic.Int32

	mu   sync.Mutex
	reqs []Request
}

func (f *fakeAnswerer) Provider() string { return ProviderOpenAI }
func (f *fakeAnswerer) Model() string    { return "gpt-6-luna" }

func (f *fakeAnswerer) Answer(ctx context.Context, req Request) (Reply, error) {
	f.calls.Add(1)
	n := f.running.Add(1)
	defer f.running.Add(-1)
	for {
		p := f.peak.Load()
		if n <= p || f.peak.CompareAndSwap(p, n) {
			break
		}
	}
	f.mu.Lock()
	f.reqs = append(f.reqs, req)
	f.mu.Unlock()
	if f.delay > 0 {
		select {
		case <-time.After(f.delay):
		case <-ctx.Done():
			return Reply{}, ctx.Err()
		}
	}
	if f.reply != nil {
		return f.reply(req)
	}
	place := ""
	if len(req.Places) > 0 {
		place = req.Places[0]
	}
	return Reply{Kind: KindAnswer, Text: "That's in Favorites.", Place: place, Usage: Usage{In: 1500, Out: 60}}, nil
}

func (f *fakeAnswerer) lastRequest() Request {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.reqs[len(f.reqs)-1]
}

func newService(t testing.TB, ans Answerer, c *clock, mutate func(*Config)) *Service {
	t.Helper()
	cfg := Config{Help: SeedSource{H: seedHelp(t)}, Answerer: ans, Logf: func(string, ...any) {}}
	if mutate != nil {
		mutate(&cfg)
	}
	s, err := New(openDB(t), cfg, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func question(c *clock, account, text string) Question {
	return Question{Account: account, Device: "d1", ID: "q-" + text, Text: text, Lang: "en",
		Provider: ProviderOpenAI, Build: 2612091530, Epoch: 1, Expires: c.Now().Add(5 * time.Second)}
}

func consent(t testing.TB, s *Service, account string, epoch int64) {
	t.Helper()
	if err := s.SetConsent(context.Background(), account, Consent{Provider: ProviderOpenAI, State: ConsentYes, CardV: MinConsentCardV, Epoch: epoch}); err != nil {
		t.Fatal(err)
	}
}
