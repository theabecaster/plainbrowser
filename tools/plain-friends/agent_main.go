//go:build plaindev

package main

// plain-dev's binary (agent.go). Build on the owner's Mac only:
//
//	go build -tags plaindev -o plain-dev . && codesign -s - -f plain-dev

import (
	"fmt"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"time"
)

func main() {
	// The home folder from the passwd database: $HOME is the caller's.
	u, err := user.LookupId(strconv.Itoa(os.Getuid()))
	if err != nil || u.HomeDir == "" {
		fmt.Fprintln(os.Stderr, "plain-dev: no home folder")
		os.Exit(exitUsage)
	}
	home := u.HomeDir
	saveFailed = func(f *Friend, err error) {
		fmt.Fprintln(os.Stderr, "plain-dev: cannot save to the Keychain:", err)
		os.Exit(exitKeychain)
	}
	sys := &agentSys{Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr, Getenv: os.Getenv,
		Store: keychainStore, Dir: filepath.Join(home, "Library", "Application Support", "plain-dev"),
		Guard: defaultGuard, Worktrees: filepath.Join(home, "plainbrowser", ".claude", "worktrees"),
		Servers: agentServers, HTTP: &http.Client{Timeout: 40 * time.Second},
		Poll: agentDefaultPollS * time.Second, Now: time.Now}
	os.Exit(agentMain(os.Args[1:], sys))
}
