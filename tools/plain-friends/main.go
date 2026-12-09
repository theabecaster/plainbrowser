// Command plain-friends runs Plain's test friends against the dev server:
// each friend signs in with the dev sign-in, publishes real keys, and
// chats like a person (docs/decisions.md, "Messages: test friends").
//
//	plain-friends [-server URL] [-state DIR] [-names ana,robin,kai] [-host ana]
//
// The dev sign-in secret comes from PLAIN_DEV_AUTH_SECRET, else from the
// login Keychain item "plain-dev-auth-secret"; it is read only to sign in
// and never written anywhere. The state directory holds each friend's
// keys and session (mode 0600).
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Config is shared by every friend.
type Config struct {
	Server string
	Names  []string
	Host   string // the friend who starts the group
	// Review, when set, is review mode (review.go): Plain Team for App Review.
	Review *Review
}

// Secret reads the dev sign-in secret.
func (c *Config) Secret() (string, error) {
	if s := os.Getenv("PLAIN_DEV_AUTH_SECRET"); s != "" {
		return s, nil
	}
	out, err := exec.Command("/usr/bin/security", "find-generic-password", "-s", "plain-dev-auth-secret", "-w").Output()
	if err != nil {
		return "", errors.New("no dev sign-in secret: set PLAIN_DEV_AUTH_SECRET or the Keychain item plain-dev-auth-secret")
	}
	return strings.TrimSpace(string(out)), nil
}

// Friend is one test friend.
type Friend struct {
	cfg     *Config
	st      *State
	c       *api.Client
	index   int
	handle  string
	handles map[string]proto.ID
	friends map[proto.ID]bool
	jobs    []job
	log     *log.Logger
	// observe, when set, sees every opened envelope and turns the
	// friend's own behaviour off (the e2e test's person).
	observe func(*Incoming)
	// Review mode (review.go): the reviewer's account and when it and its
	// devices were last looked up, and the last comment seeding try.
	reviewID                    proto.ID
	reviewLooked, devicesLooked time.Time
	// greeting is the hello under way (welcomeMark), "" for none.
	greeting  string
	seedTried time.Time
}

func (f *Friend) logf(format string, args ...any) { f.log.Printf(format, args...) }

