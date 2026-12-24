package assist

// Outcome counts: how many questions ended each way, per UTC day, by name.
// They hold no question or reply text and no account, only a name and a
// number, and are deleted after CountsKeptDays. plain-team status shows
// today's and the last 7 days'.

import (
	"context"
	"time"
)

// Count names. Some take a suffix: CountLocal + the local kind, CountDropped
// + the cap, CountChecks + the check's category.
const (
	CountSent               = "sent"
	CountLocal              = "local:"
	CountDropped            = "dropped:"
	CountProviderError      = "provider_error"
	CountRefusal            = "refusal"
	CountMalformed          = "malformed"
	CountChecks             = "checks:"
	CountDeadline           = "deadline"
	CountNoConsent          = "no_consent"
	CountModerationQuestion = "moderation_flag_question"
	CountModerationReply    = "moderation_flag_reply"
	CountModerationError    = "moderation_error"
	// CountModerationBelowBar: a question flagged illicit alone below IllicitQuestionBar, let on.
	CountModerationBelowBar = "moderation_below_bar"
	// CountModerationSecondTry: a question's first moderation failed; a second ran beside
	// the model. CountModerationNoVerdict: it gave no verdict in time, so the not-sure line.
	CountModerationSecondTry = "moderation_question_second_try"
	CountModerationNoVerdict = "moderation_question_no_verdict"
	CountGrade               = "grade:"
	// Device details on request (device.go): asks sent, shares and Not Nows
	// recorded, choices dropped (no such ask, chosen already, or a field
	// outside the closed formats), and device replies over the cap or not
	// offered, sent as the fixed "not sure" line.
	CountDeviceAsk      = "device:ask"
	CountFlowEnd        = "flow:end" // the server ended a flow after its last question (flow.go)
	CountDeviceShared   = "device:shared"
	CountDeviceDeclined = "device:declined"
	CountDeviceInvalid  = "device:invalid"
	CountDeviceCapped   = "device:capped"
	// A team_forget honoured: the person deleted the Plain Team chat and its
	// copy here went (ForgetChat, ForgetChatTx).
	CountChatForget = "chat:forget"
)

// CountsKeptDays is how long a day's counts are kept.
const CountsKeptDays = 30

// count adds one to name for the day of now. A failed write is logged and
// never stops an answer.
func (s *Service) count(ctx context.Context, now time.Time, name string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.db.ExecContext(context.WithoutCancel(ctx), `INSERT INTO assist_counts (day, name, n) VALUES (?, ?, 1)
		ON CONFLICT (day, name) DO UPDATE SET n = n + 1`, now.UTC().Format("2006-01-02"), name); err != nil {
		s.cfg.Logf("assist: count %s: %v", name, err)
	}
}

// counts returns today's counts and the last 7 days' (today included).
func (s *Service) counts(ctx context.Context, now time.Time) (today, week map[string]int, err error) {
	today, week = map[string]int{}, map[string]int{}
	day := now.UTC().Format("2006-01-02")
	rows, err := s.db.QueryContext(ctx, `SELECT day, name, n FROM assist_counts WHERE day > ?`, now.UTC().AddDate(0, 0, -7).Format("2006-01-02"))
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var d, name string
		var n int
		if err := rows.Scan(&d, &name, &n); err != nil {
			return nil, nil, err
		}
		week[name] += n
		if d == day {
			today[name] += n
		}
	}
	return today, week, rows.Err()
}
