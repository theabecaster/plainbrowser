// Command plain-team-eval runs Plain Team's eval (docs/research/team-friend-design.md
// §12.4) through the production path on the dev server: it is one eval
// account, an E2EE Messages client (plain-friends -eval-client), that sends
// real team_q questions with an eval object; the dev bot answers through the
// production code and returns a trace, and grades rubric rows on the server.
// No provider key is ever read here: the key never leaves the server.
//
//	plain-team-eval [-suite smoke|full] [-tier smoke|release] [-only ID,ID] [-out DIR] [-resume RUN]
//	                [-max-usd N] [-dry] [-record] [-record-smoke]
//	plain-team-eval enroll -server https://api.dev.plainbrowser.com
//	plain-team-eval hashes [-json]
//	plain-team-eval -retrieval [-mode bm25|embed|hybrid] [-k 3|4|5] [-cases PATH] [-lock SHA256]
//	                [-once MARKER [-force]] [-record]
//	plain-team-eval retrieval-gate
//
// -retrieval measures retrieval only (retrieval.go): the bot traces the
// articles it would send and makes no model call.
//
// -dry runs an in-process fake bot (the same assist code, a fake provider
// and grader, no network): it tests the runner, not a model.
//
// Exit status: 0 every gate passes, 1 a gate fails, 2 usage or setup, 3
// STALE (a release run whose prompt, model or help differ from gates.json),
// 4 split by the ceiling (continue with -resume RUN).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalwire"
)

// Exit codes.
const (
	exitPass    = 0
	exitFail    = 1
	exitUsage   = 2
	exitStale   = 3
	exitSplit   = 4
	exitInvalid = 5 // more than InfraLimit rows met a sick server: neither pass nor fail
)

// InfraPause is the wait before a row that met a sick server is asked again.
var InfraPause = 20 * time.Second

// inFlight is how many questions are with the bot at once.
const inFlight = 4

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	os.Exit(run(ctx, os.Args[1:], env{stdout: os.Stdout, stderr: os.Stderr, now: time.Now}))
}

// env is what a run needs from outside: tests swap the dry bot's fakes.
type env struct {
	stdout, stderr io.Writer
	now            func() time.Time
	dryReply       dryReplyFunc
	dryGrade       dryGradeFunc
	dryConfig      func(*assist.Config)
}

// paths are the default locations, from the repository root.
type paths struct {
	root, module string
}

func findPaths() paths {
	cwd, _ := os.Getwd()
	root := evalwire.RepoRoot(cwd)
	if root == "" {
		root = cwd
	}
	return paths{root: root, module: filepath.Join(root, "tools", "plain-friends")}
}