func main() {
	server := flag.String("server", "https://api.dev.plainbrowser.com", "API base URL")
	home, _ := os.UserHomeDir()
	stateDir := flag.String("state", filepath.Join(home, "Library", "Application Support", "plain-friends"), "state directory")
	names := flag.String("names", "ana,robin,kai", "friend names (handles are plain.<name>)")
	host := flag.String("host", "ana", "the friend who starts the group")
	review := flag.Bool("review", false, "review mode: Plain Team for App Review, on the production server by default (review.go)")
	flag.Parse()
	set := map[string]bool{}
	flag.Visit(func(f *flag.Flag) { set[f.Name] = true })
	cfg := &Config{Server: strings.TrimRight(*server, "/"), Names: strings.Split(*names, ","), Host: *host}
	if *review {
		if !set["server"] {
			cfg.Server = "https://api.plainbrowser.com"
		}
		if !set["state"] {
			*stateDir = filepath.Join(home, "Library", "Application Support", "plain-review-friend")
		}
		cfg.Names, cfg.Host = []string{reviewTeamName}, reviewTeamName
		cfg.Review = &Review{Handle: reviewHandle, CommentsHost: "plainbrowser.com"}
	} else if strings.Contains(*server, "api.plainbrowser.com") {
		log.Fatal("plain-friends runs against the dev server only (or -review)")
	}
	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		log.Fatal(err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var wg sync.WaitGroup
	for i, n := range cfg.Names {
		f, err := newFriend(cfg, *stateDir, n, i)
		if err != nil {
			log.Fatalf("%s: %v", n, err)
		}
		wg.Add(1)
		go func() { defer wg.Done(); f.run(ctx) }()
	}
	wg.Wait()
}

func newFriend(cfg *Config, dir, name string, index int) (*Friend, error) {
	st, err := loadState(dir, name)
	if err != nil {
		return nil, err
	}
	return &Friend{cfg: cfg, st: st, index: index, handles: map[string]proto.ID{}, friends: map[proto.ID]bool{},
		c:   &api.Client{Base: cfg.Server, Token: st.Session, HTTP: &http.Client{Timeout: 40 * time.Second}},
		log: log.New(os.Stderr, fmt.Sprintf("[%s] ", name), log.LstdFlags)}, nil
}

// run is the friend's loop: get ready, then poll the queue, process and
// acknowledge rows, and run due jobs. A dead session signs in again and
// enrolls a new device.
func (f *Friend) run(ctx context.Context) {
	backoff := time.Second
	ready, waited := false, false
	var lastTopUp, lastPoll time.Time
	for ctx.Err() == nil {
		if !ready {
			err := f.ready(ctx)
			switch {
			case err == nil:
				ready, backoff = true, time.Second
				lastTopUp = time.Now()
				f.learnFriends(ctx)
				f.logf("ready as @%s", f.handleOr())
			case errors.Is(err, errWaitHandle):
				if !waited {
					f.logf("%v", err)
					waited = true
				}
				sleep(ctx, 30*time.Second)
			default:
				f.logf("not ready: %v", err)
				f.dropDeadSession(err)
				sleep(ctx, backoff)
				backoff = min(backoff*2, 5*time.Minute)
			}
			continue
		}
		if time.Since(lastPoll) >= 1500*time.Millisecond {
			lastPoll = time.Now()
			if err := f.poll(ctx); err != nil {
				f.logf("queue: %v", err)
				if f.dropDeadSession(err) {
					ready = false
					continue
				}
				sleep(ctx, backoff)
				backoff = min(backoff*2, time.Minute)
				continue
			}
			backoff = time.Second
		}
		f.runJobs(ctx)
		if f.cfg.Review != nil && f.observe == nil {
			f.reviewTick(ctx)
		}
		if time.Since(lastTopUp) > 6*time.Hour {
			lastTopUp = time.Now()
			if err := f.topUp(ctx); err != nil {
				f.logf("%v", err)
			}
			f.pruneReplay()
		}
		sleep(ctx, 250*time.Millisecond)
	}
}

func (f *Friend) handleOr() string {
	if f.handle != "" {
		return f.handle
	}
	return "plain." + f.st.Name
}

// dropDeadSession forgets a session the server no longer knows.
func (f *Friend) dropDeadSession(err error) bool {
	if api.Code(err) != "session_invalid" {
		return false
	}
	f.logf("session ended; signing in again as a new device")
	f.st.Session, f.st.Bound = "", false
	f.st.save()
	return true
}

func (f *Friend) learnFriends(ctx context.Context) {
	for _, n := range f.cfg.Names {
		if id, err := f.lookup(ctx, "plain."+n); err == nil {
			f.friends[id] = true
		}
	}
}

// poll reads one page of the queue, processes it and acknowledges.
func (f *Friend) poll(ctx context.Context) error {
	page, err := f.c.Queue(ctx, f.st.LastQ)
	if err != nil {
		return err
	}
	if page.ExpiredThrough > f.st.LastQ {
		f.st.LastQ = page.ExpiredThrough
	}
	done := f.st.LastQ
	for _, r := range page.Rows {
		if r.Q <= done {
			continue
		}
		if err := f.process(ctx, r); err != nil {
			if api.Transient(err) || errors.Is(err, context.Canceled) || api.Code(err) == "session_invalid" {
				break
			}
			var s errSkip
			if !errors.As(err, &s) {
				f.logf("row %d (%s): %v", r.Q, r.Kind, err)
			} else {
				f.logf("row %d: %s", r.Q, s.why)
			}
		}
		done = r.Q
	}
	if done == f.st.LastQ {
		return nil
	}
	f.st.LastQ = done
	if err := f.st.save(); err != nil {
		return err
	}
	return f.c.Ack(ctx, done)
}

func sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}
