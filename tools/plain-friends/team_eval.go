package main

// The eval path in team mode (docs/research/team-friend-design.md §12.4):
// one allowlisted account on the dev server sends team_q bodies with an eval
// object and team_eval_grade bodies; the bot answers through the production
// code and sends a team_eval trace after each answer, and a
// team_eval_grade_r after each grade. Who may do this is the assistant's one
// decision (assist.Service.EvalAllowed): on production, or for anyone else,
// the eval object and grade requests are dropped before anything is stored.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// AssistEval is optional: the assistant's eval path (team_assist_real.go).
type AssistEval interface {
	// EvalAllowed is the one decision of who gets eval behaviour.
	EvalAllowed(account string) bool
	// ParseEval validates a team_q's eval object and returns it as stored.
	ParseEval(raw []byte) ([]byte, error)
	// Grade answers a team_eval_grade body with team_eval_grade_r's members
	// (in_reply_to and t, v excluded); false drops it.
	Grade(ctx context.Context, account string, body []byte) (map[string]any, bool)
}

// evalTraceLife is how long a trace or grade reply may wait to be sent: the
// runner waits for it well past the answer's 5 s.
const evalTraceLife = 2 * time.Minute

func (t *Team) evalAI() AssistEval {
	if e, ok := t.ai.(AssistEval); ok {
		return e
	}
	return nil
}

// evalAllowed reports whether account gets eval behaviour (the assistant
// decides; no assistant, none).
func (t *Team) evalAllowed(account proto.ID) bool {
	e := t.evalAI()
	return e != nil && e.EvalAllowed(account.String())
}

func (t *Team) parseEval(raw []byte) ([]byte, error) {
	e := t.evalAI()
	if e == nil {
		return nil, errors.New("no eval")
	}
	return e.ParseEval(raw)
}

func nullBytes(b []byte) any {
	if b == nil {
		return nil
	}
	return b
}

// traceAlone writes a trace for a question the assistant never saw: over the
// size limit, or the assistant switched off.
func (t *Team) traceAlone(in *Incoming, qid string, eval []byte, stage string) error {
	return t.traceDropped(t.db, qid, in.Header.SenderAccount.String(), in.Header.SenderDevice.String(), eval, stage, "")
}

// traceDropped writes the trace of an eval question that no worker answered
// (stage and reason say why), so the runner is told instead of waiting.
func (t *Team) traceDropped(x execer, qid, account, device string, eval []byte, stage, reason string) error {
	var e struct {
		Run string `json:"run"`
	}
	json.Unmarshal(eval, &e)
	tr := map[string]any{"run": e.Run, "stage": stage, "reason": reason, "sent": false, "articles": []string{}, "places": []string{}}
	return t.writeTrace(x, qid, account, device, tr, t.ms())
}

type execer interface {
	Exec(query string, args ...any) (sql.Result, error)
}

// writeTrace writes the team_eval body for question qid to the outbox, to
// the asking device only. created orders it after the question's team_a.
func (t *Team) writeTrace(x execer, qid, account, device string, tr map[string]any, created int64) error {
	body := map[string]any{}
	for k, v := range tr {
		body[k] = v
	}
	body["t"], body["v"], body["in_reply_to"] = "team_eval", 1, qid
	data := mustJSON(body)
	// A body the protocol cannot read (a fraction, say: §9 takes whole numbers only) would
	// reach the eval client as "malformed" and the row would wait for nothing (dev,
	// 2026-12-16): such a trace goes as its stage and reason alone, with the line why.
	if _, perr := proto.ParseBody(data); perr != nil {
		t.log.Printf("eval-%s: the trace is not a valid body; sent as its stage alone", qid)
		data = mustJSON(map[string]any{"t": "team_eval", "v": 1, "in_reply_to": qid, "run": tr["run"], "stage": tr["stage"],
			"reason": tr["reason"], "sent": tr["sent"], "articles": []string{}, "places": []string{}, "trace_error": "not a valid body"})
	}
	_, err := x.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, ?, 'eval', ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
		"eval-"+qid, proto.NewV7(time.Now()).String(), account, device, laneNow, data, created,
		t.now().Add(evalTraceLife).UnixMilli(), time.Now().UnixMilli())
	return err
}

type teamEvalGradeBody struct {
	V  *int64 `json:"v"`
	ID string `json:"id"`
}

// onEvalGrade queues a team_eval_grade from an eval account; from anyone
// else it is dropped.
func (t *Team) onEvalGrade(ctx context.Context, f *Friend, in *Incoming) error {
	if !t.evalAllowed(in.Header.SenderAccount) {
		return nil
	}
	var g teamEvalGradeBody
	if err := json.Unmarshal(in.Raw, &g); err != nil || g.V == nil || *g.V != 1 || !isUUID(g.ID) {
		return skip("team_eval_grade: malformed")
	}
	if t.hasOutbox("grade-" + g.ID) {
		return nil // answered before a restart
	}
	if _, err := t.db.Exec(`INSERT INTO eval_grades (id, account, device, body, state, created) VALUES (?, ?, ?, ?, 'pending', ?)
		ON CONFLICT (id) DO NOTHING`, g.ID, in.Header.SenderAccount.String(), in.Header.SenderDevice.String(), []byte(in.Raw), t.ms()); err != nil {
		return t.fail(f, "team_eval_grade", err)
	}
	select {
	case t.graded <- struct{}{}:
	default:
	}
	return nil
}

// gradeOne takes one waiting grade request, asks the assistant, and writes
// the team_eval_grade_r to the outbox; it reports whether it took one.
func (t *Team) gradeOne(ctx context.Context) bool {
	e := t.evalAI()
	if e == nil {
		return false
	}
	var id, account, device string
	var body []byte
	err := t.db.QueryRow(`UPDATE eval_grades SET state = 'grading' WHERE id = (SELECT id FROM eval_grades WHERE state = 'pending'
		ORDER BY created LIMIT 1) RETURNING id, account, device, body`).Scan(&id, &account, &device, &body)
	if errors.Is(err, sql.ErrNoRows) {
		return false
	}
	if err != nil {
		t.fatal(fmt.Errorf("eval grades: %w", err))
		return false
	}
	out, ok := e.Grade(ctx, account, body)
	tx, err := t.db.Begin()
	if err != nil {
		t.fatal(fmt.Errorf("eval grades: %w", err))
		return true
	}
	defer tx.Rollback()
	res, err := tx.Exec(`DELETE FROM eval_grades WHERE id = ? AND state = 'grading'`, id)
	if err != nil {
		t.fatal(fmt.Errorf("eval grades: %w", err))
		return true
	}
	if n, _ := res.RowsAffected(); n == 1 && ok {
		out["t"], out["v"], out["in_reply_to"] = "team_eval_grade_r", 1, id
		if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
			VALUES (?, ?, ?, ?, 'eval', ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
			"grade-"+id, proto.NewV7(time.Now()).String(), account, device, laneNow, mustJSON(out), t.ms(),
			t.now().Add(evalTraceLife).UnixMilli(), time.Now().UnixMilli()); err != nil {
			t.fatal(fmt.Errorf("eval grades: %w", err))
			return true
		}
	}
	if err := tx.Commit(); err != nil {
		t.fatal(fmt.Errorf("eval grades: %w", err))
		return true
	}
	select {
	case t.sendWake <- struct{}{}:
	default:
	}
	return true
}