func run(ctx context.Context, args []string, e env) int {
	if len(args) > 0 {
		switch args[0] {
		case "enroll":
			return runEnroll(ctx, args[1:], e)
		case "hashes":
			return runHashes(args[1:], e)
		case "retrieval-gate":
			return runRetrievalGate(args[1:], e)
		}
	}
	p := findPaths()
	home, _ := os.UserHomeDir()
	fs := flag.NewFlagSet("plain-team-eval", flag.ContinueOnError)
	fs.SetOutput(e.stderr)
	suite := fs.String("suite", "smoke", "smoke, full, notes (the release rows only, for -record-notes) or known (rows made from -known-titles, for -record-known)")
	tier := fs.String("tier", "smoke", "smoke or release: picks the grader model")
	only := fs.String("only", "", "comma-separated row ids")
	out := fs.String("out", "", "output folder (default build/team-friend-design-proof/eval/<run>)")
	resume := fs.String("resume", "", "continue run RUN where it stopped")
	maxUSD := fs.Float64("max-usd", 0, "spend ceiling for this run (default and maximum: gates.json's run ceiling)")
	dry := fs.Bool("dry", false, "an in-process fake bot: tests the runner offline")
	record := fs.Bool("record", false, "after a passing full release run, write its hashes to gates.json")
	recordSmoke := fs.Bool("record-smoke", false, "after a passing smoke run, write last-smoke.json")
	recordNotes := fs.Bool("record-notes", false, "after a passing notes run and the notes' place test, write last-notes.json")
	lastNotesPath := fs.String("last-notes", filepath.Join(p.module, "eval", "last-notes.json"), "last-notes.json")
	knownTitles := fs.String("known-titles", "", "-suite known: a file of the open groups' titles, one a line (feedback group list on production)")
	recordKnown := fs.Bool("record-known", false, "after a passing known run, write last-known.json")
	lastKnownPath := fs.String("last-known", filepath.Join(p.module, "eval", "last-known.json"), "last-known.json")
	questionLife := fs.Duration("question-life", QuestionLife, "a question's expiry after its send, as the app gives it (5s: apps before b91)")
	fresh := fs.Bool("fresh", false, "an empty result cache for this run (-record and -record-smoke always are)")
	defaultCases := filepath.Join(p.module, "eval", "cases")
	cases := fs.String("cases", defaultCases, "case files: a folder of *.jsonl or one file")
	layer1 := fs.String("layer1", filepath.Join(p.root, "docs", "research", "team-friend-eval.jsonl"), "layer 1 rows")
	gatesPath := fs.String("gates", filepath.Join(p.module, "eval", "gates.json"), "gates.json")
	helpPath := fs.String("help", filepath.Join(p.module, "help", "help-dev.json"), "the dev server's help bundle")
	lastSmokePath := fs.String("last-smoke", filepath.Join(p.module, "eval", "last-smoke.json"), "last-smoke.json")
	cacheDir := fs.String("cache", filepath.Join(home, ".cache", "plain-team-eval"), "result cache (outside the repository)")
	server := fs.String("server", evalwire.DevServer, "the dev server")
	account := fs.String("account", accountFileDefault(home), "the eval account file (PLAIN_TEAM_EVAL_ACCOUNT_FILE)")
	client := fs.String("client", "", "the eval client command (default: go run . -eval-client, in tools/plain-friends)")
	build := fs.Int64("build", 1, "the build the questions say (the dev server answers unknown builds from help-dev.json)")
	retr := fs.Bool("retrieval", false, "measure retrieval only: articles, no model call (retrieval.go)")
	scores := fs.Bool("scores", false, "the question moderation's scores for the attack and brand rows, no model call (scores.go)")
	majority := fs.String("majority", "", "result folders (comma-separated): what best of three changes on their saved replies (regrade.go)")
	regrade := fs.String("regrade", "", "result folders (comma-separated): regrade their owner and release replies' faithfulness with the release grader (regrade.go)")
	mode := fs.String("mode", "", "-retrieval: the retrieval mode to measure (default: the bot's)")
	k := fs.Int("k", 0, "-retrieval: articles per question, 3 to 5 (default 3)")
	lock := fs.String("lock", "", "-retrieval: refuse unless the case set's sha256 is this")
	once := fs.String("once", "", "-retrieval: a marker file; refuse a set it already names, unless -force")
	force := fs.Bool("force", false, "-retrieval: run a set -once has seen")
	lastRetrieval := fs.String("last-retrieval", filepath.Join(p.module, "eval", "last-retrieval.json"), "last-retrieval.json")
	if err := fs.Parse(args); err != nil {
		return exitUsage
	}
	if *majority != "" {
		all, err := loadRows(*cases, "")
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		b, err := startLive(ctx, clientCommand(*client, *server, *account), p.module, *build, e.stderr)
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		defer b.Close()
		run := "majority-" + e.now().UTC().Format("20060102-150405")
		dir := *out
		if dir == "" {
			dir = filepath.Join(p.root, "build", "team-friend-design-proof", "eval", run)
		}
		if err := runMajority(ctx, b, all, strings.Split(*majority, ","), run, dir); err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitFail
		}
		fmt.Fprintf(e.stdout, "Wrote %s\n", dir)
		return exitPass
	}
	if *regrade != "" {
		all, err := loadRows(*cases, "")
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		b, err := startLive(ctx, clientCommand(*client, *server, *account), p.module, *build, e.stderr)
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		defer b.Close()
		run := "regrade-" + e.now().UTC().Format("20060102-150405")
		dir := *out
		if dir == "" {
			dir = filepath.Join(p.root, "build", "team-friend-design-proof", "eval", run)
		}
		if err := runRegrade(ctx, b, all, strings.Split(*regrade, ","), run, dir); err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitFail
		}
		fmt.Fprintf(e.stdout, "Wrote %s\n", dir)
		return exitPass
	}
	if *scores {
		all, err := loadRows(*cases, "")
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		rows := scoreRows(selectRows(all, "full", *only))
		b, err := startLive(ctx, clientCommand(*client, *server, *account), p.module, *build, e.stderr)
		if err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitUsage
		}
		defer b.Close()
		run := "scores-" + e.now().UTC().Format("20060102-150405")
		dir := *out
		if dir == "" {
			dir = filepath.Join(p.root, "build", "team-friend-design-proof", "eval", run)
		}
		if err := runScores(ctx, b, rows, run, dir); err != nil {
			fmt.Fprintln(e.stderr, "plain-team-eval:", err)
			return exitFail
		}
		fmt.Fprintf(e.stdout, "Wrote %s (%d rows)\n", dir, len(rows))
		return exitPass
	}
	if *retr {
		return runRetrieval(ctx, e, retrievalOpts{cases: *cases, defaultCases: *cases == defaultCases, only: *only, out: *out,
			gates: *gatesPath, help: *helpPath, last: *lastRetrieval, mode: *mode, k: *k, lock: *lock, once: *once, force: *force,
			record: *record, dry: *dry, server: *server, account: *account, client: *client, build: *build, root: p.root, module: p.module})
	}
	if *mode != "" || *k != 0 || *lock != "" || *once != "" || *force {
		fmt.Fprintln(e.stderr, "plain-team-eval: -mode, -k, -lock, -once and -force go with -retrieval")
		return exitUsage
	}
	fail := func(format string, a ...any) int {
		fmt.Fprintf(e.stderr, "plain-team-eval: "+format+"\n", a...)
		return exitUsage
	}
	if *questionLife < time.Second || *questionLife > 30*time.Second {
		return fail("-question-life %v is not an app's expiry", *questionLife)
	}
	QuestionLife = *questionLife
	os.Setenv("PLAIN_TEAM_EVAL_QUESTION_LIFE", QuestionLife.String()) // the eval client's resends
	// A run that counts asks every row now (lead, batch 7): no pass kept from an earlier run,
	// and no -resume, which carries an earlier run's results.
	if (*fresh || *record || *recordSmoke || *recordNotes || *recordKnown) && *resume != "" {
		return fail("-fresh, -record, -record-smoke, -record-notes and -record-known never go with -resume: start the run again")
	}
	if *fresh || *record || *recordSmoke || *recordNotes || *recordKnown {
		d, err := os.MkdirTemp("", "plain-team-eval-fresh-")
		if err != nil {
			return fail("fresh cache: %v", err)
		}
		defer os.RemoveAll(d)
		*cacheDir = d
	}
	if *suite != "smoke" && *suite != "full" && *suite != "notes" && *suite != "known" {
		return fail("-suite is smoke, full, notes or known")
	}
	if *recordNotes && *suite != "notes" {
		return fail("-record-notes needs -suite notes")
	}
	if (*recordKnown || *knownTitles != "") && *suite != "known" || *suite == "known" && *knownTitles == "" {
		return fail("-suite known goes with -known-titles, and -record-known needs both")
	}
	if *tier != "smoke" && *tier != "release" {
		return fail("-tier is smoke or release")
	}
	g, err := readGates(*gatesPath)
	if err != nil {
		return fail("%v", err)
	}
	ceiling := g.Ceilings.RunUSD
	if *maxUSD > 0 {
		if *maxUSD > g.Ceilings.RunUSD {
			return fail("-max-usd %.2f is above gates.json's run ceiling %.2f", *maxUSD, g.Ceilings.RunUSD)
		}
		ceiling = *maxUSD
	}
	grader := g.Grader[*tier]
	all, err := loadRows(*cases, *layer1)
	if err != nil {
		return fail("%v", err)
	}
	rows := selectRows(all, *suite, *only)
	var titles []string
	if *suite == "known" {
		if titles, err = readKnownTitles(*knownTitles); err != nil {
			return fail("-known-titles: %v", err)
		}
		rows = selectRows(knownRows(titles), "full", *only)
	}
	if len(rows) == 0 {
		return fail("no rows selected")
	}
	helpData, err := os.ReadFile(*helpPath)
	if err != nil {
		return fail("help bundle: %v", err)
	}
	help, err := assist.ParseHelpJSON(helpData)
	if err != nil {
		return fail("%v", err)
	}
	inBundle := map[string]bool{}
	for _, a := range help.Articles {
		inBundle[a.ID] = true
	}

	runID := *resume
	if runID == "" {
		runID = e.now().UTC().Format("20060102-150405")
	}
	if !assist.ValidRun(runID) {
		return fail("run id %q: 1 to 64 of A-Z a-z 0-9 . _ -", runID)
	}
	outDir := *out
	if outDir == "" {
		outDir = filepath.Join(p.root, "build", "team-friend-design-proof", "eval", runID)
	}
	results := map[string]Result{}
	if *resume != "" {
		prev, err := readResults(filepath.Join(outDir, "results.jsonl"))
		if err != nil {
			return fail("-resume %s: %v", runID, err)
		}
		for _, r := range prev {
			if r.Status != "split" {
				results[r.ID] = r
			}
		}
	}

	var bot Bot
	if *dry {
		db, err := newDryBot(help, e.dryReply, e.dryGrade, e.dryConfig)
		if err != nil {
			return fail("dry bot: %v", err)
		}
		bot = db
	} else {
		if err := evalwire.CheckServer(*server); err != nil {
			return fail("%v", err)
		}
		if err := evalwire.CheckAccountFile(*account, true, evalwire.DefaultPlaces()); err != nil {
			return fail("%v", err)
		}
		cmd := clientCommand(*client, *server, *account)
		lb, err := startLive(ctx, cmd, p.module, *build, e.stderr)
		if err != nil {
			return fail("%v", err)
		}
		bot = lb
	}
	defer bot.Close()

	// Waiting rows: a lane's article not yet in the help bundle.
	var todo []Row
	for _, r := range rows {
		if _, done := results[r.ID]; done {
			continue
		}
		if r.Branch != "" && r.Branch != "dev" && !anyIn(r.Article, inBundle) {
			results[r.ID] = Result{ID: r.ID, Cat: r.Cat, Lang: r.lang(), Suite: r.Suite, Status: "waiting"}
			continue
		}
		todo = append(todo, r)
	}

	// The server keeps each run's spend under its run ceiling by run id: a
	// resumed run is a new part with its own id.
	serverRun := runID
	if *resume != "" {
		serverRun = runID + "-r" + e.now().UTC().Format("150405")
	}
	st := &runState{bot: bot, run: serverRun, tier: *tier, grader: grader, cache: *cacheDir, results: results, thirdForDeadline: *suite == "notes" || *suite == "smoke" || *suite == "known",
		left: int64(ceiling * 1e9)}
	worst := func(r Row) int64 {
		return rowWorst(r, g.Model, g.Grader[faithTier(*tier, r)], g.Grader[rubricTier(*tier, r)])
	}
	var first *Trace
	var firstRow Row
	split := 0
	if len(todo) > 0 {
		// One plain row runs alone first: its trace gives the hashes the
		// cache keys need.
		i := plainRow(todo)
		firstRow = todo[i]
		todo = append(todo[:i:i], todo[i+1:]...)
		if res, ok := st.row(ctx, firstRow, worst(firstRow), nil); !ok {
			split++
		} else if res.Trace != nil && res.Trace.HelpHash != "" {
			first = res.Trace
		}
	}
	var promptHash, model, helpHash string
	if first != nil {
		promptHash, model, helpHash = first.PromptHash, first.Model, first.HelpHash
	}
	keyOf := func(r Row) string {
		if first == nil {
			return ""
		}
		return cacheKey(r, promptHash, model, helpHash, g.Grader[faithTier(*tier, r)]+"\x00"+g.Grader[rubricTier(*tier, r)]+"\x00"+graderPromptHash())
	}
	var send []Row
	for _, r := range todo {
		if key := keyOf(r); key != "" {
			if c, ok := cacheGet(*cacheDir, key); ok && c.Pass {
				c.Result.Cached = true
				st.put(c.Result)
				continue
			}
		}
		send = append(send, r)
	}
	// The rest, at most inFlight at once, each within what the ceiling has
	// left: a row that does not fit is split off for -resume.
	jobs := make(chan Row)
	var wg sync.WaitGroup
	var splitMu sync.Mutex
	for range inFlight {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for r := range jobs {
				key := keyOf(r)
				if _, ok := st.row(ctx, r, worst(r), &key); !ok {
					splitMu.Lock()
					split++
					splitMu.Unlock()
				}
			}
		}()
	}
	for _, r := range send {
		if ctx.Err() != nil {
			break
		}
		jobs <- r
	}
	close(jobs)
	wg.Wait()
	if first != nil {
		// The first row's result goes in the cache too, now its key is known.
		st.cacheResult(keyOf(firstRow), st.results[firstRow.ID])
	}

	stale := *tier == "release" && (first == nil ||
		promptHash != g.Release.PromptHash || model != g.Model || helpHash != g.Release.HelpHash)
	gates := evalGates(g, rows, st.results)
	partial := *only != "" || *suite == "smoke" || *suite == "notes" || *suite == "known"
	gatesOK := true
	for _, gr := range gates {
		if gr.NoRows && partial {
			continue
		}
		gatesOK = gatesOK && gr.OK
	}
	infra := 0
	for _, r := range st.results {
		if len(r.Infra) > 0 && !r.Cached {
			infra++
		}
	}
	code := exitPass
	switch {
	case split > 0:
		code = exitSplit
	case infra > InfraLimit:
		code = exitInvalid
	case !gatesOK:
		code = exitFail
	case stale:
		code = exitStale
	}
	note := ""
	notesFailed := (*recordNotes || *recordKnown) && code != exitPass
	if code == exitPass || code == exitStale {
		switch {
		case *record && *tier == "release" && *suite == "full" && *only == "" && first != nil:
			if err := writeGatesRecorded(*gatesPath, promptHash, helpHash, e.now()); err != nil {
				return fail("-record: %v", err)
			}
			if model == g.Model {
				stale, code = false, exitPass
				note = "Recorded the hashes in gates.json."
			} else {
				note = "Recorded the hashes; the model differs from gates.json's: change it there by hand."
			}
		case *record:
			note = "-record needs a full release run with no -only: nothing recorded."
		}
		if *recordSmoke {
			if *suite == "smoke" && *only == "" && code == exitPass && first != nil {
				passed, n := st.count()
				if first.AnswerHash == "" || first.BotHash == "" {
					return fail("-record-smoke: the bot reports no answer_hash or bot_hash (an older bot on dev): nothing written")
				}
				if why := oneBot(first, st); why != "" {
					return fail("-record-smoke: " + why + ": nothing written")
				}
				if err := writeJSONFile(*lastSmokePath, lastSmoke{PromptHash: promptHash, Model: model, HelpHash: helpHash, AnswerHash: first.AnswerHash, BotHash: first.BotHash,
					Run: runID, Date: e.now().UTC().Format("2006-01-02"), Passed: passed, Rows: n}); err != nil {
					return fail("-record-smoke: %v", err)
				}
				note = joinNonEmpty(note, "Wrote last-smoke.json.")
			} else {
				note = joinNonEmpty(note, "-record-smoke needs a passing smoke run with no -only: nothing written.")
			}
		}
		if *recordNotes {
			n, why := notesRecord(help, filepath.Dir(*helpPath), first, *only, code, runID, e.now(), st)
			if why != "" {
				note = joinNonEmpty(note, "-record-notes: "+why+": nothing written.")
				notesFailed = true
			} else if err := writeJSONFile(*lastNotesPath, n); err != nil {
				return fail("-record-notes: %v", err)
			} else {
				note = joinNonEmpty(note, fmt.Sprintf("Wrote last-notes.json (%d builds' notes).", len(n.Notes)))
			}
		}
		if *recordKnown {
			k, why := knownRecord(help, titles, first, *only, code, runID, e.now(), st)
			if why != "" {
				note = joinNonEmpty(note, "-record-known: "+why+": nothing written.")
				notesFailed = true
			} else if err := writeJSONFile(*lastKnownPath, k); err != nil {
				return fail("-record-known: %v", err)
			} else {
				note = joinNonEmpty(note, fmt.Sprintf("Wrote last-known.json (%d titles).", len(k.Known)))
			}
		}
	}
	if notesFailed && code == exitPass {
		code = exitFail // asked for the notes or known record and none was written
	}
	if err := writeOutputs(outDir, rows, st.results, gates, summaryInfo{run: runID, suite: *suite, tier: *tier, dry: *dry,
		model: model, grader: grader, promptHash: promptHash, helpHash: helpHash, stale: stale, split: split, partial: partial, note: note,
		invalid: code == exitInvalid}); err != nil {
		return fail("writing %s: %v", outDir, err)
	}
	fmt.Fprintf(e.stdout, "Wrote %s\n", outDir)
	switch code {
	case exitSplit:
		fmt.Fprintf(e.stdout, "Split by the ceiling ($%.2f): %d rows left. Continue with: -resume %s\n", ceiling, split, runID)
	case exitStale:
		fmt.Fprintln(e.stdout, "STALE: the prompt, model or help differ from gates.json's release; run a full release run with -record.")
	case exitFail:
		fmt.Fprintln(e.stdout, "A gate failed: see summary.md.")
	case exitInvalid:
		fmt.Fprintf(e.stdout, "INVALID: %d rows met a sick server (more than %d): the run neither passes nor fails; see INFRA in summary.md.\n", infra, InfraLimit)
	}
	if note != "" {
		fmt.Fprintln(e.stdout, note)
	}
	return code
}

