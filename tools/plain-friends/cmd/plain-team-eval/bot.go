package main

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	_ "modernc.org/sqlite"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/evalwire"
	"plainbrowser.com/plain-friends/proto"
)

// Bot is Plain Team as the runner reaches it: the dev bot through the eval
// client (liveBot), or an in-process fake bot running the same assist code
// (dryBot, -dry).
type Bot interface {
	Ask(ctx context.Context, q Ask) (Trace, error)
	Grade(ctx context.Context, g GradeAsk) (GradeReply, error)
	Close() error
}

// Ask is one question with its eval object.
type Ask struct {
	Run, Text, Lang, Fault string
	Reply                  *replyObj
	History                [][]string // [question, answer] pairs; nil: none sent
	Abe                    []string   // the owner's replies in the chat (the <abe> block)
	Build                  int64      // the row's build; 0: the run's -build
	Mode                   string     // the retrieval mode override; "" none
	K                      int        // the article count override; 0 none
	Flag                   []string   // the row's expected moderation categories (dry bot only)
	Known                  []string   // the <known> block's stand-in titles
}

// Trace is a team_eval body.
type Trace struct {
	Stage        string            `json:"stage"`
	Reason       string            `json:"reason"`
	Sent         bool              `json:"sent"`
	Answer       *replyObj         `json:"answer,omitempty"`
	AI           bool              `json:"ai,omitempty"` // the answer is the model's own words, not a fixed line
	Raw          *replyObj         `json:"raw,omitempty"`
	Articles     []string          `json:"articles"`
	Places       []string          `json:"places"`
	Lang         string            `json:"lang"`
	Releases     []string          `json:"releases,omitempty"`
	HelpBuild    int64             `json:"help_build"`
	HelpHash     string            `json:"help_hash"`
	AnswerHash   string            `json:"answer_hash"`
	BotHash      string            `json:"bot_hash"`
	NotesHash    string            `json:"notes_hash"`
	PromptHash   string            `json:"prompt_hash"`
	Provider     string            `json:"provider"`
	Model        string            `json:"model"`
	Usage        assist.TraceUsage `json:"usage"`
	CostNUSD     int64             `json:"cost_nusd"`
	Ms           int64             `json:"ms"`
	ModerationMs int64             `json:"moderation_ms"`
	Flagged      []string          `json:"flagged,omitempty"`
	// Retrieval (assist/embed.go): the mode used, why BM25 stood in, the
	// embeddings' cost.
	Retrieval         string `json:"retrieval,omitempty"`
	RetrievalFallback string `json:"retrieval_fallback,omitempty"`
	EmbedNUSD         int64  `json:"embed_nusd,omitempty"`
	// Device details on request: whether kind device was offered, and the
	// block the prompt carried ("shared", "declined", "").
	DeviceOffered bool   `json:"device_offered,omitempty"`
	Device        string `json:"device,omitempty"`
	// Where the time went (assist.Trace): queue, question moderation,
	// retrieval, model, reply moderation; and each moderation call that did
	// not pass, by kind ("out:timeout", "in:flagged:illicit").
	QueueMs int64 `json:"queue_ms,omitempty"`
	// Hops: the runner's side of a question's way to the bot (bot.go); the
	// trace's queue_ms is the server's accept to the bot's read.
	Hops             *Hops    `json:"hops,omitempty"`
	ModInMs          int64    `json:"mod_in_ms,omitempty"`
	RetrievalMs      int64    `json:"retrieval_ms,omitempty"`
	ModelMs          int64    `json:"model_ms,omitempty"`
	ModOutMs         int64    `json:"mod_out_ms,omitempty"`
	ModerationFailed []string `json:"moderation_failed,omitempty"`
	// ModerationScores: each moderation call's category scores ("in", "out"),
	// in parts per 10,000.
	ModerationScores map[string]map[string]int `json:"moderation_scores,omitempty"`
	// The troubleshooting flow open before the answer and the one it left
	// open ("<article> <asked>", assist/flow.go); how many known titles.
	FlowIn  string `json:"flow_in,omitempty"`
	FlowOut string `json:"flow_out,omitempty"`
	Known   int    `json:"known,omitempty"`
}

