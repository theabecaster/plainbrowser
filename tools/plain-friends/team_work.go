package main

// Work beside the receive loop (review round 1): a slow provider or mail
// service must never hold the queue, so a question waiting for its answer,
// or the day's mail, never delays a consent change or another person's
// question. The assistant's calls and the mail run in workers that touch
// only the database and their own service; each claims its row durably
// (questions "asking", mail "sending") before the call. Sending messages
// needs the friend's protocol state, which has one owner, the receive
// loop: the outbox runs there between rows, a bounded slice at a time,
// and yields as soon as a queue row is waiting (team_outbox.go).

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// questionWorkers is how many questions are with the assistant at once:
// the assistant's own cap of provider calls (PLAIN_TEAM_AI_CONCURRENCY,
// §8.5), so a worker never waits on a slot another worker holds.
var questionWorkers = assistWorkers()

// fatal hands a worker's failed save to the receive loop, which stops the
// process the way a failed state save does (fatal.go).
func (t *Team) fatal(err error) {
	t.log.Printf("FATAL: %v", err)
	select {
	case t.fatalCh <- err:
	default:
	}
}

// startWorkers starts the mail worker, the question workers and the
// assistant's upkeep; they end with ctx.
func (t *Team) startWorkers(ctx context.Context, f *Friend) error {
	if res, err := t.db.Exec(`DELETE FROM questions WHERE state = 'asking'`); err != nil {
		return err // a question cut short by a restart is long past its 5 s
	} else if n, _ := res.RowsAffected(); n > 0 {
		t.log.Printf("team_q: dropped %d cut short by the restart", n)
	}
	if err := t.expireQuestions(); err != nil {
		return err
	}
	if err := t.recoverMail(); err != nil {
		return err
	}
	t.goLoop(ctx, time.Second, nil, t.runMail)
	for range questionWorkers {
		t.goLoop(ctx, 250*time.Millisecond, t.asked, func(ctx context.Context) {
			for ctx.Err() == nil && t.answerOne(ctx) {
			}
		})
	}
	t.goLoop(ctx, time.Minute, nil, t.maintain)
	if _, ok := t.ai.(AssistEval); ok {
		if _, err := t.db.Exec(`DELETE FROM eval_grades WHERE state = 'grading'`); err != nil {
			return err // a grade cut short by a restart: the runner asks again
		}
		t.goLoop(ctx, 250*time.Millisecond, t.graded, func(ctx context.Context) {
			for ctx.Err() == nil && t.gradeOne(ctx) {
			}
		})
	}
	t.goLoop(ctx, 250*time.Millisecond, t.sendWake, func(ctx context.Context) { t.runOutbox(ctx, f) })
	t.goLoop(ctx, 500*time.Millisecond, nil, func(ctx context.Context) { t.runDaily(ctx, f) })
	if t.gate != nil {
		t.goLoop(ctx, t.gate.every, nil, func(ctx context.Context) { t.gate.Poll(ctx, t.gatedWaiting()) })
	}
	return nil
}

// goLoop runs loop on its own goroutine, counted in t.workers.
func (t *Team) goLoop(ctx context.Context, d time.Duration, wake chan struct{}, fn func(context.Context)) {
	t.workers.Add(1)
	go func() {
		defer t.workers.Done()
		t.loop(ctx, d, wake, fn)
	}()
}

// stopWorkers waits, at most timeout, for the loops to end once their
// context is done: an answer or a mail under way stops at its next step and
// leaves its row as it was (pending), for the next start. False when one did
// not end in time.
func (t *Team) stopWorkers(timeout time.Duration) bool {
	done := make(chan struct{})
	go func() {
		t.workers.Wait()
		close(done)
	}()
	select {
	case <-done:
		return true
	case <-time.After(timeout):
		return false
	}
}

// loop runs fn now, then every d or when wake fires, until ctx ends.
func (t *Team) loop(ctx context.Context, d time.Duration, wake chan struct{}, fn func(context.Context)) {
	for {
		if fatal.isStopping() {
			return
		}
		fn(ctx)
		select {
		case <-ctx.Done():
			return
		case <-wake:
		case <-time.After(d):
		}
	}
}

// AssistAuthorizer is optional: whether the consent a question was answered
// under still stands (not withdrawn, account not deleted), read inside the
// transaction that writes the answer to the outbox.
type AssistAuthorizer interface {
	StillAuthorized(ctx context.Context, tx *sql.Tx, q AssistQuestion) (bool, error)
}

// AssistMaintainer is optional: the assistant's upkeep (its retention),
// run at start and hourly whether or not questions come.
// AssistStopper is optional: the assistant's own work (a cold article-vector
// build) ends at the process's stop, its spend settled, within timeout.
// AssistWarmer is optional: the assistant's warm-up before the event stream
// (runTeam). It returns one line for the log.
type AssistWarmer interface {
	WarmUp(ctx context.Context) string
}

