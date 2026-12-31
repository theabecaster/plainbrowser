// Package app wires the server: listeners, the pool, migrations, health,
// the API routes and graceful shutdown.
package app

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log"
	"log/slog"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/aireports"
	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/apple"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/claims"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/health"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/jobs"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/nearby"
	"plainbrowser.com/server/internal/notices"
	"plainbrowser.com/server/internal/ratelimit"
	"plainbrowser.com/server/internal/reportalerts"
	"plainbrowser.com/server/internal/web"
	"plainbrowser.com/server/internal/webauthn"
)

// Deps are the outside things the server talks to, each behind an
// interface so tests run with fakes and no network.
type Deps struct {
	Log   *slog.Logger
	Clock clock.Clock
	// AppleKeys fetches Apple's key set and Apple is its token endpoint.
	// Nil: the real HTTP client (never in tests).
	AppleKeys apple.KeyFetcher
	Apple     apple.API
	// Bucket is the object store. Nil: an in-memory one, for local runs
	// only; Start refuses that in prod.
	Bucket bucket.Store
	// Push sends notifications. Nil: the real APNs client when the key is
	// configured, else none (the jobs wait). Tests pass a fake.
	Push apns.Sender
	// ManualJobs stops the scheduler from running jobs on its own; tests
	// run them by name.
	ManualJobs bool
	// Hooks are the devices layer's parts of auth's transactions.
	Hooks auth.Hooks
	// Mail sends email sign-in codes. Nil: from the config (Resend, the
	// log, or off). Tests pass a mail.Recorder.
	Mail mail.Sender
	// ClaimResolvers answer site claims' DNS checks. Nil: the three public
	// DNS-over-HTTPS resolvers (never in tests).
	ClaimResolvers []claims.Resolver
}

// App is a running server.
type App struct {
	cfg    config.Config
	deps   Deps
	Pool   *pgxpool.Pool
	Health *health.Health
	Stats  *httpx.Stats
	Web    *web.Site
	Auth   *auth.Service
	Devs   *devices.Service
	Cmts   *comments.Service
	Claims *claims.Service
	Near   *nearby.Service
	AIRep  *aireports.Service
	Notes  *notices.Service
	Jobs   *jobs.Runner
	// Patterns are the API routes' patterns, in the order routes() made
	// them (the banned-session test walks them).
	Patterns []string

	apiLn    net.Listener
	healthLn net.Listener
	servers  []*http.Server
	api      atomic.Pointer[http.Handler]

	// streamCtx ends when shutdown begins, so long-lived requests (the
	// event stream) finish before the listeners drain.
	streamCtx    context.Context
	streamCancel context.CancelFunc
	bgCancel     context.CancelFunc
	bgCtx        context.Context
	// startCode is the readiness code that keeps the API closed, if any.
	startCode atomic.Pointer[string]
	bg        sync.WaitGroup
	closeOnce sync.Once
	closeErr  error
}

