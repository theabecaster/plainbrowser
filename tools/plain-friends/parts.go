package main

// plain-friends parts: uploads in parts against the dev server, run by hand
// (docs/messages-operations.md, "Checking uploads in parts on dev").
//
//	plain-friends parts -as NAME,NAME [-state DIR] [-times N] all | a b c d e f g h i | cleanup
//	plain-friends parts -server http://127.0.0.1:PORT ...
//
// On dev it acts as two of the test friends, with the state they saved, and
// never makes an account: a friend whose session has ended is signed in again
// once, as the friend itself would, and only when its account is known to
// exist. It refuses while one of them runs. Without -as it takes only a server
// on this machine, with two accounts of its own that it makes there.
//
// It prints attachment ids, times and counts: never a token, a key, a signed
// address or an account.

import (
	"bytes"
	"context"
	crand "crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

const (
	partsDevHost   = "api.dev.plainbrowser.com"
	partsPerHour   = 2400 // the server's limit for one account in a UTC clock hour
	partsSignIns   = 3    // for one account in 24 hours
	partsAtOnce    = 4
	partsFinalWait = 6 * time.Minute // over the 5 minutes one assembly gets
	// A friend writes its heartbeat every minute; one this fresh runs, as
	// launchagent.sh health sees it.
	partsHeartbeat = 3 * time.Minute
)

// partsRefusal is a run that never began: nothing was sent or written.
type partsRefusal string

func (e partsRefusal) Error() string { return string(e) }

var partsFriendName = regexp.MustCompile(`^[a-z0-9]{1,14}$`)

// partsNames reads -as.
func partsNames(s string) ([]string, error) {
	names := strings.Split(s, ",")
	if len(names) != 2 || !partsFriendName.MatchString(names[0]) || !partsFriendName.MatchString(names[1]) {
		return nil, partsRefusal("-as takes two names of test friends, like one,two")
	}
	if names[0] == names[1] {
		return nil, partsRefusal("-as takes two different friends")
	}
	return names, nil
}

var partsWhich = [2]string{"first", "second"}

// partsServer reads -server: the dev server, or one on this machine. Parsed,
// not compared by its first letters: "http://127.0.0.1:1@host" names host.
func partsServer(s string) (string, error) {
	refused := errors.New("the dev server only (https://" + partsDevHost + "), or one on this machine")
	u, err := url.Parse(s)
	if err != nil || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return "", refused
	}
	dev := u.Scheme == "https" && strings.EqualFold(u.Host, partsDevHost)
	local := u.Scheme == "http" && loopback(u.Hostname())
	if !dev && !local {
		return "", refused
	}
	return u.Scheme + "://" + strings.ToLower(u.Host), nil
}

func loopback(host string) bool { return host == "localhost" || net.ParseIP(host).IsLoopback() }

// partsGuard lets a request go to the server under test and to its bucket,
// never to another host of Plain, and follows the count of them.
type partsGuard struct {
	next http.RoundTripper
	host string
	n    *atomic.Int64
}

func (g partsGuard) RoundTrip(r *http.Request) (*http.Response, error) {
	h := strings.TrimSuffix(strings.ToLower(r.URL.Hostname()), ".")
	plain := h == "plainbrowser.com" || strings.HasSuffix(h, ".plainbrowser.com")
	if r.URL.Host != g.host && (plain || r.Header.Get("Authorization") != "" || (r.URL.Scheme != "https" && !loopback(h))) {
		return nil, errors.New("a request to another host was refused")
	}
	g.n.Add(1)
	return g.next.RoundTrip(r)
}

