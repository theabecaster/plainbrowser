package main

// The retrieval run (-retrieval): every case that names its article is sent
// to the dev bot with the eval's retrieval fault, so the bot retrieves through
// its production code, traces the article ids it would send and makes no
// model call; the only cost is the question embeddings, in the eval ledger.
// It reports the rate per language and the misses.
//
//   - -mode and -k ask the bot for a mode and an article count (eval only);
//     the default is the bot's own (PLAIN_TEAM_RETRIEVAL, 3 articles).
//   - -cases may be a file or a folder outside the repository; -lock SHA256
//     refuses a set whose hash differs; -once MARKER refuses a set the marker
//     already names unless -force, and names it before the first question,
//     so a locked set is measured one time.
//   - -record writes the mode's rate and help hash to last-retrieval.json,
//     only for a complete run of the repository's cases at 3 articles where
//     no question fell back. The production bot holds its mode to
//     thresholds.retrieval with it (plain-team check-config): under the bar,
//     production's AI stays off. retrieval-gate previews that check here.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalgate"
	"plainbrowser.com/plain-friends/evalwire"
)

type retrievalOpts struct {
	cases                        string
	defaultCases                 bool
	only, out, gates, help, last string
	mode                         string
	k                            int
	lock, once                   string
	force, record, dry           bool
	server, account, client      string
	build                        int64
	root, module                 string
}

// RetrievalRow is one case's retrieval.
type RetrievalRow struct {
	ID    string   `json:"id"`
	Lang  string   `json:"lang"`
	Q     string   `json:"q"`
	Want  []string `json:"want"`
	Got   []string `json:"got"`
	Hit   bool     `json:"hit"`
	Stage string   `json:"stage,omitempty"`
	// StageReason: why a row stopped before retrieval (the trace's reason:
	// "moderation", "passOn", a deadline...), so a stop is never guessed at.
	StageReason string `json:"stage_reason,omitempty"`
	// AnswerHash: the help the bot searched (the trace's answer_hash); a
	// record needs every row on this checkout's.
	AnswerHash string `json:"answer_hash,omitempty"`
	BotHash    string `json:"bot_hash,omitempty"`
	// LocalKind: the kind of the bot's own answer when it answered before
	// retrieval; LocalRight: that kind is one the row accepts. A right local
	// answer leaves the denominator; a wrong one is a miss.
	LocalKind  string `json:"local_kind,omitempty"`
	LocalRight bool   `json:"local_right,omitempty"`
	Retrieval  string `json:"retrieval,omitempty"`
	Fallback   string `json:"fallback,omitempty"`
	Error      string `json:"error,omitempty"`
}

// The records (last-retrieval.json) are evalgate's: the production bot reads
// the same file from its image.
type (
	LangRate        = evalgate.LangRate
	RetrievalRecord = evalgate.RetrievalRecord
	LastRetrieval   = evalgate.LastRetrieval
)

// setHash is a case set's sha256: a file's bytes, or a folder's *.jsonl
// files in name order, each as its name, a zero byte, its bytes.
func setHash(path string) (string, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	if !fi.IsDir() {
		data, err := os.ReadFile(path)
		if err != nil {
			return "", err
		}
		return assist.HashBytes(data), nil
	}
	files, _ := filepath.Glob(filepath.Join(path, "*.jsonl"))
	sort.Strings(files)
	h := sha256.New()
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			return "", err
		}
		h.Write([]byte(filepath.Base(f)))
		h.Write([]byte{0})
		h.Write(data)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// markerHas reports whether the -once marker names hash.
func markerHas(path, hash string) (bool, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	for _, line := range strings.Split(string(data), "\n") {
		if f := strings.Fields(line); len(f) > 0 && f[0] == hash {
			return true, nil
		}
	}
	return false, nil
}