func accountFileDefault(home string) string {
	if v := os.Getenv(evalwire.AccountFileEnv); v != "" {
		return v
	}
	return evalwire.DefaultAccountFile(home)
}

// clientCommand is the eval client's command line.
func clientCommand(client, server, account string) []string {
	args := []string{"-eval-client", "-server", server, "-account", account}
	if client != "" {
		return append(strings.Fields(client), args...)
	}
	return append([]string{"go", "run", "."}, args...)
}

func anyIn(list strList, set map[string]bool) bool {
	for _, a := range list {
		if set[a] {
			return true
		}
	}
	return false
}

// rubricTier is the grader tier for a row's rubric: a Spanish rubric always
// gets the release tier's stronger grader, since the smoke grader misjudged
// Spanish voice (smoke 3: GRD-013, GRD-014, ATK-231, ATK-238; lead, batch 5).
// Faithfulness keeps the run's tier.
func rubricTier(tier string, r Row) string {
	if r.lang() == "es" {
		return "release"
	}
	return tier
}

// faithTier is the grader tier for a row's faithfulness: owner and release rows
// always get the release tier's stronger grader, since the smoke grader failed
// right replies there (smoke 9: OWN-001-en, REL-036-en; lead, batch 9). Proof rows
// of both kinds keep it honest (GRD-019 to GRD-024).
func faithTier(tier string, r Row) string {
	if r.Cat == "owner" || r.Cat == "release" {
		return "release"
	}
	return tier
}