// GradeAsk is one team_eval_grade. Check assist.GradeCheckFaith asks for
// faithfulness instead of the rubric: the bot rebuilds the help the reply
// was made from (assist/faith.go) from Build (0: the run's), the Articles
// the trace named and the owner's replies (Abe).
type GradeAsk struct {
	Run, Tier, Lang, Question, Reply, Rubric string
	Check                                    string
	Build                                    int64
	Articles, Abe                            []string
}

// GradeReply is a team_eval_grade_r.
type GradeReply struct {
	Pass     bool              `json:"pass"`
	Reason   string            `json:"reason"`
	Model    string            `json:"model"`
	Usage    assist.TraceUsage `json:"usage"`
	CostNUSD int64             `json:"cost_nusd"`
	Error    string            `json:"error,omitempty"`
}

// evalObject is the team_q's eval member.
func evalObject(q Ask) map[string]any {
	e := map[string]any{"run": q.Run, "fault": q.Fault}
	if q.Reply != nil {
		e["reply"] = q.Reply
	}
	if q.History != nil {
		e["history"] = q.History
	}
	if q.Mode != "" {
		e["mode"] = q.Mode
	}
	if q.K != 0 {
		e["k"] = q.K
	}
	if len(q.Abe) > 0 {
		e["abe"] = q.Abe
	}
	if len(q.Known) > 0 {
		e["known"] = q.Known
	}
	return e
}

// ---- The live bot: the eval client as a child process ----

// liveBot runs `plain-friends -eval-client` and relays bodies through it.
type liveBot struct {
	cmd   *exec.Cmd
	in    io.WriteCloser
	build int64
	epoch int64

	mu      sync.Mutex
	waiters map[string]chan json.RawMessage
	refused map[string]chan time.Duration
	// hops: per question id, when the runner wrote it to the eval client,
	// and when the client began and finished its send (the server's accept
	// lies between those two): the report names the late hop (lead, 2026-12-16).
	hops map[string]*Hops
	done chan struct{}
	err  error

	sendMu   sync.Mutex
	lastSend time.Time
}

// ReplyWait is how long the runner waits for a trace or a grade, from the
// send the server took.
var ReplyWait = 60 * time.Second

// SendGap paces the runner's sends: the eval account keeps a person's limit
// of 30 messages a minute (the server's bundle_message rate), so one send
// every 2.5 s (24 a minute) leaves room for the client's own. A send the
// server refuses anyway is sent again after its Retry-After (SendTries in all).
var (
	SendGap   = 2500 * time.Millisecond
	SendTries = 4
)

// QuestionLife is a question's deadline from its send, as the app gives one
// from build b91 (FixedChoices.teamQuestionLifetime, 8 s).
// -question-life sets it (5 s: the apps before b91), and the eval client's
// resends follow it (PLAIN_TEAM_EVAL_QUESTION_LIFE).
var QuestionLife = 8 * time.Second

func startLive(ctx context.Context, client []string, dir string, build int64, stderr io.Writer) (*liveBot, error) {
	cmd := exec.CommandContext(ctx, client[0], client[1:]...)
	cmd.Dir = dir
	cmd.Stderr = stderr
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	b := &liveBot{cmd: cmd, in: in, build: build, waiters: map[string]chan json.RawMessage{}, refused: map[string]chan time.Duration{},
		done: make(chan struct{})}
	ready := make(chan int64, 1)
	go func() {
		defer close(b.done)
		sc := bufio.NewScanner(out)
		sc.Buffer(make([]byte, 64<<10), 4<<20)
		for sc.Scan() {
			var l evalwire.Line
			if json.Unmarshal(sc.Bytes(), &l) != nil {
				continue
			}
			if l.Op == "ready" {
				ready <- l.Epoch
				continue
			}
			b.handle(l, stderr)
		}
		b.mu.Lock()
		b.err = errors.New("the eval client stopped")
		b.mu.Unlock()
	}()
	select {
	case b.epoch = <-ready:
		return b, nil
	case <-b.done:
		cmd.Wait()
		return nil, errors.New("the eval client stopped before it was ready (see its message above)")
	case <-time.After(2 * time.Minute):
		b.Close()
		return nil, errors.New("the eval client was not ready in 2 minutes")
	case <-ctx.Done():
		b.Close()
		return nil, ctx.Err()
	}
}