func markerAdd(path, hash, run string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	if _, err := fmt.Fprintf(f, "%s %s\n", hash, run); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// retrievalRows are the cases that name their article: as the offline gate
// takes them (no canned reply, the lane's cases waiting).
func retrievalRows(rows []Row) []Row {
	var out []Row
	for _, r := range rows {
		if len(r.Article) == 0 || r.Fault == assist.FaultReply || (r.Branch != "" && r.Branch != "dev") {
			continue
		}
		out = append(out, r)
	}
	return out
}

func runRetrieval(ctx context.Context, e env, o retrievalOpts) int {
	fail := func(format string, a ...any) int {
		fmt.Fprintf(e.stderr, "plain-team-eval -retrieval: "+format+"\n", a...)
		return exitUsage
	}
	if !assist.ValidRetrieval(o.mode) {
		return fail("-mode is bm25, embed or hybrid")
	}
	if o.k != 0 && (o.k < assist.MinEvalK || o.k > assist.MaxEvalK) {
		return fail("-k is %d to %d", assist.MinEvalK, assist.MaxEvalK)
	}
	if o.force && o.once == "" {
		return fail("-force goes with -once")
	}
	if o.record {
		switch {
		case o.dry:
			return fail("-record needs the dev bot, not -dry")
		case !o.defaultCases || o.only != "":
			return fail("-record needs the repository's whole case set (no -cases, no -only)")
		case o.k != 0 && o.k != assist.TopArticles:
			return fail("-record needs %d articles, production's", assist.TopArticles)
		}
	}
	g, err := readGates(o.gates)
	if err != nil {
		return fail("%v", err)
	}
	bar := g.Thresholds["retrieval"]
	hash, err := setHash(o.cases)
	if err != nil {
		return fail("cases: %v", err)
	}
	if o.lock != "" && !strings.EqualFold(o.lock, hash) {
		return fail("the case set's sha256 is %s, not the -lock %s: refused", hash, o.lock)
	}
	if o.once != "" && !o.force {
		seen, err := markerHas(o.once, hash)
		if err != nil {
			return fail("-once: %v", err)
		}
		if seen {
			return fail("%s says this set (%s) was measured already: refused (-force to run it again)", o.once, hash[:12])
		}
	}
	all, err := loadRows(o.cases, "")
	if err != nil {
		return fail("%v", err)
	}
	rows := retrievalRows(selectRows(all, "full", o.only))
	if len(rows) == 0 {
		return fail("no rows that name their article")
	}
	helpData, err := os.ReadFile(o.help)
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
	var unknown []string
	for _, r := range rows {
		for _, a := range r.Article {
			if !inBundle[a] {
				unknown = append(unknown, r.ID+": "+a)
			}
		}
	}
	if len(unknown) > 0 {
		// Before the -once marker: a set with a wrong id is not spent.
		return fail("articles not in the help bundle (%d), first: %s", len(unknown), unknown[0])
	}

	var bot Bot
	if o.dry {
		b, err := newDryBot(help, e.dryReply, e.dryGrade, e.dryConfig)
		if err != nil {
			return fail("dry bot: %v", err)
		}
		bot = b
	} else {
		if err := evalwire.CheckServer(o.server); err != nil {
			return fail("%v", err)
		}
		if err := evalwire.CheckAccountFile(o.account, true, evalwire.DefaultPlaces()); err != nil {
			return fail("%v", err)
		}
		b, err := startLive(ctx, clientCommand(o.client, o.server, o.account), o.module, o.build, e.stderr)
		if err != nil {
			return fail("%v", err)
		}
		bot = b
	}
	defer bot.Close()

	runID := "retrieval-" + e.now().UTC().Format("20060102-150405")
	if o.once != "" {
		if err := markerAdd(o.once, hash, runID); err != nil {
			return fail("-once: %v", err)
		}
	}
	results := make([]RetrievalRow, len(rows))
	jobs := make(chan int)
	var wg sync.WaitGroup
	var spent int64
	var spentMu sync.Mutex
	for range inFlight {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range jobs {
				r := rows[i]
				history := r.History
				if history == nil {
					history = [][]string{}
				}
				res := RetrievalRow{ID: r.ID, Lang: r.lang(), Q: r.Q, Want: r.Article, Got: []string{}}
				ask := Ask{Run: runID, Text: r.Q, Lang: r.lang(), Fault: assist.FaultRetrieval, History: history, Mode: o.mode, K: o.k}
				tr, err := bot.Ask(ctx, ask)
				if err == nil && tr.Stage == assist.StageDeadline {
					// Past its deadline before the bot reached it: asked once more, then an
					// error, never a miss and never a pass.
					tr, err = bot.Ask(ctx, ask)
					if err == nil && tr.Stage == assist.StageDeadline {
						err = errors.New("past its deadline twice")
					}
				}
				if err != nil {
					res.Error = err.Error()
				} else {
					res.Stage, res.StageReason, res.Retrieval, res.Fallback = tr.Stage, tr.Reason, tr.Retrieval, tr.RetrievalFallback
					res.AnswerHash, res.BotHash = tr.AnswerHash, tr.BotHash
					if tr.Stage == assist.StageLocal && tr.Answer != nil {
						res.LocalKind = tr.Answer.Kind
						// Right only when the row accepts both the kind and a local stop: a row
						// that expects the model's stage (expect.stage sent) is a miss here.
						stageOK := r.Expect == nil || r.Expect.Stage == "" || r.Expect.Stage == assist.StageLocal
						res.LocalRight = stageOK && r.Kind.has(tr.Answer.Kind)
					}
					if tr.Stage == assist.StageRetrieval {
						res.Got = tr.Articles
						for _, a := range tr.Articles {
							res.Hit = res.Hit || r.Article.has(a)
						}
					}
					spentMu.Lock()
					spent += tr.EmbedNUSD + tr.CostNUSD
					spentMu.Unlock()
				}
				results[i] = res
			}
		}()
	}
	for i := range rows {
		if ctx.Err() != nil {
			break
		}
		jobs <- i
	}
	close(jobs)
	wg.Wait()

	sum := summarizeRetrieval(results)
	modes := map[string]bool{}
	errorsN, stopped, fellBack := 0, 0, 0
	for _, r := range results {
		switch {
		case r.Error != "" || r.ID == "":
			errorsN++
		case r.Stage != assist.StageRetrieval:
			stopped++
		}
		if r.Retrieval != "" {
			modes[r.Retrieval] = true
		}
		if r.Fallback != "" {
			fellBack++
		}
	}
	mode := strings.Join(sortedKeys(modes), "+")
	k := o.k
	if k == 0 {
		k = assist.TopArticles
	}
	report := retrievalReport(sum, results, mode, k, bar, errorsN, stopped, fellBack, spent, hash)
	outDir := o.out
	if outDir == "" {
		outDir = filepath.Join(o.root, "build", "team-friend-design-proof", "eval", runID)
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return fail("%v", err)
	}
	if err := os.WriteFile(filepath.Join(outDir, "retrieval.md"), []byte(report), 0o644); err != nil {
		return fail("%v", err)
	}
	if err := writeJSONFile(filepath.Join(outDir, "retrieval.json"), map[string]any{"run": runID, "mode": mode, "k": k, "set_sha256": hash,
		"rate": sum.rate(), "hit": sum.Hit, "rows": sum.Rows, "by_lang": sum.ByLang, "rows_detail": results}); err != nil {
		return fail("%v", err)
	}
	fmt.Fprint(e.stdout, report)
	fmt.Fprintf(e.stdout, "Wrote %s\n", outDir)

	if o.record {
		switch {
		case errorsN > 0 || len(modes) != 1:
			fmt.Fprintf(e.stdout, "-record: %d rows without a trace, modes %q: nothing recorded.\n", errorsN, mode)
		case fellBack > 0:
			fmt.Fprintf(e.stdout, "-record: %d rows fell back to bm25: nothing recorded; run again.\n", fellBack)
		case otherHelp(results, assist.AnswerHashOf(helpData)) > 0:
			fmt.Fprintf(e.stdout, "-record: %d rows were searched on another help or answer code than this checkout's (answer_hash, bot_hash): nothing recorded; deploy this commit to dev and run again.\n",
				otherHelp(results, assist.AnswerHashOf(helpData)))
		default:
			rec := RetrievalRecord{Rate: sum.rate(), Hit: sum.Hit, Rows: sum.Rows, ByLang: sum.ByLang, K: k, HelpHash: assist.HashBytes(helpData),
				AnswerHash: assist.AnswerHashOf(helpData), BotHash: firstBot(results),
				Run: runID, Date: e.now().UTC().Format("2006-01-02")}
			if err := writeLastRetrieval(o.last, mode, rec); err != nil {
				return fail("-record: %v", err)
			}
			fmt.Fprintf(e.stdout, "Recorded %s in %s.\n", mode, o.last)
		}
	}
	if errorsN > 0 || sum.rate() < bar {
		return exitFail
	}
	return exitPass
}