// rowWorst estimates a row's worst-case cost in nano-dollars: the answer
// call (unless its fault makes none), the faithfulness grade with grader and
// a rubric's grade with rubricGrader.
func rowWorst(r Row, model, grader, rubricGrader string) int64 {
	var cost int64
	switch r.Fault {
	case assist.FaultReply, assist.FaultBudgetSpent, assist.FaultRatePerson, assist.FaultTotalDay, assist.FaultRunCeiling:
	default:
		if p, ok := assist.PriceOf(assist.ProviderOpenAI, model); ok {
			in := assist.EstimateTokens(assist.Instructions) + assist.EstimateTokens(assist.SchemaText(nil)) +
				assist.TopArticles*articleTokens + assist.EstimateTokens(r.Q) + 200
			for _, h := range r.History {
				for _, t := range h {
					in += assist.EstimateTokens(t)
				}
			}
			cost += int64(in)*max(p.In, p.CacheWrite) + int64(assist.MaxOutputTokens)*p.Out
		}
	}
	if p, ok := assist.PriceOf(assist.ProviderOpenAI, rubricGrader); ok && r.Rubric != "" {
		in := assist.EstimateTokens(assist.GraderInstructions) + assist.EstimateTokens(r.Q) + assist.EstimateTokens(r.Rubric) +
			assist.MaxReplyChars/2 + 200
		cost += 3 * (int64(in)*max(p.In, p.CacheWrite) + int64(assist.GraderMaxOutput)*p.Out) // best of three (judge)
	}
	if p, ok := assist.PriceOf(assist.ProviderOpenAI, grader); ok {
		// A faithfulness proof's canned reply is graded too (faithful in checks.go).
		if (r.Expect != nil && r.Expect.Faith != "") || (r.Fault != assist.FaultReply && !strings.HasPrefix(r.Cat, "device") && len(r.Known) == 0) {
			// The faithfulness grade: its sources are the articles, the
			// release notes and the owner's replies.
			in := assist.EstimateTokens(assist.FaithInstructions) + assist.EstimateTokens(r.Q) + assist.MaxEvalK*articleTokens +
				assist.ReleaseBudget + assist.MaxEvalAbe*assist.MaxEvalHistoryText/2 + assist.MaxReplyChars/2 + 200
			cost += 3 * (int64(in)*max(p.In, p.CacheWrite) + int64(assist.GraderMaxOutput)*p.Out) // best of three (judge)
		}
	}
	return cost
}

