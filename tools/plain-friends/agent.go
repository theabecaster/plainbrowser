package main

// plain-dev: the agents' text line to the owner (docs/decisions.md,
// "plain-dev: agents write to the owner"). The agents on the owner's Mac
// write to him from the account @plain.dev, and read his replies. Built
// as its own binary, `go build -tags plaindev -o plain-dev .` (agent_main.go),
// macOS only: its keys, session and state live in one login-Keychain item
// that only this exact binary may read (agent_keychain_darwin.go).
//
//	plain-dev send --from <task> [--countdown <min>] "<text>"   (or the text on stdin)
//	plain-dev inbox --for <task> [--since <id>] [--wait <s>] [--json]
//	plain-dev status [--for <task>] [--json]
//	plain-dev provision | enroll | rotate-secret [confirm] | rotate-device | adopt | repin | forget [--keep-account]
//
// Every command takes --env prod|dev (default prod). The scope lock is
// enforced here, not by flags: one recipient (the owner's account, fixed
// in the Keychain item at provisioning), text only, 1,000 characters,
// a credential filter, rate limits, and every message starts with the
// sender's name, "[<project>/<task>] " (agent_names.go): the project is the
// git repository the command runs in, the task the session's label. The
// name is a label, not an identity: any agent on the Mac can use any task.
//
// Exit codes: 0 ok, 1 usage, 2 refused by the scope lock, 3 rate limited,
// 4 remote session or root, 5 not provisioned, Keychain or sign-in
// refused, 6 network or server, 7 --wait ended with nothing new, 8 the
// owner has not accepted yet.

