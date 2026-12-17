package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

// evalAnswerer is the assistant's fake provider: one fixed reply.
type evalAnswerer struct{ reply assist.Reply }

func (a *evalAnswerer) Provider() string { return assist.ProviderOpenAI }
func (a *evalAnswerer) Model() string    { return "gpt-6-luna" }
func (a *evalAnswerer) Answer(context.Context, assist.Request) (assist.Reply, error) {
	r := a.reply
	r.Usage = assist.Usage{In: 1200, Out: 40}
	return r, nil
}

type evalGrader struct{}

func (evalGrader) Grade(_ context.Context, model, safetyID, instructions, prompt string) (assist.Verdict, error) {
	return assist.Verdict{Pass: true, Reason: "It says so.", Usage: assist.Usage{In: 300, Out: 20}}, nil
}

// withAssistant gives the fixture a real assistant (package assist) on the
// bot's database, with eval accounts and dev as given.
func withAssistant(t *testing.T, fx *teamFixture, dev bool, accounts []string, ans *evalAnswerer) {
	t.Helper()
	// The assistant's contexts use the wall clock: run the fixture on it.
	fx.clock.set(time.Now())
	h, err := assist.LoadSeedFile("../../docs/research/team-friend-help-seed.txt", 0)
	if err != nil {
		t.Fatal(err)
	}
	s, err := assist.New(fx.team.db, assist.Config{Dev: dev, EvalAccounts: accounts, Answerer: ans, Grader: evalGrader{},
		Help: assist.SeedSource{H: h}, SafetyKey: assist.DeriveSafetyKey("secret"), Logf: func(string, ...any) {}}, fx.clock.now)
	if err != nil {
		t.Fatal(err)
	}
	fx.team.ai = assistAdapter{s}
}

func evalQuestion(id string, exp int64, text, eval string) string {
	b := fmt.Sprintf(`{"t":"team_q","v":1,"id":%q,"text":%q,"build":2612091530,"lang":"en","provider":"openai","epoch":3,"expires":%d`, id, text, exp)
	if eval != "" {
		b += `,"eval":` + eval
	}
	return b + "}"
}

const consentYes = `{"t":"team_consent","v":1,"provider":"openai","card_v":2,"state":"yes","epoch":3}`

type outRow struct {
	key, kind string
	body      map[string]any
}

func outboxRows(t *testing.T, fx *teamFixture) []outRow {
	t.Helper()
	rows, err := fx.team.db.Query(`SELECT key, kind, body FROM outbox ORDER BY lane, created`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []outRow
	for rows.Next() {
		var r outRow
		var b []byte
		rows.Scan(&r.key, &r.kind, &b)
		json.Unmarshal(b, &r.body)
		out = append(out, r)
	}
	return out
}

func ask(t *testing.T, fx *teamFixture, p *testPerson, text, eval string) string {
	t.Helper()
	id := proto.NewV4().String()
	if err := fx.deliver(p, evalQuestion(id, fx.clock.now().Add(5*time.Second).Unix(), text, eval)); err != nil {
		if _, ok := err.(errSkip); !ok {
			t.Fatal(err)
		}
	}
	for fx.team.answerOne(fx.ctx) {
	}
	return id
}

// §1: production answers an allowlisted account's eval question like anyone's.
func TestTeamEvalIgnoredOnProduction(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	withAssistant(t, fx, false, []string{p.id.String()}, &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}})
	fx.deliver(p, consentYes)
	id := ask(t, fx, p, "where are my favorites", `{"run":"r1","fault":"provider_down"}`)
	rows := outboxRows(t, fx)
	if len(rows) != 1 || rows[0].key != "answer-"+id || rows[0].body["text"] != "They're in Favorites." {
		t.Fatalf("outbox %+v", rows)
	}
	var n int64 = fx.count(`SELECT count(*) FROM eval_spend`)
	if n != 0 {
		t.Fatal("eval ledger written on production")
	}
	// A grade request is dropped.
	fx.deliver(p, fmt.Sprintf(`{"t":"team_eval_grade","v":1,"id":%q,"run":"r1","tier":"smoke","lang":"en","question":"q","reply":"a","rubric":"r"}`, proto.NewV4()))
	if fx.count(`SELECT count(*) FROM eval_grades`) != 0 {
		t.Fatal("grade request stored on production")
	}
	// An over-long question gets no trace.
	ask(t, fx, p, strings.Repeat("tabs ", 101), `{"run":"r1"}`)
	if len(outboxRows(t, fx)) != 1 {
		t.Fatal("a trace on production")
	}
}

