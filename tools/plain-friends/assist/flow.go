package assist

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Troubleshooting flows (docs/research/team-app-knowledge-plan.md, part 2).
// A help article of kind fix is a flow: a few numbered steps, each one check
// the person can do, each answer going on to a later step or ending it
// ([design], [likely], [bug]). The model walks it one question a turn.
//
// Retrieval sees only this question and the one before, and the thread keeps
// six turns, so a short reply ("no") would lose the flow. The open flow is
// therefore kept with the thread: each assistant row of assist_turns carries
// the flow it left open (its article and the questions asked in it), deleted
// with the row (24 hours, a withdrawal, a deleted chat, a forgotten account).
// While a flow is open its article is pinned into the request, and the server,
// not the model, ends it after MaxFlowQuestions questions with the report
// offer (Check).

// KindFix is the help article kind of a troubleshooting flow.
const KindFix = "fix"

// MaxFlowQuestions is the most questions one flow asks: the fifth is never
// asked; the flow ends with the report offer instead.
const MaxFlowQuestions = 4

// reasonFlowEnd is Checked.Reason when the server ended a flow (Check).
const reasonFlowEnd = "flow ended"

// Flow is a troubleshooting flow open in the thread: its article and how many
// questions were asked in it.
type Flow struct {
	ID    string
	Asked int
}

// flowArticle is the id of the first flow among the request's articles, or "".
func (req *Request) flowArticle() string {
	for _, a := range req.Articles {
		if a.Kind == KindFix {
			return a.ID
		}
	}
	return ""
}

// pinFlow puts the open flow's article first in the request, beside at most
// TopArticles others that are not flows (a flow rides along, as in
// Retrieve): a short reply ("no") must not lose the flow it answers. A flow
// whose article this build's help lacks is dropped.
func (req *Request) pinFlow(h *Help, question string) {
	if req.Flow == nil {
		return
	}
	if broadAsked(*req) {
		// A broad question ("what can you do?") is the tour's, never a step's
		// answer: the flow ends.
		req.Flow = nil
		return
	}
	var pinned *HelpArticle
	for i := range h.Articles {
		if h.Articles[i].ID == req.Flow.ID && h.Articles[i].Kind == KindFix {
			pinned = &h.Articles[i]
			break
		}
	}
	if pinned == nil {
		req.Flow = nil
		return
	}
	if len(req.Articles) > 0 && req.Articles[0].ID == pinned.ID {
		return
	}
	arts := []HelpArticle{*pinned}
	for _, a := range req.Articles {
		if a.Kind == KindFix || len(arts) == TopArticles+1 {
			continue
		}
		for i := range h.Articles {
			if h.Articles[i].ID == a.ID {
				arts = append(arts, h.Articles[i])
				break
			}
		}
	}
	req.useArticles(h, arts, question)
}

// flowMayAsk reports whether a question back may go though the last answer
// was a question: only while an open flow has questions left. Opening a flow
// is an ordinary question back: never right after the model's own question,
// never on a broad question (the tour).
func flowMayAsk(req Request) bool {
	return req.Flow != nil && req.Flow.Asked < MaxFlowQuestions && !broadAsked(req)
}

// flowQuestion reports whether a question back walks a flow: one is open, or
// one among the articles opens with it (nextFlow).
func flowQuestion(req Request) bool {
	return req.Flow != nil || req.flowArticle() != ""
}

// flowSpent reports whether the open flow has asked all its questions.
func flowSpent(req Request) bool {
	return req.Flow != nil && req.Flow.Asked >= MaxFlowQuestions
}

// reAsks is a question mark that ends a sentence, before any closing quote
// or bracket: "Is Wi-Fi on?", Does it say "Can't connect?" Try again.
var reAsks = regexp.MustCompile(`\?["'”’»)\]]*(\s|$)`)

// reFlowSentence ends a sentence for dropQuestions: its mark, any closing
// quotes or brackets, then a space or the end.
var reFlowSentence = regexp.MustCompile(`[.!?…]+["'”’»)\]]*(\s+|$)`)

// asksBack reports a reply text that asks the person something: a sentence
// in it ends with a question mark ("Try again. Does it send now?").
func asksBack(text string) bool {
	return reAsks.MatchString(text)
}

// dropQuestions takes the questions off the end of a text ("Try again. Does
// it send now?" is "Try again."): "" when it is only questions, or when a
// question is left before other words, which may lean on it ("Is Wi-Fi on?
// If so, try again.").
func dropQuestions(text string) string {
	var sentences []string
	last := 0
	for _, m := range reFlowSentence.FindAllStringIndex(text, -1) {
		sentences = append(sentences, text[last:m[1]])
		last = m[1]
	}
	if last < len(text) {
		sentences = append(sentences, text[last:])
	}
	for len(sentences) > 0 && asksBack(sentences[len(sentences)-1]) {
		sentences = sentences[:len(sentences)-1]
	}
	rest := strings.TrimSpace(strings.Join(sentences, ""))
	if asksBack(rest) {
		return ""
	}
	return rest
}

// flowAsks reports a model reply that asks a question in the flow: a question
// back, or, while a flow is open, an answer that still asks something. The
// server counts it, not the model's kind: both use one of the flow's
// MaxFlowQuestions questions.
func flowAsks(r Reply, req Request) bool {
	return r.Kind == KindClarify || r.Kind == KindAnswer && req.Flow != nil && asksBack(r.Text)
}

// followFlow is the flow a device ask's one more call answers in: the ask's,
// or the thread's open one when that is the same flow walked further since
// (an answer stored in between), so the call never asks a question the
// flow already used.
func followFlow(ask, open *Flow) *Flow {
	if ask != nil && open != nil && open.ID == ask.ID && open.Asked > ask.Asked {
		return open
	}
	return ask
}