import (
	"bufio"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Exit codes.
const (
	exitOK       = 0
	exitUsage    = 1
	exitScope    = 2
	exitRate     = 3
	exitRemote   = 4
	exitKeychain = 5
	exitNetwork  = 6
	exitNoNews   = 7
	exitPending  = 8
)

// The scope lock's numbers.
const (
	agentMaxText      = 1000 // characters, after cleaning, prefix not counted
	agentPerHour      = 4    // one agent's messages an hour
	agentBurst        = 2    // one agent's messages in agentBurstWindow
	agentBurstWindow  = 10 * time.Minute
	agentAllPerHour   = 12 // every agent's messages an hour
	agentAllPerDay    = 40 // every agent's messages a day
	agentMaxWait      = 3600
	agentKeepSent     = 2000          // sent records kept for reply routing
	agentDisplayName  = "Night Shift" // the owner's name for the line (2026-12-17)
	agentItemVersion  = 1
	agentDefaultPollS = 20
)

// agentServers are the two servers; nothing else is ever reached.
var agentServers = map[string]string{
	"prod": "https://api.plainbrowser.com",
	"dev":  "https://api.dev.plainbrowser.com",
}

// agentSys is everything the CLI touches outside itself, so tests run it
// against a fake Keychain, a temporary folder and a test server.
type agentSys struct {
	Stdin          io.Reader
	Stdout, Stderr io.Writer
	Getenv         func(string) string
	// Store opens the Keychain item of an environment.
	Store func(env string) secretStore
	// Dir is ~/Library/Application Support/plain-dev.
	Dir string
	// Guard refuses a remote session or root (agent_guard.go).
	Guard func() error
	// Getwd is the current folder, whose git repository is the project.
	Getwd   func() (string, error)
	Servers map[string]string
	HTTP    *http.Client
	Poll    time.Duration
	Now     func() time.Time
}

// agentItem is the whole Keychain item: config, secret, protocol state,
// and the sent records the limits and reply routing read.
type agentItem struct {
	V          int             `json:"v"`
	Env        string          `json:"env"`
	Account    proto.ID        `json:"account"`
	Owner      proto.ID        `json:"owner"`
	Secret     []byte          `json:"secret"`
	NextSecret []byte          `json:"next_secret,omitempty"`
	Requested  bool            `json:"requested"`
	Sent       []agentSent     `json:"sent"`
	State      json.RawMessage `json:"state"`
}

type agentSent struct {
	Agent     string   `json:"agent"`
	Client    proto.ID `json:"client"`
	At        int64    `json:"at"`
	Log       int64    `json:"log"`
	Countdown bool     `json:"countdown,omitempty"` // a countdown: only these take answers
}

// agentRecord is one line of log.jsonl.
type agentRecord struct {
	ID     int64    `json:"id"`
	At     int64    `json:"at"`
	Dir    string   `json:"dir"`            // out or in
	Agent  string   `json:"agent"`          // out: the sender; in: the agent the reply answers, "" for all
	Client proto.ID `json:"client"`         // the message's client id
	Text   string   `json:"text"`           // out: as sent, with the prefix
	Note   string   `json:"note,omitempty"` // in: what the CLI did not show (an attachment)
}

type agentErr struct {
	code int
	msg  string
}

func (e *agentErr) Error() string { return e.msg }

func fail(code int, format string, a ...any) error {
	return &agentErr{code, fmt.Sprintf(format, a...)}
}

// agentMain runs one command and returns its exit code.
func agentMain(args []string, sys *agentSys) int {
	err := agentRun(args, sys)
	if err == nil {
		return exitOK
	}
	var ae *agentErr
	if errors.As(err, &ae) {
		fmt.Fprintln(sys.Stderr, "plain-dev:", ae.msg)
		return ae.code
	}
	fmt.Fprintln(sys.Stderr, "plain-dev:", err)
	return exitNetwork
}

func agentRun(args []string, sys *agentSys) error {
	if err := sys.Guard(); err != nil {
		return fail(exitRemote, "%v", err)
	}
	if len(args) == 0 {
		return fail(exitUsage, "usage: plain-dev send|inbox|status|provision|enroll|rotate-secret|rotate-device|adopt|repin|forget [flags]")
	}
	cmd := args[0]
	if !cmdName.MatchString(cmd) {
		return fail(exitUsage, "unknown command")
	}
	fs := flag.NewFlagSet("plain-dev "+cmd, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	env := fs.String("env", "prod", "prod or dev")
	from := fs.String("from", "", "the sending agent's name")
	forName := fs.String("for", "", "the reading agent's name")
	since := fs.Int64("since", -1, "show messages after this log id")
	wait := fs.Int("wait", 0, "seconds to wait for a message")
	asJSON := fs.Bool("json", false, "JSON lines")
	verbose := fs.Bool("verbose", false, "protocol log on stderr (never message text)")
	keepAccount := fs.Bool("keep-account", false, "forget: delete only the Keychain item")
	countdown := fs.String("countdown", "", "send: a countdown of this many minutes (5, 10, 20, 30 or 60)")
	if err := fs.Parse(args[1:]); err != nil {
		// The parser's message may quote an argument, which may be text.
		return fail(exitUsage, "bad flags for %s: --env, --from, --for, --since, --wait, --json, --verbose, --keep-account, --countdown", cmd)
	}
	minutes := 0
	countdownSet := false
	fs.Visit(func(f *flag.Flag) { countdownSet = countdownSet || f.Name == "countdown" })
	if countdownSet {
		if cmd != "send" {
			return fail(exitUsage, "--countdown is for send only")
		}
		var err error
		if minutes, err = countdownMinutes(*countdown); err != nil {
			return err
		}
	}
	if _, ok := sys.Servers[*env]; !ok {
		return fail(exitUsage, "--env is prod or dev")
	}
	r := &agentRunner{sys: sys, env: *env, verbose: *verbose}
	switch cmd {
	case "send":
		return r.send(*from, fs.Args(), minutes)
	case "inbox":
		return r.inbox(*forName, *since, *wait, *asJSON)
	case "status":
		return r.status(*forName, *asJSON)
	case "provision":
		return r.provision()
	case "enroll":
		return r.enroll()
	case "rotate-secret":
		return r.rotateSecret(fs.Args())
	case "rotate-device":
		return r.rotateDevice()
	case "adopt":
		return r.adopt()
	case "forget":
		return r.forget(*keepAccount)
	case "repin":
		return r.repin()
	}
	return fail(exitUsage, "unknown command %s", cmd)
}

type agentRunner struct {
	sys     *agentSys
	env     string
	verbose bool
	item    *agentItem
	store   secretStore
	f       *Friend
	lock    *os.File
}

// --- names and text --------------------------------------------------------

// cmdName is a command's shape; sender names are agent_names.go's.
var cmdName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,39}$`)

// cleanText applies the protocol's text rules (§9: NFC, no control
// characters but newlines, no bidi controls) and trims.
func cleanText(s string) string {
	return strings.TrimSpace(proto.Clean(norm.NFC.String(s)))
}

var secretPatterns = []*regexp.Regexp{
	regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*-----`),
	regexp.MustCompile(`\b(sk|rk|pk)-[A-Za-z0-9_-]{16,}`),
	regexp.MustCompile(`\bAKIA[0-9A-Z]{16}\b`),
	regexp.MustCompile(`\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}`),
	regexp.MustCompile(`\bgithub_pat_[A-Za-z0-9_]{20,}`),
	regexp.MustCompile(`\bxox[abprs]-[A-Za-z0-9-]{10,}`),
	regexp.MustCompile(`\bAIza[0-9A-Za-z_-]{30,}`),
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.`),
	regexp.MustCompile(`(?i)(password|passwd|secret|token|api[_-]?key)\s*[:=]\s*\S{6,}`),
	regexp.MustCompile(`\b[0-9a-fA-F]{48,}\b`),
}

var tokenRun = regexp.MustCompile(`[A-Za-z0-9+_=-]{32,}`)

// looksSecret reports a credential-shaped run: known key formats, a
// "secret=…"-style assignment, long hex (a git commit's 40 digits pass),
// or a run of 32 or more base64 characters with both cases and a digit or
// - _ + (a CamelCase name or a lowercase lane name passes).
func looksSecret(s string) bool {
	for _, p := range secretPatterns {
		if p.MatchString(s) {
			return true
		}
	}
	for _, run := range tokenRun.FindAllString(s, -1) {
		var up, low, other bool
		for _, c := range run {
			up = up || unicode.IsUpper(c)
			low = low || unicode.IsLower(c)
			other = other || unicode.IsDigit(c) || c == '-' || c == '_' || c == '+'
		}
		if up && low && other {
			return true
		}
	}
	return false
}

func checkText(text string) (string, error) {
	t := cleanText(text)
	if t == "" {
		return "", fail(exitUsage, "no text")
	}
	if n := len([]rune(t)); n > agentMaxText {
		return "", fail(exitScope, "the text is %d characters; the limit is %d (never cut: shorten it)", n, agentMaxText)
	}
	if looksSecret(t) {
		return "", fail(exitScope, "the text looks like it holds a credential or key: refused")
	}
	return t, nil
}

// agentBody is the message as the owner reads it: "[<project>/<task>] "
// and the text. The cap holds for the whole message, prefix included.
func agentBody(agent, text string) (string, error) {
	body := "[" + agent + "] " + text
	if n := len([]rune(body)); n > agentMaxText {
		return "", fail(exitScope, "the message with its [%s] prefix is %d characters; the limit is %d (never cut: shorten it)", agent, n, agentMaxText)
	}
	return body, nil
}

// agentCountdownMinutes are the app's choices (FixedChoices
// messagesCountdownPresets: 300, 600, 1200, 1800, 3600 seconds), as typed.
var agentCountdownMinutes = map[string]int{"5": 5, "10": 10, "20": 20, "30": 30, "60": 60}

// countdownMinutes reads --countdown: exactly one of the app's choices, in
// decimal ("0", "05" or "0x14" are refused).
func countdownMinutes(v string) (int, error) {
	if m, ok := agentCountdownMinutes[v]; ok {
		return m, nil
	}
	return 0, fail(exitUsage, "--countdown is 5, 10, 20, 30 or 60 minutes, the app's choices")
}

// agentCountdown is a countdown's body (text with its time line) and the
// bundle's countdown member, as smoke.go's countdown builds them.
func agentCountdown(text string, line, minutes int, conv, sender, client proto.ID) ([]byte, map[string]any) {
	body := mustJSON(map[string]any{"t": "text", "text": text, "countdown": map[string]any{"duration_s": minutes * 60, "line": line}})
	return body, map[string]any{"key": countdownKey(conv, sender, client), "duration_s": minutes * 60}
}

// checkCountdown holds send's minutes to the choices (0: no countdown).
func checkCountdown(minutes int) error {
	for _, m := range agentCountdownMinutes {
		if m == minutes {
			return nil
		}
	}
	if minutes == 0 {
		return nil
	}
	return fail(exitUsage, "--countdown is 5, 10, 20, 30 or 60 minutes, the app's choices")
}

// --- limits -----------------------------------------------------------------

// rateCheck refuses a send past the limits; the answer names the wait.
func rateCheck(sent []agentSent, agent string, now time.Time) error {
	var mineHour, mineBurst, allHour, allDay int
	var oldestMine, oldestBurst, oldestAll, oldestDay int64 = 1<<62 - 1, 1<<62 - 1, 1<<62 - 1, 1<<62 - 1
	n := now.UnixMilli()
	for _, s := range sent {
		age := time.Duration(n-s.At) * time.Millisecond
		if age < 24*time.Hour {
			allDay++
			oldestDay = min(oldestDay, s.At)
		}
		if age < time.Hour {
			allHour++
			oldestAll = min(oldestAll, s.At)
			if canonAgent(s.Agent) == agent {
				mineHour++
				oldestMine = min(oldestMine, s.At)
			}
		}
		if age < agentBurstWindow && canonAgent(s.Agent) == agent {
			mineBurst++
			oldestBurst = min(oldestBurst, s.At)
		}
	}
	retry := func(oldest int64, window time.Duration) int64 {
		return max(1, (oldest+window.Milliseconds()-n+999)/1000)
	}
	switch {
	case mineBurst >= agentBurst:
		return fail(exitRate, "rate limited: %d messages from %s in 10 minutes; retry_after_s=%d", agentBurst, agent, retry(oldestBurst, agentBurstWindow))
	case mineHour >= agentPerHour:
		return fail(exitRate, "rate limited: %d messages from %s in an hour; retry_after_s=%d", agentPerHour, agent, retry(oldestMine, time.Hour))
	case allHour >= agentAllPerHour:
		return fail(exitRate, "rate limited: %d messages from all agents in an hour; retry_after_s=%d", agentAllPerHour, retry(oldestAll, time.Hour))
	case allDay >= agentAllPerDay:
		return fail(exitRate, "rate limited: %d messages from all agents in a day; retry_after_s=%d", agentAllPerDay, retry(oldestDay, 24*time.Hour))
	}
	return nil
}

// --- the item, the lock and the friend -------------------------------------

func (r *agentRunner) openDir() error {
	if err := os.MkdirAll(r.sys.Dir, 0o700); err != nil {
		return fail(exitKeychain, "the state folder: %v", err)
	}
	if err := os.Chmod(r.sys.Dir, 0o700); err != nil {
		return fail(exitKeychain, "the state folder: %v", err)
	}
	return nil
}

// lockState takes the one lock every command holds while it reads or
// writes the item, the queue or the log.
func (r *agentRunner) lockState() error {
	if err := r.openDir(); err != nil {
		return err
	}
	f, err := os.OpenFile(filepath.Join(r.sys.Dir, "lock."+r.env), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return fail(exitKeychain, "the lock: %v", err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		f.Close()
		return fail(exitKeychain, "the lock: %v", err)
	}
	r.lock = f
	return nil
}

func (r *agentRunner) unlock() {
	if r.lock != nil {
		syscall.Flock(int(r.lock.Fd()), syscall.LOCK_UN)
		r.lock.Close()
		r.lock = nil
	}
	r.f, r.item = nil, nil
}

// load reads and checks the item.
func (r *agentRunner) load() error {
	r.store = r.sys.Store(r.env)
	b, err := r.store.Load()
	if errors.Is(err, errNoItem) {
		return fail(exitKeychain, "not provisioned for %s: the lead runs `plain-dev provision --env %s`", r.env, r.env)
	}
	if err != nil {
		return fail(exitKeychain, "the Keychain item: %v", err)
	}
	var it agentItem
	if err := json.Unmarshal(b, &it); err != nil || it.V != agentItemVersion || it.Env != r.env ||
		it.Account.IsZero() || it.Owner.IsZero() || it.Account == it.Owner || len(it.Secret) != 32 {
		return fail(exitKeychain, "the Keychain item is not a plain-dev item for %s", r.env)
	}
	r.item = &it
	return nil
}

func (r *agentRunner) saveItem() error {
	b, err := json.Marshal(r.item)
	if err != nil {
		return err
	}
	if err := r.store.Save(b); err != nil {
		return fail(exitKeychain, "the Keychain item: %v", err)
	}
	return nil
}

// friend builds the protocol client over the item's state; every save of
// the state writes the whole item.
func (r *agentRunner) friend() (*Friend, error) {
	st := &State{Name: "plain.dev"}
	if len(r.item.State) > 0 {
		if err := json.Unmarshal(r.item.State, st); err != nil {
			return nil, fail(exitKeychain, "the Keychain item's state: %v", err)
		}
	}
	if err := st.loaded(); err != nil {
		return nil, fail(exitKeychain, "the Keychain item's state: %v", err)
	}
	if st.AccountID.IsZero() {
		st.AccountID = r.item.Account
	}
	if st.AccountID != r.item.Account {
		return nil, fail(exitKeychain, "the Keychain item's state is another account's")
	}
	st.sink = func(b []byte) error {
		r.item.State = b
		return r.saveItem()
	}
	server := r.sys.Servers[r.env]
	lw := io.Discard
	if r.verbose {
		lw = r.sys.Stderr
	}
	f := &Friend{cfg: &Config{Server: server}, st: st, handles: map[string]proto.ID{}, friends: map[proto.ID]bool{},
		c:   &api.Client{Base: server, Token: st.Session, HTTP: r.sys.HTTP},
		log: log.New(lw, "[plain-dev] ", log.LstdFlags), tm: defaultTiming, display: agentDisplayName}
	f.signInFn = r.signIn
	f.onRequest = func(ctx context.Context, conv proto.ID) error {
		if conv != r.dm() {
			return nil // a stranger's request: never accepted, never shown
		}
		// The owner opened the DM himself. A failed accept keeps the row,
		// so the next command tries again.
		if err := f.c.Accept(ctx, conv); err != nil {
			return errRowLater{err}
		}
		f.conv(conv).Accepted = true
		return nil
	}
	f.observe = r.observe
	// A new account key or a forked list is never taken by itself. The
	// owner's: the row stays unacknowledged and every command stops until
	// the lead has checked with him and runs `plain-dev repin`. Anyone
	// else's: refused, and their rows are skipped.
	f.keyChange = func(account proto.ID, err error) error {
		if account != r.item.Owner {
			return err // refused: that contact's rows are skipped, nothing waits on them
		}
		return errRowLater{fail(exitKeychain, "the owner's identity key or device list changed (%v): stopped; the lead checks with the owner, then runs `plain-dev repin`", err)}
	}
	r.f = f
	return f, nil
}

func (r *agentRunner) dm() proto.ID { return proto.DMConversationID(r.item.Account, r.item.Owner) }

// signIn is POST /v1/auth/agent with the device the state holds, so the
// server binds the session to it; a device it never took (a fresh state,
// or a publish whose answer was lost and never reached the server) gets
// an unbound session, to publish or enroll. Whether the session is bound
// is read back from the server (GET /v1/queue: 403 device_required when
// it is not), so a lost answer never makes a second device. A rotation in
// progress tries the next secret after the current one.
func (r *agentRunner) signIn(ctx context.Context) (*api.SignedIn, bool, error) {
	device := r.f.st.DeviceID
	if device.IsZero() || len(r.f.st.DeviceKeySeed) != 32 {
		device = proto.NewV4()
	}
	out, err := r.signInRaw(ctx, device, r.item.Secret)
	if err != nil && api.Code(err) == "agent_sign_in_refused" && len(r.item.NextSecret) == 32 {
		if out, err = r.signInRaw(ctx, device, r.item.NextSecret); err == nil {
			r.item.Secret, r.item.NextSecret = r.item.NextSecret, nil
		}
	}
	if err != nil {
		return nil, false, signInErr(err)
	}
	if out.Account.ID != r.item.Account {
		return nil, false, fail(exitKeychain, "the sign-in reached another account")
	}
	bound, err := r.probeBound(ctx, out.SessionToken)
	return out, bound, err
}

func (r *agentRunner) signInRaw(ctx context.Context, device proto.ID, secret []byte) (*api.SignedIn, error) {
	return r.f.c.AgentSignIn(ctx, r.item.Account, device, base64.RawURLEncoding.EncodeToString(secret))
}

// signInWith is one sign-in, its refusal as an exit code.
func (r *agentRunner) signInWith(ctx context.Context, device proto.ID, secret []byte) (*api.SignedIn, error) {
	out, err := r.signInRaw(ctx, device, secret)
	if err != nil {
		return nil, signInErr(err)
	}
	if out.Account.ID != r.item.Account {
		return nil, fail(exitKeychain, "the sign-in reached another account")
	}
	return out, nil
}

func signInErr(err error) error {
	if api.Code(err) == "agent_sign_in_refused" || api.Code(err) == "not_found" {
		return fail(exitKeychain, "the server refused the sign-in (revoked, rotated, a device it removed, or not set up): %s", api.Code(err))
	}
	return err
}

// probeBound asks the server whether a session is bound to a device.
func (r *agentRunner) probeBound(ctx context.Context, token string) (bool, error) {
	c := &api.Client{Base: r.f.c.Base, Token: token, HTTP: r.f.c.HTTP}
	_, err := c.Queue(ctx, r.f.st.LastQ)
	switch {
	case err == nil:
		return true, nil
	case api.Code(err) == "device_required":
		return false, nil
	}
	return false, err
}

// ready signs in when needed, publishes or tops up keys, and reads the
// queue to its head (the owner's messages go to the log on the way).
func (r *agentRunner) ready(ctx context.Context) error {
	err := r.readyOnce(ctx)
	if err != nil && api.Code(err) == "session_invalid" {
		// The session ended (90 days, a rotation, a revoke undone): sign
		// in again as the same device, once.
		r.f.st.Session = ""
		err = r.readyOnce(ctx)
	}
	if err != nil {
		return r.netErr(err)
	}
	return r.f.st.save()
}

func (r *agentRunner) readyOnce(ctx context.Context) error {
	f := r.f
	if f.st.Session != "" && !f.st.Bound && !f.st.DeviceID.IsZero() {
		// A publish or enrollment whose answer was lost may have bound
		// this session already: ask, so no second device is made.
		bound, err := r.probeBound(ctx, f.st.Session)
		if err != nil {
			return err
		}
		if bound {
			f.st.Bound = true
			f.c.Token = f.st.Session
		}
	}
	if err := f.ready(ctx); err != nil {
		return err
	}
	for i := 0; i < 20; i++ {
		page, err := f.page(ctx)
		if err != nil {
			return err
		}
		if len(page.Rows) == 0 {
			return nil
		}
	}
	return nil
}

func (r *agentRunner) netErr(err error) error {
	var ae *agentErr
	if errors.As(err, &ae) {
		return err
	}
	return fail(exitNetwork, "server: %v", err)
}

// --- the log ----------------------------------------------------------------

func (r *agentRunner) logPath() string { return filepath.Join(r.sys.Dir, "log."+r.env+".jsonl") }

func (r *agentRunner) readLog() ([]agentRecord, error) {
	b, err := os.ReadFile(r.logPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []agentRecord
	sc := bufio.NewScanner(strings.NewReader(string(b)))
	sc.Buffer(make([]byte, 0, 64*1024), 1<<20)
	for sc.Scan() {
		var rec agentRecord
		if json.Unmarshal(sc.Bytes(), &rec) == nil {
			out = append(out, rec)
		}
	}
	return out, nil
}

// appendLog adds a record (a client id already logged is not added
// again: a row that comes twice after a crash) and returns its id.
func (r *agentRunner) appendLog(rec agentRecord) (int64, error) {
	recs, err := r.readLog()
	if err != nil {
		return 0, err
	}
	var last int64
	for _, x := range recs {
		if x.Client == rec.Client && x.Dir == rec.Dir {
			return x.ID, nil
		}
		last = max(last, x.ID)
	}
	rec.ID = last + 1
	b, err := json.Marshal(rec)
	if err != nil {
		return 0, err
	}
	lf, err := os.OpenFile(r.logPath(), os.O_CREATE|os.O_APPEND|os.O_RDWR, 0o600)
	if err != nil {
		return 0, err
	}
	defer lf.Close()
	if err := lf.Chmod(0o600); err != nil {
		return 0, err
	}
	// A crash mid-write leaves a torn last line: end it first, so this
	// record stands on a line of its own (the torn one is never read).
	if st, err := lf.Stat(); err == nil && st.Size() > 0 {
		last := make([]byte, 1)
		if _, err := lf.ReadAt(last, st.Size()-1); err == nil && last[0] != '\n' {
			b = append([]byte{'\n'}, b...)
		}
	}
	if _, err := lf.Write(append(b, '\n')); err != nil {
		return 0, err
	}
	return rec.ID, lf.Sync()
}

// observe keeps the owner's messages in his DM with @plain.dev; anything
// else (other people, other conversations, controls) is dropped unseen.
func (r *agentRunner) observe(in *Incoming) {
	h := in.Header
	if h.SenderAccount != r.item.Owner || h.ConversationID != r.dm() || h.Class != proto.ClassMessage {
		return
	}
	b := in.Body
	rec := agentRecord{At: int64(h.SenderTS), Dir: "in", Client: h.ClientID}
	if b.Text != nil {
		rec.Text = cleanText(*b.Text)
	}
	reply := h.Reply // a countdown answer routes as a reply to its countdown
	switch b.T {
	case "text":
	case "card":
		rec.Text = strings.TrimSpace(rec.Text + " " + b.URL)
	case "media", "file":
		rec.Note = "an attachment the CLI does not show"
	case "reaction":
		// Only a countdown answer to one of @plain.dev's messages is kept;
		// a plain reaction is dropped, as before.
		if b.Target == nil || b.TAuthor == nil || *b.TAuthor != r.item.Account {
			return
		}
		a := countdownAnswer(in.Raw)
		if a == "" {
			return
		}
		for _, s := range r.item.Sent {
			if s.Client == *b.Target && !s.Countdown {
				return // an answer to a message that was no countdown
			}
		}
		rec.Text = "countdown answer: " + agentAnswerWords[a]
		reply = &proto.Reply{ClientID: *b.Target, SenderAccount: r.item.Account}
	default:
		return
	}
	if reply != nil && reply.SenderAccount == r.item.Account {
		found := false
		for _, s := range r.item.Sent {
			if s.Client == reply.ClientID {
				rec.Agent, found = canonAgent(s.Agent), true
			}
		}
		if !found {
			// A reply to a message this Mac no longer remembers: the lead
			// sorts it out, no lane sees it as its own.
			rec.Agent = leadAgent
			rec.Note = strings.TrimSpace(rec.Note + " a reply to an older message this Mac no longer remembers")
		}
	}
	if _, err := r.appendLog(rec); err != nil {
		// Never acknowledge what the log does not hold.
		saveFailed(r.f, fmt.Errorf("log: %w", err))
	}
}

// agentAnswerWords are the app's answer chips (docs/messages-protocol.md,
// "Countdowns").
var agentAnswerWords = map[string]string{"in": "In 👍", "late": "Late ⏳", "out": "Can't 👎"}

// --- commands ---------------------------------------------------------------

func (r *agentRunner) ctx() (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), 90*time.Second)
}

// openDM makes sure the state holds the DM's chain: the server's commits
// when it exists, else our signed create.
func (r *agentRunner) openDM(ctx context.Context) error {
	f := r.f
	dm := r.dm()
	if f.conv(dm).Head() != nil {
		return nil
	}
	for _, a := range []proto.ID{r.item.Account, r.item.Owner} {
		d, err := f.c.Devices(ctx, a)
		if err != nil {
			return r.netErr(err)
		}
		if a == r.item.Owner && (d.Deleted || d.List == nil) {
			return fail(exitNetwork, "the owner's account has no keys on this server")
		}
		if _, err := f.recipientsWith(ctx, a, d); err != nil {
			return r.netErr(err)
		}
	}
	list, err := f.c.Commits(ctx, dm, 0, 0)
	if err == nil && len(list) > 0 {
		for _, e := range list {
			if err := f.applyCommit(ctx, dm, e.Commit, e.Sig, e.Seq); err != nil {
				return r.netErr(err)
			}
		}
		return f.st.save()
	}
	if err != nil && api.Code(err) != "not_found" && api.Code(err) != "not_member" {
		return r.netErr(err)
	}
	if _, err := f.createDM(ctx, r.item.Owner); err != nil {
		return r.netErr(err)
	}
	return f.st.save()
}

// ownerState is the owner's state in the DM: "accepted", "request", or
// "" before the DM exists.
func (r *agentRunner) ownerState(ctx context.Context) (string, error) {
	members, err := r.f.c.Conversation(ctx, r.dm())
	if err != nil {
		if api.Code(err) == "not_found" || api.Code(err) == "not_member" {
			return "", nil
		}
		return "", r.netErr(err)
	}
	for _, m := range members {
		if m.AccountID == r.item.Owner {
			return m.State, nil
		}
	}
	return "", nil
}

func (r *agentRunner) send(given string, args []string, minutes int) error {
	agent, err := r.agentName(given)
	if err != nil {
		return err
	}
	if err := checkCountdown(minutes); err != nil {
		return err
	}
	var text string
	switch {
	case len(args) == 1 && args[0] != "-":
		text = args[0]
	case len(args) == 0 || (len(args) == 1 && args[0] == "-"):
		b, err := io.ReadAll(io.LimitReader(r.sys.Stdin, 64*1024+1))
		if err != nil {
			return fail(exitUsage, "stdin: cannot read it")
		}
		if len(b) > 64*1024 {
			return fail(exitScope, "the text on stdin is over 64 KiB; the limit is %d characters (never cut: shorten it)", agentMaxText)
		}
		text = string(b)
	default:
		return fail(exitUsage, "one text: quote it, or pass it on stdin")
	}
	t, err := checkText(text)
	if err != nil {
		return err
	}
	body, err := agentBody(agent, t)
	if err != nil {
		return err
	}
	// The whole message passes the credential filter: a name may not carry
	// what the text may not.
	if looksSecret(body) {
		return fail(exitScope, "the message with its name looks like it holds a credential or key: refused")
	}
	// A countdown is the app's: the words, then "\n⏱ N min" for builds
	// before countdowns (smoke.go's countdownText), all inside the cap.
	line := 0
	if minutes > 0 {
		body, line = countdownText(body, minutes)
		if n := len([]rune(body)); n > agentMaxText {
			return fail(exitScope, "the countdown with its prefix and its time line is %d characters; the limit is %d (never cut: shorten it)", n, agentMaxText)
		}
	}
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	now := r.sys.Now()
	if err := rateCheck(r.item.Sent, agent, now); err != nil {
		return err
	}
	if _, err := r.friend(); err != nil {
		return err
	}
	ctx, cancel := r.ctx()
	defer cancel()
	if err := r.ready(ctx); err != nil {
		return err
	}
	if err := r.openDM(ctx); err != nil {
		return err
	}
	state, err := r.ownerState(ctx)
	if err != nil {
		return err
	}
	first := false
	if state != "accepted" && minutes > 0 {
		return fail(exitPending, "a countdown goes only once the owner has accepted @plain.dev (state %q): nothing sent", state)
	}
	if state != "accepted" {
		if r.item.Requested {
			return fail(exitPending, "the owner has not accepted @plain.dev's request yet (state %q): nothing sent", state)
		}
		first = true // this message is the request
	}
	// The send is counted, and the request marked, in the Keychain before
	// it leaves: a lost answer or a crash can never send uncounted. Only a
	// refusal that proves nothing was taken gives the count back.
	client := proto.NewV7(now)
	wasRequested := r.item.Requested
	if len(r.item.Sent) >= agentKeepSent {
		r.item.Sent = r.item.Sent[len(r.item.Sent)-agentKeepSent+1:]
	}
	r.item.Sent = append(r.item.Sent, agentSent{Agent: agent, Client: client, At: now.UnixMilli(), Countdown: minutes > 0})
	r.item.Requested = true
	if err := r.f.st.save(); err != nil {
		return err
	}
	r.f.profile(ctx, r.dm())
	// Whether the message's POST left at all: before it (sealing, device
	// lookups, a key change) nothing can have reached the server.
	posted := false
	hc := http.Client{}
	if r.f.c.HTTP != nil {
		hc = *r.f.c.HTTP
	}
	base := hc.Transport
	if base == nil {
		base = http.DefaultTransport
	}
	hc.Transport = agentRoundTrip(func(q *http.Request) (*http.Response, error) {
		if q.Method == "POST" && strings.HasSuffix(q.URL.Path, "/v1/bundles") {
			posted = true
		}
		return base.RoundTrip(q)
	})
	plain := r.f.c.HTTP
	r.f.c.HTTP = &hc
	msg := Send{Conv: r.dm(), Body: mustJSON(map[string]any{"t": "text", "text": body}),
		Class: proto.ClassMessage, Notify: func(proto.ID) uint8 { return proto.NotifyNormal }}
	var res api.SendResult
	if minutes > 0 {
		// Built as the phone smoke builds one (smoke.go, countdown): the
		// body's countdown member, and the bundle's, keyed on this client id.
		msg.Body, msg.Countdown = agentCountdown(body, line, minutes, r.dm(), r.item.Account, client)
		msg.Result = &res
	}
	_, _, err = r.f.sendAs(ctx, msg, client)
	r.f.c.HTTP = plain
	if err != nil {
		if !posted || notSent(err) {
			r.item.Sent = r.item.Sent[:len(r.item.Sent)-1]
			r.item.Requested = wasRequested
		}
		if serr := r.f.st.save(); serr != nil {
			return serr
		}
		return r.netErr(err)
	}
	id, lerr := r.appendLog(agentRecord{At: now.UnixMilli(), Dir: "out", Agent: agent, Client: client, Text: body})
	r.item.Sent[len(r.item.Sent)-1].Log = id
	if len(r.item.Sent) > agentKeepSent {
		r.item.Sent = r.item.Sent[len(r.item.Sent)-agentKeepSent:]
	}
	if err := r.f.st.save(); err != nil {
		return err
	}
	if lerr != nil {
		return fail(exitKeychain, "sent, but the local log failed: %v", lerr)
	}
	if first {
		fmt.Fprintf(r.sys.Stdout, "sent %d (a request: the owner accepts it once in Plain)\n", id)
	} else if minutes > 0 {
		// "skipped": the server made no Live Activity for it (another
		// countdown runs in the chat); the message itself went.
		fmt.Fprintf(r.sys.Stdout, "sent %d (countdown %d min: %s)\n", id, minutes, cmp.Or(res.Countdown, "no answer"))
	} else {
		fmt.Fprintf(r.sys.Stdout, "sent %d\n", id)
	}
	return nil
}

// notSent reports a failure of a POST that left which proves the server
// took nothing: a refusal (4xx, not id_reused). A transport failure, a 5xx
// or an answer that does not parse may have been taken, so it stays
// counted. (A failure before any POST left is never sent: send checks.)
func notSent(err error) bool {
	var ae *api.Error
	return errors.As(err, &ae) && ae.Status >= 400 && ae.Status < 500 && ae.Code != "id_reused"
}

type agentRoundTrip func(*http.Request) (*http.Response, error)

func (f agentRoundTrip) RoundTrip(q *http.Request) (*http.Response, error) { return f(q) }

// inbox reads the queue and prints the owner's messages for agent after
// since: replies to its own messages and messages that reply to nobody.
// Without --since it starts after what the agent was last shown, else
// after its first sent message (defaultSince).
func (r *agentRunner) inbox(given string, since int64, wait int, asJSON bool) error {
	agent, err := r.agentName(given)
	if err != nil {
		return err
	}
	if wait < 0 || wait > agentMaxWait {
		return fail(exitUsage, "--wait is 0 to %d seconds", agentMaxWait)
	}
	deadline := r.sys.Now().Add(time.Duration(wait) * time.Second)
	for {
		recs, err := r.fetch()
		if err != nil {
			return err
		}
		if since < 0 {
			since = defaultSince(recs, agent, r.cursor(agent))
		}
		got := inboxMatches(recs, agent, since)
		if len(got) > 0 {
			for _, x := range got {
				if asJSON {
					b, _ := json.Marshal(map[string]any{"id": x.ID, "at": x.At, "for": canonAgent(x.Agent), "text": x.Text, "note": x.Note})
					fmt.Fprintln(r.sys.Stdout, string(b))
					continue
				}
				when := time.UnixMilli(x.At).Local().Format("2006-01-02 15:04")
				line := fmt.Sprintf("%d  %s  owner: %s", x.ID, when, x.Text)
				if x.Note != "" {
					line += " (" + x.Note + ")"
				}
				fmt.Fprintln(r.sys.Stdout, line)
			}
			return r.setCursor(agent, got[len(got)-1].ID)
		}
		if !r.sys.Now().Before(deadline) {
			return fail(exitNoNews, "nothing new")
		}
		time.Sleep(min(r.sys.Poll, time.Until(deadline)+time.Millisecond))
	}
}

// defaultSince is where an inbox without --since starts: after the last
// message the agent was shown, else after its first sent message (0:
// it sent none).
func defaultSince(recs []agentRecord, agent string, cursor int64) int64 {
	if cursor > 0 {
		return cursor
	}
	for _, x := range recs {
		if x.Dir == "out" && canonAgent(x.Agent) == agent {
			return x.ID
		}
	}
	return 0
}

func (r *agentRunner) cursorPath() string { return filepath.Join(r.sys.Dir, "cursors."+r.env+".json") }

// cursor is the last log id the agent was shown (0: none).
func (r *agentRunner) cursor(agent string) int64 {
	b, err := os.ReadFile(r.cursorPath())
	if err != nil {
		return 0
	}
	var m map[string]int64
	json.Unmarshal(b, &m)
	return cursorOf(m, agent)
}

// cursorOf is the agent's cursor; one stored before names had a project
// ("lead", a lane's name) counts as its "plainbrowser/" name.
func cursorOf(m map[string]int64, agent string) int64 {
	var c int64
	for k, v := range m {
		if canonAgent(k) == agent {
			c = max(c, v)
		}
	}
	return c
}

func (r *agentRunner) setCursor(agent string, id int64) error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	m := map[string]int64{}
	if b, err := os.ReadFile(r.cursorPath()); err == nil {
		json.Unmarshal(b, &m)
	}
	if id <= cursorOf(m, agent) {
		return nil
	}
	for k := range m {
		if canonAgent(k) == agent {
			delete(m, k)
		}
	}
	m[agent] = id
	b, _ := json.Marshal(m)
	tmp := r.cursorPath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return fail(exitKeychain, "the cursor: %v", err)
	}
	return os.Rename(tmp, r.cursorPath())
}

// inboxMatches are the owner's messages after since that answer the
// agent's messages or nobody's.
func inboxMatches(recs []agentRecord, agent string, since int64) []agentRecord {
	var got []agentRecord
	for _, x := range recs {
		if x.Dir == "in" && x.ID > since && (x.Agent == "" || canonAgent(x.Agent) == agent) {
			got = append(got, x)
		}
	}
	return got
}

// fetch reads the queue under the lock and returns the log.
func (r *agentRunner) fetch() ([]agentRecord, error) {
	if err := r.lockState(); err != nil {
		return nil, err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return nil, err
	}
	if _, err := r.friend(); err != nil {
		return nil, err
	}
	ctx, cancel := r.ctx()
	defer cancel()
	if err := r.ready(ctx); err != nil {
		return nil, err
	}
	recs, err := r.readLog()
	if err != nil {
		return nil, fail(exitKeychain, "the local log: %v", err)
	}
	return recs, nil
}

func (r *agentRunner) status(given string, asJSON bool) error {
	agent := ""
	if given != "" {
		var err error
		if agent, err = r.agentName(given); err != nil {
			return err
		}
	}
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	if _, err := r.friend(); err != nil {
		return err
	}
	ctx, cancel := r.ctx()
	defer cancel()
	out := map[string]any{"env": r.env, "provisioned": true, "enrolled": r.f.st.Bound}
	var stop error
	if err := r.ready(ctx); err != nil {
		out["server"] = err.Error()
		var ae *agentErr
		if errors.As(err, &ae) && ae.code == exitKeychain {
			stop = err // printed, then the exit code says it
		}
	} else {
		out["enrolled"] = r.f.st.Bound
		state, err := r.ownerState(ctx)
		if err != nil {
			out["server"] = err.Error()
		}
		if state == "" {
			state = "no conversation yet"
		}
		out["owner"] = state
		if pin := r.f.st.Pins[r.item.Owner]; pin != nil && len(r.f.st.AccountKeySeed) == 32 {
			own := r.f.st.accountKey().Public().(ed25519.PublicKey)
			out["safety_number"] = safetyNumber(r.item.Account, own, r.item.Owner, pin.AccountKey)
		}
	}
	now := r.sys.Now()
	out["sent_last_hour"], out["sent_last_day"] = countSent(r.item.Sent, "", now)
	if agent != "" {
		h, _ := countSent(r.item.Sent, agent, now)
		out["agent"], out["agent_sent_last_hour"] = agent, h
	}
	out["limits"] = fmt.Sprintf("%d an hour per agent (%d in 10 min), %d an hour and %d a day in all", agentPerHour, agentBurst, agentAllPerHour, agentAllPerDay)
	if asJSON {
		b, _ := json.Marshal(out)
		fmt.Fprintln(r.sys.Stdout, string(b))
		return stop
	}
	keys := make([]string, 0, len(out))
	for k := range out {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		fmt.Fprintf(r.sys.Stdout, "%-22s %v\n", k, out[k])
	}
	return stop
}

func countSent(sent []agentSent, agent string, now time.Time) (hour, day int) {
	for _, s := range sent {
		if agent != "" && canonAgent(s.Agent) != agent {
			continue
		}
		age := now.UnixMilli() - s.At
		if age < time.Hour.Milliseconds() {
			hour++
		}
		if age < (24 * time.Hour).Milliseconds() {
			day++
		}
	}
	return
}

// provision makes the item once: the account ids from stdin
// ("account=<id>" and "owner=<id>" lines), a new secret. It prints only
// the secret's hash, the value of PLAIN_AGENT_SECRET_HASH.
func (r *agentRunner) provision() error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	r.store = r.sys.Store(r.env)
	if _, err := r.store.Load(); err == nil {
		return fail(exitUsage, "already provisioned for %s: nothing changed (forget first to start over)", r.env)
	} else if !errors.Is(err, errNoItem) {
		return fail(exitKeychain, "the Keychain item: %v", err)
	}
	vals := map[string]string{}
	sc := bufio.NewScanner(io.LimitReader(r.sys.Stdin, 4096))
	for sc.Scan() {
		k, v, ok := strings.Cut(strings.TrimSpace(sc.Text()), "=")
		if ok {
			vals[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	account, err1 := proto.ParseID(strings.ToLower(vals["account"]))
	owner, err2 := proto.ParseID(strings.ToLower(vals["owner"]))
	if err1 != nil || err2 != nil || account.IsZero() || owner.IsZero() || account == owner {
		return fail(exitUsage, "stdin needs two lines: account=<@plain.dev's id> and owner=<the owner's id>")
	}
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		return err
	}
	st, _ := json.Marshal(&State{Name: "plain.dev", AccountID: account})
	r.item = &agentItem{V: agentItemVersion, Env: r.env, Account: account, Owner: owner, Secret: secret, State: st}
	b, err := json.Marshal(r.item)
	if err != nil {
		return err
	}
	if err := r.store.Create(b); err != nil {
		return fail(exitKeychain, "the Keychain item: %v", err)
	}
	fmt.Fprintf(r.sys.Stdout, "PLAIN_AGENT_SECRET_HASH=%s\n", agentSecretHash(secret))
	return nil
}

// agentSecretHash is the server's auth.AgentSecretHash, base64url.
func agentSecretHash(secret []byte) string {
	h := sha256.Sum256(append([]byte("plain.agent.secret\x00"), secret...))
	return base64.RawURLEncoding.EncodeToString(h[:])
}

// enroll signs in and publishes the first identity (or a new device).
func (r *agentRunner) enroll() error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	if _, err := r.friend(); err != nil {
		return err
	}
	ctx, cancel := r.ctx()
	defer cancel()
	if err := r.ready(ctx); err != nil {
		return err
	}
	fmt.Fprintf(r.sys.Stdout, "enrolled: device list v%d\n", r.f.st.ListVersion)
	return nil
}

// rotateSecret starts a rotation (a next secret; its hash printed) or,
// with "confirm", finishes it by signing in with the next secret.
func (r *agentRunner) rotateSecret(args []string) error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	if len(args) == 1 && args[0] == "confirm" {
		if len(r.item.NextSecret) != 32 {
			return fail(exitUsage, "no rotation in progress")
		}
		if _, err := r.friend(); err != nil {
			return err
		}
		ctx, cancel := r.ctx()
		defer cancel()
		// Signed in with the next secret alone, as the device the state
		// holds: one try, and the session it ends is replaced by its own.
		device := r.f.st.DeviceID
		if device.IsZero() {
			return fail(exitUsage, "not enrolled yet: run enroll first")
		}
		out, err := r.signInWith(ctx, device, r.item.NextSecret)
		if err != nil {
			return err
		}
		bound, err := r.probeBound(ctx, out.SessionToken)
		if err != nil {
			return r.netErr(err)
		}
		r.item.Secret, r.item.NextSecret = r.item.NextSecret, nil
		r.f.st.Session, r.f.st.Bound = out.SessionToken, bound
		r.f.c.Token = out.SessionToken
		if err := r.f.st.save(); err != nil {
			return err
		}
		fmt.Fprintln(r.sys.Stdout, "rotated: the next secret is the secret now")
		return nil
	}
	if len(args) != 0 {
		return fail(exitUsage, "rotate-secret [confirm]")
	}
	next := make([]byte, 32)
	if _, err := rand.Read(next); err != nil {
		return err
	}
	r.item.NextSecret = next
	if err := r.saveItem(); err != nil {
		return err
	}
	fmt.Fprintf(r.sys.Stdout, "PLAIN_AGENT_SECRET_HASH=%s\n", agentSecretHash(next))
	return nil
}

// rotateDevice drops the session and device: the next run signs in fresh
// and enrolls a new device, which replaces this one in the list.
func (r *agentRunner) rotateDevice() error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	if _, err := r.friend(); err != nil {
		return err
	}
	// A fresh device id gets an unbound session; enrollment then replaces
	// the old device with a new one in the list.
	r.f.st.Session, r.f.st.Bound, r.f.st.DeviceID = "", false, proto.ID{}
	ctx, cancel := r.ctx()
	defer cancel()
	if err := r.ready(ctx); err != nil {
		return err
	}
	fmt.Fprintf(r.sys.Stdout, "new device: device list v%d\n", r.f.st.ListVersion)
	return nil
}

// adopt moves the item to this build after an upgrade: macOS asks the
// owner for his login password once (the only command that may prompt),
// then the item is written again trusting this build alone.
func (r *agentRunner) adopt() error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	r.store = r.sys.Store(r.env)
	b, err := r.store.Adopt()
	if err != nil {
		return fail(exitKeychain, "adopt: %v", err)
	}
	fmt.Fprintf(r.sys.Stdout, "adopted: %d bytes, now readable by this build only\n", len(b))
	return nil
}

// repin drops the owner's pinned key: the next command takes his current
// one as a first contact. The lead runs it only after the owner confirmed
// the change (a new phone, Start Fresh); status then shows the new safety
// number to compare with his Passport.
func (r *agentRunner) repin() error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	if err := r.load(); err != nil {
		return err
	}
	if _, err := r.friend(); err != nil {
		return err
	}
	delete(r.f.st.Pins, r.item.Owner)
	r.f.st.touchPin(r.item.Owner)
	if err := r.f.st.save(); err != nil {
		return err
	}
	fmt.Fprintln(r.sys.Stdout, "the owner's key will be taken again on the next command; compare `plain-dev status`'s safety number with his")
	return nil
}

// forget ends @plain.dev for good: it deletes the account on the server
// while the item can still sign in (so `plain-server agent setup` can make
// a new one, which a new item then serves), then deletes the item. With
// --keep-account it deletes only the item, and the account it served can
// never be used again (its keys went with the item).
func (r *agentRunner) forget(keepAccount bool) error {
	if err := r.lockState(); err != nil {
		return err
	}
	defer r.unlock()
	r.store = r.sys.Store(r.env)
	if !keepAccount {
		if err := r.load(); err != nil {
			return fmt.Errorf("%w (to delete only the item, add --keep-account)", err)
		}
		if _, err := r.friend(); err != nil {
			return err
		}
		ctx, cancel := r.ctx()
		defer cancel()
		if err := r.f.signIn(ctx); err != nil && r.f.st.Session == "" {
			return r.netErr(fmt.Errorf("%w (to delete only the item, add --keep-account)", err))
		}
		r.f.c.Token = r.f.st.Session
		err := r.f.c.DeleteAccount(ctx)
		if err != nil && api.Code(err) == "session_invalid" {
			r.f.st.Session = ""
			if err = r.f.signIn(ctx); err == nil {
				r.f.c.Token = r.f.st.Session
				err = r.f.c.DeleteAccount(ctx)
			}
		}
		if err != nil {
			return r.netErr(fmt.Errorf("deleting the account: %w (to delete only the item, add --keep-account)", err))
		}
		fmt.Fprintf(r.sys.Stdout, "deleted @plain.dev's account on the %s server\n", r.env)
	}
	if err := r.store.Delete(); err != nil && !errors.Is(err, errNoItem) {
		return fail(exitKeychain, "forget: %v", err)
	}
	fmt.Fprintf(r.sys.Stdout, "forgot the %s item\n", r.env)
	return nil
}

// --- safety number (protocol §13) -------------------------------------------

func fingerprint(account proto.ID, key []byte) string {
	h := sha512.New()
	h.Write([]byte{byte(len("plain.safety.v1"))})
	h.Write([]byte("plain.safety.v1"))
	h.Write(account[:])
	h.Write(key)
	sum := h.Sum(nil)[:30]
	var sb strings.Builder
	for i := 0; i < 6; i++ {
		var chunk [8]byte
		copy(chunk[3:], sum[i*5:i*5+5])
		sb.WriteString(fmt.Sprintf("%05d", binary.BigEndian.Uint64(chunk[:])%100000))
	}
	return sb.String()
}

// safetyNumber is the two fingerprints ordered by account id, in 12
// groups of 5.
func safetyNumber(a proto.ID, ak []byte, b proto.ID, bk []byte) string {
	fa, fb := fingerprint(a, ak), fingerprint(b, bk)
	if strings.Compare(string(b[:]), string(a[:])) < 0 {
		fa, fb = fb, fa
	}
	s := fa + fb
	var groups []string
	for i := 0; i < len(s); i += 5 {
		groups = append(groups, s[i:i+5])
	}
	return strings.Join(groups, " ")
}