type AssistStopper interface {
	Stop(timeout time.Duration) bool
}

type AssistMaintainer interface {
	Maintain(ctx context.Context) error
}

func (t *Team) maintain(ctx context.Context) {
	if err := t.expireQuestions(); err != nil {
		t.fatal(fmt.Errorf("questions: %w", err))
		return
	}
	if err := t.chatMaintain(); err != nil {
		t.log.Printf("chat log upkeep: %v", err)
	}
	if err := t.flagPrune(); err != nil {
		t.log.Printf("flag log upkeep: %v", err)
	}
	m, ok := t.ai.(AssistMaintainer)
	if !ok || time.Since(t.maintained) < time.Hour {
		return
	}
	t.maintained = time.Now()
	if err := m.Maintain(ctx); err != nil {
		t.log.Printf("assistant upkeep: %v", err)
	}
}

// expireQuestions erases questions past their deadline, and answered
// ones a minute after it, whether or not the assistant is on (at start,
// in upkeep, before each claim). With the assistant off, none waits.
func (t *Team) expireQuestions() error {
	now := t.ms()
	// A question no worker took before its deadline leaves a line, and an eval
	// question its trace (lead, batch 5: never a silent drop).
	if err := t.noteExpired(now); err != nil {
		return err
	}
	if t.ai == nil || t.cfg.AIOff {
		_, err := t.db.Exec(`DELETE FROM questions WHERE state != 'done' OR deadline < ?`, now-time.Minute.Milliseconds())
		return err
	}
	_, err := t.db.Exec(`DELETE FROM questions WHERE (state != 'done' AND deadline <= ?) OR (state = 'done' AND deadline < ?)`,
		now, now-time.Minute.Milliseconds())
	return err
}

