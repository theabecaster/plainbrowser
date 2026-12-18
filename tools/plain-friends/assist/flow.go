package assist

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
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
// was a question: while an open flow has questions left, or when a flow among
// the articles would open with it. Never on a broad question (the tour).
func flowMayAsk(req Request) bool {
	if broadAsked(req) {
		return false
	}
	if req.Flow != nil {
		return req.Flow.Asked < MaxFlowQuestions
	}
	return req.flowArticle() != ""
}

// flowSpent reports whether the open flow has asked all its questions.
func flowSpent(req Request) bool {
	return req.Flow != nil && req.Flow.Asked >= MaxFlowQuestions
}

// nextFlow is the flow the sent answer leaves open: a question back walks the
// open flow on (or opens the first flow among the articles), a device ask
// keeps it as it is, and anything else ends it.
func nextFlow(req Request, c Checked) *Flow {
	switch {
	case c.Kind == KindDevice:
		if req.Flow == nil {
			return nil
		}
		f := *req.Flow
		return &f
	case c.Kind != KindClarify || !c.Model:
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
	var id string
	var asked int
	err := s.db.QueryRowContext(ctx, `SELECT flow, flow_asked FROM assist_turns WHERE account = ? AND role = 'assistant'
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

// evalFlow is the flow the scripted turns leave open: a ["flow", article,
// asked] turn marks the assistant turn before it; any later assistant turn
// without one ends it, as a stored row would. A device ask keeps it, as the
// stored ask does (nextFlow).
func evalFlow(turns []EvalTurn) *Flow {
	var f *Flow
	for _, t := range turns {
		switch t.Role {
		case "assistant":
			f = nil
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
