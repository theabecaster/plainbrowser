package ops

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

// aiReport is a stored report of an AI summary (POST /v1/ai-reports). It
// names no person: there is no reporter and no author.
type aiReport struct {
	ID       ids.ID
	Feature  string
	Reason   int
	Answer   string
	PageURL  *string
	Query    *string
	Sources  []string
	Model    string
	Platform string
	Received time.Time
	State    string
	Outcome  *string
}

var aiReasons = map[int]string{1: "wrong", 2: "offensive", 3: "harmful", 4: "other"}

func (e *Env) aiReports(ctx context.Context, where string, args ...any) ([]*aiReport, error) {
	rows, err := e.Pool.Query(ctx, `SELECT report_id, feature, reason, answer, page_url, query, sources, model, platform, received_at, state, outcome
		FROM ai_reports WHERE `+where, args...)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (*aiReport, error) {
		var r aiReport
		err := row.Scan(&r.ID, &r.Feature, &r.Reason, &r.Answer, &r.PageURL, &r.Query, &r.Sources, &r.Model, &r.Platform, &r.Received, &r.State, &r.Outcome)
		return &r, err
	})
}

// aiReportByID finds one AI report by id, or nil.
func (e *Env) aiReportByID(ctx context.Context, id string) (*aiReport, error) {
	rid, err := ids.Parse(id)
	if err != nil {
		return nil, nil
	}
	list, err := e.aiReports(ctx, `report_id = $1`, rid)
	if err != nil || len(list) == 0 {
		return nil, err
	}
	return list[0], nil
}

// subject is the page's address or the search, printed safe.
func (r *aiReport) subject() string {
	switch {
	case r.Query != nil:
		return "search " + devices.Safe(*r.Query)
	case r.PageURL != nil && *r.PageURL != "":
		return devices.Safe(*r.PageURL)
	}
	return "(no address)"
}

// aiReportsList prints the open AI reports, oldest first, after the
// comment reports. Nothing is printed when there are none.
func (e *Env) aiReportsList(ctx context.Context) error {
	list, err := e.aiReports(ctx, `state = 'open' ORDER BY received_at`)
	if err != nil || len(list) == 0 {
		return err
	}
	now := e.Clock.Now()
	e.printf("\n%-36s  %-9s  %-4s  %-9s  %-8s  %s\n", "id", "kind", "age", "reason", "platform", "subject")
	for _, r := range list {
		e.printf("%-36s  %-9s  %-4s  %-9s  %-8s  %s\n", r.ID, "ai "+r.Feature, age(now, r.Received), aiReasons[r.Reason], r.Platform, r.subject())
	}
	e.printf("%d AI summary reports\n", len(list))
	return nil
}

// aiReportShow is `reports show` for an AI report: what the person saw
// on the Report sheet, every line made safe to print.
func (e *Env) aiReportShow(ctx context.Context, r *aiReport) error {
	status := r.State
	if r.Outcome != nil {
		status += " (" + *r.Outcome + ")"
	}
	e.printf("AI summary report %s  %s  %s  reason %s  received %s ago\n", r.ID, status, r.Feature, aiReasons[r.Reason], age(e.Clock.Now(), r.Received))
	e.printf("Model: %s  Platform: %s\n", devices.Safe(r.Model), r.Platform)
	if r.Query != nil {
		e.printf("Search: %s\n", devices.Safe(*r.Query))
	}
	if r.PageURL != nil {
		e.printf("Page: %s\n", r.subject())
	}
	for i, s := range r.Sources {
		e.printf("Source %d: %s\n", i+1, devices.Safe(s))
	}
	e.printf("Answer:\n")
	for _, line := range strings.Split(r.Answer, "\n") {
		e.printf("    %s\n", devices.Safe(line))
	}
	if e.ReadOnly {
		return nil
	}
	return e.logRow(ctx, "reports show", nil, &r.ID, nil, "")
}

// aiReportClose is `reports close` for an AI report: no_action only,
// since an AI report names no account to ban. A prompt or filter change
// goes in the next build; the note says which.
func (e *Env) aiReportClose(ctx context.Context, r *aiReport, outcome, text string) error {
	if outcome != "no_action" {
		return errors.New("refused: an AI summary report names no account; close it with --outcome no_action and a --note")
	}
	if _, err := e.Pool.Exec(ctx, `UPDATE ai_reports SET state = 'closed', outcome = $2, closed_at = $3 WHERE report_id = $1`,
		r.ID, outcome, e.Clock.Now()); err != nil {
		return err
	}
	e.printf("closed: %s\n", outcome)
	return e.logRow(ctx, "reports close "+outcome, nil, &r.ID, nil, text)
}