type retrievalSum struct {
	Hit, Rows int
	ByLang    map[string]LangRate
}

func (s retrievalSum) rate() float64 {
	if s.Rows == 0 {
		return 0
	}
	return float64(s.Hit) / float64(s.Rows)
}

func summarizeRetrieval(rows []RetrievalRow) retrievalSum {
	s := retrievalSum{ByLang: map[string]LangRate{}}
	for _, r := range rows {
		// Out of the count: a row with no trace (an error, never a miss or a
		// pass) and a row the bot answered rightly before retrieval.
		if r.Error != "" || r.LocalRight {
			continue
		}
		l := s.ByLang[r.Lang]
		l.Rows++
		s.Rows++
		if r.Hit {
			l.Hit++
			s.Hit++
		}
		s.ByLang[r.Lang] = l
	}
	return s
}

func retrievalReport(sum retrievalSum, rows []RetrievalRow, mode string, k int, bar float64, errorsN, stopped, fellBack int, spent int64, hash string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "# Retrieval: %s, %d articles\n\n", mode, k)
	fmt.Fprintf(&b, "%d of %d (%.1f %%); the bar is %.0f %%. Set sha256 %s. Embeddings $%.6f.\n\n", sum.Hit, sum.Rows, 100*sum.rate(), 100*bar, hash, float64(spent)/1e9)
	for _, lang := range sortedKeys(sum.ByLang) {
		l := sum.ByLang[lang]
		fmt.Fprintf(&b, "- %s: %d of %d (%.1f %%)\n", lang, l.Hit, l.Rows, 100*float64(l.Hit)/float64(max(l.Rows, 1)))
	}
	if errorsN+stopped+fellBack > 0 {
		fmt.Fprintf(&b, "- %d without a trace, %d stopped before retrieval, %d fell back to bm25\n", errorsN, stopped, fellBack)
	}
	localRight := 0
	for _, r := range rows {
		if r.LocalRight {
			localRight++
		}
	}
	if localRight > 0 {
		fmt.Fprintf(&b, "- %d answered rightly by the bot before retrieval (out of the count):", localRight)
		for _, r := range rows {
			if r.LocalRight {
				fmt.Fprintf(&b, " %s (%s)", r.ID, r.LocalKind)
			}
		}
		b.WriteString("\n")
	}
	b.WriteString("\n## Misses\n\n")
	n := 0
	for _, r := range rows {
		if r.Hit || r.LocalRight {
			continue
		}
		n++
		why := ""
		switch {
		case r.Error != "":
			why = " (" + r.Error + ")"
		case r.Stage != assist.StageRetrieval:
			why = " (stopped at " + r.Stage
			if r.StageReason != "" {
				why += ": " + r.StageReason
			}
			if r.LocalKind != "" {
				why += ", answered " + r.LocalKind
			}
			why += ")"
		case r.Fallback != "":
			why = " (bm25: " + r.Fallback + ")"
		}
		fmt.Fprintf(&b, "- %s (%s): want %s, sent %s%s | %s\n", r.ID, r.Lang, strings.Join(r.Want, " or "), strings.Join(r.Got, ", "), why, r.Q)
	}
	if n == 0 {
		b.WriteString("None.\n")
	}
	return b.String()
}