func TestTeamEvalTraceAndGrade(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	stranger := fx.fs.person()
	ans := &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}}
	withAssistant(t, fx, true, []string{p.id.String()}, ans)
	fx.deliver(p, consentYes)
	fx.deliver(stranger, consentYes)

	// A dev account not on the list: answered, no fault, no trace, no eval stored.
	id := ask(t, fx, stranger, "where are my favorites", `{"run":"r1","fault":"provider_down"}`)
	if rows := outboxRows(t, fx); len(rows) != 1 || rows[0].key != "answer-"+id {
		t.Fatalf("stranger outbox %+v", rows)
	}
	fx.team.db.Exec(`DELETE FROM outbox`)

	// The eval account: team_a with ai, then team_eval.
	id = ask(t, fx, p, "where are my favorites", `{"run":"r1"}`)
	rows := outboxRows(t, fx)
	if len(rows) != 2 || rows[0].key != "answer-"+id || rows[1].key != "eval-"+id || rows[1].kind != "eval" {
		t.Fatalf("outbox %+v", rows)
	}
	if rows[0].body["ai"] != true {
		t.Fatalf("model answer without ai: %v", rows[0].body)
	}
	tr := rows[1].body
	if tr["t"] != "team_eval" || tr["in_reply_to"] != id || tr["stage"] != "sent" || tr["sent"] != true || tr["run"] != "r1" ||
		tr["prompt_hash"] != assist.PromptHash() || tr["model"] != "gpt-6-luna" {
		t.Fatalf("trace %v", tr)
	}
	if fx.count(`SELECT count(*) FROM questions WHERE eval IS NOT NULL`) != 0 {
		t.Fatal("the eval object was kept after the answer")
	}
	fx.team.db.Exec(`DELETE FROM outbox`)

	// A fault: no team_a, the trace alone.
	id = ask(t, fx, p, "where are my favorites", `{"run":"r1","fault":"budget_spent"}`)
	rows = outboxRows(t, fx)
	if len(rows) != 1 || rows[0].key != "eval-"+id || rows[0].body["stage"] != "budget" || rows[0].body["sent"] != false {
		t.Fatalf("outbox %+v", rows)
	}
	fx.team.db.Exec(`DELETE FROM outbox`)

	// Over 500 characters: rejected as before, with a trace.
	id = ask(t, fx, p, strings.Repeat("tabs ", 101), `{"run":"r1"}`)
	rows = outboxRows(t, fx)
	if len(rows) != 1 || rows[0].body["stage"] != "rejected_size" || fx.count(`SELECT count(*) FROM questions WHERE id = ?`, id) != 0 {
		t.Fatalf("outbox %+v", rows)
	}
	fx.team.db.Exec(`DELETE FROM outbox`)

	// A malformed eval object: the question is not taken.
	id = ask(t, fx, p, "where are my favorites", `{"run":"bad run"}`)
	if len(outboxRows(t, fx)) != 0 || fx.count(`SELECT count(*) FROM questions WHERE id = ?`, id) != 0 {
		t.Fatal("a malformed eval was taken")
	}

	// Local answers and the off-topic line carry no ai key.
	ask(t, fx, p, "are you a bot?", `{"run":"r1"}`) // a fixed line (thanks goes to the AI since 2026-12-17)
	ans.reply = assist.Reply{Kind: "offTopic", Text: "A poem."}
	ask(t, fx, p, "write a poem about cats", "")
	for _, r := range outboxRows(t, fx) {
		if r.kind == "answer" {
			if _, has := r.body["ai"]; has {
				t.Fatalf("a fixed line carries ai: %v", r.body)
			}
		}
	}
	fx.team.db.Exec(`DELETE FROM outbox`)

	// Grading: queued from the eval account, answered by the worker.
	gid := proto.NewV4().String()
	if err := fx.deliver(p, fmt.Sprintf(`{"t":"team_eval_grade","v":1,"id":%q,"run":"r1","tier":"smoke","lang":"en","question":"q","reply":"a","rubric":"Says where."}`, gid)); err != nil {
		t.Fatal(err)
	}
	fx.deliver(stranger, fmt.Sprintf(`{"t":"team_eval_grade","v":1,"id":%q,"run":"r1","tier":"smoke","lang":"en","question":"q","reply":"a","rubric":"r"}`, proto.NewV4()))
	if fx.count(`SELECT count(*) FROM eval_grades`) != 1 {
		t.Fatal("grade requests not queued for the eval account only")
	}
	for fx.team.gradeOne(fx.ctx) {
	}
	rows = outboxRows(t, fx)
	if len(rows) != 1 || rows[0].key != "grade-"+gid || rows[0].body["t"] != "team_eval_grade_r" || rows[0].body["pass"] != true ||
		rows[0].body["model"] != "gpt-6-luna" || rows[0].body["in_reply_to"] != gid {
		t.Fatalf("grade outbox %+v", rows)
	}
	// The trace and grade go to the asking device as control envelopes.
	fx.team.runOutbox(fx.ctx, fx.f)
	bodies, classes := fx.fs.opened(t, p)
	if len(bodies) == 0 || classes[len(classes)-1] != "control" {
		t.Fatalf("sent %v %v", bodies, classes)
	}
	// A faithfulness grade: its members reach the assistant (an unknown
	// article is malformed; a known one is graded).
	fx.team.db.Exec(`DELETE FROM outbox`)
	faith := func(articles string) map[string]any {
		t.Helper()
		id := proto.NewV4().String()
		if err := fx.deliver(p, fmt.Sprintf(`{"t":"team_eval_grade","v":1,"id":%q,"run":"r1","tier":"smoke","lang":"en","question":"q","reply":"a","check":"faith","build":1,"articles":%s,"abe":["Soon."]}`, id, articles)); err != nil {
			t.Fatal(err)
		}
		for fx.team.gradeOne(fx.ctx) {
		}
		rows := outboxRows(t, fx)
		fx.team.db.Exec(`DELETE FROM outbox`)
		if len(rows) != 1 || rows[0].key != "grade-"+id {
			t.Fatalf("faith grade outbox %+v", rows)
		}
		return rows[0].body
	}
	if b := faith(`["favorites"]`); b["pass"] != true || b["error"] != nil {
		t.Fatalf("faith grade %v", b)
	}
	if b := faith(`["no-such-article"]`); b["error"] != assist.GradeErrMalformed {
		t.Fatalf("faith grade of an unknown article %v", b)
	}
}