// Start opens the listeners (health first, answering in every state),
// connects the pool, runs the migrations, then opens the API.
func Start(ctx context.Context, cfg config.Config, deps Deps) (*App, error) {
	if deps.Log == nil {
		deps.Log = slog.Default()
	}
	if deps.Clock == nil {
		deps.Clock = clock.System{}
	}
	// Every setting that can fail is checked before the database is
	// touched (N1): a start that fails after the migrations leaves the old
	// build serving a schema it can no longer start on.
	if (cfg.AppleKeyPEM != "" && cfg.AppleKey == nil) || (cfg.APNs.KeyPEM != "" && cfg.APNs.Key == nil) {
		return nil, errors.New("app: the .p8 keys were not parsed; build the config with config.Load")
	}
	if cfg.Env == "prod" && deps.Bucket == nil {
		return nil, errors.New("app: prod needs a bucket")
	}
	if len(cfg.BlockedWords.Entries) == 0 {
		return nil, errors.New("app: no word list; build the config with config.Load (or set BlockedWords)")
	}
	a := &App{cfg: cfg, deps: deps, Health: health.New(), Stats: &httpx.Stats{}}
	a.streamCtx, a.streamCancel = context.WithCancel(context.Background())

	var err error
	if a.apiLn, err = net.Listen("tcp", cfg.Addr); err != nil {
		return nil, err
	}
	if cfg.HealthAddr != "" {
		if a.healthLn, err = net.Listen("tcp", cfg.HealthAddr); err != nil {
			_ = a.apiLn.Close()
			return nil, err
		}
		a.serve(a.healthLn, a.healthMux(http.HandlerFunc(httpx.NotFound)))
	}
	// The API listener serves health at once; API routes answer 503 until
	// the pool and the schema are ready.
	a.serve(a.apiLn, a.healthMux(http.HandlerFunc(a.gate)))

	a.Pool, err = db.Open(ctx, cfg.DatabaseURL, cfg.DBMaxConns)
	if err != nil {
		_ = a.Close(context.Background())
		return nil, err
	}
	migrations, err := db.Migrations()
	if err == nil {
		err = db.Migrate(ctx, a.Pool, migrations)
	}
	if err != nil {
		_ = a.Close(context.Background())
		return nil, err
	}

	if err := a.buildAuth(); err != nil {
		_ = a.Close(context.Background())
		return nil, err
	}
	a.Health.Register(health.DBCheck(a.Pool))
	a.Health.Register(a.Jobs.HealthCheck(deps.Clock.Now()))
	a.Health.Register(health.ErrorsCheck(a.Stats, deps.Clock.Now))
	a.Health.Register(a.Devs.ObjectsCheck())
	a.Health.Register(a.Devs.PushCheck())
	a.Health.Register(pushOffCheck(cfg.Env, a.Devs.Push != nil))
	a.Health.Register(health.DiskCheck(a.Pool, cfg.DBVolumeBytes))
	a.Health.Register(health.ArchiveCheck(a.Pool))
	a.Health.Register(a.Devs.DeletesCheck())
	a.Health.Register(a.Devs.StorageCheck())
	a.Health.Register(a.Devs.HistoryCheck())
	a.Health.Register(a.Auth.CapCheck())
	a.Health.Register(a.Auth.EmailBudgetCheck())
	a.Health.Register(a.Auth.CreationsCheck())
	if !deps.ManualJobs {
		// Not in tests: they set the fake bucket's failure hooks while the
		// health loop would be reading them.
		a.Health.Register(health.Consecutive("bucket", 3, func(ctx context.Context) error {
			_, err := a.deps.Bucket.List(ctx, "banned/")
			return err
		}))
	}

	bgCtx, cancel := context.WithCancel(context.Background())
	a.bgCancel, a.bgCtx = cancel, bgCtx
	// The database is checked before anything serves (operations 7.3): a
	// restore step runs here; another database without the runbook's id
	// keeps the listener closed, and /readyz says why.
	a.Health.Register(func(context.Context) []string {
		if code := a.startCode.Load(); code != nil && *code != "" {
			return []string{*code}
		}
		return nil
	})
	a.bg.Add(1)
	go func() {
		defer a.bg.Done()
		a.Health.Run(bgCtx)
	}()
	code, err := a.checkDatabase(ctx)
	if code == "" && err != nil {
		_ = a.Close(context.Background())
		return nil, err
	}
	if code != "" {
		a.startCode.Store(&code)
		a.Health.Evaluate(ctx)
		deps.Log.Error("start", slog.String("kind", code))
		if code == codeRestoreFail {
			// Retried every 60 seconds; it never serves in between.
			a.bg.Add(1)
			go func() {
				defer a.bg.Done()
				for {
					select {
					case <-bgCtx.Done():
						return
					case <-time.After(restoreRetry):
					}
					code, _ := a.checkDatabase(bgCtx)
					a.startCode.Store(&code)
					if code == "" {
						a.open(bgCtx)
						a.Health.Evaluate(bgCtx)
						return
					}
				}
			}()
		}
		return a, nil
	}
	a.open(ctx)
	return a, nil
}

