package main

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// testSys is a plain-dev with a memory Keychain, a temporary folder, run
// from a repository "plainbrowser", and a guard that passes. No server: the tests below
// stop before the network, or never reach it.
func testSys(t *testing.T) (*agentSys, *bytes.Buffer, *bytes.Buffer, map[string]*memStore) {
	t.Helper()
	dir := t.TempDir()
	repo := filepath.Join(dir, "plainbrowser")
	if err := os.MkdirAll(filepath.Join(repo, ".git"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repo, ".git", "HEAD"), []byte("ref: refs/heads/dev\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	stores := map[string]*memStore{"prod": {}, "dev": {}}
	var out, errOut bytes.Buffer
	sys := &agentSys{Stdin: strings.NewReader(""), Stdout: &out, Stderr: &errOut, Getenv: func(string) string { return "" },
		Store: func(env string) secretStore { return stores[env] }, Dir: filepath.Join(dir, "state"),
		Guard: func() error { return nil }, Getwd: func() (string, error) { return repo, nil },
		Servers: map[string]string{"prod": "http://127.0.0.1:1", "dev": "http://127.0.0.1:1"},
		Poll:    10 * time.Millisecond, Now: time.Now}
	return sys, &out, &errOut, stores
}

func run(sys *agentSys, stdin string, args ...string) int {
	sys.Stdin = strings.NewReader(stdin)
	return agentMain(args, sys)
}

const (
	testAccount = "4f6a2d1c-8e3b-4c7a-9b5d-2e1f0a9c8b7d"
	testOwner   = "0b6c3f9e-5c1e-4b8e-9a5e-6f1d2c3b4a59"
)

func TestAgentProvision(t *testing.T) {
	sys, out, errOut, stores := testSys(t)
	if code := run(sys, "account="+testAccount+"\nowner="+testOwner+"\n", "provision", "--env", "dev"); code != exitOK {
		t.Fatalf("provision: %d %s", code, errOut)
	}
	var it agentItem
	if err := json.Unmarshal(stores["dev"].data, &it); err != nil {
		t.Fatal(err)
	}
	if it.Env != "dev" || it.Account.String() != testAccount || it.Owner.String() != testOwner || len(it.Secret) != 32 || it.V != agentItemVersion {
		t.Fatalf("item %+v", it)
	}
	// Only the hash is printed, the server's formula, never the secret.
	h := sha256.Sum256(append([]byte("plain.agent.secret\x00"), it.Secret...))
	if want := "PLAIN_AGENT_SECRET_HASH=" + base64.RawURLEncoding.EncodeToString(h[:]) + "\n"; out.String() != want {
		t.Fatalf("printed %q", out.String())
	}
	if strings.Contains(out.String(), base64.RawURLEncoding.EncodeToString(it.Secret)) {
		t.Fatal("the secret was printed")
	}
	if stores["prod"].data != nil {
		t.Fatal("dev provisioning touched prod")
	}
	// Once only.
	before := append([]byte(nil), stores["dev"].data...)
	if code := run(sys, "account="+testOwner+"\nowner="+testAccount+"\n", "provision", "--env", "dev"); code != exitUsage ||
		!bytes.Equal(before, stores["dev"].data) {
		t.Fatalf("second provision: %d", code)
	}
	// Bad input.
	for name, in := range map[string]string{
		"nothing":   "",
		"no owner":  "account=" + testAccount,
		"same ids":  "account=" + testAccount + "\nowner=" + testAccount,
		"not an id": "account=plain.dev\nowner=" + testOwner,
	} {
		if code := run(sys, in, "provision", "--env", "prod"); code != exitUsage || stores["prod"].data != nil {
			t.Errorf("%s: %d", name, code)
		}
	}
	if code := run(sys, "", "provision", "--env", "staging"); code != exitUsage {
		t.Fatalf("another env: %d", code)
	}
}

// The item is refused when it is not a plain-dev item of the env asked.
func TestAgentItemChecks(t *testing.T) {
	sys, _, errOut, stores := testSys(t)
	if code := run(sys, "", "status", "--env", "dev"); code != exitKeychain || !strings.Contains(errOut.String(), "not provisioned") {
		t.Fatalf("none: %d %s", code, errOut)
	}
	good := agentItem{V: agentItemVersion, Env: "prod", Account: mustID(testAccount), Owner: mustID(testOwner), Secret: make([]byte, 32)}
	for name, edit := range map[string]func(*agentItem){
		"other env":    func(i *agentItem) { i.Env = "prod" },
		"no owner":     func(i *agentItem) { i.Owner = proto.ID{} },
		"owner is us":  func(i *agentItem) { i.Owner = i.Account },
		"short secret": func(i *agentItem) { i.Secret = i.Secret[:16] },
		"version":      func(i *agentItem) { i.V = 9 },
	} {
		it := good
		it.Env = "dev"
		edit(&it)
		b, _ := json.Marshal(it)
		stores["dev"].data = b
		errOut.Reset()
		if code := run(sys, "", "status", "--env", "dev"); code != exitKeychain {
			t.Errorf("%s: %d %s", name, code, errOut)
		}
	}
	stores["dev"].data = []byte("not json")
	if code := run(sys, "", "send", "--env", "dev", "--from", "lead", "hi"); code != exitKeychain {
		t.Fatalf("junk: %d", code)
	}
}

func mustID(s string) proto.ID {
	id, err := proto.ParseID(s)
	if err != nil {
		panic(err)
	}
	return id
}

func TestAgentNames(t *testing.T) {
	sys, _, _, _ := testSys(t)
	r := &agentRunner{sys: sys}
	for given, want := range map[string]string{
		"lead":                      leadAgent,
		"plainbrowser/lead":         leadAgent,
		"lane-a":                    "plainbrowser/lane-a",
		"plainbrowser/fix-crash":    "plainbrowser/fix-crash",
		"a":                         "plainbrowser/a",
		"fix-crash-2":               "plainbrowser/fix-crash-2",
		strings.Repeat("a", 32):     "plainbrowser/" + strings.Repeat("a", 32),
		"plainbrowser/" + "x-y-z-9": "plainbrowser/x-y-z-9",
	} {
		got, err := r.agentName(given)
		if err != nil || got != want {
			t.Errorf("%q: %q %v, want %q", given, got, err, want)
		}
	}
	for name, want := range map[string]int{
		"":                                exitUsage,
		"Lead":                            exitScope,
		"../lane-a":                       exitScope,
		"lane-a/..":                       exitScope,
		"owner/":                          exitScope,
		"/lead":                           exitScope,
		"a/b/c":                           exitScope,
		"plainbrowser/Lead":               exitScope,
		"aloud/fix-crash":                 exitScope, // not this folder's project
		"fix_crash":                       exitScope,
		"fix.crash":                       exitScope,
		"fïx":                             exitScope,
		"a b":                             exitScope,
		"-lane":                           exitScope,
		"x\nlead":                         exitScope,
		"lead ":                           exitScope,
		strings.Repeat("a", 33):           exitScope,
		strings.Repeat("a", 33) + "/lead": exitScope,
	} {
		_, err := r.agentName(name)
		if errCode(err) != want {
			t.Errorf("%q: %v, want %d", name, err, want)
		}
	}
	// Outside every repository there is no project: refused, never "~".
	sys.Getwd = func() (string, error) { return t.TempDir(), nil }
	if _, err := r.agentName("fix-crash"); errCode(err) != exitScope || !strings.Contains(err.Error(), "no git repository") {
		t.Errorf("no repository: %v", err)
	}
	// "lead" is Plain's lead from any folder.
	if got, err := r.agentName("lead"); err != nil || got != leadAgent {
		t.Errorf("lead outside a repository: %q %v", got, err)
	}
	sys.Getwd = func() (string, error) { return "", errors.New("gone") }
	if _, err := r.agentName("fix-crash"); errCode(err) != exitScope {
		t.Errorf("no folder: %v", err)
	}
}

func TestAgentGitProject(t *testing.T) {
	root := t.TempDir()
	mk := func(parts ...string) string {
		p := filepath.Join(append([]string{root}, parts...)...)
		if err := os.MkdirAll(p, 0o700); err != nil {
			t.Fatal(err)
		}
		return p
	}
	write := func(path, s string) {
		if err := os.WriteFile(path, []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	gitDir := func(parts ...string) string {
		p := mk(parts...)
		write(filepath.Join(p, "HEAD"), "ref: refs/heads/main\n")
		return p
	}
	// A main repository, from a folder deep inside it.
	gitDir("plainbrowser", ".git")
	deep := mk("plainbrowser", "tools", "plain-friends")
	// A worktree inside it (an absolute gitdir), and one beside it (relative).
	gitDir("plainbrowser", ".git", "worktrees", "lane")
	write(filepath.Join(root, "plainbrowser", ".git", "worktrees", "lane", "commondir"), "../..\n")
	lane := mk("plainbrowser", ".claude", "worktrees", "lane")
	write(filepath.Join(lane, ".git"), "gitdir: "+filepath.Join(root, "plainbrowser", ".git", "worktrees", "lane")+"\n")
	gitDir("plainbrowser", ".git", "worktrees", "side")
	write(filepath.Join(root, "plainbrowser", ".git", "worktrees", "side", "commondir"), "../..\n")
	side := mk("side-wt")
	write(filepath.Join(side, ".git"), "gitdir: ../plainbrowser/.git/worktrees/side\n")
	// A bare main repository with a worktree.
	gitDir("Aloud.git")
	gitDir("Aloud.git", "worktrees", "x")
	write(filepath.Join(root, "Aloud.git", "worktrees", "x", "commondir"), "../..\n")
	aloudWT := mk("aloud-fix")
	write(filepath.Join(aloudWT, ".git"), "gitdir: "+filepath.Join(root, "Aloud.git", "worktrees", "x"))
	// A submodule: its gitdir has no commondir; it is its own project.
	gitDir("parent", ".git")
	gitDir("parent", ".git", "modules", "sub")
	sub := mk("parent", "sub")
	write(filepath.Join(sub, ".git"), "gitdir: ../.git/modules/sub\n")
	// Folder names that need making into a name.
	gitDir("plainbrowserAndroid", ".git")
	gitDir("abuelo_uchy_home", ".git")
	gitDir("My Project!!", ".git")
	gitDir("___", ".git")
	long := strings.Repeat("ab", 20)
	gitDir(long, ".git")
	// Broken metadata is refused, never guessed: a .git file that is no
	// gitdir line, or names a missing folder; an empty .git folder; a
	// worktree whose commondir names a missing folder or cannot be read.
	broken := mk("broken")
	write(filepath.Join(broken, ".git"), "nonsense\n")
	dangling := mk("dangling")
	write(filepath.Join(dangling, ".git"), "gitdir: "+filepath.Join(root, "nowhere")+"\n")
	empty := filepath.Dir(mk("empty", ".git"))
	gitDir("plainbrowser", ".git", "worktrees", "lost")
	write(filepath.Join(root, "plainbrowser", ".git", "worktrees", "lost", "commondir"), "../../../gone\n")
	lost := mk("lost-wt")
	write(filepath.Join(lost, ".git"), "gitdir: "+filepath.Join(root, "plainbrowser", ".git", "worktrees", "lost"))
	gitDir("plainbrowser", ".git", "worktrees", "locked")
	mk("plainbrowser", ".git", "worktrees", "locked", "commondir") // a folder: not readable as a file
	locked := mk("locked-wt")
	write(filepath.Join(locked, ".git"), "gitdir: "+filepath.Join(root, "plainbrowser", ".git", "worktrees", "locked"))
	none := mk("none")
	// A symlink into the repository names the repository, not where it sits.
	gitDir("elsewhere", ".git") // a repository around the link must not win
	link := filepath.Join(root, "elsewhere", "pb")
	if err := os.Symlink(deep, link); err != nil {
		t.Fatal(err)
	}

	for dir, want := range map[string]string{
		filepath.Join(root, "plainbrowser"): "plainbrowser",
		deep:                                "plainbrowser",
		lane:                                "plainbrowser",
		filepath.Join(lane, "sub"):          "plainbrowser",
		side:                                "plainbrowser",
		aloudWT:                             "aloud",
		sub:                                 "sub",
		filepath.Join(root, "plainbrowserAndroid"): "plainbrowserandroid",
		filepath.Join(root, "abuelo_uchy_home"):    "abuelo-uchy-home",
		filepath.Join(root, "My Project!!"):        "my-project",
		filepath.Join(root, long):                  long[:32],
		link:                                       "plainbrowser",
	} {
		if dir == filepath.Join(lane, "sub") {
			mk("plainbrowser", ".claude", "worktrees", "lane", "sub")
		}
		got, err := gitProject(dir)
		if err != nil || got != want {
			t.Errorf("%s: %q %v, want %q", strings.TrimPrefix(dir, root), got, err, want)
		}
	}
	for _, dir := range []string{filepath.Join(root, "___"), broken, dangling, empty, lost, locked, none} {
		if got, err := gitProject(dir); err == nil {
			t.Errorf("%s: %q, want an error", strings.TrimPrefix(dir, root), got)
		}
	}
	// From the worktree, a task gets the main repository's project.
	sys, _, _, _ := testSys(t)
	sys.Getwd = func() (string, error) { return lane, nil }
	r := &agentRunner{sys: sys}
	if got, err := r.agentName("lane"); err != nil || got != "plainbrowser/lane" {
		t.Errorf("worktree: %q %v", got, err)
	}
	sys.Getwd = func() (string, error) { return aloudWT, nil }
	if got, err := r.agentName("fix-crash"); err != nil || got != "aloud/fix-crash" {
		t.Errorf("aloud: %q %v", got, err)
	}
	if _, err := r.agentName("plainbrowser/fix-crash"); errCode(err) != exitScope {
		t.Errorf("another project's name: %v", err)
	}
}

// Names stored before names had a project ("lead", a lane's name) are
// Plain's: they count toward the same limits, cursor and replies.
func TestAgentLegacyNames(t *testing.T) {
	for stored, want := range map[string]string{
		"":                                   "",
		"lead":                               leadAgent,
		"lane-a":                             "plainbrowser/lane-a",
		leadAgent:                            leadAgent,
		"aloud/fix-crash":                    "aloud/fix-crash",
		strings.Repeat("a", 31) + "-bcdefgh": "plainbrowser/" + strings.Repeat("a", 31), // 40: first 32, hyphen cut
		strings.Repeat("b", 40):              "plainbrowser/" + strings.Repeat("b", 32),
	} {
		if got := canonAgent(stored); got != want {
			t.Errorf("%q: %q, want %q", stored, got, want)
		}
	}
	now := time.Now()
	ago := func(d time.Duration) int64 { return now.Add(-d).UnixMilli() }
	// One old "lead" and one new: the lead's burst is full; others are free.
	sent := []agentSent{{Agent: "lead", At: ago(5 * time.Minute)}, {Agent: leadAgent, At: ago(time.Minute)}}
	if err := rateCheck(sent, leadAgent, now); errCode(err) != exitRate {
		t.Fatalf("mixed names: %v", err)
	}
	if err := rateCheck(sent, "aloud/lead", now); err != nil {
		t.Fatalf("another project's lead: %v", err)
	}
	sent = []agentSent{{Agent: "lane-a", At: ago(30 * time.Minute)}, {Agent: "lane-a", At: ago(25 * time.Minute)},
		{Agent: "plainbrowser/lane-a", At: ago(20 * time.Minute)}, {Agent: "plainbrowser/lane-a", At: ago(15 * time.Minute)}}
	if err := rateCheck(sent, "plainbrowser/lane-a", now); errCode(err) != exitRate || !strings.Contains(err.Error(), "in an hour") {
		t.Fatalf("lane hour: %v", err)
	}
	if err := rateCheck(sent, "aloud/lane-a", now); err != nil {
		t.Fatalf("the same task in another project: %v", err)
	}
	if h, d := countSent(sent, "plainbrowser/lane-a", now); h != 4 || d != 4 {
		t.Fatalf("count %d %d", h, d)
	}
	// Replies: old records route to the new names.
	recs := []agentRecord{{ID: 1, Dir: "out", Agent: "lane-a"}, {ID: 2, Dir: "in", Agent: "lane-a"},
		{ID: 3, Dir: "in", Agent: "lead"}, {ID: 4, Dir: "in", Agent: "aloud/fix-crash"}, {ID: 5, Dir: "in"}}
	ids := func(rs []agentRecord) (out []int64) {
		for _, x := range rs {
			out = append(out, x.ID)
		}
		return
	}
	for agent, want := range map[string]string{
		"plainbrowser/lane-a": "[2 5]",
		leadAgent:             "[3 5]",
		"aloud/fix-crash":     "[4 5]",
		"aloud/lane-a":        "[5]",
	} {
		if got := fmt.Sprint(ids(inboxMatches(recs, agent, 0))); got != want {
			t.Errorf("%s: %s, want %s", agent, got, want)
		}
	}
	if s := defaultSince(recs, "plainbrowser/lane-a", 0); s != 1 {
		t.Fatalf("since %d", s)
	}
	// Cursors: an old key counts, and the next write replaces it.
	sys, _, _, _ := testSys(t)
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.openDir(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(r.cursorPath(), []byte(`{"lead":5,"lane-a":3}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if r.cursor(leadAgent) != 5 || r.cursor("plainbrowser/lane-a") != 3 || r.cursor("aloud/lead") != 0 {
		t.Fatal("old cursors")
	}
	if err := r.setCursor(leadAgent, 4); err != nil || r.cursor(leadAgent) != 5 {
		t.Fatal("the cursor went back")
	}
	if err := r.setCursor(leadAgent, 7); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(r.cursorPath())
	var m map[string]int64
	json.Unmarshal(b, &m)
	if len(m) != 2 || m[leadAgent] != 7 || m["lane-a"] != 3 {
		t.Fatalf("cursors %v", m)
	}
}

func TestAgentPrefix(t *testing.T) {
	body, err := agentBody("aloud/fix-crash", "Need a call on the crash fix.")
	if err != nil || body != "[aloud/fix-crash] Need a call on the crash fix." {
		t.Fatalf("%q %v", body, err)
	}
	p := len("[" + leadAgent + "] ")
	if _, err := agentBody(leadAgent, strings.Repeat("x", agentMaxText-p)); err != nil {
		t.Fatalf("at the cap: %v", err)
	}
	if _, err := agentBody(leadAgent, strings.Repeat("x", agentMaxText-p+1)); errCode(err) != exitScope {
		t.Fatalf("over the cap: %v", err)
	}
}

func errCode(err error) int {
	var ae *agentErr
	if errors.As(err, &ae) {
		return ae.code
	}
	if err == nil {
		return exitOK
	}
	return -1
}

func TestAgentText(t *testing.T) {
	ok := []string{
		"Build 2612171200 is on TestFlight.",
		"Merged at 7f3e31f1e4c5a0b9d8e7f6a5b4c3d2e1f0a9b8c7 (a full commit hash passes)",
		"See https://github.com/example/repo/pull/123 for the change",
		"Line one\nline two",
		"plain-dev-cli-lane-with-a-rather-long-name-here is ready",
		"TestAgentSendRefusedBeforeTheNetwork passed",
		strings.Repeat("é", agentMaxText),
	}
	for _, s := range ok {
		if _, err := checkText(s); err != nil {
			t.Errorf("%.40q: %v", s, err)
		}
	}
	refused := []string{
		"-----BEGIN OPENSSH PRIVATE KEY-----",
		"the key is sk-ant-api03-abcdefghijklmnopqrstuvwxyz",
		"AKIAIOSFODNN7EXAMPLE",
		"ghp_abcdefghijklmnopqrstuvwxyz0123456789",
		"token: hunter2hunter2",
		"PLAIN_TEAM_SECRET=" + base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{0xa7, 0x13, 0x5c}, 11)),
		"x " + hex.EncodeToString(bytes.Repeat([]byte{0xab}, 32)),
		"value " + base64.RawURLEncoding.EncodeToString([]byte("\x8f\x1aQ\x9c\xe2\x07\xbb\x14\x91\x5d\xf0\x33\xa8\x6e\x02\xc7\x19\x84\xd5\x4b\x7a\x61\xfe\x28\x90\x0c\xb3\x57\x6a\xe1\x3f\x95")),
		"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig",
		strings.Repeat("a", agentMaxText+1),
	}
	for _, s := range refused {
		_, err := checkText(s)
		var ae *agentErr
		if !errors.As(err, &ae) || ae.code != exitScope {
			t.Errorf("%.40q: %v", s, err)
		}
	}
	if _, err := checkText(" \n\t "); err == nil {
		t.Error("empty text passed")
	}
	// Controls and bidi controls go; NFC; newlines stay.
	got, _ := checkText("a‮b\x07c\né")
	if got != "abc\né" {
		t.Errorf("cleaned %q", got)
	}
}

func TestAgentRateLimits(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	ago := func(d time.Duration) int64 { return now.Add(-d).UnixMilli() }
	code := func(err error) int {
		var ae *agentErr
		if errors.As(err, &ae) {
			return ae.code
		}
		return 0
	}
	if err := rateCheck(nil, leadAgent, now); err != nil {
		t.Fatal(err)
	}
	// Burst: 2 in 10 minutes.
	sent := []agentSent{{Agent: "lead", At: ago(9 * time.Minute)}, {Agent: "lead", At: ago(time.Minute)}}
	if err := rateCheck(sent, leadAgent, now); code(err) != exitRate || !strings.Contains(err.Error(), "retry_after_s=60") {
		t.Fatalf("burst: %v", err)
	}
	if err := rateCheck(sent, "aloud/fix-crash", now); err != nil {
		t.Fatalf("another agent: %v", err)
	}
	// 4 an hour.
	sent = []agentSent{{Agent: "lead", At: ago(50 * time.Minute)}, {Agent: "lead", At: ago(40 * time.Minute)},
		{Agent: "lead", At: ago(30 * time.Minute)}, {Agent: "lead", At: ago(20 * time.Minute)}}
	if err := rateCheck(sent, leadAgent, now); code(err) != exitRate {
		t.Fatalf("hour: %v", err)
	}
	if err := rateCheck(sent, leadAgent, now.Add(11*time.Minute)); err != nil {
		t.Fatalf("an hour later: %v", err)
	}
	// 12 an hour in all, 40 a day in all.
	sent = nil
	for i := 0; i < 12; i++ {
		sent = append(sent, agentSent{Agent: "lane-" + string(rune('a'+i)), At: ago(time.Duration(i+1) * 4 * time.Minute)})
	}
	if err := rateCheck(sent, leadAgent, now); code(err) != exitRate || !strings.Contains(err.Error(), "all agents in an hour") {
		t.Fatalf("all hour: %v", err)
	}
	sent = nil
	for i := 0; i < 40; i++ {
		sent = append(sent, agentSent{Agent: "lane-" + string(rune('a'+i%26)), At: ago(time.Duration(i+2) * 30 * time.Minute)})
	}
	if err := rateCheck(sent, leadAgent, now); code(err) != exitRate || !strings.Contains(err.Error(), "in a day") {
		t.Fatalf("all day: %v", err)
	}
}

// The limits apply before any network: a send past them exits 3 with no
// server at all.
func TestAgentSendRefusedBeforeTheNetwork(t *testing.T) {
	sys, _, errOut, stores := testSys(t)
	if code := run(sys, "account="+testAccount+"\nowner="+testOwner+"\n", "provision", "--env", "dev"); code != exitOK {
		t.Fatal(code)
	}
	var it agentItem
	json.Unmarshal(stores["dev"].data, &it)
	now := time.Now().UnixMilli()
	it.Sent = []agentSent{{Agent: "lead", At: now - 1000}, {Agent: "lead", At: now - 2000}}
	b, _ := json.Marshal(it)
	stores["dev"].data = b
	for _, tc := range []struct {
		args []string
		in   string
		want int
	}{
		{[]string{"send", "--env", "dev", "--from", "lead", "hello"}, "", exitRate},
		{[]string{"send", "--env", "dev", "--from", "aloud/nobody", "hello"}, "", exitScope}, // another project
		{[]string{"send", "--env", "dev", "--from", "No-Body", "hello"}, "", exitScope},
		{[]string{"send", "--env", "dev", "--from", "lane-a", "the key is sk-live-0123456789abcdefghij"}, "", exitScope},
		{[]string{"send", "--env", "dev", "--from", "lane-a"}, strings.Repeat("x", 1001), exitScope},
		{[]string{"send", "--env", "dev", "--from", "lane-a", "a", "b"}, "", exitUsage},
		{[]string{"send", "--env", "dev", "--from", "lane-a"}, "", exitUsage},
		{[]string{"inbox", "--env", "dev", "--for", "lane-a", "--wait", "3601"}, "", exitUsage},
		{[]string{"bogus"}, "", exitUsage},
	} {
		errOut.Reset()
		if code := run(sys, tc.in, tc.args...); code != tc.want {
			t.Errorf("%v: %d, want %d (%s)", tc.args, code, tc.want, errOut)
		}
		if strings.Contains(errOut.String(), "sk-live") {
			t.Errorf("%v: stderr echoes the text", tc.args)
		}
	}
	// A refused guard refuses everything, provisioning included.
	sys.Guard = func() error { return errors.New("refused: a remote session") }
	if code := run(sys, "", "status", "--env", "dev"); code != exitRemote {
		t.Fatalf("guard: %d", code)
	}
}

func TestAgentGuard(t *testing.T) {
	env := func(m map[string]string) func(string) string { return func(k string) string { return m[k] } }
	chain := func(names ...string) func(int) (int, string, error) {
		i := 0
		return func(pid int) (int, string, error) {
			// Each step goes one up; past the names, launchd.
			if i >= len(names) {
				return 1, "/sbin/launchd", nil
			}
			i++
			return pid + 1, names[i-1], nil
		}
	}
	local := func() func(int) (int, string, error) {
		return chain("/bin/zsh", "/Applications/Ghostty.app/Contents/MacOS/ghostty")
	}
	console := func(uid int) func() (int, error) { return func() (int, error) { return uid, nil } }
	if err := agentGuard(env(nil), 501, local(), console(501)); err != nil {
		t.Fatalf("local: %v", err)
	}
	for name, err := range map[string]error{
		"root":         agentGuard(env(nil), 0, local(), console(0)),
		"SSH_TTY":      agentGuard(env(map[string]string{"SSH_TTY": "/dev/ttys001"}), 501, local(), console(501)),
		"SSH_CLIENT":   agentGuard(env(map[string]string{"SSH_CLIENT": "100.64.0.2 5 22"}), 501, local(), console(501)),
		"sshd":         agentGuard(env(nil), 501, chain("/bin/zsh", "/usr/libexec/sshd-session"), console(501)),
		"mosh":         agentGuard(env(nil), 501, chain("zsh", "tmux", "mosh-server"), console(501)),
		"ps fails":     agentGuard(env(nil), 501, func(int) (int, string, error) { return 0, "", errors.New("no ps") }, console(501)),
		"console user": agentGuard(env(nil), 501, local(), console(502)),
	} {
		if err == nil || !strings.Contains(err.Error(), "refused") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// protocol-vectors.json's safety number.
func TestAgentSafetyNumber(t *testing.T) {
	b, err := os.ReadFile("../../docs/messages-fixtures/protocol-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		S struct {
			A      string `json:"account_a"`
			BB     string `json:"account_b"`
			KA     string `json:"account_key_a"`
			KB     string `json:"account_key_b"`
			FA     string `json:"fingerprint_a"`
			Safety string `json:"safety_number"`
		} `json:"safety_number"`
	}
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	id := func(h string) proto.ID {
		var x proto.ID
		raw, _ := hex.DecodeString(h)
		copy(x[:], raw)
		return x
	}
	key := func(h string) []byte { k, _ := hex.DecodeString(h); return k }
	a, bb := id(v.S.A), id(v.S.BB)
	if got := fingerprint(a, key(v.S.KA)); got != v.S.FA {
		t.Fatalf("fingerprint %s, want %s", got, v.S.FA)
	}
	want := v.S.Safety
	for _, got := range []string{safetyNumber(a, key(v.S.KA), bb, key(v.S.KB)), safetyNumber(bb, key(v.S.KB), a, key(v.S.KA))} {
		if strings.ReplaceAll(got, " ", "") != want || len(strings.Fields(got)) != 12 {
			t.Fatalf("safety number %q, want %s", got, want)
		}
	}
}

// The owner's messages go to the log with the agent they answer; nobody
// else's are kept; a row that comes twice is logged once; the log is 0600.
func TestAgentObserveAndInbox(t *testing.T) {
	sys, _, _, _ := testSys(t)
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.openDir(); err != nil {
		t.Fatal(err)
	}
	self, owner, other := mustID(testAccount), mustID(testOwner), proto.NewV4()
	asked := proto.NewV7(time.Now())
	r.item = &agentItem{Account: self, Owner: owner, Sent: []agentSent{{Agent: "lane-a", Client: asked}}}
	dm := proto.DMConversationID(self, owner)
	text := func(s string) *proto.Body { return &proto.Body{T: "text", Text: &s} }
	in := func(from, conv proto.ID, class uint8, body *proto.Body, reply *proto.Reply) *Incoming {
		c := proto.NewV7(time.Now())
		return &Incoming{Header: &proto.Header{SenderAccount: from, ConversationID: conv, Class: class, ClientID: c,
			SenderTS: proto.V7Millis(c), Reply: reply}, Body: body}
	}
	r.observe(in(owner, dm, proto.ClassMessage, text("yes, go ahead"), &proto.Reply{ClientID: asked, SenderAccount: self}))
	r.observe(in(owner, dm, proto.ClassMessage, text("good morning, everyone"), nil))
	dup := in(owner, dm, proto.ClassMessage, text("twice"), nil)
	r.observe(dup)
	r.observe(dup)
	r.observe(in(other, dm, proto.ClassMessage, text("not the owner"), nil))
	r.observe(in(owner, proto.NewV4(), proto.ClassMessage, text("another conversation"), nil))
	r.observe(in(owner, dm, proto.ClassControl, &proto.Body{T: "receipt"}, nil))
	url := "https://example.com/a"
	r.observe(in(owner, dm, proto.ClassMessage, &proto.Body{T: "card", Text: text("look").Text, URL: url}, nil))
	r.observe(in(owner, dm, proto.ClassMessage, &proto.Body{T: "media"}, nil))
	recs, err := r.readLog()
	if err != nil {
		t.Fatal(err)
	}
	var texts []string
	for _, x := range recs {
		texts = append(texts, x.Agent+":"+x.Text)
	}
	want := []string{"plainbrowser/lane-a:yes, go ahead", ":good morning, everyone", ":twice", ":look " + url, ":"}
	if strings.Join(texts, "|") != strings.Join(want, "|") {
		t.Fatalf("log %q", texts)
	}
	if recs[4].Note == "" {
		t.Fatal("an attachment is not noted")
	}
	if st, _ := os.Stat(r.logPath()); st.Mode().Perm() != 0o600 {
		t.Fatalf("log mode %v", st.Mode())
	}
	if st, _ := os.Stat(sys.Dir); st.Mode().Perm() != 0o700 {
		t.Fatalf("folder mode %v", st.Mode())
	}
	// Routing: lane-a sees its reply and the general ones; lead only the general ones.
	ids := func(rs []agentRecord) (out []int64) {
		for _, x := range rs {
			out = append(out, x.ID)
		}
		return
	}
	if got := ids(inboxMatches(recs, "plainbrowser/lane-a", 0)); len(got) != 5 {
		t.Fatalf("lane-a %v", got)
	}
	if got := ids(inboxMatches(recs, leadAgent, 0)); len(got) != 4 || got[0] != 2 {
		t.Fatalf("lead %v", got)
	}
	if got := ids(inboxMatches(recs, leadAgent, 3)); len(got) != 2 {
		t.Fatalf("lead after 3 %v", got)
	}
	// The default start: the cursor, else the agent's first sent message.
	withOut := append([]agentRecord{{ID: 2, Dir: "out", Agent: "lead"}}, recs...)
	withOut = append(withOut, agentRecord{ID: 9, Dir: "out", Agent: "lead"})
	if s := defaultSince(withOut, leadAgent, 0); s != 2 {
		t.Fatalf("since %d: the first sent message, not the newest", s)
	}
	if s := defaultSince(withOut, leadAgent, 4); s != 4 {
		t.Fatalf("cursor %d", s)
	}
	if err := r.setCursor(leadAgent, 4); err != nil || r.cursor(leadAgent) != 4 || r.cursor("plainbrowser/lane-a") != 0 {
		t.Fatalf("cursor: %v", err)
	}
	if err := r.setCursor(leadAgent, 2); err != nil || r.cursor(leadAgent) != 4 {
		t.Fatal("the cursor went back")
	}
}

// A new account key for the owner is never taken by itself: the row stays
// unacknowledged (errRowLater) and the command exits 5 until repin.
func TestAgentKeyChangeHalts(t *testing.T) {
	sys, _, _, stores := testSys(t)
	if code := run(sys, "account="+testAccount+"\nowner="+testOwner+"\n", "provision", "--env", "dev"); code != exitOK {
		t.Fatal(code)
	}
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.load(); err != nil {
		t.Fatal(err)
	}
	f, err := r.friend()
	if err != nil {
		t.Fatal(err)
	}
	owner := mustID(testOwner)
	list := func(seed byte, version uint64) proto.SignedList {
		k := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{seed}, 32))
		dk := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{seed + 1}, 32))
		l := &proto.DeviceList{AccountID: owner, AccountKey: k.Public().(ed25519.PublicKey), Version: version,
			IssuedAt: uint64(time.Now().UnixMilli()),
			Devices:  []proto.ListDevice{{ID: proto.NewV4(), Key: dk.Public().(ed25519.PublicKey), AddedIn: version}}}
		return proto.SignList(l, k)
	}
	first := list(1, 1)
	if _, err := f.pinList(context.Background(), owner, first); err != nil {
		t.Fatalf("first contact: %v", err)
	}
	_, err = f.pinList(context.Background(), owner, list(7, 1))
	var later errRowLater
	var ae *agentErr
	if !errors.As(err, &later) || !errors.As(err, &ae) || ae.code != exitKeychain || !strings.Contains(err.Error(), "the owner's identity") {
		t.Fatalf("key change: %v", err)
	}
	if l, _ := first.Open(); !bytes.Equal(f.st.Pins[owner].AccountKey, l.AccountKey) {
		t.Fatal("the pin moved")
	}
	// Anyone else's new key is refused without stopping anything.
	other := proto.NewV4()
	olist := func(seed byte) proto.SignedList {
		k := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{seed}, 32))
		l := &proto.DeviceList{AccountID: other, AccountKey: k.Public().(ed25519.PublicKey), Version: 1,
			IssuedAt: uint64(time.Now().UnixMilli()), Devices: []proto.ListDevice{{ID: proto.NewV4(), Key: k.Public().(ed25519.PublicKey), AddedIn: 1}}}
		return proto.SignList(l, k)
	}
	if _, err := f.pinList(context.Background(), other, olist(3)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.pinList(context.Background(), other, olist(4)); err == nil || errors.As(err, &later) {
		t.Fatalf("a stranger's key change: %v (refused, never a stop)", err)
	}
	if err := f.st.save(); err != nil { // the owner's pin is in the item
		t.Fatal(err)
	}
	var before agentItem
	json.Unmarshal(stores["dev"].data, &before)
	var bst State
	json.Unmarshal(before.State, &bst)
	if bst.Pins[owner] == nil {
		t.Fatal("the pin was never saved")
	}
	// repin drops it; the next contact pins the new key.
	if code := run(sys, "", "repin", "--env", "dev"); code != exitOK {
		t.Fatalf("repin: %d", code)
	}
	var it agentItem
	json.Unmarshal(stores["dev"].data, &it)
	var st State
	json.Unmarshal(it.State, &st)
	if st.Pins[owner] != nil {
		t.Fatal("repin kept the pin")
	}
}

// Fixes from the review: a torn log line never swallows the next record;
// the cap counts the prefix; stdin over the limit is refused, never cut;
// a flag error never echoes an argument; a reply to a forgotten message is
// marked; a failed accept of the owner's request keeps the row.
func TestAgentReviewFixes(t *testing.T) {
	sys, _, errOut, _ := testSys(t)
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.openDir(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(r.logPath(), []byte(`{"id":1,"dir":"in","text":"whole"}`+"\n"+`{"id":2,"dir":"in","te`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := r.appendLog(agentRecord{Dir: "in", Client: proto.NewV4(), Text: "after the tear"}); err != nil {
		t.Fatal(err)
	}
	recs, _ := r.readLog()
	if len(recs) != 2 || recs[1].Text != "after the tear" || recs[1].ID != 2 {
		t.Fatalf("after a torn line: %+v", recs)
	}

	if code := run(sys, "account="+testAccount+"\nowner="+testOwner+"\n", "provision", "--env", "dev"); code != exitOK {
		t.Fatal(code)
	}
	for name, tc := range map[string]struct {
		in   string
		args []string
		want int
	}{
		"prefix over the cap":    {"", []string{"send", "--env", "dev", "--from", "lead", strings.Repeat("x", agentMaxText-5)}, exitScope},
		"stdin over 64 KiB":      {strings.Repeat("y", 64*1024+10), []string{"send", "--env", "dev", "--from", "lead"}, exitScope},
		"a flag that is text":    {"", []string{"send", "--env", "dev", "--from", "lead", "--the-launch-code-is-1234"}, exitUsage},
		"a command that is text": {"", []string{"Tell Abe the code is 1234"}, exitUsage},
	} {
		errOut.Reset()
		if code := run(sys, tc.in, tc.args...); code != tc.want {
			t.Errorf("%s: %d, want %d", name, code, tc.want)
		}
		if strings.Contains(errOut.String(), "1234") {
			t.Errorf("%s: stderr echoes the argument: %q", name, errOut.String())
		}
	}

	if err := r.load(); err != nil {
		t.Fatal(err)
	}
	self, owner := mustID(testAccount), mustID(testOwner)
	dm := proto.DMConversationID(self, owner)
	txt := "about that"
	c := proto.NewV7(time.Now())
	r.observe(&Incoming{Header: &proto.Header{SenderAccount: owner, ConversationID: dm, Class: proto.ClassMessage, ClientID: c,
		SenderTS: proto.V7Millis(c), Reply: &proto.Reply{ClientID: proto.NewV7(time.Now()), SenderAccount: self}},
		Body: &proto.Body{T: "text", Text: &txt}})
	recs, _ = r.readLog()
	last := recs[len(recs)-1]
	if last.Text != txt || last.Agent != leadAgent || !strings.Contains(last.Note, "older message") {
		t.Fatalf("an unrouted reply goes to the lead: %+v", last)
	}

	// The owner's request: a failed accept is errRowLater (the row stays);
	// a stranger's request is never accepted and never calls the server.
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		calls++
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	sys.Servers = map[string]string{"dev": srv.URL, "prod": srv.URL}
	sys.HTTP = srv.Client()
	f, err := r.friend()
	if err != nil {
		t.Fatal(err)
	}
	if err := f.onRequest(context.Background(), proto.NewV4()); err != nil || calls != 0 {
		t.Fatalf("a stranger's request: %v, %d calls", err, calls)
	}
	var later errRowLater
	if err := f.onRequest(context.Background(), dm); !errors.As(err, &later) || calls == 0 {
		t.Fatalf("the owner's request, accept failing: %v", err)
	}
	// Through the queue: the row is not taken, nothing is acknowledged.
	calls = 0
	if err := f.take(context.Background(), []api.Row{{Kind: "conversation_state", Q: 1, State: "request", ConversationID: dm}}); !errors.As(err, &later) {
		t.Fatalf("take: %v", err)
	}
	if f.st.LastQ != 0 || calls != 1 {
		t.Fatalf("the request row was taken (cursor %d, %d calls)", f.st.LastQ, calls)
	}
}

// Which send failures give the count back: only those that prove nothing
// reached the server.
func TestAgentNotSent(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want bool
	}{
		{&api.Error{Status: 403, Code: "not_member"}, true},
		{&api.Error{Status: 429, Code: "rate_limited"}, true},
		{&api.Error{Status: 409, Code: "id_reused"}, false},
		{&api.Error{Status: 503, Code: "unavailable"}, false},
		{errors.New("invalid character 'x' looking for beginning of value"), false},
		{context.DeadlineExceeded, false},
	} {
		if got := notSent(tc.err); got != tc.want {
			t.Errorf("%v: %v", tc.err, got)
		}
	}
}

// A rotation in progress: the current secret is refused, the next one
// signs in and becomes the secret; the session is read back as bound.
func TestAgentPendingSecret(t *testing.T) {
	sys, _, _, stores := testSys(t)
	if code := run(sys, "account="+testAccount+"\nowner="+testOwner+"\n", "provision", "--env", "dev"); code != exitOK {
		t.Fatal(code)
	}
	var it agentItem
	json.Unmarshal(stores["dev"].data, &it)
	next := bytes.Repeat([]byte{0x77}, 32)
	it.NextSecret = next
	b, _ := json.Marshal(it)
	stores["dev"].data = b
	var tries []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		switch q.URL.Path {
		case "/v1/auth/agent":
			var body struct{ Secret string }
			json.NewDecoder(q.Body).Decode(&body)
			tries = append(tries, body.Secret)
			if body.Secret != base64.RawURLEncoding.EncodeToString(next) {
				w.WriteHeader(401)
				w.Write([]byte(`{"error":"agent_sign_in_refused"}`))
				return
			}
			w.Write([]byte(`{"session_token":"t","account":{"id":"` + testAccount + `","state":"active"}}`))
		case "/v1/queue":
			w.Write([]byte(`{"rows":[],"head":0}`))
		}
	}))
	defer srv.Close()
	sys.Servers, sys.HTTP = map[string]string{"dev": srv.URL, "prod": srv.URL}, srv.Client()
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.load(); err != nil {
		t.Fatal(err)
	}
	if _, err := r.friend(); err != nil {
		t.Fatal(err)
	}
	r.f.st.DeviceID, r.f.st.DeviceKeySeed = proto.NewV4(), bytes.Repeat([]byte{1}, 32)
	out, bound, err := r.signIn(context.Background())
	if err != nil || out.SessionToken != "t" || !bound || len(tries) != 2 {
		t.Fatalf("%v %v %v %d tries", out, bound, err, len(tries))
	}
	if !bytes.Equal(r.item.Secret, next) || r.item.NextSecret != nil {
		t.Fatal("the next secret did not become the secret")
	}
}

// A countdown: the app's choices only, inside the cap with its time line,
// built as the phone smoke builds one, and send only.
func TestAgentCountdown(t *testing.T) {
	for _, m := range []int{0, 5, 10, 20, 30, 60} {
		if err := checkCountdown(m); err != nil {
			t.Errorf("%d: %v", m, err)
		}
	}
	for _, m := range []int{-5, 1, 4, 7, 15, 45, 61, 240} {
		if errCode(checkCountdown(m)) != exitUsage {
			t.Errorf("%d is not a choice", m)
		}
	}
	sys, _, _, _ := testSys(t)
	p := len("[" + leadAgent + "] ")
	_, line := countdownText("", 60)
	for name, tc := range map[string]struct {
		args []string
		want int
	}{
		"not a choice":     {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "7", "hi"}, exitUsage},
		"zero":             {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "0", "hi"}, exitUsage},
		"leading zero":     {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "05", "hi"}, exitUsage},
		"hex":              {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "0x14", "hi"}, exitUsage},
		"empty":            {[]string{"send", "--env", "dev", "--from", "lead", "--countdown=", "hi"}, exitUsage},
		"secret name":      {[]string{"send", "--env", "dev", "--from", "sk-live-0123456789abcdefghij", "hi"}, exitScope},
		"not on inbox":     {[]string{"inbox", "--env", "dev", "--for", "lead", "--countdown", "5"}, exitUsage},
		"not on status":    {[]string{"status", "--env", "dev", "--countdown", "5"}, exitUsage},
		"line over cap":    {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "60", strings.Repeat("x", agentMaxText-p-line+1)}, exitScope},
		"credential":       {[]string{"send", "--env", "dev", "--from", "lead", "--countdown", "5", "the key is sk-live-0123456789abcdefghij"}, exitScope},
		"name still holds": {[]string{"send", "--env", "dev", "--from", "Lead", "--countdown", "5", "hi"}, exitScope},
	} {
		if code := run(sys, "", tc.args...); code != tc.want {
			t.Errorf("%s: %d, want %d", name, code, tc.want)
		}
	}
	// At the cap exactly, the countdown passes the scope lock (and stops at
	// the missing Keychain item, before the network).
	if code := run(sys, "", "send", "--env", "dev", "--from", "lead", "--countdown", "60", strings.Repeat("x", agentMaxText-p-line)); code != exitKeychain {
		t.Errorf("at the cap: %d", code)
	}

	conv, self, client := proto.NewV4(), mustID(testAccount), proto.NewV7(time.Now())
	text, ln := countdownText("[plainbrowser/lead] Game in 10?", 10)
	body, member := agentCountdown(text, ln, 10, conv, self, client)
	if text != "[plainbrowser/lead] Game in 10?\n⏱ 10 min" || ln != 9 {
		t.Fatalf("text %q line %d", text, ln)
	}
	pb, err := proto.ParseBody(body)
	if err != nil || pb.T != "text" || *pb.Text != text || countdownOf(body) != 600 {
		t.Fatalf("body %s: %v", body, err)
	}
	var raw struct {
		Countdown map[string]any `json:"countdown"`
	}
	json.Unmarshal(body, &raw)
	if raw.Countdown["line"] != float64(9) || len(raw.Countdown) != 2 {
		t.Fatalf("countdown member %v", raw.Countdown)
	}
	if member["key"] != countdownKey(conv, self, client) || member["duration_s"] != 600 || len(member) != 2 {
		t.Fatalf("bundle member %v", member)
	}
}