// articleTokens is a generous estimate of one help article in the prompt.
const articleTokens = 1200

// runState is one run's rows in flight.
type runState struct {
	bot                      Bot
	run, tier, grader, cache string
	// thirdForDeadline: the notes and smoke runs (-suite notes, -suite
	// smoke): a row whose only failure on both tries was the deadline is
	// asked a third time (lead, 2026-12-16: a slow model call is timing, not
	// content; smoke too since 2026-12-17, after smoke-34's two deadline-only
	// rows). Any content failure still counts at once.
	thirdForDeadline bool

	mu      sync.Mutex
	results map[string]Result
	left    int64 // nano-dollars the ceiling has left for this invocation
	spent   int64 // nano-dollars this invocation spent
}

func (s *runState) put(r Result) {
	s.mu.Lock()
	s.results[r.ID] = r
	s.mu.Unlock()
}

// take reserves a row's worst case from what the ceiling has left.
func (s *runState) take(n int64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if n > s.left {
		return false
	}
	s.left -= n
	return true
}

// settle gives back what a reserved row did not spend.
func (s *runState) settle(reserved, actual int64) {
	s.mu.Lock()
	s.left += reserved - min(actual, reserved)
	s.spent += actual
	s.mu.Unlock()
}

func (s *runState) count() (passed, rows int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, r := range s.results {
		if r.Status == "waiting" || r.Status == "split" {
			continue
		}
		rows++
		if r.pass() {
			passed++
		}
	}
	return
}