// open starts the stream hub, opens the API and starts the jobs and the
// push worker. It runs once the database is known to be the right one.
func (a *App) open(ctx context.Context) {
	cfg, deps, bgCtx := a.cfg, a.deps, a.bgCtx
	a.Health.Register(a.Devs.Hub.HealthCheck())
	a.bg.Add(1)
	go func() {
		defer a.bg.Done()
		a.Devs.Hub.Run(bgCtx)
	}()
	// The API opens once the hub listens, so no stream starts deaf. If the
	// hub is slow the API opens anyway: streams re-read on their own timer.
	select {
	case <-a.Devs.Hub.Ready():
	case <-time.After(10 * time.Second):
	case <-ctx.Done():
	}

	mw := &httpx.Middleware{Log: deps.Log, Now: deps.Clock.Now, Stats: a.Stats, TrustProxy: cfg.TrustProxyHeader,
		TrustCloudflare: cfg.TrustCloudflare}
	var h http.Handler = mw.Wrap(a.routes())
	a.api.Store(&h)
	a.Health.APIOpen()

	if !deps.ManualJobs {
		// The push worker; tests send by hand.
		a.bg.Add(1)
		go func() {
			defer a.bg.Done()
			a.Devs.RunPush(bgCtx)
		}()
		// The countdown worker, apart, so a fan-out never holds up messages.
		a.bg.Add(1)
		go func() {
			defer a.bg.Done()
			a.Devs.RunCountdowns(bgCtx)
		}()
	}
	a.bg.Add(1)
	go func() {
		defer a.bg.Done()
		if !deps.ManualJobs {
			a.Jobs.Run(bgCtx)
		}
	}()
}

// Addr is the API listener's address (useful with port 0 in tests).
func (a *App) Addr() string { return a.apiLn.Addr().String() }

// HealthAddr is the health listener's address: the API's unless a separate
// one is configured.
func (a *App) HealthAddr() string {
	if a.healthLn != nil {
		return a.healthLn.Addr().String()
	}
	return a.Addr()
}

func (a *App) healthMux(rest http.Handler) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", a.Health.Healthz)
	mux.HandleFunc("GET /readyz", a.Health.Readyz)
	mux.HandleFunc("GET /startz", a.Health.Startz)
	mux.Handle("/", rest)
	return mux
}

// gate passes requests to the API once it is open.
func (a *App) gate(w http.ResponseWriter, r *http.Request) {
	if h := a.api.Load(); h != nil {
		(*h).ServeHTTP(w, r)
		return
	}
	w.Header().Set("Retry-After", "1")
	httpx.WriteError(w, r, httpx.ErrUnavailable)
}

func (a *App) serve(ln net.Listener, h http.Handler) {
	var protocols http.Protocols
	protocols.SetHTTP1(true)
	// Railway's edge speaks HTTP/1.1 or cleartext HTTP/2 to the service;
	// TLS ends at the edge.
	protocols.SetUnencryptedHTTP2(true)
	srv := &http.Server{
		Handler:           h,
		Protocols:         &protocols,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       60 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    16 << 10,
		ErrorLog:          log.New(transportLog{a.deps.Log}, "", 0),
	}
	a.servers = append(a.servers, srv)
	a.bg.Add(1)
	go func() {
		defer a.bg.Done()
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			a.deps.Log.Error("listener stopped", slog.String("kind", "serve"))
		}
	}()
}

// StreamContext ends when shutdown begins. Long-lived handlers select on it.
func (a *App) StreamContext() context.Context { return a.streamCtx }

