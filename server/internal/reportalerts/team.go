package reportalerts

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/mail"
)

// The Plain Team watchdog (docs/research/team-friend-design.md §8.4): every
// 5 minutes it reads devices.TeamProblems. A failure that lasts 15 minutes
// sends one email to the report alert address, and its end sends one more.
// Both come out of the report alerts' daily budget (Rules.PerDay); with the
// day's budget spent, the mail waits for the next run. No address: the
// state is kept and nothing is mailed.

// TeamFailingFor is how long a problem lasts before the email.
const TeamFailingFor = 15 * time.Minute

// teamProblemText says each problem and where to look first.
var teamProblemText = map[string]string{
	devices.TeamNoDevice:     "Plain Team has no signed-in device. The bot is not set up, or its device was signed out.",
	devices.TeamStreamClosed: "Plain Team's device has no open event stream: the bot is down or cannot connect.",
	devices.TeamQueueLate:    "Plain Team's oldest unread queue row is over 15 minutes old: the bot is stuck or restarting in a loop.",
	devices.TeamGreetingLate: "A welcome has been waiting over 2 hours.",
}

// TeamWatch is the team_watch job. problems is devices.TeamProblems.
func (s *Service) TeamWatch(problems func(ctx context.Context) ([]string, error)) func(ctx context.Context) error {
	return func(ctx context.Context) error {
		probs, err := problems(ctx)
		if err != nil {
			return err
		}
		now := s.Clock.Now()
		var failing, alerted *time.Time
		if err := s.Pool.QueryRow(ctx, `SELECT failing_since, alerted_at FROM team_state`).Scan(&failing, &alerted); err != nil {
			return err
		}
		if probs == nil {
			probs = []string{}
		}
		if len(probs) == 0 {
			if alerted != nil && s.To != "" {
				lasted := now.Sub(*alerted) + TeamFailingFor
				if failing != nil {
					lasted = now.Sub(*failing)
				}
				sent, err := s.sendBudgeted(ctx, TeamClearMessage(s.To, lasted), now)
				if err != nil || !sent {
					return err // the clear mail is tried again next run
				}
			}
			_, err := s.Pool.Exec(ctx, `UPDATE team_state SET failing_since = NULL, problems = '{}', alerted_at = NULL`)
			return err
		}
		if failing == nil {
			failing = &now
		}
		if _, err := s.Pool.Exec(ctx, `UPDATE team_state SET failing_since = $1, problems = $2`, *failing, probs); err != nil {
			return err
		}
		if alerted != nil || now.Sub(*failing) < TeamFailingFor || s.To == "" {
			return nil
		}
		sent, err := s.sendBudgeted(ctx, TeamAlertMessage(s.To, probs, now.Sub(*failing)), now)
		if err != nil || !sent {
			return err
		}
		_, err = s.Pool.Exec(ctx, `UPDATE team_state SET alerted_at = $1`, now)
		return err
	}
}

// sendBudgeted sends one mail out of the report alerts' daily budget: the
// day's count is taken first and given back if the send fails. false, nil:
// the day's budget is spent.
func (s *Service) sendBudgeted(ctx context.Context, msg mail.Message, now time.Time) (bool, error) {
	today := utcDay(now)
	limit := s.Rules.PerDay
	if limit <= 0 {
		limit = 1 << 30
	}
	tag, err := s.Pool.Exec(ctx, `UPDATE report_alert_state SET day = $1, day_count = CASE WHEN day = $1 THEN day_count + 1 ELSE 1 END
		WHERE day IS DISTINCT FROM $1 OR day_count < $2`, today, limit)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() == 0 {
		s.Log.Error("plain team alert waits: the day's alert mails are used", slog.String("kind", "team_watch"))
		return false, nil
	}
	sctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	sendErr := s.Mail.Send(sctx, msg)
	cancel()
	if sendErr != nil {
		s.Log.Error("plain team alert not sent", slog.String("kind", "team_watch"))
		_, err := s.Pool.Exec(context.WithoutCancel(ctx), `UPDATE report_alert_state SET day_count = day_count - 1 WHERE day = $1 AND day_count > 0`, today)
		if err != nil {
			return false, err
		}
		return false, sendErr
	}
	return true, nil
}

func minutes(d time.Duration) int { return int(d / time.Minute) }

// TeamAlertMessage is the watchdog's one email for a failure.
func TeamAlertMessage(to string, probs []string, lasting time.Duration) mail.Message {
	var b strings.Builder
	fmt.Fprintf(&b, "Plain Team has not been working for %d minutes. Welcomes and answers from the bot wait until it is back; nothing is lost.\n\n", minutes(lasting))
	for _, p := range probs {
		text := teamProblemText[p]
		if text == "" {
			text = p
		}
		fmt.Fprintf(&b, "- %s\n", text)
	}
	b.WriteString("\nCheck: railway ssh -- ./plain-server team status, then the plain-team service's logs.\n")
	b.WriteString("You get one more email when it works again.\n")
	return mail.Message{To: to, Subject: "Plain Team is not working", Text: b.String()}
}

// TeamClearMessage is the watchdog's email when the failure ends.
func TeamClearMessage(to string, lasted time.Duration) mail.Message {
	return mail.Message{To: to, Subject: "Plain Team is working again",
		Text: fmt.Sprintf("Plain Team works again, after about %d minutes.\n", minutes(lasted))}
}
