package comments_test

import (
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/wordlist"
)

// Made-up entries only: no test names a real entry.
const madeUpList = "# made up\nzqxv token\nfrobnitz\n"

// PLAIN_BLOCKED_WORDS, through config.Load and the app: an entry only the
// variable holds is refused, and a built-in entry the variable lacks is
// accepted (the variable replaces the built-in list, never merges). The
// start log names the list's source, count and hash, never a word.
func TestWordListFromVariable(t *testing.T) {
	value, _, err := wordlist.Encode(madeUpList)
	if err != nil {
		t.Fatal(err)
	}
	key := "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	vars := map[string]string{"PLAIN_ENV": "dev", "DATABASE_URL": "postgres://x", "PLAIN_RATE_KEY": key,
		"PLAIN_TOMBSTONE_KEY": key, wordlist.Var: value}
	cfg, err := config.Load(func(k string) string { return vars[k] })
	if err != nil {
		t.Fatal(err)
	}
	e := newEnvWords(t, cfg.BlockedWords)
	ana, host := e.old("ana"), "example.com"
	e.want(e.tryPost(ana, host, "a FROBNITZ here"), 422, "blocked_text")
	e.want(e.tryPost(ana, host, "the zqxv tokens"), 422, "blocked_text")
	builtin := wordlist.Builtin()[0] // by index: the test names no entry
	e.want(e.tryPost(ana, host, "well, "+builtin+"!"), 201, "")
	logs := e.logs.String()
	line := `"msg":"word list","source":"env","entries":2,"sha256":"` + cfg.BlockedWords.Hash() + `"`
	if !strings.Contains(logs, line) {
		t.Fatalf("no word list line in the start log:\n%s", logs)
	}
	if strings.Contains(strings.ToLower(logs), "frobnitz") || strings.Contains(logs, "zqxv") {
		t.Fatal("the log names an entry")
	}
}

func (e *env) blockedCount(u *user) int {
	return e.count(`SELECT coalesce(sum(n), 0)::int FROM rate_limits WHERE bucket = 'comment_blocked' AND key = $1`, u.id[:])
}

// The probing limit (docs/research/private-tuning-design.md §2): each
// blocked_text refusal counts, committed after the post rolled back; past
// 10 in a UTC day every post of the account answers 429 rate_limited, a
// clean one too, until the next day. Clean posts never count, a retry of a
// stored comment still answers it, and other accounts are not touched.
func TestBlockedTextLimit(t *testing.T) {
	e := newEnvWords(t, wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"frobnitz"}})
	ana, ben, host := e.old("ana"), e.old("ben"), "example.com"
	id := ids.NewV7(e.clock.Now())
	first := e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, "a stored comment", nil, nil)), 201, "")
	e.want(e.tryPost(ana, "example.org", "another clean one"), 201, "")
	if n := e.blockedCount(ana); n != 0 {
		t.Fatalf("clean posts counted: %d", n)
	}
	for i := range 10 {
		e.want(e.tryPost(ana, "example.net", "you frobnitz "+strings.Repeat("!", i)), 422, "blocked_text")
	}
	if n := e.blockedCount(ana); n != 10 {
		t.Fatalf("refusals counted: %d, want 10 (the count survives the rollback)", n)
	}
	for _, body := range []string{"a clean comment", "frobnitz again"} {
		r := e.want(e.tryPost(ana, "example.net", body), 429, "rate_limited")
		if r.num("retry_after_s") < 1 || r.Header.Get("Retry-After") == "" {
			t.Fatalf("no retry time: %s", r.Raw)
		}
	}
	if n := e.blockedCount(ana); n != 10 {
		t.Fatalf("a refusal past the limit counted: %d", n)
	}
	again := e.want(e.call("POST", "/v1/comments", ana.token, postBody(id, host, "a stored comment", nil, nil)), 201, "")
	if again.Raw != first.Raw {
		t.Fatalf("retry: %s", again.Raw)
	}
	e.want(e.tryPost(ben, "example.net", "ben is fine"), 201, "")
	// The next UTC day.
	now := e.clock.Now()
	e.clock.Advance(now.Truncate(24*time.Hour).Add(24*time.Hour).Sub(now) + time.Second)
	e.want(e.tryPost(ana, "example.net", "a new day"), 201, "")
	e.want(e.tryPost(ana, "example.net", "frobnitz"), 422, "blocked_text")
}

// Concurrent refusals never pass the limit: with 7 counted, 8 at once give
// exactly 3 blocked_text and 5 rate_limited, and the count stops at 10.
// Below the limit none is lost to a race.
func TestBlockedTextConcurrent(t *testing.T) {
	e := newEnvWords(t, wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"frobnitz"}})
	ana, ben := e.old("ana"), e.old("ben")
	burst := func(u *user, n int) map[int]int {
		statuses := make([]int, n)
		var wg sync.WaitGroup
		for i := range n {
			id := ids.NewV7(e.clock.Now().Add(time.Duration(i) * time.Millisecond))
			wg.Go(func() {
				statuses[i] = e.call("POST", "/v1/comments", u.token, postBody(id, "example.com", "frobnitz", nil, nil)).Status
			})
		}
		wg.Wait()
		out := map[int]int{}
		for _, s := range statuses {
			out[s]++
		}
		return out
	}
	if got := burst(ben, 8); got[422] != 8 || e.blockedCount(ben) != 8 {
		t.Fatalf("below the limit: %v, counted %d", got, e.blockedCount(ben))
	}
	for range 7 {
		e.want(e.tryPost(ana, "example.com", "frobnitz"), 422, "blocked_text")
	}
	if got := burst(ana, 8); got[422] != 3 || got[429] != 5 {
		t.Fatalf("crossing the limit: %v", got)
	}
	if n := e.blockedCount(ana); n != 10 {
		t.Fatalf("counted %d, want 10", n)
	}
}

// A refusal whose count cannot be saved answers a server error, never
// blocked_text: an uncounted refusal would be a free probe.
func TestBlockedTextCountFailure(t *testing.T) {
	e := newEnvWords(t, wordlist.List{Source: wordlist.SourceEnv, Entries: []string{"frobnitz"}})
	ana := e.old("ana")
	e.exec(`CREATE FUNCTION refuse_blocked() RETURNS trigger LANGUAGE plpgsql AS $$
		BEGIN IF NEW.bucket = 'comment_blocked' THEN RAISE EXCEPTION 'refused'; END IF; RETURN NEW; END $$`)
	e.exec(`CREATE TRIGGER refuse_blocked BEFORE INSERT OR UPDATE ON rate_limits FOR EACH ROW EXECUTE FUNCTION refuse_blocked()`)
	e.want(e.tryPost(ana, "example.com", "frobnitz"), 500, "internal")
	e.want(e.tryPost(ana, "example.com", "a clean comment"), 201, "")
	e.exec(`DROP TRIGGER refuse_blocked ON rate_limits`)
	e.want(e.tryPost(ana, "example.com", "frobnitz"), 422, "blocked_text")
	if n := e.blockedCount(ana); n != 1 {
		t.Fatalf("counted %d", n)
	}
}