// nextFlow is the flow the sent answer leaves open: a question (Checked.Asks)
// or a device ask walks the open flow on, a question back opens the first
// flow among the articles, and anything else ends it.
func nextFlow(req Request, c Checked) *Flow {
	switch {
	case c.Kind == KindDevice:
		// The ask is a question too: it counts against the flow's questions.
		if req.Flow == nil {
			return nil
		}
		return &Flow{ID: req.Flow.ID, Asked: req.Flow.Asked + 1}
	case !c.Asks || !c.Model:
		return nil
	case req.Flow != nil:
		return &Flow{ID: req.Flow.ID, Asked: req.Flow.Asked + 1}
	}
	if id := req.flowArticle(); id != "" {
		return &Flow{ID: id, Asked: 1}
	}
	return nil
}

// flowBlock is the <flow> tag before the question while a flow is open.
func flowBlock(f *Flow) string {
	if f == nil {
		return ""
	}
	return fmt.Sprintf("<flow article=%q asked=\"%d\" left=\"%d\"/>\n", f.ID, f.Asked, max(0, MaxFlowQuestions-f.Asked))
}

// flowCols are the stored flow of an assistant row: its article ("" for
// none) and the questions asked.
func flowCols(f *Flow) (string, int) {
	if f == nil {
		return "", 0
	}
	return f.ID, f.Asked
}

// openFlow is the flow the newest assistant row of the account's thread left
// open since the last withdrawal, within the thread's lifetime; nil for none.
func (s *Service) openFlow(ctx context.Context, account string, now time.Time) (*Flow, error) {
	return threadFlow(ctx, s.db, account, now)
}

// threadFlow is openFlow read through q: the database, or the transaction
// that stores the next answer (flowWrite).
func threadFlow(ctx context.Context, q Querier, account string, now time.Time) (*Flow, error) {
	var id string
	var asked int
	err := q.QueryRowContext(ctx, `SELECT flow, flow_asked FROM assist_turns WHERE account = ? AND role = 'assistant'
		AND epoch >= COALESCE((SELECT withdrawn_epoch FROM assist_consent WHERE account = ?), 0) AND at > ?
		ORDER BY id DESC LIMIT 1`, account, account, now.Add(-ThreadLifetime).Unix()).Scan(&id, &asked)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil || id == "" {
		return nil, err
	}
	return &Flow{ID: id, Asked: asked}, nil
}

// flowWrite is the flow an answer leaves open (Next), and, when Guard, the
// flow the answer was made for (Base). The write checks Base against the
// thread's open flow in its own transaction: two answers made at once from
// one open flow must not both count as the same question (errFlowMoved).
type flowWrite struct {
	Next, Base *Flow
	Guard      bool
}

// maxFlowRetries is how many times one answer is checked again after another
// moved the open flow (finish); past it, the answer is not sent.
const maxFlowRetries = 3

// errFlowMoved is a write refused because another answer moved the thread's
// open flow (to Now) since the answer was made: Check it again from Now.
type errFlowMoved struct{ Now *Flow }

func (e errFlowMoved) Error() string { return "assist: the open flow moved" }

// sameFlow reports two flows equal, nil for none.
func sameFlow(a, b *Flow) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

// still refuses the write (errFlowMoved) when the thread's open flow is no
// longer the one the answer was made for. Called inside the write's
// transaction (BEGIN IMMEDIATE), so no other answer is stored in between.
func (fw flowWrite) still(ctx context.Context, tx Querier, account string, now time.Time) error {
	if !fw.Guard {
		return nil
	}
	cur, err := threadFlow(ctx, tx, account, now)
	if err != nil {
		return err
	}
	if !sameFlow(cur, fw.Base) {
		return errFlowMoved{Now: cur}
	}
	return nil
}

// askFlow is the flow a device ask left open (its assist_turns row), for the
// ask's one more call; nil for none or an ask that is gone.
func (s *Service) askFlow(ctx context.Context, account, qid string) (*Flow, error) {
	var id string
	var asked int
	err := s.db.QueryRowContext(ctx, `SELECT t.flow, t.flow_asked FROM assist_asks a JOIN assist_turns t ON t.id = a.aturn
		WHERE a.qid = ? AND a.account = ?`, qid, account).Scan(&id, &asked)
	if errors.Is(err, sql.ErrNoRows) || err == nil && id == "" {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &Flow{ID: id, Asked: asked}, nil
}

// evalFlow is the flow the scripted turns leave open: a ["flow", article,
// asked] turn marks the assistant turn before it; any later assistant turn
// without one ends it, as a stored row would. A device ask keeps it, as the
// stored ask does, counted as a question (nextFlow).
func evalFlow(turns []EvalTurn) *Flow {
	var f *Flow
	for _, t := range turns {
		switch t.Role {
		case "assistant":
			f = nil
		case "ask":
			if f != nil {
				f = &Flow{ID: f.ID, Asked: f.Asked + 1} // the ask is a question (nextFlow)
			}
		case "flow":
			f = &Flow{ID: t.Text, Asked: t.Asked}
		}
	}
	return f
}

// parseAsked reads a flow turn's question count: 1 to MaxFlowQuestions.
func parseAsked(s string) (int, bool) {
	n, err := strconv.Atoi(s)
	return n, err == nil && n >= 1 && n <= MaxFlowQuestions
}

// flowTrace is a flow as the eval trace names it: "<article> <asked>", "" for none.
func flowTrace(f *Flow) string {
	if f == nil {
		return ""
	}
	return fmt.Sprintf("%s %d", f.ID, f.Asked)
}