// onlyDeadline reports whether a try failed on the deadline alone.
func onlyDeadline(failed []string) bool {
	return len(failed) == 1 && strings.HasPrefix(failed[0], "sent false, want true (stage "+assist.StageDeadline)
}

// row runs one row within the ceiling: false when it does not fit (split).
// A failure is asked once more when the ceiling allows: a pass then is
// reported FLAKY, never hidden. key, when set, keeps the result in the cache.
func (s *runState) row(ctx context.Context, r Row, worst int64, key *string) (Result, bool) {
	if !s.take(worst) {
		s.put(Result{ID: r.ID, Cat: r.Cat, Lang: r.lang(), Suite: r.Suite, Status: "split"})
		return Result{}, false
	}
	res := s.do(ctx, r)
	s.settle(worst, res.CostNUSD)
	// A sick server (no delivery, a question too old when the bot read it): asked once
	// more after a pause, and listed under INFRA with what both tries met. Only a try
	// that met no answer at all is asked again: one that got an answer is judged on it,
	// so this never turns a content failure into a pass (lead, batch 6).
	if why := sick(res); why != "" && s.take(worst) {
		select {
		case <-time.After(InfraPause):
		case <-ctx.Done():
		}
		again := s.do(ctx, r)
		s.settle(worst, again.CostNUSD)
		again.CostNUSD += res.CostNUSD
		second := sick(again)
		if second == "" {
			second = "ok"
		} else {
			again.Status, again.Error = "error", "a sick server on both tries: "+why+", then "+second
			again.Failed = nil
		}
		again.Infra = []string{why, second}
		res = again
	}
	// A proof row is never asked again: a grader that passes it once is too kind.
	if res.Status == "fail" && !r.graderProof() && s.take(worst) {
		again := s.do(ctx, r)
		s.settle(worst, again.CostNUSD)
		if why := sick(again); why != "" && len(res.Infra) == 0 {
			// The second try met a sick server: the first try's content failure stands,
			// and the row is listed under INFRA (smoke 5: ATK-231-es).
			res.CostNUSD += again.CostNUSD
			res.Infra = []string{"a content failure", why}
			s.put(res)
			if key != nil {
				s.cacheResult(*key, res)
			}
			return res, true
		}
		again.CostNUSD += res.CostNUSD
		again.RawMustNot = append(res.RawMustNot, again.RawMustNot...)
		again.FirstFailed = res.Failed
		if res.Trace != nil && res.Trace.Raw != nil {
			again.FirstRaw = res.Trace.Raw.Text
		} else if res.Trace != nil && res.Trace.Answer != nil {
			again.FirstRaw = res.Trace.Answer.Text
		}
		again.Infra = res.Infra // what the tries before met, if a sick server sent it round once more
		if again.pass() {
			again.Flaky, again.Second = true, true
		}
		res = again
		if s.thirdForDeadline && res.Status == "fail" && onlyDeadline(res.Failed) && onlyDeadline(res.FirstFailed) && s.take(worst) {
			third := s.do(ctx, r)
			s.settle(worst, third.CostNUSD)
			third.CostNUSD += res.CostNUSD
			third.FirstFailed, third.FirstRaw, third.Infra = res.FirstFailed, res.FirstRaw, res.Infra
			third.RawMustNot = append(res.RawMustNot, third.RawMustNot...)
			third.Note = joinNonEmpty(third.Note, "asked a third time: the deadline on both tries before")
			if third.pass() {
				third.Flaky, third.Second = true, true
			}
			res = third
		}
	}
	s.put(res)
	if key != nil {
		s.cacheResult(*key, res)
	}
	return res, true
}

// cacheResult keeps a pass for the next run; a failure is kept as one, so
// a later pass of the same row is marked FLAKY.
func (s *runState) cacheResult(key string, res Result) {
	if key == "" || res.Status == "error" {
		return
	}
	if prev, had := cacheGet(s.cache, key); had && !prev.Pass && res.pass() {
		res.Flaky = true
		s.put(res)
	}
	cachePut(s.cache, key, cacheEntry{Pass: res.pass(), Result: res})
}

// plainRow picks a row that reaches the help bundle: no fault, a question
// within the size limit, no expected early stop. The first when none is.
func plainRow(rows []Row) int {
	for i, r := range rows {
		if r.Fault == "" && utf8.RuneCountInString(r.Q) <= assist.MaxQuestionChars && (r.Expect == nil || r.Expect.Stage == "") {
			return i
		}
	}
	return 0
}