// Close shuts down gracefully: readiness fails first, streams are told to
// end, in-flight requests get until ctx is done, then the pool closes.
func (a *App) Close(ctx context.Context) error {
	a.closeOnce.Do(func() {
		a.Health.APIClosed()
		a.streamCancel()
		var wg sync.WaitGroup
		errs := make([]error, len(a.servers))
		for i, srv := range a.servers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if err := srv.Shutdown(ctx); err != nil {
					errs[i] = err
					_ = srv.Close()
				}
			}()
		}
		wg.Wait()
		if a.bgCancel != nil {
			a.bgCancel()
		}
		a.bg.Wait()
		if a.Pool != nil {
			a.Pool.Close()
		}
		a.closeErr = errors.Join(errs...)
	})
	return a.closeErr
}

// Run starts the server and blocks until ctx is done, then shuts down
// within the configured grace period.
func Run(ctx context.Context, cfg config.Config, deps Deps) error {
	a, err := Start(ctx, cfg, deps)
	if err != nil {
		return err
	}
	a.deps.Log.Info("serving", slog.String("env", cfg.Env))
	<-ctx.Done()
	a.deps.Log.Info("shutting down")
	sctx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownGrace)
	defer cancel()
	return a.Close(sctx)
}

// transportLog receives net/http's own diagnostics. Their text carries peer
// addresses and request fragments, which the logs must never hold
// (operations 9.4), so only a fixed class is logged.
type transportLog struct{ log *slog.Logger }

var transportClasses = []struct{ marker, class string }{
	{"TLS handshake", "tls_handshake"},
	{"http2:", "http2"},
	{"panic serving", "panic"},
	{"superfluous response.WriteHeader", "superfluous_write_header"},
	{"Accept error", "accept"},
	{"URL query contains semicolon", "query_semicolon"},
}

func (t transportLog) Write(p []byte) (int, error) {
	class := "other"
	for _, c := range transportClasses {
		if bytes.Contains(p, []byte(c.marker)) {
			class = c.class
			break
		}
	}
	t.log.Warn("transport", slog.String("kind", class))
	return len(p), nil
}

// unconfiguredApple answers every call with an error: without the Sign in
// with Apple key no code can be exchanged, so Apple accounts cannot be
// created or linked, and nothing is revoked.
type unconfiguredApple struct{}

var errAppleNotConfigured = errors.New("apple: PLAIN_APPLE_* is not set")

func (unconfiguredApple) ExchangeCode(context.Context, string, string) (*apple.Exchange, error) {
	return nil, errAppleNotConfigured
}
func (unconfiguredApple) Revoke(context.Context, string, string) error { return errAppleNotConfigured }