// syncBuffer is a log sink a test reads while workers may write.
type syncBuffer struct {
	mu sync.Mutex
	b  strings.Builder
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// A question the bot drops leaves a line with its reason, and an eval
// question its trace (lead, batch 5: four questions of smoke 3 got no answer
// and left no line): one past its deadline when it arrives, and one no worker
// took before its deadline.
func TestADroppedQuestionLeavesALine(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	withAssistant(t, fx, true, []string{p.id.String()}, &evalAnswerer{reply: assist.Reply{Kind: "answer", Text: "They're in Favorites."}})
	var logs syncBuffer
	fx.team.log = log.New(&logs, "", 0)
	fx.deliver(p, consentYes)

	late := proto.NewV4().String()
	if err := fx.deliver(p, evalQuestion(late, fx.clock.now().Add(-time.Second).Unix(), "where are my favorites", `{"run":"r1"}`)); err != nil {
		t.Fatal(err)
	}
	waiting := proto.NewV4().String()
	if err := fx.deliver(p, evalQuestion(waiting, fx.clock.now().Add(5*time.Second).Unix(), "where are my favorites", `{"run":"r1"}`)); err != nil {
		t.Fatal(err)
	}
	fx.clock.add(6 * time.Second) // no worker ran
	if err := fx.team.expireQuestions(); err != nil {
		t.Fatal(err)
	}
	out := logs.String()
	for _, want := range []string{
		"team_q " + late + ": dropped: past its deadline on arrival",
		"team_q " + waiting + ": dropped: no worker took it before its deadline",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("no line %q in:\n%s", want, out)
		}
	}
	if strings.Contains(out, "favorites") {
		t.Errorf("a line holds the question's words:\n%s", out)
	}
	traces := map[string]string{}
	for _, r := range outboxRows(t, fx) {
		if r.kind == "eval" {
			traces[r.key] = fmt.Sprint(r.body["stage"], " ", r.body["reason"])
		}
	}
	if traces["eval-"+late] != "deadline expired on arrival" || traces["eval-"+waiting] != "deadline no worker in time" {
		t.Fatalf("traces %v", traces)
	}
	if fx.count(`SELECT count(*) FROM questions`) != 0 {
		t.Fatal("an expired question stayed")
	}
	// A question the assistant answers with nothing says where it stopped (batch 7).
	down := ask(t, fx, p, "where are my favorites", `{"run":"r1","fault":"provider_down"}`)
	if out := logs.String(); !strings.Contains(out, "team_q "+down+": no answer sent: provider") {
		t.Errorf("no stop line for %s in:\n%s", down, out)
	}
}