// partsClient has no overall timeout and follows no redirect. A small write
// buffer lets a slow or cut body leave as it is read.
func partsClient(host string, n *atomic.Int64, writeBuffer int) *http.Client {
	return &http.Client{
		Transport: partsGuard{host: host, n: n, next: &http.Transport{ForceAttemptHTTP2: true, WriteBufferSize: writeBuffer,
			TLSHandshakeTimeout: 15 * time.Second, IdleConnTimeout: 60 * time.Second, MaxIdleConnsPerHost: 8}},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

// partsNote is what lasts between runs beside the accounts' own state.
type partsNote struct {
	Uploads []*partsUpload
	Hour    map[string]map[int64]int // account -> UTC hour -> part requests
	SignIns map[string][]time.Time
}

type partsUpload struct {
	ID     proto.ID
	Step   string
	By     string // the account's name in the state directory
	Who    int    `json:"-"` // its index in this run, -1 for another's
	Direct bool   // not in parts: it cannot be given up
	// Final: the object is kept until Until, or its conversation's end.
	Final bool
	Until time.Time
	Ended bool
	mine  bool // of this run
	data  []byte
	unit  int64
	max   int64
}

type partsCheck struct {
	who   [2]*Friend
	slow  *http.Client
	dm    proto.ID
	note  partsNote
	path  string
	times int
	as    bool // two test friends, not accounts of its own
	beats [2]string
	list  bool // cleanup: name every final object, not only this run's
	out   io.Writer
	total atomic.Int64
	mu    sync.Mutex // note
}

func (p *partsCheck) say(format string, args ...any) { fmt.Fprintf(p.out, format+"\n", args...) }

func (p *partsCheck) save() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	b, err := json.Marshal(p.note)
	if err != nil {
		return err
	}
	return os.WriteFile(p.path, b, 0o600)
}

type partsStep struct {
	name string
	what string
	who  int // the account that sends the parts
	need func(times int) int
	run  func(*partsCheck, context.Context) error
}

func fixed(n int) func(int) int { return func(int) int { return n } }

var partsSteps = []partsStep{
	{"a", "1 MiB in parts, to the final object and back", 0, fixed(30), (*partsCheck).stepA},
	{"b", "a part with other bytes, then a whole with another hash", 0, fixed(30), (*partsCheck).stepB},
	{"c", "a part cut in the middle, then going on", 0, fixed(30), (*partsCheck).stepC},
	{"d", "the bucket's own SHA-256, as far as it shows from outside", 0, fixed(10), (*partsCheck).stepD},
	{"e", "503 with Retry-After, Content-Range, slow small bodies", 0, fixed(20), (*partsCheck).stepE},
	{"f", "2,048 small parts", 1, fixed(2100), (*partsCheck).stepF},
	{"g", "100 MiB", 0, func(times int) int { return 130 * times }, (*partsCheck).stepG},
	{"h", "giving up while parts are written, listed and deleted", 0, fixed(400), (*partsCheck).stepH},
	{"i", "a direct upload, as apps 1.0 and 1.1.0 make it", 0, fixed(5), (*partsCheck).stepI},
}

func partsRun(args []string, out io.Writer) int {
	fs := flag.NewFlagSet("parts", flag.ContinueOnError)
	server := fs.String("server", "https://"+partsDevHost, "API base URL (dev, or one on this machine)")
	home, _ := os.UserHomeDir()
	support := filepath.Join(home, "Library", "Application Support")
	as := fs.String("as", "", "two test friends to act as, NAME,NAME; required on dev")
	state := fs.String("state", "", "state directory (default: the friends' own with -as, else plain-parts-check)")
	times := fs.Int("times", 1, "how often step g runs (1 or 2)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	base, err := partsServer(*server)
	if err != nil {
		fmt.Fprintln(out, "refused:", err)
		return 2
	}
	var names []string
	switch {
	case *as != "":
		if names, err = partsNames(*as); err == nil && *state == "" && !strings.HasPrefix(base, "https:") {
			// The friends' own sessions are dev's: they never go to another server.
			err = partsRefusal("-as with a server on this machine needs -state")
		}
		if *state == "" {
			*state = filepath.Join(support, "plain-friends")
		}
	case strings.HasPrefix(base, "https:"):
		err = partsRefusal("on dev it needs -as and two test friends; it makes no account there")
	case *state == "":
		*state = filepath.Join(support, "plain-parts-check")
	}
	if err != nil {
		fmt.Fprintln(out, "refused:", err)
		return 2
	}
	var steps []partsStep
	cleanup := false
	for _, a := range fs.Args() {
		i := slices.IndexFunc(partsSteps, func(s partsStep) bool { return s.name == a })
		switch {
		case a == "all" && fs.NArg() == 1:
			steps = partsSteps
		case a == "cleanup" && fs.NArg() == 1:
			cleanup = true
		case i >= 0:
			steps = append(steps, partsSteps[i])
		default:
			fmt.Fprintf(out, "no step %q\n", a)
			return 2
		}
	}
	if (len(steps) == 0 && !cleanup) || *times < 1 || *times > 2 {
		fmt.Fprintln(out, "usage: plain-friends parts [-as NAME,NAME] [-server URL] [-state DIR] [-times 1|2] all | a b c d e f g h i | cleanup")
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, time.Hour)
	defer cancel()
	p := &partsCheck{times: *times, list: cleanup, out: out}
	if err := p.open(base, *state, names); err != nil {
		var no partsRefusal
		if errors.As(err, &no) {
			p.say("refused: %s", no)
			return 2
		}
		p.say("FAIL state: %s", clean(err))
		return 1
	}
	code := 0
	if err := p.setup(ctx); err != nil {
		p.say("FAIL setup: %s", clean(err))
		code = 1
	} else {
		for _, s := range steps {
			if err := p.step(ctx, s); err != nil {
				p.say("%s FAIL: %s", s.name, clean(err))
				p.say("stopped at the first failure")
				code = 1
				break
			}
		}
	}
	if !p.end() {
		code = 1
	}
	return code
}

// open reads the state. The accounts of its own have one directory for each
// server; the friends' directory is taken as it is, and must hold both.
func (p *partsCheck) open(base, dir string, as []string) error {
	u, err := url.Parse(base)
	if err != nil {
		return err
	}
	p.as = as != nil
	names := as
	if !p.as {
		names = []string{"one", "two"}
		dir = filepath.Join(dir, strings.ReplaceAll(u.Host, ":", "_"))
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	hc := partsClient(u.Host, &p.total, 0)
	p.slow = partsClient(u.Host, &p.total, 64)
	for i, name := range names {
		f, err := newFriend(&Config{Server: base, Names: names, Host: names[0]}, dir, name, i)
		if err != nil {
			return errors.New("the saved state cannot be read")
		}
		f.log = log.New(io.Discard, "", 0) // it names accounts
		f.c.HTTP = hc
		p.beats[i], f.heartbeatPath = f.heartbeatPath, ""
		p.who[i] = f
		if !p.as {
			f.devSignIn, f.display = "partscheck_"+name, "Parts Check"
			continue
		}
		switch {
		case f.st.AccountID.IsZero() || f.st.AccountKeySeed == nil || f.st.DeviceKeySeed == nil:
			return partsRefusal("the " + partsWhich[i] + " friend has no saved state here")
		case f.st.Halted != "":
			return partsRefusal("the " + partsWhich[i] + " friend is halted (launchagent.sh new-device)")
		}
		st := f.st
		// Every write of the friend's state first looks for the friend itself.
		var sink func([]byte) error
		sink = func([]byte) error {
			if err := p.beside(); err != nil {
				return err
			}
			st.sink = nil
			defer func() { st.sink = sink }()
			return st.save()
		}
		st.sink = sink
	}
	if err := p.beside(); err != nil {
		return err
	}
	p.path = filepath.Join(dir, "parts-note.json")
	if b, err := os.ReadFile(p.path); err == nil {
		if err := json.Unmarshal(b, &p.note); err != nil {
			return err
		}
	}
	if p.note.Hour == nil {
		p.note.Hour = map[string]map[int64]int{}
	}
	if p.note.SignIns == nil {
		p.note.SignIns = map[string][]time.Time{}
	}
	for _, u := range p.note.Uploads {
		u.Who = slices.IndexFunc(p.who[:], func(f *Friend) bool { return f.st.Name == u.By })
	}
	return nil
}

// beside refuses while one of the friends runs with this state: both would
// write it, and the later would undo the other's. There is no lock; the
// heartbeat, written at a friend's start and every minute, is what shows it.
func (p *partsCheck) beside() error {
	if !p.as {
		return nil
	}
	for i, path := range p.beats {
		b, err := os.ReadFile(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		var hb heartbeatFile
		if err != nil || json.Unmarshal(b, &hb) != nil {
			return partsRefusal("the " + partsWhich[i] + " friend's heartbeat cannot be read")
		}
		if !strings.HasPrefix(hb.State, "stopped") && (time.Since(hb.Updated) < partsHeartbeat || alive(hb.PID)) {
			return partsRefusal("the " + partsWhich[i] + " friend runs, or did within 3 minutes and did not say it stopped")
		}
	}
	return nil
}

func alive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// setup makes both accounts ready and gives them one accepted chat.
func (p *partsCheck) setup(ctx context.Context) error {
	fresh := 0
	if p.as {
		if err := p.friendsReady(ctx, &fresh); err != nil {
			return err
		}
	} else {
		for _, f := range p.who {
			err := p.ready(ctx, f, &fresh)
			if api.Code(err) == "session_invalid" {
				f.st.Session, f.st.Bound = "", false
				err = p.ready(ctx, f, &fresh)
			}
			if err != nil {
				return err
			}
		}
	}
	one, two := p.who[0], p.who[1]
	p.dm = proto.DMConversationID(one.st.AccountID, two.st.AccountID)
	states := func() (map[proto.ID]string, error) {
		out := map[proto.ID]string{}
		members, err := one.c.Conversation(ctx, p.dm)
		for _, m := range members {
			out[m.AccountID] = m.State
		}
		if status(err) == http.StatusNotFound {
			err = nil
		}
		return out, err
	}
	accepted := func(st map[proto.ID]string) bool {
		return st[one.st.AccountID] == "accepted" && st[two.st.AccountID] == "accepted"
	}
	st, err := states()
	if err != nil {
		return err
	}
	had := "had"
	if len(st) == 0 {
		had = "made"
		if _, err := one.createDM(ctx, two.st.AccountID); err != nil {
			return err
		}
		if err := one.st.save(); err != nil {
			return err
		}
	}
	if !accepted(st) {
		if c := one.st.Convs[p.dm]; c != nil && c.Head() != nil {
			if _, _, err := one.sayText(ctx, p.dm, "Parts check", nil); err != nil {
				return err
			}
		}
		for _, f := range p.who {
			if err := f.c.Accept(ctx, p.dm); err != nil {
				return err
			}
		}
		if st, err = states(); err != nil || !accepted(st) {
			return errors.Join(errors.New("the chat was not accepted"), err)
		}
		if err := one.st.save(); err != nil {
			return err
		}
	}
	p.say("ready: 2 accounts, their chat (%s), %d fresh sign-ins", had, fresh)
	return nil
}

// friendsReady signs in only a friend whose session has ended. The dev sign-in
// makes the account it does not find, so the account must be known first: the
// server gave a reason for the end, or the other friend can look it up.
func (p *partsCheck) friendsReady(ctx context.Context, fresh *int) error {
	var live, known [2]bool
	for i, f := range p.who {
		if f.st.Session == "" {
			continue
		}
		f.c.Token = f.st.Session
		_, err := f.c.Me(ctx)
		if api.Code(err) == "session_invalid" {
			var ae *api.Error
			var why struct {
				Reason string `json:"reason"`
			}
			if errors.As(err, &ae) {
				json.Unmarshal(ae.Body, &why)
			}
			if why.Reason == "account_deleted" {
				return fmt.Errorf("the %s friend's account was deleted", partsWhich[i])
			}
			known[i] = why.Reason != ""
			continue
		}
		if err != nil {
			return err
		}
		if err := f.ready(ctx); err != nil {
			return err
		}
		live[i] = true
	}
	for range p.who { // a friend signed in here can vouch for the other
		for i, f := range p.who {
			if live[i] {
				continue
			}
			if other := p.who[1-i]; !known[i] && live[1-i] {
				d, err := other.c.Devices(ctx, f.st.AccountID)
				if err != nil && status(err) != http.StatusNotFound {
					return err
				}
				if err != nil || d.Deleted {
					return fmt.Errorf("the %s friend's account is gone; none is made", partsWhich[i])
				}
				known[i] = true
			}
			if !known[i] {
				continue
			}
			if err := p.maySignIn(f); err != nil {
				return err
			}
			f.st.Session, f.st.Bound = "", false
			*fresh++
			p.say("the %s friend's session had ended: signing in once, as a new device of the same account", partsWhich[i])
			if err := f.ready(ctx); err != nil {
				return err
			}
			live[i] = true
		}
	}
	if !live[0] || !live[1] {
		return errors.New("both sessions have ended and nothing shows that the accounts still exist: start the friends once, stop them, then run this again")
	}
	return nil
}

// maySignIn counts a sign-in before it is made.
func (p *partsCheck) maySignIn(f *Friend) error {
	now := time.Now()
	recent := slices.DeleteFunc(p.note.SignIns[f.st.Name], func(t time.Time) bool { return now.Sub(t) >= 24*time.Hour })
	if len(recent) >= partsSignIns {
		return errors.New("this account signed in 3 times within 24 hours: wait")
	}
	p.note.SignIns[f.st.Name] = append(recent, now)
	return p.save()
}

func (p *partsCheck) ready(ctx context.Context, f *Friend, fresh *int) error {
	if f.st.Session == "" {
		if err := p.maySignIn(f); err != nil {
			return err
		}
		*fresh++
		if err := f.signIn(ctx); err != nil {
			return err
		}
	}
	f.c.Token = f.st.Session
	me, err := f.c.Me(ctx)
	if err != nil {
		return err
	}
	if me.Handle == nil {
		if err := f.c.SetHandle(ctx, "partscheck"+f.st.Name); err != nil {
			return err
		}
	}
	return f.ready(ctx)
}

func (p *partsCheck) step(ctx context.Context, s partsStep) error {
	if err := p.beside(); err != nil {
		return err
	}
	name, need := p.who[s.who].st.Name, s.need(p.times)
	if used := p.used(name); used+need > partsPerHour {
		next := time.Now().UTC().Truncate(time.Hour).Add(time.Hour)
		return fmt.Errorf("%d part requests used in this clock hour and up to %d needed, over the limit of %d: run it after %s",
			used, need, partsPerHour, next.Format(time.RFC3339))
	}
	before, all, start := p.parts(), p.total.Load(), time.Now()
	p.say("%s start %s  %s", s.name, stamp(start), s.what)
	err := s.run(p, ctx)
	if serr := p.save(); err == nil {
		err = serr
	}
	if err != nil {
		return err
	}
	p.say("%s ok    %s  %.1f s, %d requests, %d of them part requests", s.name, stamp(time.Now()), time.Since(start).Seconds(),
		p.total.Load()-all, p.parts()-before)
	return nil
}

func stamp(t time.Time) string { return t.UTC().Format("2006-01-02T15:04:05Z") }

func hourNow() int64 { return time.Now().Unix() / 3600 }

func (p *partsCheck) used(name string) int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.note.Hour[name][hourNow()]
}

func (p *partsCheck) parts() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	n := 0
	for _, hours := range p.note.Hour {
		for _, c := range hours {
			n += c
		}
	}
	return n
}

// hit counts one part request of an account before it is made.
func (p *partsCheck) hit(f *Friend) *api.Client {
	p.mu.Lock()
	defer p.mu.Unlock()
	m := p.note.Hour[f.st.Name]
	if m == nil {
		m = map[int64]int{}
		p.note.Hour[f.st.Name] = m
	}
	m[hourNow()]++
	return f.c
}

// hitSlow is hit for a body that must leave as it is read.
func (p *partsCheck) hitSlow(f *Friend) *api.Client {
	c := p.hit(f)
	return &api.Client{Base: c.Base, Token: c.Token, HTTP: p.slow}
}

// clean is an error as it may be printed: a network error carries the
// address it was for, and that can be a signed one.
func clean(err error) string {
	s := err.Error()
	if ue := (*url.Error)(nil); errors.As(err, &ue) {
		what := "no answer"
		if ue.Timeout() {
			what = "timed out"
		}
		s = strings.Replace(s, ue.Error(), what, 1)
	}
	if e := (*api.Error)(nil); errors.As(err, &e) && e.RetryAfter > 0 {
		s += fmt.Sprintf(", Retry-After %d", int(e.RetryAfter.Seconds()))
	}
	return s
}

func status(err error) int {
	if err == nil {
		return http.StatusOK
	}
	var e *api.Error
	if errors.As(err, &e) {
		return e.Status
	}
	return 0
}

// want is nil when err is the answer status with code.
func want(what string, err error, st int, code string) error {
	if status(err) == st && api.Code(err) == code {
		return nil
	}
	if err == nil {
		return fmt.Errorf("%s: answer 200, want %d %s", what, st, code)
	}
	return fmt.Errorf("%s: %w (want %d %s)", what, err, st, code)
}

func randomBytes(n int) []byte {
	var seed [32]byte
	crand.Read(seed[:])
	b := make([]byte, n)
	rand.NewChaCha8(seed).Read(b)
	return b
}

// reserve starts an upload in parts; sum is what the server is told.
func (p *partsCheck) reserve(ctx context.Context, step string, who int, data, sum []byte) (*partsUpload, error) {
	kind := "image"
	if len(data) > 25<<20 {
		kind = "video"
	}
	r, err := p.who[who].c.ReserveParts(ctx, p.dm, len(data), sum, kind)
	if err != nil {
		return nil, fmt.Errorf("reserve: %w", err)
	}
	if r.Parts == nil || r.Parts.Unit < 1 || r.Parts.Max < r.Parts.Unit {
		return nil, errors.New("reserve: the server does not take parts")
	}
	u := &partsUpload{ID: r.AttachmentID, Step: step, By: p.who[who].st.Name, Who: who, mine: true, data: data, unit: r.Parts.Unit, max: r.Parts.Max}
	p.track(u)
	return u, p.save()
}

func (p *partsCheck) track(u *partsUpload) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.note.Uploads = append(p.note.Uploads, u)
}

func (u *partsUpload) size() int64 { return int64(len(u.data)) }

// split cuts [from, to) into parts of n bytes.
func split(from, to, n int64) [][2]int64 {
	var out [][2]int64
	for ; from < to; from += n {
		out = append(out, [2]int64{from, min(from+n, to)})
	}
	return out
}

func (p *partsCheck) put(ctx context.Context, u *partsUpload, r [2]int64) (*api.PartAnswer, error) {
	return p.hit(p.who[u.Who]).PutPart(ctx, u.ID, api.PartRange(r[0], r[1], u.size()), bytes.NewReader(u.data[r[0]:r[1]]), r[1]-r[0])
}

// putAll sends ranges, a few at once, each up to four times, and returns how
// long each took and how many were sent again.
func (p *partsCheck) putAll(ctx context.Context, u *partsUpload, ranges [][2]int64) (took []time.Duration, again int, err error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var mu sync.Mutex
	var wg sync.WaitGroup
	next := make(chan [2]int64)
	for range partsAtOnce {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for r := range next {
				start := time.Now()
				var perr error
				for try := 0; ; try++ {
					if _, perr = p.put(ctx, u, r); perr == nil || try == 3 || !api.Transient(perr) {
						break
					}
					wait := time.Second
					if e := (*api.Error)(nil); errors.As(perr, &e) {
						wait = max(wait, e.RetryAfter)
					}
					if wait > 30*time.Second {
						break
					}
					mu.Lock()
					again++
					mu.Unlock()
					sleep(ctx, wait)
				}
				mu.Lock()
				took = append(took, time.Since(start))
				if perr != nil && err == nil {
					err = fmt.Errorf("a part: %w", perr)
					cancel()
				}
				mu.Unlock()
			}
		}()
	}
feed:
	for _, r := range ranges {
		select {
		case next <- r:
		case <-ctx.Done():
			break feed
		}
	}
	close(next)
	wg.Wait()
	if err == nil {
		err = ctx.Err()
	}
	return took, again, err
}

