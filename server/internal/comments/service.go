package comments

import (
	"context"
	"crypto/sha256"
	_ "embed"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
	"plainbrowser.com/server/internal/wordlist"
)

// The fixed numbers of §7 and §10.
const (
	bodyLimit      = 16 << 10 // every comment route
	maxScalars     = 500
	maxBytes       = 2000
	maxLineFeeds   = 10
	maxLinks       = 2
	pageSize       = 30
	replyPageSize  = 20
	indexSize      = 1000
	getIDs         = 8
	newAccountAge  = 7 * 24 * time.Hour
	duplicateSpan  = 24 * time.Hour
	lifeAfterReply = 365 * 24 * time.Hour
	lifeCap        = 730 * 24 * time.Hour
	readsPerMinute = 120
	hostPerMinute  = 60
	reportsPerDay  = 10 // shared with Messages reports (kind "report")
	noteScalars    = 280
	noteBytes      = 1120
	slowWindow     = ratelimit.Window(10 * time.Minute)
)

// Refusals of §11. account_banned is auth's, with auth's body.
var (
	errBadHost         = httpx.E(http.StatusBadRequest, "bad_host", "not a Site Comments host key")
	errCommentsOff     = httpx.E(http.StatusForbidden, "comments_off", "Site Comments are off for this host or for everyone")
	errReadOnly        = httpx.E(http.StatusForbidden, "read_only", "commenting is paused")
	errBlockedText     = httpx.E(http.StatusUnprocessableEntity, "blocked_text", "the text holds a blocked word")
	errLinksNotAllowed = httpx.E(http.StatusUnprocessableEntity, "links_not_allowed", "no links in an account's first 7 days")
	errTooManyLinks    = httpx.E(http.StatusUnprocessableEntity, "too_many_links", "at most 2 links a comment")
	errBlockedLink     = httpx.E(http.StatusUnprocessableEntity, "blocked_link", "a link's host is blocked")
	errDuplicate       = httpx.E(http.StatusUnprocessableEntity, "duplicate", "the same text was posted on this host in the last 24 hours")
	errIDReused        = httpx.E(http.StatusConflict, "id_reused", "this id was used for another comment")
	errAccountBanned   = httpx.E(http.StatusForbidden, "account_banned", "account_banned")
)

// hostBusy is 429 host_busy: the host-wide brake, with the same
// Retry-After and retry_after_s as rate_limited.
func hostBusy(retryAfterS int) *httpx.Error {
	return &httpx.Error{Status: http.StatusTooManyRequests, Code: "host_busy",
		Message: "too many comments on this host this minute", RetryAfter: retryAfterS}
}

//go:embed blocked-hosts.txt
var blockedHostsFile string

// Service is the Site Comments layer.
type Service struct {
	Pool  *pgxpool.Pool
	Clock clock.Clock
	Log   *slog.Logger
	Auth  *auth.Service
	// RateKey keys the HMAC of source addresses (auth §11), for the read
	// limiter.
	RateKey []byte
	// OwnerPush queues the owner's "New report" push after a report commits
	// (moderation 6.1, the shared 10-minute cap). Nil: no push.
	OwnerPush func(ctx context.Context) error
	// Hold is the automatic hold's rule (moderation §5.5), tried after a
	// report commits. Zero: off.
	Hold HoldRule
	// ReportStored is called after a report commits (the alert job's
	// wake). It must not block. Nil: nothing.
	ReportStored func()

	mu           sync.RWMutex
	words        *wordlist.Filter    // the word filter
	blockedHosts map[string]struct{} // link-filter hosts

	reads readLimiter
}

// New returns the service with the word list config.Load chose (the built-in
// one or PLAIN_BLOCKED_WORDS; it embeds none itself) and the bundled host
// list. It logs which list runs: source, count and hash, never a word.
func New(pool *pgxpool.Pool, c clock.Clock, log *slog.Logger, a *auth.Service, rateKey []byte, words wordlist.List) *Service {
	s := &Service{Pool: pool, Clock: c, Log: log, Auth: a, RateKey: rateKey}
	s.SetBlockedWords(words.Entries)
	s.SetBlockedHosts(wordlist.Lines(blockedHostsFile))
	if log != nil {
		log.Info("word list", "source", words.Source, "entries", len(words.Entries), "sha256", words.Hash())
	}
	return s
}