// noteExpired logs each waiting question past its deadline, and writes an
// eval question's trace, before expireQuestions erases them.
func (t *Team) noteExpired(now int64) error {
	rows, err := t.db.Query(`SELECT id, account, device, received, eval FROM questions WHERE state = 'pending' AND deadline <= ?`, now)
	if err != nil {
		return err
	}
	type expired struct {
		id, account, device string
		received            int64
		eval                []byte
	}
	var list []expired
	for rows.Next() {
		var e expired
		var received sql.NullInt64
		if err := rows.Scan(&e.id, &e.account, &e.device, &received, &e.eval); err != nil {
			rows.Close()
			return err
		}
		e.received = received.Int64
		list = append(list, e)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, e := range list {
		waited := int64(-1)
		if e.received > 0 {
			waited = now - e.received
		}
		t.log.Printf("team_q %s: dropped: no worker took it before its deadline (waited %d ms)", e.id, waited)
		if len(e.eval) > 0 {
			if err := t.traceDropped(t.db, e.id, e.account, e.device, e.eval, "deadline", "no worker in time"); err != nil {
				return err
			}
		}
	}
	return nil
}

// answerOne takes one waiting question, asks the assistant within the
// question's deadline, and writes the answer to the outbox; it reports
// whether it took one. The question's words are emptied once answered. The
// answer is written only while the question's claim stands: a purge or a
// withdrawn consent meanwhile deletes the claim, and the answer goes nowhere.
func (t *Team) answerOne(ctx context.Context) bool {
	if err := t.expireQuestions(); err != nil {
		t.fatal(fmt.Errorf("questions: %w", err))
		return false
	}
	if t.ai == nil || t.cfg.AIOff {
		return false
	}
	q, deadline, received, ok, err := t.claimQuestion(ctx)
	if err != nil {
		t.fatal(fmt.Errorf("questions: %w", err))
		return false
	}
	if !ok {
		return false
	}
	q.Expires = time.UnixMilli(deadline)
	if received > 0 {
		q.Received = time.UnixMilli(received)
	}
	q.Abe = t.ownerTurns(q.Account, q.Epoch)
	actx, cancel := context.WithTimeout(ctx, q.Expires.Sub(t.now()))
	out, err := t.ai.Handle(actx, q)
	cancel()
	// The process is stopping: whatever the call brought, nothing is written
	// now. The question stays as it was; the next start drops it ('asking',
	// startWorkers), its few seconds long gone, and the phone has answered
	// from its own help.
	if ctx.Err() != nil {
		return false
	}
	if err != nil {
		t.log.Printf("team_q %s: no answer", q.ID) // the assistant's error text stays out of the log
	}
	if !out.Deadline.IsZero() && out.Deadline.Before(q.Expires) {
		q.Expires = out.Deadline // the assistant's one deadline also bounds delivery
	}
	tx, terr := t.db.Begin()
	if terr != nil {
		t.fatal(fmt.Errorf("questions: %w", terr))
		return true
	}
	defer tx.Rollback()
	// The first write takes the database's write lock, so the authorization
	// read below sees every revocation or deletion committed before it, and
	// none can commit until this answer is written. The claim must still stand.
	res, uerr := tx.Exec(`UPDATE questions SET state = 'done', text = '', eval = NULL WHERE id = ? AND state = 'asking'`, q.ID)
	if uerr != nil {
		t.fatal(fmt.Errorf("questions: %w", uerr))
		return true
	}
	claimed, _ := res.RowsAffected()
	authorized := claimed == 1
	if az, ok := t.ai.(AssistAuthorizer); ok && authorized && err == nil && out.Send {
		ok, aerr := az.StillAuthorized(ctx, tx, q)
		if aerr != nil {
			t.fatal(fmt.Errorf("questions: %w", aerr))
			return true
		}
		authorized = ok
	}
	answered := false
	if err == nil && out.Send && authorized && strings.TrimSpace(out.Text) != "" && answerKind(out.Kind) && t.now().Before(q.Expires) {
		answered = true
		// A follow-up after a device card answers the question the ask was for.
		replyTo := q.ID
		if q.FollowUp != "" {
			replyTo = q.FollowUp
		}
		a := map[string]any{"t": "team_a", "v": 1, "in_reply_to": replyTo, "kind": out.Kind, "text": clip(proto.Clean(out.Text), 4000)}
		if out.Reason != "" {
			a["reason"] = out.Reason // a device ask: the app shows its own fixed line for it
		}
		if out.AI {
			a["ai"] = true // the model's own words: the app shows the AI byline
		}
		if out.Place != "" {
			a["place"] = out.Place
		}
		if out.Offer != "" {
			a["offer"] = out.Offer
		}
		// Not kept for the reading log here: the phone sends the answer it showed
		// (team_log), and only that is kept (docs/privacy.md, "the answer shown").
		// The outbox row carries the shortened deadline: delivery never passes it.
		if _, err := tx.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
			VALUES (?, ?, ?, ?, 'answer', ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
			"answer-"+q.ID, proto.NewV7(time.Now()).String(), q.Account, q.Device, laneNow, mustJSON(a), t.ms(), q.Expires.UnixMilli(),
			time.Now().UnixMilli()); err != nil {
			t.fatal(fmt.Errorf("questions: %w", err))
			return true
		}
	}
	fixedSent := false
	// A question from a build with no stand-in answer (q.Auto) never goes
	// unanswered while its chat stands: a fixed line instead (unansweredLine).
	if !answered && q.Auto && claimed == 1 && t.now().Before(q.Expires) {
		current := true
		if az, ok := t.ai.(AssistAuthorizer); ok {
			c, aerr := az.StillAuthorized(ctx, tx, q)
			if aerr != nil {
				t.fatal(fmt.Errorf("questions: %w", aerr))
				return true
			}
			current = c
		}
		if line, offer := unansweredLine(out, err, q.Lang); current && line != "" {
			replyTo := q.ID
			if q.FollowUp != "" {
				replyTo = q.FollowUp
			}
			if ferr := t.sendFixed(tx, replyTo, q.Account, q.Device, line, offer, q.Expires); ferr != nil {
				t.fatal(fmt.Errorf("questions: %w", ferr))
				return true
			}
			fixedSent = true
		}
	}
	// The flag log (team_flags.go): a refused reply or a flagged question.
	flagQID := q.ID
	if q.FollowUp != "" {
		flagQID = q.FollowUp
	}
	if claimed == 1 && authorized && err == nil {
		if ferr := t.flagAnswer(tx, q, flagQID, out); ferr != nil {
			t.fatal(fmt.Errorf("questions: %w", ferr))
			return true
		}
	}
	if out.Trace != nil && claimed == 1 {
		// The eval trace goes after the team_a, or alone.
		if !answered && out.Send {
			out.Trace["sent"] = false
			if !authorized {
				out.Trace["stage"] = "consent"
			} else {
				out.Trace["stage"] = "deadline"
			}
			delete(out.Trace, "answer")
		}
		if err := t.writeTrace(tx, q.ID, q.Account, q.Device, out.Trace, t.ms()+1); err != nil {
			t.fatal(fmt.Errorf("questions: %w", err))
			return true
		}
	}
	if err := tx.Commit(); err != nil {
		t.fatal(fmt.Errorf("questions: %w", err))
		return true
	}
	if answered {
		t.noteAnswer(q, flagQID, out)
	} else if fixedSent {
		t.log.Printf("team_q %s: a fixed line sent: %s", q.ID, out.Stop)
	} else if err == nil {
		// No answer sent: the line says where it stopped (lead, batch 7: a question in the
		// first seconds after a start got a trace and no answer, and no line said why).
		why := out.Stop
		switch {
		case out.Send && !authorized:
			why = "consent or the chat ended during the call"
		case out.Send:
			why = "past its deadline before delivery"
		case why == "":
			why = "no answer"
		}
		t.log.Printf("team_q %s: no answer sent: %s", q.ID, why)
	}
	select {
	case t.sendWake <- struct{}{}:
	default:
	}
	return true
}

// claimQuestion claims the next waiting question, and reads its account's
// chat generation in the same transaction: a delete (team_forget.go) either
// commits first, and the question is gone, or after, and the question carries
// the generation the delete then moves on.
func (t *Team) claimQuestion(ctx context.Context) (q AssistQuestion, deadline, received int64, ok bool, err error) {
	tx, err := t.db.Begin()
	if err != nil {
		return q, 0, 0, false, err
	}
	defer tx.Rollback()
	var can, auto int64
	err = tx.QueryRow(`UPDATE questions SET state = 'asking' WHERE id = (SELECT id FROM questions WHERE state = 'pending'
		ORDER BY deadline LIMIT 1) RETURNING id, account, device, text, lang, provider, build, epoch, deadline, received, eval, can, follow, auto`).
		Scan(&q.ID, &q.Account, &q.Device, &q.Text, &q.Lang, &q.Provider, &q.Build, &q.Epoch, &deadline, &received, &q.Eval, &can, &q.FollowUp, &auto)
	if errors.Is(err, sql.ErrNoRows) {
		return q, 0, 0, false, nil
	}
	if err != nil {
		return q, 0, 0, false, err
	}
	q.CanDevice = can == 1
	q.Auto = auto == 1
	if q.Gen, err = t.chatGen(ctx, tx, q.Account); err != nil {
		return q, 0, 0, false, err
	}
	return q, deadline, received, true, tx.Commit()
}

// gatedWaiting reports whether a message waits for the replica (any
// outbox row but an answer that is not yet confirmed).
func (t *Team) gatedWaiting() bool {
	var n int
	t.db.QueryRow(`SELECT count(*) FROM outbox WHERE state = 'pending' AND kind NOT IN ('answer', 'eval') AND wall > ?`,
		t.gate.Confirmed().UnixMilli()).Scan(&n)
	return n > 0
}

// sendFixed queues a fixed line as the answer to question id (team_a, kind
// unknown), before the question's deadline; offer "report" shows Send to the
// Team under it.
func (t *Team) sendFixed(db execer, id, account, device, line, offer string, deadline time.Time) error {
	a := map[string]any{"t": "team_a", "v": 1, "in_reply_to": id, "kind": "unknown", "text": line}
	if offer != "" {
		a["offer"] = offer
	}
	_, err := db.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, ?, 'answer', ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
		"answer-"+id, proto.NewV7(time.Now()).String(), account, device, laneNow, mustJSON(a), t.ms(), deadline.UnixMilli(),
		time.Now().UnixMilli())
	return err
}

