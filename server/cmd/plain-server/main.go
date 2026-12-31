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
	"runtime/debug"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/app"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/claims"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/wordlist"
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
		return checkConfig(os.Getenv, os.Stdout, os.Stderr)
	}
	if cmd == "words" {
		// An operator tool: reads no configuration and opens no database.
		return words(args[1:], os.Stdin, os.Stdout, os.Stderr)
	}
	if cmd != "serve" {
		return command(args, os.Getenv, os.Stdout, os.Stderr)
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

// checkConfig is the start's first step alone (N1): every variable, both
// .p8 keys and the word list, no database. It prints names and reasons,
// never values, then which word list would run: source, count and hash.
func checkConfig(get config.Getenv, out, errOut io.Writer) int {
	cfg, err := config.Load(get)
	if err != nil {
		fmt.Fprintln(errOut, "plain-server:", err)
		return 2
	}
	fmt.Fprintln(out, "config ok")
	fmt.Fprintln(out, cfg.BlockedWords.Summary())
	// Plain Team's cloud answers, when there is a Plain Team: a provider
	// with no processor name never gets them, and the line says so.
	if cfg.Team.Account != ids.Nil {
		fmt.Fprintln(out, cfg.Team.AISummary())
	}
	// The agents' sign-in (POST /v1/auth/agent): on with both variables,
	// off with neither. One alone starts (the revoke) but is refused here.
	if cfg.Agent.Partial != "" {
		fmt.Fprintln(errOut, "plain-server:", cfg.Agent.Partial)
		return 2
	}
	if cfg.Agent.On() {
		fmt.Fprintln(out, "agent sign-in on")
	} else {
		fmt.Fprintln(out, "agent sign-in off")
	}
	return 0
}

// words is `plain-server words encode < list.txt`: it checks a word list
// (the loader's checks and the lint: wordlist.Check) and prints the
// PLAIN_BLOCKED_WORDS value on stdout, and its count and hash on stderr.
// A refusal names a line number, never a word. Exit 0 done, 1 the list
// is refused, 2 a usage error.
func words(args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) != 1 || args[0] != "encode" {
		fmt.Fprintln(errOut, "usage: plain-server words encode < list.txt > value")
		return 2
	}
	text, err := io.ReadAll(io.LimitReader(in, wordlist.MaxDecoded+1))
	if err != nil {
		fmt.Fprintln(errOut, "plain-server words: cannot read the list")
		return 1
	}
	if len(text) > wordlist.MaxDecoded {
		fmt.Fprintf(errOut, "plain-server words: the list is over %d KiB\n", wordlist.MaxDecoded>>10)
		return 1
	}
	value, list, err := wordlist.Encode(string(text))
	if err != nil {
		fmt.Fprintln(errOut, "plain-server words: refused:", err)
		return 1
	}
	fmt.Fprintln(out, value)
	fmt.Fprintf(errOut, "words: entries=%d sha256=%s\n", len(list.Entries), list.Hash())
	return 0
}