// The owner's countdown answers reach the sender of the countdown; plain
// reactions and reactions to his own messages are dropped.
func TestAgentCountdownAnswers(t *testing.T) {
	sys, _, _, _ := testSys(t)
	r := &agentRunner{sys: sys, env: "dev"}
	if err := r.openDir(); err != nil {
		t.Fatal(err)
	}
	self, owner := mustID(testAccount), mustID(testOwner)
	asked := proto.NewV7(time.Now())
	plain := proto.NewV7(time.Now())
	r.item = &agentItem{Account: self, Owner: owner, Sent: []agentSent{{Agent: "aloud/fix-crash", Client: asked, Countdown: true},
		{Agent: "aloud/fix-crash", Client: plain}}}
	dm := proto.DMConversationID(self, owner)
	react := func(target, author proto.ID, answer string, remove bool) *Incoming {
		c := proto.NewV7(time.Now())
		emoji := cmp.Or(answerEmoji[answer], "👍")
		m := map[string]any{"t": "reaction", "target": target.String(), "target_author": author.String(), "emoji": emoji, "remove": remove}
		if answer != "" {
			m["answer"] = answer
		}
		rm := remove
		return &Incoming{Header: &proto.Header{SenderAccount: owner, ConversationID: dm, Class: proto.ClassMessage, ClientID: c,
			SenderTS: proto.V7Millis(c)}, Body: &proto.Body{T: "reaction", Target: &target, TAuthor: &author, Emoji: "👍", Remove: &rm},
			Raw: mustJSON(m)}
	}
	r.observe(react(asked, self, "in", false))
	r.observe(react(asked, self, "late", false))
	r.observe(react(asked, self, "", false))      // a plain reaction
	r.observe(react(asked, self, "out", true))    // a removal
	r.observe(react(asked, owner, "in", false))   // his own message
	r.observe(react(asked, self, "maybe", false)) // not an answer
	r.observe(react(plain, self, "in", false))    // a message that was no countdown
	wrong := react(asked, self, "late", false)    // an answer with another emoji
	wrong.Raw = []byte(strings.Replace(string(wrong.Raw), "⏳", "👍", 1))
	r.observe(wrong)
	r.observe(react(proto.NewV7(time.Now()), self, "out", false)) // a countdown this Mac forgot
	recs, err := r.readLog()
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, x := range recs {
		got = append(got, x.Agent+":"+x.Text)
	}
	want := []string{"aloud/fix-crash:countdown answer: In 👍", "aloud/fix-crash:countdown answer: Late ⏳", leadAgent + ":countdown answer: Can't 👎"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("log %q", got)
	}
	if !strings.Contains(recs[2].Note, "older message") {
		t.Fatalf("note %q", recs[2].Note)
	}
	if m := inboxMatches(recs, "aloud/fix-crash", 0); len(m) != 2 {
		t.Fatalf("inbox %v", m)
	}
}