// sendConsentState queues the account's AI choice (team_a, kind "consent":
// "yes", "no" or "none" as its text, the record's epoch) under key, for one
// device, or for every device of the account when device is "". It answers
// question inReplyTo, or names "consent" when it answers no question.
func (t *Team) sendConsentState(db execer, key, inReplyTo, account, device, state string, epoch int64, expires time.Time) error {
	if state == "off" {
		state = "no"
	}
	a := map[string]any{"t": "team_a", "v": 1, "in_reply_to": inReplyTo, "kind": consentKind, "text": state, "epoch": epoch}
	_, err := db.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, ?, 'answer', ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
		key, proto.NewV7(time.Now()).String(), account, device, laneNow, mustJSON(a), t.ms(), expires.UnixMilli(),
		time.Now().UnixMilli())
	return err
}

// unansweredLine is the fixed line for a question nothing was sent for: the
// minute and day limits as they are, "not sure" when the checks or the moderation
// stopped the reply, and the unavailable line for the rest (the gate, the
// provider, the budget, the deadline). A question whose chat ended (consent)
// gets nothing.
func unansweredLine(out AssistOutcome, err error, lang string) (line, offer string) {
	if err != nil {
		return inLang(lang, lineUnavailable, lineUnavailableES), "report"
	}
	stage, _, _ := strings.Cut(out.Stop, " ")
	switch stage {
	case "consent", "rejected_size":
		return "", ""
	case "rate":
		return inLang(lang, linePerPerson, linePerPersonES), ""
	case "rate_minute":
		return inLang(lang, linePerMinute, linePerMinuteES), ""
	case "total":
		return inLang(lang, lineTotal, lineTotalES), ""
	case "checks", "refused":
		return inLang(lang, lineNotSure, lineNotSureES), "report"
	}
	return inLang(lang, lineUnavailable, lineUnavailableES), "report"
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
