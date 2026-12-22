package reportalerts

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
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
//
// A mail is first stored in team_state, with its place in the day's alert
// budget taken in the same transaction; then it is sent. A failed or
// unanswered send is tried again at the next run with the same bytes and
// the same idempotency key, and takes no second place. Only a send that
// answered is recorded as done. A stored mail is sent first. While one is
// unsent, the health check still runs and keeps the failure state, but it
// stores no second mail; the send's error is returned after the check.
func (s *Service) TeamWatch(problems func(ctx context.Context) ([]string, error)) func(ctx context.Context) error {
	return func(ctx context.Context) error {
		pending, sendErr := s.teamSendStored(ctx)
		if sendErr != nil && !pending {
			return sendErr
		}
		if err := s.teamCheck(ctx, problems, pending); err != nil {
			return err
		}
		return sendErr
	}
}

// teamCheck reads the problems and keeps the failure state. held: a stored
// mail is still unsent, so no new mail is stored and the state a clear mail
// would end is left as it is.
func (s *Service) teamCheck(ctx context.Context, problems func(ctx context.Context) ([]string, error), held bool) error {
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
		if held {
			// The stored mail keeps the failure open; only what is true now moves.
			_, err := s.Pool.Exec(ctx, `UPDATE team_state SET problems = '{}'`)
			return err
		}
		if alerted != nil && s.To != "" {
			since := *alerted
			if failing != nil {
				since = *failing
			}
			msg := TeamClearMessage(s.To, since)
			msg.IdempotencyKey = teamMailKey("clear", since)
			stored, err := s.teamStoreAndSend(ctx, "clear", msg, now)
			if err != nil || stored {
				return err
			}
			// The clear mail waits for the day's budget: the problems are
			// gone now, the failure stays open until the mail can go.
			_, err = s.Pool.Exec(ctx, `UPDATE team_state SET problems = '{}'`)
			return err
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
	if held || alerted != nil || now.Sub(*failing) < TeamFailingFor || s.To == "" {
		return nil
	}
	msg := TeamAlertMessage(s.To, probs)
	msg.IdempotencyKey = teamMailKey("alert", *failing)
	_, err = s.teamStoreAndSend(ctx, "alert", msg, now)
	return err
}

// teamStoreAndSend stores the mail with its budget place, then sends it.
// With the day's places used, nothing is stored (stored false): the mail
// waits.
func (s *Service) teamStoreAndSend(ctx context.Context, kind string, msg mail.Message, now time.Time) (stored bool, err error) {
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		_, ok, err := s.reserve(ctx, tx, utcDay(now))
		if err != nil || !ok {
			stored = false
			return err
		}
		stored = true
		_, err = tx.Exec(ctx, `UPDATE team_state SET mail_kind = $1, mail_to = $2, mail_subject = $3, mail_text = $4, mail_key = $5`,
			kind, msg.To, msg.Subject, msg.Text, msg.IdempotencyKey)
		return err
	})
	if err != nil {
		return false, err
	}
	if !stored {
		s.Log.Error("plain team alert waits: the day's alert mails are used", slog.String("kind", "team_watch"))
		return false, nil
	}
	_, err = s.teamSendStored(ctx)
	return true, err
}

// teamSendStored sends the stored mail, if any, and records it done once a
// send answered. pending: a stored mail is still unsent.
func (s *Service) teamSendStored(ctx context.Context) (pending bool, err error) {
	var kind, to, subject, text, key *string
	if err := s.Pool.QueryRow(ctx, `SELECT mail_kind, mail_to, mail_subject, mail_text, mail_key FROM team_state`).
		Scan(&kind, &to, &subject, &text, &key); err != nil {
		return false, err
	}
	if kind == nil {
		return false, nil
	}
	msg := mail.Message{To: *to, Subject: *subject, Text: *text, IdempotencyKey: *key}
	sctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	sendErr := s.Mail.Send(sctx, msg)
	cancel()
	if sendErr != nil {
		s.Log.Error("plain team alert not sent; tried again next run", slog.String("kind", "team_watch"))
		return true, sendErr
	}
	wctx := context.WithoutCancel(ctx)
	if *kind == "clear" {
		_, err = s.Pool.Exec(wctx, `UPDATE team_state SET failing_since = NULL, problems = '{}', alerted_at = NULL,
			mail_kind = NULL, mail_to = NULL, mail_subject = NULL, mail_text = NULL, mail_key = NULL`)
	} else {
		_, err = s.Pool.Exec(wctx, `UPDATE team_state SET alerted_at = $1,
			mail_kind = NULL, mail_to = NULL, mail_subject = NULL, mail_text = NULL, mail_key = NULL`, s.Clock.Now())
	}
	return false, err
}

// TeamAlertMessage is the watchdog's one email for a failure. It depends
// only on what is stored, so a retry sends the same bytes.
func TeamAlertMessage(to string, probs []string) mail.Message {
	var b strings.Builder
	fmt.Fprintf(&b, "Plain Team has not been working for %d minutes or more. Welcomes and answers from the bot wait until it is back; nothing is lost.\n\n", minutes(TeamFailingFor))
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
func TeamClearMessage(to string, since time.Time) mail.Message {
	return mail.Message{To: to, Subject: "Plain Team is working again",
		Text: fmt.Sprintf("Plain Team works again. It had stopped at %s UTC.\n", since.UTC().Format("2006-01-02 15:04"))}
}

func minutes(d time.Duration) int { return int(d / time.Minute) }

// teamMailKey names one failure's alert or clear mail: the same failure
// always gives the same key.
func teamMailKey(kind string, failing time.Time) string {
	return fmt.Sprintf("plain-team-%s-%d", kind, failing.UnixMilli())
}