// final waits until the server has put the upload together.
func (p *partsCheck) final(ctx context.Context, u *partsUpload) (time.Duration, error) {
	start := time.Now()
	for {
		at, err := p.who[u.Who].c.FinalizeAttachment(ctx, u.ID)
		if err == nil {
			u.Final, u.Until = true, time.UnixMilli(at)
			return time.Since(start), p.save()
		}
		if !api.Transient(err) || ctx.Err() != nil {
			return 0, fmt.Errorf("finalize: %w", err)
		}
		if time.Since(start) > partsFinalWait {
			return 0, fmt.Errorf("not final after %s: %w", partsFinalWait, err)
		}
		sleep(ctx, 500*time.Millisecond)
	}
}

// compare downloads the object as the other account and compares every byte.
func (p *partsCheck) compare(ctx context.Context, u *partsUpload) (http.Header, error) {
	other := p.who[1-u.Who]
	address, err := other.c.DownloadURL(ctx, u.ID)
	if err != nil {
		return nil, fmt.Errorf("download: %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", address, nil)
	if err != nil {
		return nil, errors.New("download: the address is not valid")
	}
	res, err := other.c.HTTP.Do(req)
	if err != nil {
		return nil, fmt.Errorf("download: %w", err)
	}
	defer res.Body.Close()
	got, err := io.ReadAll(io.LimitReader(res.Body, u.size()+1))
	if err != nil {
		return nil, errors.New("download: cut short")
	}
	if res.StatusCode != http.StatusOK || !bytes.Equal(got, u.data) {
		return nil, fmt.Errorf("download: status %d, %d of %d bytes, not the same", res.StatusCode, len(got), len(u.data))
	}
	return res.Header, nil
}

// whole sends all of u and sees it through to the comparison.
func (p *partsCheck) whole(ctx context.Context, u *partsUpload, ranges [][2]int64) error {
	_, again, err := p.putAll(ctx, u, ranges)
	if err != nil {
		return err
	}
	took, err := p.final(ctx, u)
	if err != nil {
		return err
	}
	if _, err := p.compare(ctx, u); err != nil {
		return err
	}
	p.say("  %d parts, %d sent again; final %.1f s after the last; %d bytes back, the same", len(ranges), again, took.Seconds(), u.size())
	return nil
}

func sumOf(b []byte) []byte { s := sha256.Sum256(b); return s[:] }

func (p *partsCheck) stepA(ctx context.Context) error {
	data := randomBytes(1 << 20)
	u, err := p.reserve(ctx, "a", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	ranges := split(0, u.size(), 64<<10)
	rand.Shuffle(len(ranges), func(i, j int) { ranges[i], ranges[j] = ranges[j], ranges[i] })
	return p.whole(ctx, u, ranges)
}

func (p *partsCheck) stepB(ctx context.Context) error {
	data := randomBytes(64 << 10)
	u, err := p.reserve(ctx, "b", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	first := [2]int64{0, 16 << 10}
	for range 2 { // the second is a repeat
		if _, err := p.put(ctx, u, first); err != nil {
			return fmt.Errorf("the first part: %w", err)
		}
	}
	other := *u
	other.data = randomBytes(len(data))
	_, err = p.put(ctx, &other, first)
	if err := want("the same range with other bytes", err, http.StatusConflict, "part_conflict"); err != nil {
		return err
	}
	_, err = p.put(ctx, u, [2]int64{8 << 10, 24 << 10})
	if err := want("a range across a stored part", err, http.StatusConflict, "part_conflict"); err != nil {
		return err
	}
	p.say("  a repeat is taken; other bytes and an overlap are refused with 409 part_conflict")
	if err := p.whole(ctx, u, split(16<<10, u.size(), 16<<10)); err != nil {
		return err
	}
	bad, err := p.reserve(ctx, "b", 0, data, sumOf(other.data))
	if err != nil {
		return err
	}
	if _, _, err := p.putAll(ctx, bad, split(0, bad.size(), 16<<10)); err != nil {
		return err
	}
	_, err = p.final(ctx, bad)
	if err := want("finalize of a whole with another hash", err, http.StatusGone, "gone"); err != nil {
		return err
	}
	bad.Ended = true
	_, err = p.who[1].c.DownloadURL(ctx, bad.ID)
	if err := want("download of it", err, http.StatusGone, "gone"); err != nil {
		return err
	}
	_, err = p.hit(p.who[0]).Parts(ctx, bad.ID)
	if err := want("its parts", err, http.StatusGone, "gone"); err != nil {
		return err
	}
	p.say("  a whole with another hash never becomes final: 410 gone, for sender and receiver")
	return nil
}

// cutBody hands out n bytes, waits, and breaks off.
type cutBody struct {
	r io.Reader
}

func newCutBody(b []byte) io.Reader { return &cutBody{bytes.NewReader(b)} }

func (c *cutBody) Read(b []byte) (int, error) {
	n, err := c.r.Read(b)
	if err == io.EOF {
		time.Sleep(time.Second) // what was read leaves first
		return 0, errors.New("cut")
	}
	return n, err
}

func (p *partsCheck) stepC(ctx context.Context) error {
	data := randomBytes(1 << 20)
	u, err := p.reserve(ctx, "c", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	ranges := split(0, u.size(), 256<<10)
	if _, err := p.put(ctx, u, ranges[0]); err != nil {
		return fmt.Errorf("the first part: %w", err)
	}
	slow := p.hitSlow(p.who[0])
	r := ranges[1]
	if _, err := slow.PutPart(ctx, u.ID, api.PartRange(r[0], r[1], u.size()), newCutBody(data[r[0]:r[0]+128<<10]), r[1]-r[0]); err == nil || status(err) != 0 {
		return errors.New("a part cut in the middle was answered")
	}
	held, err := p.held(ctx, u)
	if err != nil {
		return err
	}
	if !slices.Equal(held, [][2]int64{ranges[0]}) {
		return errors.New("half a part counts as received")
	}
	p.say("  cut after 128 of 256 KiB: nothing of it is kept, the part before it is")
	// The connection goes once the last byte is out, before the answer.
	r = ranges[2]
	cutCtx, cut := context.WithCancel(ctx)
	defer cut()
	trace := &httptrace.ClientTrace{WroteRequest: func(httptrace.WroteRequestInfo) { cut() }}
	_, err = p.put(httptrace.WithClientTrace(cutCtx, trace), u, r)
	answered := err == nil
	sleep(ctx, 3*time.Second)
	if held, err = p.held(ctx, u); err != nil {
		return err
	}
	kept := slices.Contains(held, r)
	if answered && !kept {
		return errors.New("an answered part is not kept")
	}
	// Both are right: a proxy may drop a request whose caller is gone.
	if kept {
		p.say("  cut after the last byte, before the answer: the part arrived and is kept (either is right)")
	} else {
		p.say("  cut after the last byte, before the answer: the part did not arrive and is sent again (either is right)")
	}
	var gaps [][2]int64
	at := int64(0)
	for _, h := range append(held, [2]int64{u.size(), u.size()}) {
		gaps = append(gaps, split(at, h[0], 256<<10)...)
		at = h[1]
	}
	return p.whole(ctx, u, gaps)
}

func (p *partsCheck) held(ctx context.Context, u *partsUpload) ([][2]int64, error) {
	h, err := p.hit(p.who[u.Who]).Parts(ctx, u.ID)
	if err != nil {
		return nil, fmt.Errorf("the parts: %w", err)
	}
	return h.Received, nil
}

func (p *partsCheck) stepD(ctx context.Context) error {
	data := randomBytes(4097)
	u, err := p.reserve(ctx, "d", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	if _, _, err := p.putAll(ctx, u, [][2]int64{{0, u.size()}}); err != nil {
		return err
	}
	took, err := p.final(ctx, u)
	if err != nil {
		return err
	}
	head, err := p.compare(ctx, u)
	if err != nil {
		return err
	}
	p.say("  final after %.1f s: the server sets that only when the bucket's HEAD answers the object's size and SHA-256", took.Seconds())
	p.say("  the bucket names the SHA-256 to a download that did not ask: %v", head.Get("X-Amz-Checksum-Sha256") != "")
	return nil
}

// slowBody hands out a few bytes at a time.
type slowBody struct {
	ctx   context.Context
	b     []byte
	n     int
	pause time.Duration
}

func (s *slowBody) Read(b []byte) (int, error) {
	if len(s.b) == 0 {
		return 0, io.EOF
	}
	sleep(s.ctx, s.pause)
	if err := s.ctx.Err(); err != nil {
		return 0, err
	}
	n := copy(b[:min(len(b), s.n)], s.b)
	s.b = s.b[n:]
	return n, nil
}

func (p *partsCheck) stepE(ctx context.Context) error {
	data := randomBytes(16 << 10)
	u, err := p.reserve(ctx, "e", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	_, err = p.who[1].c.DownloadURL(ctx, u.ID)
	if err := want("download before the parts", err, http.StatusServiceUnavailable, "not_ready"); err != nil {
		return err
	}
	var e *api.Error
	if !errors.As(err, &e) || e.RetryAfter <= 0 {
		return errors.New("the 503 came without its Retry-After")
	}
	p.say("  503 not_ready arrives with Retry-After %d", int(e.RetryAfter.Seconds()))
	for _, bad := range []struct{ what, rng string }{
		{"no Content-Range", ""},
		{"another size", api.PartRange(0, 4096, u.size()+1)},
		{"a start off the grid", api.PartRange(1, 4097, u.size())},
		{"a longer range than the body", api.PartRange(0, 8192, u.size())},
	} {
		_, err := p.hit(p.who[0]).PutPart(ctx, u.ID, bad.rng, bytes.NewReader(data[:4096]), 4096)
		if status(err) != http.StatusBadRequest {
			return want(bad.what, err, http.StatusBadRequest, "")
		}
	}
	p.say("  Content-Range arrives: 4 wrong ones are refused with 400")
	for i, pause := range []time.Duration{100 * time.Millisecond, 625 * time.Millisecond} {
		from := int64(i) * 4096
		slow := p.hitSlow(p.who[0])
		start := time.Now()
		if _, err := slow.PutPart(ctx, u.ID, api.PartRange(from, from+4096, u.size()),
			&slowBody{ctx: ctx, b: data[from : from+4096], n: 64, pause: pause}, 4096); err != nil {
			return fmt.Errorf("4 KiB at %d bit/s: %w", int(64*8/pause.Seconds()), err)
		}
		p.say("  4 KiB at %d bit/s: taken after %.1f s", int(64*8/pause.Seconds()), time.Since(start).Seconds())
	}
	return p.whole(ctx, u, split(8192, u.size(), 4096))
}

func (p *partsCheck) stepF(ctx context.Context) error {
	data := randomBytes(8 << 20)
	u, err := p.reserve(ctx, "f", 1, data, sumOf(data))
	if err != nil {
		return err
	}
	ranges := split(0, u.size(), u.unit)
	if len(ranges) != 2048 {
		return fmt.Errorf("the grid gives %d parts, want 2048", len(ranges))
	}
	start := time.Now()
	took, again, err := p.putAll(ctx, u, ranges)
	if err != nil {
		return err
	}
	up := time.Since(start)
	slices.Sort(took)
	p.say("  2048 parts of %d bytes, %d at once: %.1f s; one part: middle %d ms, 95%% under %d ms, longest %d ms; %d sent again", u.unit, partsAtOnce,
		up.Seconds(), took[len(took)/2].Milliseconds(), took[len(took)*95/100].Milliseconds(), took[len(took)-1].Milliseconds(), again)
	wait, err := p.final(ctx, u)
	if err != nil {
		return err
	}
	if _, err := p.compare(ctx, u); err != nil {
		return err
	}
	p.say("  final %.1f s after the last part; %d bytes back, the same", wait.Seconds(), u.size())
	return nil
}

func (p *partsCheck) stepG(ctx context.Context) error {
	for i := range p.times {
		data := randomBytes(100 << 20)
		u, err := p.reserve(ctx, "g", 0, data, sumOf(data))
		if err != nil {
			return err
		}
		ranges := split(0, u.size(), u.max)
		start := time.Now()
		p.say("=== 100 MiB, %d of %d: START          %s", i+1, p.times, stamp(start))
		_, again, err := p.putAll(ctx, u, ranges)
		if err != nil {
			return err
		}
		p.say("=== 100 MiB, %d of %d: ALL PARTS IN   %s  %.1f s, %d parts, %d sent again", i+1, p.times, stamp(time.Now()), time.Since(start).Seconds(), len(ranges), again)
		wait, err := p.final(ctx, u)
		if err != nil {
			return err
		}
		p.say("=== 100 MiB, %d of %d: END (final)    %s  %.1f s after the last part", i+1, p.times, stamp(time.Now()), wait.Seconds())
		if _, err := p.compare(ctx, u); err != nil {
			return err
		}
		p.say("  %d bytes back from the bucket, the same", u.size())
		u.data = nil
	}
	return nil
}

func (p *partsCheck) stepH(ctx context.Context) error {
	data := randomBytes(1 << 20)
	u, err := p.reserve(ctx, "h", 0, data, sumOf(data))
	if err != nil {
		return err
	}
	ranges := split(0, u.size(), u.unit)[:192] // never whole
	var mu sync.Mutex
	seen := map[string]int{}
	var bad error
	note := func(what string, err error, ok ...int) {
		mu.Lock()
		defer mu.Unlock()
		st := status(err)
		seen[fmt.Sprintf("%s %d", what, st)]++
		if !slices.Contains(ok, st) && bad == nil {
			bad = fmt.Errorf("%s: %w", what, err)
		}
	}
	var wg sync.WaitGroup
	next := make(chan [2]int64)
	for range partsAtOnce - 1 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for r := range next {
				_, err := p.put(ctx, u, r)
				note("PUT", err, http.StatusOK, http.StatusGone)
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for range 40 {
			_, err := p.held(ctx, u)
			note("GET", err, http.StatusOK, http.StatusGone)
			sleep(ctx, 50*time.Millisecond)
		}
	}()
	for i, r := range ranges {
		if i == 96 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				note("DELETE", p.hit(p.who[0]).GiveUp(ctx, u.ID), http.StatusOK)
			}()
		}
		next <- r
	}
	close(next)
	wg.Wait()
	// The server's own cleanup lists and deletes the parts now.
	for i := range 45 {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		switch i % 3 {
		case 0:
			note("DELETE", p.hit(p.who[0]).GiveUp(ctx, u.ID), http.StatusOK)
		case 1:
			_, err := p.held(ctx, u)
			note("GET", err, http.StatusGone)
		case 2:
			_, err := p.put(ctx, u, ranges[i])
			note("PUT", err, http.StatusGone)
		}
		sleep(ctx, 300*time.Millisecond)
	}
	if bad != nil {
		return bad
	}
	u.Ended = true
	_, err = p.who[1].c.DownloadURL(ctx, u.ID)
	if err := want("download of it", err, http.StatusGone, "gone"); err != nil {
		return err
	}
	if seen["PUT 410"] < 16 || seen["PUT 200"] == 0 {
		return fmt.Errorf("the upload was not given up in the middle: %v", seen)
	}
	p.say("  answers (200 for DELETE stands for 204): %v; nothing came back after giving up", seen)
	return nil
}

func (p *partsCheck) stepI(ctx context.Context) error {
	one := p.who[0]
	data := randomBytes(300_017)
	r, err := one.c.ReserveAttachment(ctx, p.dm, len(data), sumOf(data), "image")
	if err != nil {
		return fmt.Errorf("reserve: %w", err)
	}
	u := &partsUpload{ID: r.AttachmentID, Step: "i", By: one.st.Name, Direct: true, mine: true, data: data}
	p.track(u)
	if err := p.save(); err != nil {
		return err
	}
	if r.Upload.URL == "" || r.Upload.Method != "PUT" || len(r.Upload.Headers) == 0 {
		return errors.New("reserve: no upload address, method and headers")
	}
	err = one.c.Upload(ctx, r, data)
	if err != nil {
		return fmt.Errorf("the PUT to the bucket: %w", err)
	}
	_, err = p.held(ctx, u)
	if err := want("the parts of a direct upload", err, http.StatusNotFound, "not_found"); err != nil {
		return err
	}
	if err := want("giving up a direct upload", p.hit(one).GiveUp(ctx, u.ID), http.StatusNotFound, "not_found"); err != nil {
		return err
	}
	if _, err := p.final(ctx, u); err != nil {
		return err
	}
	if _, err := p.compare(ctx, u); err != nil {
		return err
	}
	p.say("  reserve, PUT to the bucket, finalize, download: %d bytes back, the same; the parts routes do not know it", len(data))
	return nil
}

// end gives up what is still open, whatever happened before, and lists what
// stays. false: something is left that should not be.
func (p *partsCheck) end() bool {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	ok := true
	now := time.Now()
	p.say("uploads:")
	var keep []*partsUpload
	for _, u := range p.note.Uploads {
		how := ""
		switch {
		case u.Final && u.Until.Before(now):
			continue
		case u.Final:
			how = "final; expires by itself " + stamp(u.Until)
			keep = append(keep, u)
			if !u.mine && !p.list {
				continue
			}
		case u.Direct:
			how = "direct, not finished: ends by itself within the hour"
		default:
			if u.Who < 0 {
				keep = append(keep, u)
				ok = ok && !p.list
				how = "STILL OPEN, of a friend not named here: run cleanup with -as and its name"
				break
			}
			err := p.hit(p.who[u.Who]).GiveUp(ctx, u.ID)
			switch {
			case err == nil && u.Ended:
				how = "ended"
			case err == nil:
				how = "given up now"
			case api.Code(err) == "already_final":
				u.Final, u.Until = true, now.Add(30*24*time.Hour)
				keep = append(keep, u)
				how = "final; expires by itself within 30 days"
			case status(err) == http.StatusNotFound:
				how = "gone"
			default:
				keep = append(keep, u)
				ok = false
				how = "STILL OPEN (" + clean(err) + "): run cleanup; it ends by itself after 24 hours without a part"
			}
		}
		p.say("  %s  step %s  %s", u.ID, u.Step, how)
	}
	p.note.Uploads = keep
	// Old hours no longer count.
	for _, hours := range p.note.Hour {
		for h := range hours {
			if h < hourNow() {
				delete(hours, h)
			}
		}
	}
	for i, f := range p.who {
		p.say("part requests in this clock hour, %s account: %d of %d", partsWhich[i], p.used(f.st.Name), partsPerHour)
	}
	p.say("requests in all: %d", p.total.Load())
	if err := p.save(); err != nil {
		p.say("FAIL state: %s", clean(err))
		return false
	}
	return ok
}