// SetBlockedWords replaces the word filter's entries.
func (s *Service) SetBlockedWords(entries []string) {
	words := wordlist.NewFilter(entries)
	s.mu.Lock()
	s.words = words
	s.mu.Unlock()
}

// SetBlockedHosts replaces the link filter's hosts.
func (s *Service) SetBlockedHosts(hosts []string) {
	m := make(map[string]struct{}, len(hosts))
	for _, h := range hosts {
		m[strings.ToLower(h)] = struct{}{}
	}
	s.mu.Lock()
	s.blockedHosts = m
	s.mu.Unlock()
}

func (s *Service) now() time.Time { return s.Clock.Now() }

// blockedWord reports whether a filter entry occurs in the body as whole
// words (wordlist/filter.go).
func (s *Service) blockedWord(body string) bool {
	s.mu.RLock()
	f := s.words
	s.mu.RUnlock()
	return f.Match(body)
}

// BlockedHandle reports whether a handle (normalized: lowercase ASCII,
// digits, '.' and '_') holds a word of the word list, by the same
// whole-word rule as a comment ('.' and '_' end a word, so "bad_word" is
// two words and "b.a.d" is one). Trailing digits are dropped first and the
// rest is checked too, since a handle often ends in a number that would
// otherwise hide the word in front of it ("word123").
func (s *Service) BlockedHandle(h string) bool {
	if s.blockedWord(h) {
		return true
	}
	if t := strings.TrimRight(h, "0123456789"); t != h && t != "" {
		return s.blockedWord(t)
	}
	return false
}