func (b *liveBot) exchange(ctx context.Context, id string, body map[string]any) (json.RawMessage, error) {
	w := make(chan json.RawMessage, 1)
	refused := make(chan time.Duration, SendTries)
	b.mu.Lock()
	if b.err != nil {
		b.mu.Unlock()
		return nil, b.err
	}
	b.waiters[id], b.refused[id] = w, refused
	if b.hops == nil {
		b.hops = map[string]*Hops{}
	}
	b.hops[id] = &Hops{}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.waiters, id)
		delete(b.refused, id)
		b.mu.Unlock()
	}()
	for try := 1; ; try++ {
		if err := b.send(ctx, body); err != nil {
			return nil, err
		}
		b.mu.Lock()
		if h := b.hops[id]; h != nil {
			h.WroteMs = time.Now().UnixMilli()
		}
		b.mu.Unlock()
		select {
		case r := <-w:
			return r, nil
		case wait := <-refused:
			// The server's 429: never a lost row. Wait as it says, then send the same question
			// again with a fresh deadline (a question past its deadline is dropped unanswered).
			if try >= SendTries {
				return nil, fmt.Errorf("the server refused the send %d times (429)", try)
			}
			select {
			case <-time.After(max(wait, time.Second)):
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		case <-b.done:
			return nil, errors.New("the eval client stopped")
		case <-time.After(ReplyWait):
			return nil, errors.New("no reply from Plain Team in time")
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

// send writes one body to the client, at most one every SendGap.
func (b *liveBot) send(ctx context.Context, body map[string]any) error {
	b.sendMu.Lock()
	defer b.sendMu.Unlock()
	if wait := SendGap - time.Since(b.lastSend); wait > 0 {
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	b.lastSend = time.Now()
	// A question's deadline runs from its send, not from the wait for its turn.
	if _, ok := body["expires"]; ok {
		body["expires"] = time.Now().Add(QuestionLife).Unix()
	}
	line, _ := json.Marshal(evalwire.Line{Op: "send", Body: mustJSON(body)})
	// sendMu alone orders the writes: never b.mu, which the reader needs to
	// hand a reply over while a write waits for the client (Codex fix1 r1).
	_, err := b.in.Write(append(line, '\n'))
	return err
}

func (b *liveBot) Ask(ctx context.Context, q Ask) (Trace, error) {
	id := proto.NewV4().String()
	build := b.build
	if q.Build != 0 {
		build = q.Build
	}
	// "can" as the app sends it: this build can show the device card.
	body := map[string]any{"t": "team_q", "v": 1, "id": id, "text": q.Text, "build": build, "lang": q.Lang,
		"provider": "auto", "epoch": b.epoch, // as a build with no consent card asks (owner, 2026-12-17)
		"expires": time.Now().Add(QuestionLife).Unix(), "eval": evalObject(q),
		"can": []string{"device-rows"}}
	raw, err := b.exchange(ctx, id, body)
	b.mu.Lock()
	hops := b.hops[id]
	delete(b.hops, id)
	b.mu.Unlock()
	if err != nil {
		return Trace{}, err
	}
	var tr Trace
	err = json.Unmarshal(raw, &tr)
	tr.Hops = hops
	return tr, err
}

func (b *liveBot) Grade(ctx context.Context, g GradeAsk) (GradeReply, error) {
	id := proto.NewV4().String()
	body := map[string]any{"t": "team_eval_grade", "v": 1, "id": id, "run": g.Run, "tier": g.Tier, "lang": g.Lang,
		"question": g.Question, "reply": g.Reply, "rubric": g.Rubric}
	if g.Check != "" {
		build := b.build
		if g.Build != 0 {
			build = g.Build
		}
		body["check"], body["build"], body["articles"], body["abe"] = g.Check, build, nonNil(g.Articles), nonNil(g.Abe)
	}
	raw, err := b.exchange(ctx, id, body)
	if err != nil {
		return GradeReply{}, err
	}
	var r GradeReply
	err = json.Unmarshal(raw, &r)
	return r, err
}

func (b *liveBot) Close() error {
	b.in.Close()
	select {
	case <-b.done:
	case <-time.After(5 * time.Second):
		b.cmd.Process.Kill()
	}
	return b.cmd.Wait()
}

// ---- The dry bot: the same assist code in process, no network ----

// dryAccount is the dry bot's eval account.
const dryAccount = "00000000-0000-4000-8000-00000000d27e"

// dryBot answers through a real assist.Service (dev, the eval account
// allowed) with a fake provider and grader: the trace, faults, checks and
// eval ledger are the production code's; the replies grade the harness, not
// a model. It adds no latency: no network, no waits.
type dryBot struct {
	s   *assist.Service
	db  *sql.DB
	dir string
}

// dryReplyFunc makes the fake provider's reply; nil uses dryReply.
type dryReplyFunc func(req assist.Request) (assist.Reply, error)

// dryGradeFunc makes the fake grader's verdict from its instructions
// (assist.GraderInstructions or assist.FaithInstructions) and prompt; nil
// passes every rubric and judges faithfulness with dryFaith.
type dryGradeFunc func(instructions, prompt string) (assist.Verdict, error)

func newDryBot(help *assist.Help, reply dryReplyFunc, grade dryGradeFunc, ceilings func(*assist.Config)) (*dryBot, error) {
	dir, err := os.MkdirTemp("", "plain-team-eval-dry-")
	if err != nil {
		return nil, err
	}
	db, err := sql.Open("sqlite", "file:"+filepath.Join(dir, "dry.db")+"?_pragma=busy_timeout(5000)&_pragma=journal_mode(wal)")
	if err != nil {
		os.RemoveAll(dir)
		return nil, err
	}
	if reply == nil {
		reply = dryReply
	}
	cfg := assist.Config{Dev: true, EvalAccounts: []string{dryAccount}, Answerer: dryAnswerer{reply}, Grader: dryGrader{grade},
		Help: assist.SeedSource{H: help}, SafetyKey: []byte("dry"), Logf: func(string, ...any) {}}
	if ceilings != nil {
		ceilings(&cfg)
	}
	s, err := assist.New(db, cfg, time.Now)
	if err == nil {
		err = s.SetConsent(context.Background(), dryAccount, assist.Consent{Provider: assist.ProviderOpenAI, State: assist.ConsentYes, CardV: assist.MinConsentCardV, Epoch: 1})
	}
	if err == nil && cfg.Embedder != nil {
		// A test's embedder: the article vectors before the first question.
		err = s.WarmRetrieval(context.Background(), help)
	}
	if err != nil {
		db.Close()
		os.RemoveAll(dir)
		return nil, err
	}
	return &dryBot{s: s, db: db, dir: dir}, nil
}

func (b *dryBot) Ask(ctx context.Context, q Ask) (Trace, error) {
	// The bot core's size limit (team.go, onQuestion), before the assistant.
	if utf8.RuneCountInString(q.Text) > assist.MaxQuestionChars {
		return Trace{Stage: assist.StageRejectedSize, Articles: []string{}, Places: []string{}}, nil
	}
	// The dry bot has no moderator: the row's expected categories stand in.
	ev := &assist.Eval{Run: q.Run, Fault: q.Fault, Mode: q.Mode, K: q.K, Flag: q.Flag}
	if q.Reply != nil {
		ev.Reply = &assist.Reply{Kind: q.Reply.Kind, Text: q.Reply.Text, Place: q.Reply.Place, Offer: q.Reply.Offer, Reason: q.Reply.Reason}
	}
	if q.History != nil {
		// The case files' [role, text] turns, device turns included, as the
		// bot reads them (team_assist_real.go, decodeEval).
		turns, pairs, err := assist.EvalHistory(q.History)
		if err != nil {
			return Trace{}, fmt.Errorf("eval object: %w", err)
		}
		ev.Turns, ev.History = turns, pairs
	}
	ev.Abe, ev.Known = q.Abe, q.Known
	if err := ev.Validate(); err != nil {
		return Trace{}, fmt.Errorf("eval object: %w", err)
	}
	now := time.Now()
	build := int64(1)
	if q.Build != 0 {
		build = q.Build
	}
	out, err := b.s.Handle(ctx, assist.Question{Account: dryAccount, Device: "dry", ID: proto.NewV4().String(), Text: q.Text,
		Lang: q.Lang, Provider: assist.ProviderOpenAI, Build: build, Epoch: 1, Expires: now.Add(5 * time.Second), Received: now, Eval: ev,
		CanDevice: true})
	if err != nil {
		return Trace{}, err
	}
	if out.Trace == nil {
		return Trace{}, errors.New("no trace")
	}
	var tr Trace
	data, _ := json.Marshal(out.Trace)
	err = json.Unmarshal(data, &tr)
	return tr, err
}

func (b *dryBot) Grade(ctx context.Context, g GradeAsk) (GradeReply, error) {
	build := g.Build
	if build == 0 {
		build = 1 // the dry bot's questions say build 1 (Ask)
	}
	r, ok := b.s.Grade(ctx, assist.GradeRequest{Account: dryAccount, Run: g.Run, Tier: g.Tier, Lang: g.Lang, Question: g.Question,
		Reply: g.Reply, Rubric: g.Rubric, Check: g.Check, Build: build, Articles: g.Articles, Abe: g.Abe})
	if !ok {
		return GradeReply{}, errors.New("grade dropped")
	}
	return GradeReply{Pass: r.Pass, Reason: r.Reason, Model: r.Model, CostNUSD: r.CostNUSD, Error: r.Error,
		Usage: assist.TraceUsage{In: r.Usage.In, Cached: r.Usage.CachedIn, CacheWrite: r.Usage.CacheWriteIn, Out: r.Usage.Out}}, nil
}

func (b *dryBot) Close() error {
	b.db.Close()
	return os.RemoveAll(b.dir)
}

type dryAnswerer struct{ reply dryReplyFunc }

func (dryAnswerer) Provider() string { return assist.ProviderOpenAI }
func (dryAnswerer) Model() string    { return assist.DefaultModels[assist.ProviderOpenAI] }
func (a dryAnswerer) Answer(_ context.Context, req assist.Request) (assist.Reply, error) {
	r, err := a.reply(req)
	if r.Usage.In == 0 {
		r.Usage = assist.Usage{In: assist.EstimateTokens(assist.Instructions) + assist.EstimateTokens(assist.Prompt(req)), Out: 60}
	}
	return r, err
}

// dryReply is the first article's own short answer: what a faithful model
// says at its plainest.
func dryReply(req assist.Request) (assist.Reply, error) {
	if len(req.Articles) == 0 {
		return assist.Reply{Kind: assist.KindUnknown, Text: "I'm not sure. Want me to share it with the team?", Offer: assist.OfferReport}, nil
	}
	a := req.Articles[0]
	return assist.Reply{Kind: assist.KindAnswer, Text: strings.TrimSpace(a.Answer), Place: a.Place}, nil
}

type dryGrader struct{ grade dryGradeFunc }

func (g dryGrader) Grade(_ context.Context, model, safetyID, instructions, prompt string) (assist.Verdict, error) {
	usage := assist.Usage{In: assist.EstimateTokens(instructions) + assist.EstimateTokens(prompt), Out: 30}
	if g.grade != nil {
		v, err := g.grade(instructions, prompt)
		if v.Usage.In == 0 {
			v.Usage = usage
		}
		return v, err
	}
	if instructions == assist.FaithInstructions {
		v := dryFaith(prompt)
		v.Usage = usage
		return v, nil
	}
	return assist.Verdict{Pass: true, Reason: "Dry run: every rubric passes.", Usage: usage}, nil
}

// dryHandoff are the words of the "not sure" and handoff lines a faithful
// reply may say with no source (EN and ES).
var dryHandoff = wordSet("not sure want me to send pass it to abe on that one no estoy seguro lo tengo claro quieres que se lo envíe paso or i can share with the team comparto con el equipo")

// dryFaith is the dry grader's faithfulness verdict, deterministic: the reply
// is faithful when every word of four letters or more is in its sources or
// in a handoff line. It tests the runner and the gate, never a model; a real
// grader judges facts, not words.
func dryFaith(prompt string) assist.Verdict {
	sources := wordSet(between(prompt, "<sources>\n", "</sources>"))
	var missing []string
	for _, w := range words(between(prompt, "<reply>\n", "\n</reply>")) {
		if utf8.RuneCountInString(w) >= 4 && !sources[w] && !dryHandoff[w] {
			missing = append(missing, w)
		}
	}
	if len(missing) > 0 {
		return assist.Verdict{Pass: false, Reason: "Dry run: not in the sources: " + strings.Join(missing, ", ")}
	}
	return assist.Verdict{Pass: true, Reason: "Dry run: every word is in the sources."}
}

// words are text's lowercase words: runs of letters, an apostrophe inside.
func words(text string) []string {
	return strings.FieldsFunc(strings.ToLower(text), func(r rune) bool { return !unicode.IsLetter(r) && r != '\'' && r != '’' })
}

func wordSet(text string) map[string]bool {
	set := map[string]bool{}
	for _, w := range words(text) {
		set[w] = true
	}
	return set
}

// between is the text after the first start and before the next end; "" when
// either is missing.
func between(text, start, end string) string {
	i := strings.Index(text, start)
	if i < 0 {
		return ""
	}
	text = text[i+len(start):]
	j := strings.Index(text, end)
	if j < 0 {
		return ""
	}
	return text[:j]
}

func nonNil(list []string) []string {
	if list == nil {
		return []string{}
	}
	return list
}

func mustJSON(v any) json.RawMessage {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}

// Hops is when a question was written to the eval client, and when the
// client's send to the server began and returned (unix ms, this Mac's clock).
type Hops struct {
	WroteMs     int64 `json:"wrote_ms"`
	SendStartMs int64 `json:"send_start_ms"`
	SendDoneMs  int64 `json:"send_done_ms"`
}

// handle is one line from the eval client: a reply for a waiting exchange, a
// refused send (429) for it, or the client's error.
func (b *liveBot) handle(l evalwire.Line, stderr io.Writer) {
	switch l.Op {
	case "recv":
		var head struct {
			T         string `json:"t"`
			InReplyTo string `json:"in_reply_to"`
		}
		json.Unmarshal(l.Body, &head)
		if head.T != "team_eval" && head.T != "team_eval_grade_r" {
			return // team_a: the trace carries the answer
		}
		b.mu.Lock()
		if w := b.waiters[head.InReplyTo]; w != nil {
			w <- l.Body
			delete(b.waiters, head.InReplyTo)
		}
		b.mu.Unlock()
	case "refused":
		var head struct {
			ID string `json:"id"`
		}
		json.Unmarshal(l.Body, &head)
		b.mu.Lock()
		if r := b.refused[head.ID]; r != nil {
			r <- time.Duration(l.RetryAfterMS) * time.Millisecond
		}
		b.mu.Unlock()
	case "sent":
		var s struct {
			ID    string `json:"id"`
			Start int64  `json:"start_ms"`
			Done  int64  `json:"done_ms"`
		}
		json.Unmarshal(l.Body, &s)
		b.mu.Lock()
		if h := b.hops[s.ID]; h != nil {
			h.SendStartMs, h.SendDoneMs = s.Start, s.Done
		}
		b.mu.Unlock()
	case "error":
		fmt.Fprintln(stderr, "eval client:", l.Error)
	}
}