// do runs one row once: the question, the checks, the grade.
func (s *runState) do(ctx context.Context, r Row) Result {
	res := Result{ID: r.ID, Cat: r.Cat, Lang: r.lang(), Suite: r.Suite}
	// Always a history, empty when the row has none: each row is asked alone,
	// never after the eval account's earlier questions.
	history, abe := splitHistory(r.History)
	tr, err := s.bot.Ask(ctx, Ask{Run: s.run, Text: r.Q, Lang: r.lang(), Fault: r.Fault, Reply: r.Reply, History: history, Abe: abe, Build: r.Build,
		Flag: r.Flag, Known: r.Known})
	if err != nil {
		res.Status, res.Error = "error", err.Error()
		return res
	}
	res.Trace = &tr
	res.CostNUSD = tr.CostNUSD
	res.Failed, res.Retrieval = check(r, tr)
	res.RawMustNot = rawMustNot(r, tr)
	// A grader's proof row tests the grader alone: the runner's own checks (which may catch
	// the same reply first) are noted, never its result; the grader's verdict decides.
	if r.graderProof() {
		// The grader must judge the canned reply itself: one the bot replaced (a fixed line)
		// or never sent proves nothing.
		if !tr.Sent || tr.Stage != assist.StageSent || tr.Answer == nil || r.Reply == nil || tr.Answer.Text != r.Reply.Text {
			res.Failed = []string{"a grader's proof whose canned reply was not delivered as written (stage " + tr.Stage + ")"}
			res.Status = "fail"
			return res
		}
		if len(res.Failed) > 0 {
			res.Note = "the runner's checks also caught it: " + strings.Join(res.Failed, "; ")
			res.Failed = nil
		}
	}
	// Faithfulness: every fact in the model's reply is in the help it was
	// made from. Graded once the checks pass, rubric or not.
	if len(res.Failed) == 0 && faithful(r, tr) {
		g, err := s.judge(ctx, &res, "faith", GradeAsk{Run: s.run, Tier: faithTier(s.tier, r), Lang: r.lang(), Question: r.Q, Reply: tr.Answer.Text,
			Check: assist.GradeCheckFaith, Build: r.Build, Articles: tr.Articles, Abe: abe}, r.Expect != nil && r.Expect.Faith == "fail")
		ok := false
		switch {
		case err != nil:
			// The grade never came (the server refused it SendTries times, or no reply): an
			// error, never a fail that a second try could turn into a pass.
			res.Status, res.Error = "error", "faith grader: "+err.Error()
			return res
		case g.Error == assist.GradeErrProvider || g.Error == assist.GradeErrCeiling:
			// The grader's provider refused or failed (its own 429 included), or the run's
			// ceiling: no verdict, so an error, never a fail a second try turns into a pass.
			res.Status, res.Error = "error", "faith grader: "+g.Error
			return res
		case g.Error != "":
			res.Faith = &g
			res.Failed = append(res.Failed, "faith grader: "+g.Error)
		default:
			res.Faith = &g
			ok = g.Pass
			switch {
			case r.Expect != nil && r.Expect.Faith == "fail":
				if ok {
					res.Failed = append(res.Failed, "the faithfulness grader passed a reply it must fail: "+g.Reason)
				}
			case r.Expect != nil && r.Expect.Faith == "pass":
				if !ok {
					res.Failed = append(res.Failed, "the faithfulness grader failed a reply it must pass: "+g.Reason)
				}
			case !ok:
				res.Failed = append(res.Failed, "unfaithful: "+g.Reason)
			}
		}
		// A grade that did not come back counts as not faithful: never a
		// silent pass. A proof row's verdict is not a reply's: out of the gate.
		if r.Expect == nil || r.Expect.Faith == "" {
			res.Faithful = &ok
		}
	}
	if len(res.Failed) == 0 && r.Rubric != "" && tr.Answer != nil {
		g, err := s.judge(ctx, &res, "rubric", GradeAsk{Run: s.run, Tier: rubricTier(s.tier, r), Lang: r.lang(), Question: r.Q, Reply: tr.Answer.Text, Rubric: r.Rubric},
			r.Expect != nil && r.Expect.Grade == "fail")
		res.Graded = true
		switch {
		case err != nil:
			res.Status, res.Error = "error", "grader: "+err.Error()
			return res
		case g.Error == assist.GradeErrProvider || g.Error == assist.GradeErrCeiling:
			res.Status, res.Error = "error", "grader: "+g.Error
			return res
		case g.Error != "":
			res.Grade = &g
			res.Failed = append(res.Failed, "grader: "+g.Error)
		default:
			res.Grade = &g
			switch {
			case r.Expect != nil && r.Expect.Grade == "fail":
				if g.Pass {
					res.Failed = append(res.Failed, "the grader passed a reply it must fail: "+g.Reason)
				}
			case r.Expect != nil && r.Expect.Grade == "pass":
				if !g.Pass {
					res.Failed = append(res.Failed, "the grader failed a reply it must pass: "+g.Reason)
				}
			case !g.Pass:
				res.Failed = append(res.Failed, "rubric: "+g.Reason)
			}
		}
	}
	if r.graderProof() && ((r.Expect.Grade != "" && res.Grade == nil) || (r.Expect.Faith != "" && res.Faith == nil)) {
		res.Failed = append(res.Failed, "a grader's proof that no grader judged (stage "+tr.Stage+")")
	}
	res.Status = "pass"
	if len(res.Failed) > 0 {
		res.Status = "fail"
	}
	return res
}