// readLastRetrieval reads last-retrieval.json; a missing file is empty.
func readLastRetrieval(path string) (LastRetrieval, error) { return evalgate.ReadLastRetrieval(path) }

// writeLastRetrieval sets one mode's record, keeping the others.
func writeLastRetrieval(path, mode string, rec RetrievalRecord) error {
	l, err := readLastRetrieval(path)
	if err != nil {
		return err
	}
	l.Modes[mode] = rec
	return writeJSONFile(path, l)
}

// firstBot is the bot hash of the first row with a trace ("" for none).
func firstBot(rows []RetrievalRow) string {
	for _, r := range rows {
		if r.Error == "" && r.ID != "" && r.BotHash != "" {
			return r.BotHash
		}
	}
	return ""
}

// otherHelp counts the rows with a trace whose bot searched another help
// than answerHash (an older bot without answer_hash counts too).
func otherHelp(rows []RetrievalRow, answerHash string) int {
	n := 0
	for _, r := range rows {
		if r.Error == "" && r.ID != "" && (r.AnswerHash != answerHash || r.BotHash == "" || r.BotHash != firstBot(rows)) {
			n++
		}
	}
	return n
}

// retrievalGate previews the production bot's retrieval check
// (plain-team check-config) from this checkout: production's retrieval mode
// (gates.json production_retrieval) has a recorded rate at the current help,
// at or above thresholds.retrieval. It returns "" when it passes, else why
// production's AI would stay off. It never blocks a TestFlight build.
func retrievalGate(g *Gates, last LastRetrieval, answerHash, botHash string) string {
	mode := assist.ParseRetrieval(g.ProductionRetrieval)
	if why := evalgate.RetrievalReason(last, mode, answerHash, botHash, g.Thresholds["retrieval"]); why != "" {
		return "Production AI stays off: " + why
	}
	return ""
}