func (a *App) buildAuth() error {
	cfg, deps := a.cfg, a.deps
	if deps.Bucket == nil {
		if cfg.Env == "prod" {
			return errors.New("app: prod needs a bucket")
		}
		deps.Log.Warn("bucket: in memory; local runs only")
		deps.Bucket = bucket.NewMemory(deps.Clock.Now)
	}
	httpClient := &http.Client{Timeout: 15 * time.Second}
	real := &apple.HTTPClient{BaseURL: apple.Issuer, HTTP: httpClient, TeamID: cfg.AppleTeamID, KeyID: cfg.AppleKeyID, Now: deps.Clock.Now}
	if deps.AppleKeys == nil {
		deps.AppleKeys = real
	}
	if deps.Apple == nil {
		deps.Apple = unconfiguredApple{}
		if cfg.AppleKey != nil {
			// Parsed by config.Load, before the migrations (N1).
			real.Key = cfg.AppleKey
			deps.Apple = real
		}
	}
	if deps.Hooks == nil {
		deps.Hooks = auth.NoHooks{}
	}
	if deps.Mail == nil {
		switch cfg.Mail {
		case "resend":
			deps.Mail = mail.Resend{APIKey: cfg.ResendAPIKey, From: cfg.MailFrom}
		case "log":
			deps.Mail = mail.Log{Log: deps.Log}
		default:
			deps.Mail = mail.Off{}
		}
	}
	a.Jobs = jobs.New(a.Pool, deps.Clock, deps.Log)
	a.Auth = &auth.Service{
		Pool: a.Pool, Clock: deps.Clock, Log: deps.Log,
		Cfg: auth.Config{Env: cfg.Env, AppleAudiences: cfg.AppleAudiences,
			Passkey:      webauthn.Params{RPID: cfg.PasskeyRPID, Origin: cfg.PasskeyOrigin},
			TombstoneKey: cfg.TombstoneKey, RateKey: cfg.RateKey, DevAuthSecret: cfg.DevAuthSecret,
			MailDomain: mailDomain(cfg), MailDailyBudget: cfg.MailDailyBudget, Review: reviewSignIns(cfg),
			TeamAccount: cfg.Team.Account, TeamSecretHash: auth.TeamSecretHash(cfg.Team.Secret),
			AgentAccount: cfg.Agent.Account, AgentSecretHash: cfg.Agent.SecretHash,
			TeamProvider: cfg.Team.Provider, TeamProcessors: cfg.Team.Processors},
		Keys: apple.NewKeyCache(deps.AppleKeys, deps.Clock.Now), Apple: deps.Apple,
		Bucket: deps.Bucket, Hooks: deps.Hooks, Mail: deps.Mail,
		Sleep: func(ctx context.Context, d time.Duration) {
			select {
			case <-ctx.Done():
			case <-time.After(d):
			}
		},
		WakeRevocations: func() { a.Jobs.Wake("apple_revocations") },
		WakeDeletes:     func() { a.Jobs.Wake("finish_deletes") },
	}
	if deps.Push == nil && cfg.APNs.Key != nil {
		// The key and the ids were checked by config.Load (N1), so this
		// cannot fail after the migrations ran.
		client, err := apns.New(apns.Config{TeamID: cfg.APNs.TeamID, KeyID: cfg.APNs.KeyID, Key: cfg.APNs.Key, Now: deps.Clock.Now})
		if err != nil {
			return err
		}
		deps.Push = client
	}
	publishCap := cfg.CountdownPublishConcurrency
	if publishCap <= 0 {
		publishCap = config.DefaultCountdownPublishConcurrency(a.Pool.Config().MaxConns)
	}
	poolMax := int(a.Pool.Config().MaxConns)
	if poolMax < 4 || publishCap < 1 || publishCap > poolMax-2 {
		return fmt.Errorf("app: PLAIN_COUNTDOWN_PUBLISH_CONCURRENCY (%d) is invalid for PLAIN_DB_MAX_CONNS (%d): pool must be at least 4 and leave 2 connections for the scheduler and normal queries", publishCap, poolMax)
	}
	a.Devs = &devices.Service{Pool: a.Pool, Clock: deps.Clock, Log: deps.Log, Auth: a.Auth, Shutdown: a.streamCtx,
		Bucket: deps.Bucket, Push: deps.Push, PushTopic: cfg.APNs.Topic, JoinBase: "https://" + cfg.WebHost,
		StorageBudget:               cfg.StorageBudgetBytes,
		History:                     devices.HistoryCaps{ReadAccount: cfg.HistoryReadAccountBytes, ReadTotal: cfg.HistoryReadTotalBytes},
		CountdownPublishConcurrency: publishCap}
	a.Auth.NotifyDeletes = a.Devs.NotifyDeletes
	a.Auth.ProfileStep = a.Devs.ProfileChanged
	// The hub's listening connection is its own, never one of the pool's.
	a.Devs.Hub = devices.NewHub(func(ctx context.Context) (*pgx.Conn, error) {
		return pgx.ConnectConfig(ctx, a.Pool.Config().ConnConfig.Copy())
	}, deps.Log)
	// Site Comments: the same binary and database (site-comments §11).
	a.Auth.BanStep, a.Auth.UnbanStep = func(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error {
		if err := comments.BanTx(ctx, tx, account, already); err != nil {
			return err
		}
		// Countdowns (plan P10): a banned sender's cards end at once.
		if err := a.Devs.BanCountdowns(ctx, tx, account, already); err != nil {
			return err
		}
		// Site claims: the account holds nothing from now on.
		return a.Claims.BanTx(ctx, tx, account)
	}, comments.UnbanTx
	a.Cmts = comments.New(a.Pool, deps.Clock, deps.Log, a.Auth, cfg.RateKey, cfg.BlockedWords)
	a.Cmts.OwnerPush = a.Devs.OwnerReportPush
	// Handles are public (Site Comments, /@handle): the same word list
	// refuses them (App Review 1.2, audit A6).
	a.Auth.HandleBlocked = a.Cmts.BlockedHandle
	a.Jobs.Add(jobs.Job{Name: "expire_comments", Interval: 24 * time.Hour, Run: a.Cmts.Expire})
	// Site claims (docs/research/site-claim-design.md).
	checker := claims.NewChecker(deps.Clock.Now)
	if deps.ClaimResolvers != nil {
		checker.Resolvers = deps.ClaimResolvers
	}
	a.Claims = &claims.Service{Pool: a.Pool, Clock: deps.Clock, Log: deps.Log, Auth: a.Auth, Checker: checker,
		ValidKey: comments.ValidKey, NewValue: claims.NewValue, Jitter: claims.Jitter}
	a.Devs.ClaimsDelete = a.Claims.DeleteAccountTx
	a.Jobs.Add(jobs.Job{Name: "check_site_claims", Interval: time.Minute, Leased: true, Run: a.Claims.Run})
	a.Jobs.Add(jobs.Job{Name: "reconcile_site_claims", Interval: time.Hour, Run: a.Claims.Reconcile})
	a.Jobs.Add(jobs.Job{Name: "sweep_site_claims", Interval: 24 * time.Hour, Run: a.Claims.Sweep})
	// People Nearby (docs/research/nearby.md): tokens live minutes; the sweep keeps the table small.
	a.Near = &nearby.Service{Pool: a.Pool, Clock: deps.Clock, Auth: a.Auth, RateKey: cfg.RateKey}
	a.Jobs.Add(jobs.Job{Name: "expire_nearby", Interval: 10 * time.Minute, Run: a.Near.Expire})
	// AI summary reports (docs/privacy.md, "Reporting a summary"): anonymous, 90 days.
	a.AIRep = &aireports.Service{Pool: a.Pool, Clock: deps.Clock, Log: deps.Log, RateKey: cfg.RateKey, OwnerPush: a.Devs.OwnerReportPush}
	a.Health.Register(a.AIRep.CapCheck())
	a.Jobs.Add(jobs.Job{Name: "expire_ai_reports", Interval: 24 * time.Hour, Run: a.AIRep.Expire})
	if _, none := deps.Hooks.(auth.NoHooks); none {
		// The devices layer is auth's hooks unless a test replaced them.
		a.Auth.Hooks = a.Devs
	}
	for _, j := range a.Auth.Jobs() {
		a.Jobs.Add(j)
	}
	a.Jobs.Add(jobs.Job{Name: "retire_prekeys", Interval: time.Minute, Run: a.Devs.RetirePrekeys})
	a.Jobs.Add(jobs.Job{Name: "tick", Interval: time.Minute, Run: a.tick})
	a.Jobs.Add(jobs.Job{Name: "attachments", Interval: time.Minute, Run: a.Devs.RunAttachments})
	a.Jobs.Add(jobs.Job{Name: "assemble", Interval: time.Minute, Leased: true, Run: a.Devs.Assemble})
	a.Devs.PartsWhole = func() { a.Jobs.Wake("assemble") }
	a.Devs.PartsDone = func() { a.Jobs.Wake("attachment_parts") }
	a.Jobs.Add(jobs.Job{Name: "attachment_parts", Interval: time.Minute, Leased: true, Run: a.Devs.ClearParts})
	a.Jobs.Add(jobs.Job{Name: "sweep", Interval: 24 * time.Hour, Run: a.Devs.Sweep})
	a.Jobs.Add(jobs.Job{Name: "expire_history", Interval: 24 * time.Hour, Run: a.Devs.ExpireHistory})
	a.Jobs.Add(jobs.Job{Name: "expire_queue", Interval: 10 * time.Minute, Run: a.Devs.ExpireQueue})
	a.Jobs.Add(jobs.Job{Name: "expire_ended_sessions", Interval: 24 * time.Hour, Run: a.Auth.SweepEnded})
	a.Jobs.Add(jobs.Job{Name: "start_fresh_mail", Interval: time.Minute, Run: a.Auth.SendStartFreshMail})
	a.Jobs.Add(jobs.Job{Name: "expire_joins", Interval: time.Minute, Run: a.Devs.ExpireJoins})
	a.Devs.OnReplaced = func() { a.Jobs.Wake("start_fresh_mail") }
	a.Jobs.Add(jobs.Job{Name: "expire_keys", Interval: 24 * time.Hour, Run: func(ctx context.Context) error {
		if _, err := a.Pool.Exec(ctx, `DELETE FROM idempotency_keys WHERE created_at < $1`, deps.Clock.Now().Add(-24*time.Hour)); err != nil {
			return err
		}
		if err := a.Devs.ExpireUnread(ctx); err != nil {
			return err
		}
		if err := a.Devs.ExpireUploadCounters(ctx); err != nil {
			return err
		}
		return a.Devs.ExpireDedup(ctx)
	}})
	a.Jobs.Add(jobs.Job{Name: "expire_push", Interval: time.Hour, Run: func(ctx context.Context) error {
		if err := a.Devs.ExpirePush(ctx); err != nil {
			return err
		}
		return a.Devs.ExpireVisible(ctx)
	}})
	// Countdowns tier B (devices/countdowns.go): rows and channels past their 8 hours.
	a.Jobs.Add(jobs.Job{Name: "countdown_sweep", Interval: 10 * time.Minute, Run: a.Devs.SweepCountdowns})
	a.Jobs.Add(jobs.Job{Name: "countdown_reconcile", Interval: 6 * time.Hour, Run: a.Devs.ReconcileChannels})
	a.Jobs.Add(jobs.Job{Name: "report_reminder", Interval: time.Hour, Run: a.Devs.RemindReports})
	// The decisions' repair first: a ban a previous build made during a
	// deploy holds its reports (KeepReports) before the purge can take them.
	a.Jobs.Add(jobs.Job{Name: "expire_reports", Interval: 24 * time.Hour, Run: func(ctx context.Context) error {
		if _, err := comments.BackfillDecisions(ctx, a.Pool, deps.Clock.Now()); err != nil {
			return err
		}
		return a.Devs.ExpireReports(ctx)
	}})
	// Report alerts and the automatic hold (moderation §6.1a, §5.5).
	rules := cfg.ReportAlerts
	if rules == (config.ReportAlerts{}) {
		rules = config.DefaultReportAlerts()
	}
	alerts := &reportalerts.Service{Pool: a.Pool, Clock: deps.Clock, Log: deps.Log, Mail: deps.Mail, Rules: rules}
	_, off := deps.Mail.(mail.Off)
	_, logged := deps.Mail.(mail.Log)
	switch {
	case cfg.ReportAlertEmail == "":
		deps.Log.Info("report alerts: no email (PLAIN_REPORT_ALERT_EMAIL is not set); see plain-server reports summary")
	case off || logged:
		// Log mode sends nothing: alerts would be marked sent unseen.
		deps.Log.Warn("report alerts: no email (PLAIN_MAIL is off or log)")
	default:
		alerts.To = cfg.ReportAlertEmail
		deps.Log.Info("report alerts: email on")
	}
	a.Cmts.Hold = alerts.HoldRule()
	wake := func() { a.Jobs.Wake("report_alerts") }
	a.Cmts.ReportStored, a.Devs.ReportStored, a.AIRep.ReportStored = wake, wake, wake
	a.Jobs.Add(jobs.Job{Name: "report_alerts", Interval: time.Minute, Run: alerts.Alert})
	a.Jobs.Add(jobs.Job{Name: "report_digest", Interval: time.Hour, Run: alerts.Digest})
	// Plain Team (docs/research/team-friend-design.md §7.1.4, §8.4): greetings queued again,
	// and the watchdog, by email through the report alerts' address and budget.
	a.Jobs.Add(jobs.Job{Name: "team_greetings", Interval: 10 * time.Minute, Run: a.Devs.RequeueGreetings})
	// Every existing account gets Plain Team (owner, 2026-12-16): the backfill each hour, within
	// its 200 a UTC day, for accounts seen in the last 14 days.
	a.Jobs.Add(jobs.Job{Name: "team_backfill", Interval: time.Hour, Run: a.Devs.BackfillJob})
	a.Jobs.Add(jobs.Job{Name: "team_watch", Interval: 5 * time.Minute, Run: alerts.TeamWatch(a.Devs.TeamProblems)})
	// Moderation notices (docs/research/mod-notices-design.md): decisions
	// are recorded and the app's routes, push and email are on.
	a.Notes = &notices.Service{Pool: a.Pool, Clock: deps.Clock, Log: deps.Log, Auth: a.Auth, RateKey: cfg.RateKey,
		Push: deps.Push, Topic: cfg.APNs.Topic, Mail: deps.Mail, WebHost: cfg.WebHost}
	a.Jobs.Add(jobs.Job{Name: "mod_notices", Interval: time.Minute, Run: a.Notes.Send})
	// The daily retention, then the backfill: what a previous build did
	// during a deploy (a ban, an unban, a hold or a removal without its
	// decision) is repaired within a day, with no step for the operator.
	a.Jobs.Add(jobs.Job{Name: "expire_mod_events", Interval: 24 * time.Hour, Run: func(ctx context.Context) error {
		if err := modevents.Expire(ctx, a.Pool, deps.Clock.Now()); err != nil {
			return err
		}
		if err := modevents.ForgetBanCounts(ctx, a.Pool); err != nil {
			return err
		}
		_, err := comments.BackfillDecisions(ctx, a.Pool, deps.Clock.Now())
		return err
	}})
	a.Jobs.Add(jobs.Job{Name: "expire_limits", Interval: time.Hour, Run: func(ctx context.Context) error {
		if err := a.Devs.ExpireTyping(ctx); err != nil {
			return err
		}
		return ratelimit.Sweep(ctx, a.Pool, deps.Clock.Now())
	}})
	a.deps = deps
	return nil
}

// pushOffCheck reports "apns_off" in prod while no push provider is
// configured (M32): config refuses to start prod without the key, so this
// is the second line, for a sender that failed to build or was left out.
func pushOffCheck(env string, configured bool) health.Check {
	return func(context.Context) []string {
		if env == "prod" && !configured {
			return []string{"apns_off"}
		}
		return nil
	}
}

// mailDomain is the host the sign-in email's code is bound to: the web
// host when routing by host, else the environment's own.
// reviewSignIns hands config's review sign-ins to auth.
func reviewSignIns(cfg config.Config) []auth.ReviewSignIn {
	var out []auth.ReviewSignIn
	for _, r := range cfg.Review {
		out = append(out, auth.ReviewSignIn{Role: r.Role, Email: r.Email, Code: r.Code})
	}
	return out
}

func mailDomain(cfg config.Config) string {
	if cfg.WebHost != "" {
		return cfg.WebHost
	}
	if cfg.Env == "dev" {
		return "dev.plainbrowser.com"
	}
	return "plainbrowser.com"
}