// command runs one owner command (operations 9.5) against the service's
// own database and bucket, or, for a read-only one, against the database
// that --database names.
func command(args []string, getenv func(string) string, stdout, stderr io.Writer) int {
	// A write with --json: every failure is one JSON object on stdout. Read
	// from the arguments as given, before --database takes its value.
	jsonWrite := ops.JSONWrite(args)
	// --database <url>: another database, read only. Its value is never a
	// flag (as no flag's is).
	url, readOnly := "", false
	var rest []string
	var badDatabase bool
	for i := 0; i < len(args); i++ {
		if args[i] == "--database" && i+1 < len(args) {
			if strings.HasPrefix(args[i+1], "--") {
				badDatabase = true
			}
			url, readOnly = args[i+1], true
			i++
			continue
		}
		rest = append(rest, args[i])
	}
	// pool is the database once it is open: a failure after that looks the
	// op's token up; before it, what stands is not known.
	var pool *pgxpool.Pool
	fail := func(err error) int {
		if jsonWrite {
			var q db.Querier
			if pool != nil {
				q = pool
			}
			ops.PrintJSONError(context.Background(), stdout, args, err, q)
			return 1
		}
		fmt.Fprintln(stderr, "plain-server:", err)
		return 1
	}
	if badDatabase && slices.Contains(args, "--json") {
		return fail(errors.New("--database needs a value"))
	}
	cfg, err := config.Load(getenv)
	if err != nil {
		return fail(err)
	}
	if !readOnly {
		url = cfg.DatabaseURL
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	opened, err := db.Open(ctx, url, 4)
	if err != nil {
		return fail(err)
	}
	pool = opened
	defer pool.Close()
	// The memory stand-in is for dev alone: elsewhere, with no bucket, every
	// bucket call fails (closed), whatever the command and its flags.
	var store bucket.Store = noBucket{}
	if cfg.Env == "dev" {
		store = bucket.NewMemory(nil)
	}
	if cfg.Bucket.Endpoint != "" {
		if store, err = bucket.NewS3(bucket.S3Config{Endpoint: cfg.Bucket.Endpoint, Region: cfg.Bucket.Region, Bucket: cfg.Bucket.Name,
			AccessKey: cfg.Bucket.AccessKey, SecretKey: cfg.Bucket.SecretKey, PathStyle: cfg.Bucket.PathStyle}); err != nil {
			return fail(err)
		}
	} else if ops.NeedsBucket(rest) {
		return fail(errors.New("ban and unban need the bucket (PLAIN_BUCKET_*)"))
	}
	c := clock.System{}
	log := slog.New(slog.NewJSONHandler(stderr, nil))
	// Site claims: the commands, and a ban ends the account's claims.
	sc := &claims.Service{Pool: pool, Clock: c, Log: log, Checker: claims.NewChecker(c.Now), ValidKey: comments.ValidKey,
		NewValue: claims.NewValue, Jitter: claims.Jitter}
	env := &ops.Env{Claims: sc, Pool: pool, Bucket: store, Clock: c, Out: stdout, ReadOnly: readOnly, AlertEmailSet: cfg.ReportAlertEmail != "",
		Operator: strings.TrimSpace(getenv("PLAIN_OPERATOR")), ServerEnv: cfg.Env, Version: version(),
		NoBucket: cfg.Bucket.Endpoint == "",
		// A ban also deletes the account's Site Comments likes, and its
		// replies stop counting until an unban.
		Auth: &auth.Service{Pool: pool, Clock: c, Log: log, Bucket: store, Cfg: auth.Config{Env: cfg.Env, TombstoneKey: cfg.TombstoneKey, Review: reviewSignIns(cfg),
			TeamAccount: cfg.Team.Account, TeamProvider: cfg.Team.Provider, TeamProcessors: cfg.Team.Processors},
			BanStep: func(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error {
				if err := comments.BanTx(ctx, tx, account, already); err != nil {
					return err
				}
				return sc.BanTx(ctx, tx, account)
			}, UnbanStep: comments.UnbanTx},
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
		if errors.Is(err, ops.ErrReported) {
			return 1 // printed already, as JSON on stdout
		}
		return fail(err)
	}
	return 0
}

// version names this build: Railway's commit, else the module's VCS
// revision, else "dev".
func version() string {
	if v := os.Getenv("RAILWAY_GIT_COMMIT_SHA"); v != "" {
		return v
	}
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			if s.Key == "vcs.revision" && s.Value != "" {
				return s.Value
			}
		}
	}
	return "dev"
}

// reviewSignIns hands config's review sign-ins to the review command.
func reviewSignIns(cfg config.Config) []auth.ReviewSignIn {
	var out []auth.ReviewSignIn
	for _, r := range cfg.Review {
		out = append(out, auth.ReviewSignIn{Role: r.Role, Email: r.Email, Code: r.Code})
	}
	return out
}

// noBucket is the bucket where none is configured outside dev: every call
// fails, so nothing is ever written to a stand-in that is not there.
type noBucket struct{}

var errNoBucket = errors.New("no bucket is configured (PLAIN_BUCKET_*)")

func (noBucket) Put(context.Context, string, []byte) error { return errNoBucket }
func (noBucket) PutStream(context.Context, string, int64, []byte, io.Reader) error {
	return errNoBucket
}
func (noBucket) Get(context.Context, string) ([]byte, error)           { return nil, errNoBucket }
func (noBucket) Delete(context.Context, string) error                  { return errNoBucket }
func (noBucket) List(context.Context, string) ([]bucket.Object, error) { return nil, errNoBucket }
func (noBucket) ListPages(context.Context, string, func([]bucket.Object) error) error {
	return errNoBucket
}
func (noBucket) Head(context.Context, string) (bucket.Info, error) { return bucket.Info{}, errNoBucket }
func (noBucket) Copy(context.Context, string, string) error        { return errNoBucket }
func (noBucket) PresignPut(string, int64, []byte, time.Duration) (string, map[string]string, error) {
	return "", nil, errNoBucket
}
func (noBucket) PresignGet(string, time.Duration) (string, error) { return "", errNoBucket }