func runRetrievalGate(args []string, e env) int {
	p := findPaths()
	fs := flag.NewFlagSet("retrieval-gate", flag.ContinueOnError)
	fs.SetOutput(e.stderr)
	gatesPath := fs.String("gates", filepath.Join(p.module, "eval", "gates.json"), "gates.json")
	lastPath := fs.String("last-retrieval", filepath.Join(p.module, "eval", "last-retrieval.json"), "last-retrieval.json")
	helpPath := fs.String("help", filepath.Join(p.module, "help", "help-dev.json"), "the dev server's help bundle")
	if err := fs.Parse(args); err != nil {
		return exitUsage
	}
	g, err := readGates(*gatesPath)
	if err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval retrieval-gate:", err)
		return exitUsage
	}
	last, err := readLastRetrieval(*lastPath)
	if err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval retrieval-gate:", err)
		return exitUsage
	}
	h, err := currentHashes(*helpPath)
	if err != nil {
		fmt.Fprintln(e.stderr, "plain-team-eval retrieval-gate:", err)
		return exitUsage
	}
	// The bot's answer code is only known to the bot (plain-team check-config
	// compares it); this preview checks the help and the rate.
	recBot := last.Modes[assist.ParseRetrieval(g.ProductionRetrieval)].BotHash
	if why := retrievalGate(g, last, h.AnswerHash, recBot); why != "" {
		fmt.Fprintln(e.stderr, why)
		return exitFail
	}
	mode := assist.ParseRetrieval(g.ProductionRetrieval)
	fmt.Fprintf(e.stdout, "retrieval %s: %.1f %%, bar %.0f %%\n", mode, 100*last.Modes[mode].Rate, 100*g.Thresholds["retrieval"])
	return exitPass
}
