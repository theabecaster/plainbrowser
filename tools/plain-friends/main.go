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
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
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
	// Receiving (stream.go): the stream's state, its clock, and the
	// heartbeat file.
	rx            receiver
	tm            timing
	heartbeatPath string
	beatAt        time.Time
	beatCounts    []beatCount
	// seenRow, when set, sees every processed queue row (tests).
	seenRow func(api.Row)
	// Team mode (team.go): Plain Team in production. keys derives the
	// device and its prekeys from sealed seeds; gate holds an
	// acknowledgement until the replica has its rows' commit (saved).
	team *Team
	keys *teamKeys
	// mu guards the protocol state (st, rx, the client's session): the
	// receive loop holds it except while it waits for events or sleeps;
	// team mode's workers take it only for state work, never across a
	// network call of their own (team_send.go).
	mu    sync.Mutex
	gate  *replicaGate
	saved []savedQ
	// devSignIn, when set, is the dev sign-in name in place of
	// "friend_<name>" (the phone smoke's sender, smoke.go).
	devSignIn string
	// signInFn, when set, is the sign-in in place of the dev one (the
	// plain-dev CLI's POST /v1/auth/agent, agent.go); bound: the session
	// is bound to the state's device already.
	signInFn func(context.Context) (out *api.SignedIn, bound bool, err error)
	// keyChange, when set, is asked before a contact's new account key or
	// forked list is taken; an error refuses it (the plain-dev CLI).
	keyChange func(account proto.ID, err error) error
	// onRequest, when set, decides a request in place of accepting every
	// one (the plain-dev CLI accepts only the owner's DM).
	onRequest func(context.Context, proto.ID) error
	// display, when set, is the profile name in place of the persona's
	// (the phone smoke's sender: "Phone Smoke").
	display string
}

func (f *Friend) logf(format string, args ...any) { f.log.Printf(format, args...) }

// forgetSessions is -new-device: each friend's session and halt go, the
// keys stay. The next start signs in and enrolls a new device, whose queue
// starts at row 1.
func forgetSessions(dir string, names []string) error {
	for _, n := range names {
		st, err := loadState(dir, n)
		if err != nil {
			return fmt.Errorf("%s: %w", n, err)
		}
		st.Session, st.Bound, st.Halted = "", false, ""
		if err := st.save(); err != nil {
			return fmt.Errorf("%s: %w", n, err)
		}
		log.Printf("%s: the next start signs in as a new device", n)
	}
	return nil
}

func newFriend(cfg *Config, dir, name string, index int) (*Friend, error) {
	st, err := loadState(dir, name)
	if err != nil {
		return nil, err
	}
	return &Friend{cfg: cfg, st: st, index: index, handles: map[string]proto.ID{}, friends: map[proto.ID]bool{},
		c:   &api.Client{Base: cfg.Server, Token: st.Session, HTTP: &http.Client{Timeout: 40 * time.Second}},
		log: log.New(os.Stderr, fmt.Sprintf("[%s] ", name), log.LstdFlags), tm: defaultTiming,
		heartbeatPath: heartbeatPathFor(st.path), beatCounts: []beatCount{{at: time.Now()}}}, nil
}

// run is the friend's loop: get ready, then receive (serve: the queue
// and the event stream) and run due jobs. A dead session signs in again
// and enrolls a new device. It returns errReplaced when another instance
// took over this device's stream, else nil when ctx ends.
func (f *Friend) run(ctx context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	backoff := time.Second
	waited := false
	for ctx.Err() == nil {
		if fatal.isStopping() {
			return f.park(ctx)
		}
		if f.st.Halted != "" {
			// No request at all: not even a sign-in.
			f.rx.state, f.rx.lastErr = "halted: restore, run new-device", f.st.Halted
			f.beat(true)
			f.logf("%v (%s)", errHalted, f.st.Halted)
			return errHalted
		}
		f.rx.state = "signing in"
		f.beat(true)
		err := f.ready(ctx)
		switch {
		case err == nil:
			backoff = time.Second
			f.learnFriends(ctx)
			f.logf("ready as @%s", f.handleOr())
		case errors.Is(err, errWaitHandle):
			if !waited {
				f.logf("%v", err)
				waited = true
			}
			f.rx.state = "waiting for a handle"
			f.nap(ctx, 30*time.Second)
			continue
		default:
			f.logf("not ready: %v", err)
			f.failed("sign in", err)
			f.dropDeadSession(err)
			f.nap(ctx, backoff)
			backoff = min(backoff*2, 5*time.Minute)
			continue
		}
		f.mu.Unlock()
		err = f.serve(ctx) // takes the lock itself
		f.mu.Lock()
		if errors.Is(err, errStopping) {
			return err
		}
		if errors.Is(err, errHalted) {
			continue // the check above stops it
		}
		if errors.Is(err, errReplaced) {
			f.rx.state = "stopped: replaced by another instance"
			f.beat(true)
			return err
		}
		if err != nil && ctx.Err() == nil && !f.dropDeadSession(err) {
			f.logf("%v", err)
		}
	}
	f.rx.state = "stopped"
	f.beat(true)
	return nil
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

func sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}