// blockedLink reports whether the link's host, or a parent domain of it,
// is in the link filter.
func (s *Service) blockedLink(url string) bool {
	key, ok := KeyOfURL(url)
	if !ok {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for {
		if _, hit := s.blockedHosts[key]; hit {
			return true
		}
		i := strings.IndexByte(key, '.')
		if i < 0 {
			return false
		}
		key = key[i+1:]
	}
}

// forbiddenRune: a C0 or C1 control other than line feed, a bidi control,
// or U+FEFF (§7 "Body").
func forbiddenRune(r rune) bool {
	switch {
	case r == '\n':
		return false
	case r < 0x20, r >= 0x7f && r <= 0x9f:
		return true
	case r == 0x061c, r == 0x200e, r == 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069, r == 0xfeff:
		return true
	}
	return false
}

// CleanBody trims white space at both ends and applies §7's body rules.
// It returns the text as it is stored.
func CleanBody(raw string) (string, bool) {
	if !utf8.ValidString(raw) {
		return "", false
	}
	body := strings.TrimFunc(raw, unicode.IsSpace)
	if body == "" || len(body) > maxBytes || utf8.RuneCountInString(body) > maxScalars {
		return "", false
	}
	feeds, run := 0, 0
	for _, r := range body {
		if forbiddenRune(r) {
			return "", false
		}
		if r != '\n' {
			run = 0
			continue
		}
		feeds++
		run++
		if feeds > maxLineFeeds || run > 2 {
			return "", false
		}
	}
	return body, true
}

// noteOK is moderation 5.1's note rule: no character the output rule
// escapes, no white space at either end, at most 280 scalars.
func noteOK(note string) bool {
	if len(note) > noteBytes || !utf8.ValidString(note) || utf8.RuneCountInString(note) > noteScalars {
		return false
	}
	for _, r := range note {
		if r == '\n' || forbiddenRune(r) {
			return false
		}
	}
	return note == strings.TrimFunc(note, unicode.IsSpace)
}

// AuthorTag is the 4-byte tag of an author on a host (§5): the first 4
// bytes of SHA-256("plain-comment-author-v1" ‖ host ‖ the account id's 16
// bytes). A phone computes its friends' tags and matches the index locally.
func AuthorTag(host string, account ids.ID) []byte {
	h := sha256.New()
	h.Write([]byte("plain-comment-author-v1"))
	h.Write([]byte(host))
	h.Write(account[:])
	return h.Sum(nil)[:4]
}

// contentHash is what a retry is recognized by: the same comment id from
// the same account with the same content answers the stored comment. It
// covers the content, not the request's bytes, so a retry that was encoded
// again still matches.
func contentHash(host string, parent, replyTo *ids.ID, body string) []byte {
	h := sha256.New()
	h.Write([]byte("plain-comment-v1\x00"))
	h.Write([]byte(host))
	h.Write([]byte{0})
	for _, id := range []*ids.ID{parent, replyTo} {
		if id != nil {
			h.Write([]byte{1})
			h.Write(id[:])
		} else {
			h.Write([]byte{0})
		}
	}
	h.Write([]byte(body))
	return h.Sum(nil)
}

// The modes of a thread, as POST /v1/comments/read names them.
const (
	modeOpen      = "open"
	modeSlow      = "slow"
	modeOff       = "off"
	modeOptedOut  = "opted_out"
	modeReadOnly  = "read_only"
	modeGlobalOff = "global_off"
)

// thread is a host's thread as the switches and its holder have it.
type thread struct {
	Mode string
	// Claim holds the host and what it set applies (site-claim-design
	// §5.2); nil: nobody's settings do.
	Claim *ids.ID
	// Claimed: the holder can act now, so the thread says the site can
	// hide comments.
	Claimed bool
	// Hides: the claim has hidden something. Without it the plain statements
	// read the thread, so a claimed host costs what any other does.
	Hides    bool
	Pinned   *ids.ID
	PinnedAt *time.Time
}

// threadOf reads the switches for a host and its holder's settings, without
// a lock (§11: a switch that changes during a request takes effect from the
// next one). The strongest wins: global off, opted out, host off, the site
// owner's off, read-only, slow (Plain's or the owner's), open. The owner's
// off is answered as opted_out: that is what it is, and every build knows it.
func threadOf(ctx context.Context, q db.Querier, host string, now time.Time) (*thread, error) {
	var t thread
	var global string
	var optedOut bool
	var state, owner *string
	err := q.QueryRow(ctx, `SELECT s.comments_mode,
			EXISTS (SELECT 1 FROM comment_optouts o WHERE o.host = $1),
			(SELECT h.state FROM comment_hosts h WHERE h.host = $1),
			k.id, coalesce(k.state = 'active' AND k.confirmed_until > $2, false), k.owner_mode, k.pinned, k.pinned_at,
			EXISTS (SELECT 1 FROM site_claim_hides d WHERE d.claim_id = k.id)
		FROM settings s LEFT JOIN site_claims k ON k.host = $1 AND k.state IN ('active', 'paused') AND k.effects_until > $2`,
		host, now).Scan(&global, &optedOut, &state, &t.Claim, &t.Claimed, &owner, &t.Pinned, &t.PinnedAt, &t.Hides)
	if err != nil {
		return nil, err
	}
	is := func(s *string, v string) bool { return s != nil && *s == v }
	switch {
	case global == "off":
		t.Mode = modeGlobalOff
	case optedOut:
		t.Mode = modeOptedOut
	case is(state, "off"):
		t.Mode = modeOff
	case is(owner, "off"):
		t.Mode = modeOptedOut
	case global == "read_only":
		t.Mode = modeReadOnly
	case is(state, "slow"), is(owner, "slow"):
		t.Mode = modeSlow
	default:
		t.Mode = modeOpen
	}
	return &t, nil
}

// modeOf is threadOf's mode alone.
func modeOf(ctx context.Context, q db.Querier, host string, now time.Time) (string, error) {
	t, err := threadOf(ctx, q, host, now)
	if err != nil {
		return "", err
	}
	return t.Mode, nil
}

// hidden reports a mode in which the thread cannot be read.
func hidden(mode string) bool {
	return mode == modeGlobalOff || mode == modeOptedOut || mode == modeOff
}

// writable refuses a post, reply or like in a mode that does not take
// them. An opted-out host answers like a host that is off.
func writable(mode string) error {
	switch {
	case hidden(mode):
		return errCommentsOff
	case mode == modeReadOnly:
		return errReadOnly
	}
	return nil
}

// guard takes the caller's account_guard row (wire §5 lock 1), creating it
// when it is missing.
func guard(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account)
	return err
}

