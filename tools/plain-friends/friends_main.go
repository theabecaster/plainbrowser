//go:build !plainteam && !plaindev

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
)

// main is plain-friends' (the test friends and review mode); plain-team
// has its own (team_main.go).
func main() {
	if len(os.Args) > 1 && os.Args[1] == "smoke" {
		os.Exit(smokeMain(os.Args[2:]))
	}
	if len(os.Args) > 1 && os.Args[1] == "parts" {
		os.Exit(partsRun(os.Args[2:], os.Stdout))
	}
	server := flag.String("server", "https://api.dev.plainbrowser.com", "API base URL")
	home, _ := os.UserHomeDir()
	stateDir := flag.String("state", filepath.Join(home, "Library", "Application Support", "plain-friends"), "state directory")
	names := flag.String("names", "ana,robin,kai", "friend names (handles are plain.<name>)")
	host := flag.String("host", "ana", "the friend who starts the group")
	review := flag.Bool("review", false, "review mode: Plain Team for App Review, on the production server by default (review.go)")
	newDevice := flag.Bool("new-device", false, "forget each friend's session, so the next start signs in as a new device (after a server database restore), then exit")
	evalEnrollMode := flag.Bool("eval-enroll", false, "create Plain Team's eval account on the dev server and write -account (eval_client.go)")
	evalClientMode := flag.Bool("eval-client", false, "the eval runner's client: relay bodies to Plain Team on stdin and stdout (eval_client.go)")
	account := flag.String("account", "", "the eval account file, for -eval-enroll and -eval-client")
	flag.Parse()
	if *evalEnrollMode || *evalClientMode {
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
		defer stop()
		var err error
		if *evalEnrollMode {
			err = evalEnroll(ctx, *server, *account, os.Stdout)
		} else {
			err = evalClient(ctx, *server, *account, os.Stdin, os.Stdout)
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, "plain-friends:", err)
			os.Exit(2)
		}
		return
	}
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
		log.Print("stopped: halted after a database restore; run launchagent.sh new-device (docs/app-review-guide.md)")
		os.Exit(2)
	}
	if replaced.Load() == int64(len(cfg.Names)) {
		// Exit 0, the only clean exit: the LaunchAgent restarts every other
		// one (launchagent.sh), so two instances never take turns.
		log.Print("stopped: another instance of this bot opened the event stream with the same state; " +
			"stop the other one, then restart this one (docs/app-review-guide.md)")
		os.Exit(0)
	}
	// A signal: exit 1, so the LaunchAgent starts the bot again unless it
	// was unloaded (launchctl bootout, launchagent.sh install or uninstall).
	log.Print("stopped by a signal")
	os.Exit(1)
}
