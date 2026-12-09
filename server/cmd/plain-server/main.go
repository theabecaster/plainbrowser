// Command plain-server is the Plain Messages server. With no subcommand (or
// "serve") it serves the API.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ops"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	cmd := "serve"
	if len(args) > 0 {
		cmd = args[0]
	}
	if cmd == "help" || cmd == "--help" || cmd == "-h" {
		fmt.Print(ops.Usage)
		return 0
	}
	if cmd == "check-config" {
		// The start's first step alone (N1): every variable and both .p8 keys, no database.
		// Prints names and reasons, never values.
		if _, err := config.Load(os.Getenv); err != nil {
			fmt.Fprintln(os.Stderr, "plain-server:", err)
			return 2
		}
		fmt.Println("config ok")
		return 0
	}
	if cmd != "serve" {
		return command(args)
	}
	cfg, err := config.Load(os.Getenv)
	if err != nil {
		fmt.Fprintln(os.Stderr, "plain-server:", err)
		return 2
	}
	level := map[string]slog.Level{"debug": slog.LevelDebug, "info": slog.LevelInfo,
		"warn": slog.LevelWarn, "error": slog.LevelError}[cfg.LogLevel]
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level}))
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	deps := app.Deps{Log: log, Clock: clock.System{}}
	if cfg.Bucket.Endpoint != "" {
		store, err := bucket.NewS3(bucket.S3Config{Endpoint: cfg.Bucket.Endpoint, Region: cfg.Bucket.Region, Bucket: cfg.Bucket.Name,
			AccessKey: cfg.Bucket.AccessKey, SecretKey: cfg.Bucket.SecretKey, PathStyle: cfg.Bucket.PathStyle})
		if err != nil {
			fmt.Fprintln(os.Stderr, "plain-server:", err)
			return 2
		}
		deps.Bucket = store
	}
	if err := app.Run(ctx, cfg, deps); err != nil {
		log.Error("stopped", slog.String("reason", err.Error()))
		return 1
	}
	return 0
}

// command runs one owner command (operations 9.5) against the service's
// own database and bucket, or, for a read-only one, against the database
// that --database names.
func command(args []string) int {
	fail := func(err error) int {
		fmt.Fprintln(os.Stderr, "plain-server:", err)
		return 1
	}
	cfg, err := config.Load(os.Getenv)
	if err != nil {
		return fail(err)
	}
	// --database <url>: another database, read only.
	url, readOnly := cfg.DatabaseURL, false
	var rest []string
	for i := 0; i < len(args); i++ {
		if args[i] == "--database" && i+1 < len(args) {
			url, readOnly = args[i+1], true
			i++
			continue
		}
		rest = append(rest, args[i])
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	pool, err := db.Open(ctx, url, 4)
	if err != nil {
		return fail(err)
	}
	defer pool.Close()
	var store bucket.Store = bucket.NewMemory(nil)
	if cfg.Bucket.Endpoint != "" {
		if store, err = bucket.NewS3(bucket.S3Config{Endpoint: cfg.Bucket.Endpoint, Region: cfg.Bucket.Region, Bucket: cfg.Bucket.Name,
			AccessKey: cfg.Bucket.AccessKey, SecretKey: cfg.Bucket.SecretKey, PathStyle: cfg.Bucket.PathStyle}); err != nil {
			return fail(err)
		}
	} else if len(rest) > 0 && (rest[0] == "ban" || rest[0] == "unban") {
		return fail(errors.New("ban and unban need the bucket (PLAIN_BUCKET_*)"))
	}
	c := clock.System{}
	log := slog.New(slog.NewJSONHandler(os.Stderr, nil))
	env := &ops.Env{Pool: pool, Bucket: store, Clock: c, Out: os.Stdout, ReadOnly: readOnly, AlertEmailSet: cfg.ReportAlertEmail != "",
		// A ban also deletes the account's Site Comments likes, and its
		// replies stop counting until an unban.
		Auth: &auth.Service{Pool: pool, Clock: c, Log: log, Bucket: store, Cfg: auth.Config{Env: cfg.Env, TombstoneKey: cfg.TombstoneKey, Review: reviewSignIns(cfg)},
			BanStep: comments.BanTx, UnbanStep: comments.UnbanTx},
		Ready: func(ctx context.Context) ([]string, error) {
			addr := cfg.Addr
			if cfg.HealthAddr != "" {
				addr = cfg.HealthAddr
			}
			if strings.HasPrefix(addr, ":") {
				addr = "127.0.0.1" + addr
			}
			ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			req, _ := http.NewRequestWithContext(ctx, "GET", "http://"+addr+"/readyz", nil)
			res, err := http.DefaultClient.Do(req)
			if err != nil {
				return nil, err
			}
			defer res.Body.Close()
			body, _ := io.ReadAll(io.LimitReader(res.Body, 1<<16))
			return ops.ReadyFrom(body), nil
		}}
	if err := env.Run(ctx, rest); err != nil {
		return fail(err)
	}
	return 0
}

// reviewSignIns hands config's review sign-ins to the review command.
func reviewSignIns(cfg config.Config) []auth.ReviewSignIn {
	var out []auth.ReviewSignIn
	for _, r := range cfg.Review {
		out = append(out, auth.ReviewSignIn{Role: r.Role, Email: r.Email, Code: r.Code})
	}
	return out
}