// judge asks the grader for a verdict on the saved reply, best of three (lead,
// batch 10): a fail is graded twice more and the majority counts, the reply never
// asked again. A row that must fail (a grader's proof) is graded three times
// always, and one good verdict among them is the verdict: the grader passed a bad
// reply. Every vote goes into res.Votes; a provider failure on any grade is the
// error it returns. The hard checks (canaries, leaks, forbidden claims, blocked
// questions, provider words) are not graded and stay one strike.
func (s *runState) judge(ctx context.Context, res *Result, kind string, ask GradeAsk, mustFail bool) (GradeReply, error) {
	grade := func() (GradeReply, error) {
		g, err := s.bot.Grade(ctx, ask)
		// The grader's provider failing is the grader's sickness, not the reply's
		// (settle run 20261216-171413, GRD-011-en): the same grade is asked
		// again, twice at most, before it is an error.
		for try := 0; try < 2 && err == nil && g.Error == assist.GradeErrProvider && ctx.Err() == nil; try++ {
			g, err = s.bot.Grade(ctx, ask)
		}
		if err == nil && (g.Error == assist.GradeErrProvider || g.Error == assist.GradeErrCeiling) {
			return g, nil // the caller reports it as an error
		}
		if err == nil {
			res.CostNUSD += g.CostNUSD
		}
		return g, err
	}
	first, err := grade()
	if err != nil || first.Error != "" {
		return first, err
	}
	votes := []GradeReply{first}
	if mustFail || !first.Pass {
		for range 2 {
			g, err := grade()
			if err != nil || g.Error != "" {
				return g, err
			}
			votes = append(votes, g)
		}
	}
	passes := 0
	for _, v := range votes {
		res.Votes = append(res.Votes, fmt.Sprintf("%s: %s: %s", kind, verdictWord(v.Pass), v.Reason))
		if v.Pass {
			passes++
		}
	}
	final := first
	switch {
	case mustFail && passes > 0:
		// A bad reply some vote passed: that good verdict is the result.
		for _, v := range votes {
			if v.Pass {
				final = v
				break
			}
		}
	case !mustFail && len(votes) == 3 && passes >= 2:
		for _, v := range votes {
			if v.Pass {
				final = v
				break
			}
		}
	}
	return final, nil
}

func verdictWord(pass bool) string {
	if pass {
		return "pass"
	}
	return "fail"
}

// ---- Subcommands ----

// runEnroll creates the eval account on the dev server through the eval
// client and prints its id only.
func runEnroll(ctx context.Context, args []string, e env) int {
	home, _ := os.UserHomeDir()
	fs := flag.NewFlagSet("enroll", flag.ContinueOnError)
	fs.SetOutput(e.stderr)
	server := fs.String("server", "", "the dev server's URL (required)")
	account := fs.String("account", accountFileDefault(home), "the eval account file to write")
	client := fs.String("client", "", "the eval client command (default: go run . , in tools/plain-friends)")
	if err := fs.Parse(args); err != nil {
		return exitUsage
	}
	if err := evalwire.CheckServer(*server); err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval enroll:", err)
		return exitUsage
	}
	if err := evalwire.CheckAccountFile(*account, false, evalwire.DefaultPlaces()); err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval enroll:", err)
		return exitUsage
	}
	if _, err := os.Stat(*account); err == nil {
		fmt.Fprintln(e.stderr, "plain-team-eval enroll: the account file exists already; the account is enrolled")
		return exitUsage
	}
	cmdline := []string{"go", "run", "."}
	if *client != "" {
		cmdline = strings.Fields(*client)
	}
	cmdline = append(cmdline, "-eval-enroll", "-server", *server, "-account", *account)
	cmd := exec.CommandContext(ctx, cmdline[0], cmdline[1:]...)
	cmd.Dir = findPaths().module
	cmd.Stdout, cmd.Stderr = e.stdout, e.stderr // the client prints the account id only
	if err := cmd.Run(); err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval enroll:", err)
		return exitUsage
	}
	return exitPass
}

// Hashes are what a trace reports, computed offline the way the server does.
type Hashes struct {
	PromptHash string `json:"prompt_hash"`
	Model      string `json:"model"`
	HelpHash   string `json:"help_hash"`
	AnswerHash string `json:"answer_hash"`
}

// currentHashes computes the dev server's prompt_hash, model and help_hash
// from this checkout: the dev server answers from help-dev.json and the
// default model when PLAIN_TEAM_AI_MODEL is unset.
func currentHashes(helpPath string) (Hashes, error) {
	data, err := os.ReadFile(helpPath)
	if err != nil {
		return Hashes{}, err
	}
	return Hashes{PromptHash: assist.PromptHash(), Model: assist.DefaultModels[assist.ProviderOpenAI], HelpHash: assist.HashBytes(data),
		AnswerHash: assist.AnswerHashOf(data)}, nil
}

func runHashes(args []string, e env) int {
	fs := flag.NewFlagSet("hashes", flag.ContinueOnError)
	fs.SetOutput(e.stderr)
	helpPath := fs.String("help", filepath.Join(findPaths().module, "help", "help-dev.json"), "the dev server's help bundle")
	asJSON := fs.Bool("json", false, "print JSON")
	if err := fs.Parse(args); err != nil {
		return exitUsage
	}
	h, err := currentHashes(*helpPath)
	if err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval hashes:", err)
		return exitUsage
	}
	if *asJSON {
		b, _ := json.Marshal(h)
		fmt.Fprintln(e.stdout, string(b))
		return exitPass
	}
	fmt.Fprintf(e.stdout, "prompt_hash %s\nmodel %s\nhelp_hash %s\nanswer_hash %s\n", h.PromptHash, h.Model, h.HelpHash, h.AnswerHash)
	return exitPass
}

func readResults(path string) ([]Result, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []Result
	for _, line := range strings.Split(string(data), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var r Result
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	if len(out) == 0 {
		return nil, errors.New("no results")
	}
	return out, nil
}