// actor is the caller as read under the guard.
type actor struct {
	Handle string
	New    bool // under 7 days old
}

// enter is the start of every write: the guard, the ban check and the
// session recheck (wire §3 "Recheck under the locks").
func (s *Service) enter(ctx context.Context, tx pgx.Tx, sess *auth.Session, now time.Time) (*actor, error) {
	if err := guard(ctx, tx, sess.Account); err != nil {
		return nil, err
	}
	var banned bool
	var created time.Time
	var handle *string
	err := tx.QueryRow(ctx, `SELECT banned_at IS NOT NULL, created_at, handle FROM accounts WHERE id = $1`, sess.Account).Scan(&banned, &created, &handle)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, httpx.ErrSessionInvalid
	}
	if err != nil {
		return nil, err
	}
	if banned {
		return nil, errAccountBanned
	}
	if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
		return nil, err
	}
	a := &actor{New: now.Sub(created) < newAccountAge}
	if handle != nil {
		a.Handle = *handle
	}
	return a, nil
}

// readLimiter is the read routes' limit: 120 a minute per source address,
// in process memory only, so nothing about a read is ever stored (§5).
// Keys are auth's address HMAC; the map holds one clock minute.
type readLimiter struct {
	mu     sync.Mutex
	minute int64
	n      map[[sha256.Size]byte]int
}

// allow counts one read and reports whether it passes; when not, the
// seconds until the minute ends.
func (l *readLimiter) allow(key []byte, now time.Time) (bool, int) {
	var k [sha256.Size]byte
	copy(k[:], key)
	minute := now.Unix() / 60
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.n == nil || l.minute != minute {
		l.minute, l.n = minute, map[[sha256.Size]byte]int{}
	}
	l.n[k]++
	if l.n[k] > readsPerMinute {
		wait := int((minute+1)*60 - now.Unix())
		if wait < 1 {
			wait = 1
		}
		return false, wait
	}
	return true, 0
}

// readBody is the start of every read route: the per-address limit, then
// the body. It never looks at the Authorization header: a read carries no
// account, even from a signed-in phone (§5).
func (s *Service) readBody(w http.ResponseWriter, r *http.Request, v any) error {
	if ok, wait := s.reads.allow(ratelimit.AddressKey(s.RateKey, httpx.ClientAddr(r)), s.now()); !ok {
		return httpx.RateLimited(wait)
	}
	return decode(w, r, v)
}

// decode reads a comment route's JSON body: at most 16 KiB.
func decode(w http.ResponseWriter, r *http.Request, v any) error {
	b, err := httpx.ReadBody(w, r, bodyLimit)
	if err != nil {
		return err
	}
	if len(b) == 0 {
		return httpx.ErrMalformed
	}
	return httpx.DecodeJSON(b, v)
}

// noBody is the 16 KiB limit for a route that takes no body (delete,
// like, unlike): whatever was sent is read and dropped, and more than the
// limit is 413 too_large, with or without a Content-Length.
func noBody(w http.ResponseWriter, r *http.Request) error {
	if r.ContentLength > bodyLimit {
		return httpx.ErrTooLarge
	}
	if _, err := io.Copy(io.Discard, http.MaxBytesReader(w, r.Body, bodyLimit)); err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			return httpx.ErrTooLarge
		}
		return httpx.ErrMalformed
	}
	return nil
}

func noContent(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}
