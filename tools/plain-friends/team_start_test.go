package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// deploy/start.sh with a stand-in for Litestream 0.3.13 and one for the bot:
// a stop Railway asked for ends 0 when the bot stopped cleanly, even when
// Litestream's own close fails; every real failure ends non-zero.
func TestStartScriptExitCodes(t *testing.T) {
	for _, tc := range []struct {
		name            string
		stop            bool // SIGTERM to the script, once the bot runs
		bot, litestream string
		want            int
	}{
		{"a clean stop", true, "0", "0", 0},
		{"a clean stop, litestream's close fails", true, "0", "1", 0},
		{"litestream panics at a clean stop", true, "0", "2", 2},
		{"the bot fails at the stop", true, "1", "0", 1},
		{"the bot is halted at the stop", true, "2", "0", 1},
		{"the bot crashes", false, "1", "0", 1},
		{"litestream crashes", false, "", "1", 1},
		{"the bot is replaced", false, "0", "0", 0},
		{"litestream's close fails with no stop asked", false, "0", "1", 1},
	} {
		for _, shell := range []string{"/bin/sh", "/bin/dash"} {
			if _, err := os.Stat(shell); err != nil {
				continue
			}
			t.Run(tc.name+" "+filepath.Base(shell), func(t *testing.T) {
				if code, out := runStartScript(t, shell, tc.stop, tc.bot, tc.litestream); code != tc.want {
					t.Fatalf("exit %d, want %d\n%s", code, tc.want, out)
				}
			})
		}
	}
}

func runStartScript(t *testing.T, shell string, stop bool, bot, litestream string) (int, string) {
	t.Helper()
	dir := t.TempDir()
	script, err := os.ReadFile("deploy/start.sh")
	if err != nil {
		t.Fatal(err)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	// The image's folder is dir here.
	write := func(name, text string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	text := strings.ReplaceAll(string(script), "/usr/local/bin/", dir+"/")
	write("plain-team-start", strings.Replace(text, "#!/bin/sh", "#!"+shell, 1))
	for _, role := range []string{"litestream", "plain-team"} {
		write(role, fmt.Sprintf("#!/bin/sh\nSTART_ROLE=%s exec '%s' -test.run='^TestStartScriptStandIn$' -- \"$@\"\n", role, self))
	}
	write("state.db", "x") // not empty: no restore
	started := filepath.Join(dir, "started")
	cmd := exec.Command(filepath.Join(dir, "plain-team-start"))
	cmd.Env = append(os.Environ(), "PATH="+dir+":"+os.Getenv("PATH"), "PLAIN_TEAM_BUCKET_NAME=b", "PLAIN_TEAM_DB="+filepath.Join(dir, "state.db"),
		"TMPDIR="+dir, "START_BOT="+bot, "START_LITESTREAM="+litestream, "START_STARTED="+started, "START_STOP="+strconv.FormatBool(stop))
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	cmd.WaitDelay = 5 * time.Second
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	limit := time.AfterFunc(20*time.Second, func() { cmd.Process.Kill() })
	defer limit.Stop()
	if stop {
		for i := 0; ; i++ {
			if _, err := os.Stat(started); err == nil {
				break
			}
			if i == 1000 {
				t.Fatal("the bot never started")
			}
			time.Sleep(10 * time.Millisecond)
		}
		cmd.Process.Signal(syscall.SIGTERM)
	}
	err = cmd.Wait()
	var ee *exec.ExitError
	if err != nil && !errors.As(err, &ee) {
		t.Fatalf("%v\n%s", err, out.String())
	}
	return cmd.ProcessState.ExitCode(), out.String()
}

// TestStartScriptStandIn is not a test: the script's two programs run it.
func TestStartScriptStandIn(t *testing.T) {
	role := os.Getenv("START_ROLE")
	if role == "" {
		t.Skip("only for deploy/start.sh's test")
	}
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM)
	exit := func(v string) {
		n, _ := strconv.Atoi(v)
		os.Exit(n)
	}
	if role == "plain-team" {
		os.WriteFile(os.Getenv("START_STARTED"), nil, 0o600)
		if os.Getenv("START_STOP") == "true" || os.Getenv("START_BOT") == "" {
			select {
			case <-sig:
				time.Sleep(100 * time.Millisecond) // its work ends
			case <-time.After(15 * time.Second):
				os.Exit(9)
			}
		}
		exit(os.Getenv("START_BOT"))
	}
	// Litestream 0.3.13's replicate -exec: a signal goes to the child, a child
	// that fails is 1, and then its own close may fail.
	args := strings.Fields(os.Args[len(os.Args)-1])
	child := exec.Command(args[0], args[1:]...)
	child.Env = append(os.Environ(), "START_ROLE=")
	child.Stdout, child.Stderr = os.Stdout, os.Stderr
	if err := child.Start(); err != nil {
		os.Exit(1)
	}
	if os.Getenv("START_BOT") == "" { // it dies under a running bot
		time.Sleep(100 * time.Millisecond)
		child.Process.Signal(syscall.SIGTERM)
		child.Wait()
		exit(os.Getenv("START_LITESTREAM"))
	}
	done := make(chan error, 1)
	go func() { done <- child.Wait() }()
	var err error
	select {
	case err = <-done:
	case s := <-sig:
		child.Process.Signal(s)
		err = <-done
	}
	if err != nil {
		os.Exit(1)
	}
	exit(os.Getenv("START_LITESTREAM"))
}
