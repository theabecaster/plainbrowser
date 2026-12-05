// Command plain-server is the Plain Messages server. With no subcommand (or
// "serve") it serves the API.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/config"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	cmd := "serve"
	if len(args) > 0 {
		cmd = args[0]
	}
	switch cmd {
	case "serve":
	default:
		fmt.Fprintf(os.Stderr, "plain-server: unknown subcommand %q\n", cmd)
		return 2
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
