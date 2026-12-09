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
	"sync/atomic"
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
	// Hooks change how the friends behave, for a mode built on top of them
	// (Mode). Zero for the test friends.
	Hooks Hooks
}

// Hooks let a mode built on top of the test friends replace their sign-in,
// choose whom they answer, keep them from accepting anything and from the
// test friends' tricks, and run work on each pass of the loop. Every hook
// is per run (on that run's Config), so two configurations never share one.
// A mode keeps its own state per friend in Friend.Mode.
type Hooks struct {
	// SignIn gets a session for a friend with none. Nil: the dev sign-in.
	SignIn func(ctx context.Context, f *Friend) (*api.SignedIn, error)
	// Answers reports whether a text, card or media from this account is
	// answered. Nil: every sender is.
	Answers func(ctx context.Context, f *Friend, from proto.ID) bool
	// NoAccept: never accept a request, a DM or a group the friend was
	// added to (onCommit and conversation_state rows).
	NoAccept bool
	// PlainAnswers: answer with plain replies only: no edits, cards,
	// unsends, groups or group answers.
	PlainAnswers bool
	// Tick runs after the due jobs on each pass of the receive loop (not
	// for an observer).
	Tick func(ctx context.Context, f *Friend)
}

// Mode is a mode built on top of the test friends, registered by its own
// files' init (RegisterMode): flags of its own, defined before the
// command line is parsed, and a step after it that may set the server, the
// state directory, the names and the hooks, and allow the production
// server.
type Mode struct {
	// Flags defines the mode's flags on the command line's flag set.
	Flags func(fs *flag.FlagSet)
	// Setup runs after flag.Parse. It returns false when the mode is off.
	Setup func(s *Setup) (bool, error)
}

// Setup is what a mode's Setup may change, before any friend starts.
type Setup struct {
	Config   *Config
	StateDir string
	Explicit map[string]bool // the flags set on the command line
	// Production allows the production server (only a mode sets it).
	Production bool
}

var modes []Mode

// RegisterMode adds a mode; call it from an init function.
func RegisterMode(m Mode) { modes = append(modes, m) }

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
	// Mode is a mode's own state for this friend (Hooks); nil for the test
	// friends.
	Mode any
	// Receiving (stream.go): the stream's state, its clock, and the
	// heartbeat file.
	rx            receiver
	tm            timing
	heartbeatPath string
	beatAt        time.Time
	beatCounts    []beatCount
	// seenRow, when set, sees every processed queue row (tests).
	seenRow func(api.Row)
}

func (f *Friend) logf(format string, args ...any) { f.log.Printf(format, args...) }

func main() {
	server := flag.String("server", "https://api.dev.plainbrowser.com", "API base URL")
	home, _ := os.UserHomeDir()
	stateDir := flag.String("state", filepath.Join(home, "Library", "Application Support", "plain-friends"), "state directory")
	names := flag.String("names", "ana,robin,kai", "friend names (handles are plain.<name>)")
	host := flag.String("host", "ana", "the friend who starts the group")
	newDevice := flag.Bool("new-device", false, "forget each friend's session, so the next start signs in as a new device (after a server database restore), then exit")
	for _, m := range modes {
		m.Flags(flag.CommandLine)
	}
	flag.Parse()
	set := map[string]bool{}
	flag.Visit(func(f *flag.Flag) { set[f.Name] = true })
	cfg := &Config{Server: strings.TrimRight(*server, "/"), Names: strings.Split(*names, ","), Host: *host}
	s, err := setup(cfg, *stateDir, set)
	if err != nil {
		log.Fatal(err)
	}
	*stateDir = s.StateDir
	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		log.Fatal(err)
	}
	if *newDevice {
		if err := forgetSessions(*stateDir, cfg.Names); err != nil {
			log.Fatal(err)
		}
		return
	}
	fatal.friends = len(cfg.Names)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var wg sync.WaitGroup
	var replaced, halted atomic.Int64
	for i, n := range cfg.Names {
		f, err := newFriend(cfg, *stateDir, n, i)
		if err != nil {
			log.Fatalf("%s: %v", n, err)
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			// A replaced friend stops alone: with two instances, each keeps
			// the friends it still holds, and only one that holds none exits.
			switch err := f.run(ctx); {
			case errors.Is(err, errReplaced):
				replaced.Add(1)
			case errors.Is(err, errHalted):
				halted.Add(1)
			}
		}()
	}
	wg.Wait()
	if halted.Load() > 0 {
		// Exit 2: health says NOT OK. The LaunchAgent starts it again every
		// 30 s, and a halted start makes no request at all.
		log.Print("stopped: halted after a database restore; run new-device with the launch script that runs this bot")
		os.Exit(2)
	}
	if replaced.Load() == int64(len(cfg.Names)) {
		// Exit 0, the only clean exit: the LaunchAgent restarts every other
		// one (launchagent.sh), so two instances never take turns.
		log.Print("stopped: another instance of this bot opened the event stream with the same state; " +
			"stop the other one, then restart this one with the launch script that runs it")
		os.Exit(0)
	}
	// A signal: exit 1, so the LaunchAgent starts the bot again unless it
	// was unloaded (launchctl bootout, launchagent.sh install or uninstall).
	log.Print("stopped by a signal")
	os.Exit(1)
}

// setup runs every registered mode's Setup (at most one may be on), then
// keeps the test friends off the production server unless a mode allowed it.
func setup(cfg *Config, stateDir string, explicit map[string]bool) (*Setup, error) {
	s := &Setup{Config: cfg, StateDir: stateDir, Explicit: explicit}
	on := 0
	for _, m := range modes {
		ok, err := m.Setup(s)
		if err != nil {
			return nil, err
		}
		if ok {
			on++
		}
	}
	if on > 1 {
		return nil, errors.New("plain-friends: more than one mode is on")
	}
	if !s.Production && strings.Contains(cfg.Server, "api.plainbrowser.com") {
		return nil, errors.New("plain-friends runs against the dev server only")
	}
	return s, nil
}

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
		err = f.serve(ctx)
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