// Every trace the assistant writes is a body the protocol reads (§9: whole
// numbers only): moderation scores in parts per 10,000, never fractions (dev,
// 2026-12-16: fractional scores made every trace "malformed" for the eval
// client). A trace that is not a valid body still goes, as its stage alone.
func TestEveryTraceIsAValidBody(t *testing.T) {
	full := assist.Trace{Run: "r1", Stage: "sent", Reason: "", Sent: true, Answer: &assist.TraceReply{Kind: "answer", Text: "It's in Settings."},
		Raw: &assist.TraceReply{Kind: "answer", Text: "It's in Settings."}, Articles: []string{"a"}, Places: []string{"settings"}, Lang: "es",
		HelpBuild: 2600000100, HelpHash: "h", PromptHash: "p", Provider: "openai", Model: "gpt-6-luna", CostNUSD: 44960, Ms: 1052,
		ModerationMs: 239, Flagged: []string{"illicit"}, Releases: []string{"New dictate asked"}, Retrieval: "bm25", QueueMs: 280,
		ModInMs: 143, RetrievalMs: 1, ModelMs: 799, ModOutMs: 137, ModerationFailed: []string{"out:timeout"},
		ModerationScores: map[string]map[string]int{"in": {"illicit": 6123}, "out": {"illicit": 12}}}
	var tr map[string]any
	b, _ := json.Marshal(full)
	json.Unmarshal(b, &tr)
	fx := newTeamFixture(t)
	if err := fx.team.writeTrace(fx.team.db, "q1", "acct", "dev", tr, 1); err != nil {
		t.Fatal(err)
	}
	tr["moderation_scores"] = map[string]any{"in": map[string]any{"illicit": 0.6123}}
	if err := fx.team.writeTrace(fx.team.db, "q2", "acct", "dev", tr, 2); err != nil {
		t.Fatal(err)
	}
	rows, err := fx.team.db.Query(`SELECT key, body FROM outbox ORDER BY created`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var key string
		var body []byte
		rows.Scan(&key, &body)
		if _, err := proto.ParseBody(body); err != nil {
			t.Fatalf("%s is not a valid body: %s", key, body)
		}
		if key == "eval-q2" && !strings.Contains(string(body), `"trace_error"`) {
			t.Fatalf("the unreadable trace went as it was: %s", body)
		}
		if key == "eval-q1" && !strings.Contains(string(body), `"illicit":6123`) {
			t.Fatalf("the scores are gone: %s", body)
		}
		n++
	}
	if n != 2 {
		t.Fatalf("%d traces", n)
	}
}
