package notices

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/mail"
	"plainbrowser.com/server/internal/modevents"
)

// The account push and the ban emails (design §6 "Push and email"). Each
// waits in mod_outbox until its not_before (10 minutes after the action),
// is sent under the decision's lock with a 10-second limit, and is dropped
// when the decision moved on (a newer revision, a retraction, a closed or
// deleted entry). Pushes over 2 a day for an account are cancelled: the
// app's toast covers them. An email goes only to an account that signs in
// with email, read at send time; it holds no link that signs in.

// RuleNames are the short names of docs/terms.md's rules, for the emails.
var RuleNames = map[int]string{
	1: "Child safety", 2: "Threats and violence", 3: "Harassment", 4: "Private images and information",
	5: "Sexual content sent to people who did not ask for it", 6: "Spam and scams", 7: "Illegal goods and services",
	8: "Pretending to be someone else", 9: "Getting around Plain's limits or a ban", 10: "Others' work", 11: "Explicit content in public",
}

// PushKey is the push's only text, sent as its alert's loc-key (as the
// message push sends NEW_MESSAGE): no rule, site or handle on a lock
// screen. The key is the approved English text itself, so a phone whose app
// has no entry for it still shows exactly that text.
const PushKey = "An update about your account"

type outRow struct {
	id      int64
	event   ids.ID
	account ids.ID
	rev     int
	channel string
	tries   int
	created time.Time
}

// Send is the mod_notices job: it sends the due rows, one transaction
// each (rows older than a day are dropped, never sent late).
func (s *Service) Send(ctx context.Context) error {
	now := s.now()
	// A row some device already took ends as sent (partial), never as
	// cancelled.
	if _, err := s.Pool.Exec(ctx, `UPDATE mod_outbox SET done_at = $1,
			state = CASE WHEN cardinality(pushed_to) > 0 THEN 'sent' ELSE 'cancelled' END,
			outcome = CASE WHEN cardinality(pushed_to) > 0 THEN 'partial' ELSE 'stale' END
		WHERE state = 'pending' AND not_before < $2`, now, now.Add(-staleAfter)); err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT id, event_id, account_id, rev, channel, tries, created_at FROM mod_outbox
		WHERE state = 'pending' AND not_before <= $1 ORDER BY not_before, id LIMIT $2`, now, sendBatch)
	if err != nil {
		return err
	}
	due, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (outRow, error) {
		var o outRow
		return o, r.Scan(&o.id, &o.event, &o.account, &o.rev, &o.channel, &o.tries, &o.created)
	})
	if err != nil {
		return err
	}
	// The run's time budget (review 68): the job runner runs every minute
	// job in turn, so a provider that takes connections and never answers
	// holds them only this long. A row not reached stays pending, untried,
	// for the next run. Each send keeps its own limit, so a run ends at most
	// one row's sends past the budget. Read on the service's clock, which
	// tests move.
	start := s.now()
	var firstErr error
	for _, o := range due {
		if s.now().Sub(start) >= s.batchTimeout() {
			break
		}
		if err := s.sendOne(ctx, o); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

type gone struct {
	device ids.ID
	token  string
}

// sendOne goes in two transactions under the same locks and checks: the
// first commits the decision's told_at when a send would reach someone
// (from then on --mistake never retracts it silently, even if the second
// commits nothing after the push or email went); the second sends.
func (s *Service) sendOne(ctx context.Context, o outRow) error {
	if err := s.sendStep(ctx, o, true); err != nil {
		return err
	}
	if s.betweenSteps != nil {
		s.betweenSteps()
	}
	return s.sendStep(ctx, o, false)
}

func (s *Service) sendStep(ctx context.Context, o outRow, mark bool) error {
	var tokensGone []gone
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		tokensGone = nil
		now := s.now()
		// The target's row first (as every change of it does, before its
		// decision): a ban's account, a comment's row while it exists. A
		// change of the target, by either build, waits for this send, so the
		// decision's check below holds until it goes.
		var kind string
		var comment *ids.ID
		if err := tx.QueryRow(ctx, `SELECT kind, comment_id FROM mod_events WHERE id = $1`, o.event).Scan(&kind, &comment); errors.Is(err, pgx.ErrNoRows) {
			return nil
		} else if err != nil {
			return err
		}
		switch {
		case kind == modevents.KindBan:
			if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR SHARE`, o.account); err != nil {
				return err
			}
		case comment != nil:
			if _, err := tx.Exec(ctx, `SELECT 1 FROM comments WHERE id = $1 FOR SHARE`, *comment); err != nil {
				return err
			}
		}
		// The decision's lock first, then the row (design §6's order).
		ev, current, err := modevents.LockSend(ctx, tx, o.event)
		if err != nil || ev == nil {
			return err
		}
		// The row as it stands under its lock, not as the run listed it: the
		// backfill's adoption moves a waiting row to the decision's new
		// revision (review 71), and a retry changes its tries.
		var state string
		var pushedTo []ids.ID
		if err := tx.QueryRow(ctx, `SELECT state, pushed_to, rev, tries, created_at FROM mod_outbox WHERE id = $1 FOR UPDATE`, o.id).Scan(
			&state, &pushedTo, &o.rev, &o.tries, &o.created); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		}
		if state != "pending" {
			return nil
		}
		// The time after the locks: a send that waited on them past the
		// day's end is judged by now.
		now = s.now()
		finish := func(state, outcome string) error {
			// A row some device already took is sent, whatever stops it now
			// (moved on, the retry window): the rest never get it.
			if state != "sent" && len(pushedTo) > 0 {
				state, outcome = "sent", "partial"
			}
			_, err := tx.Exec(ctx, `UPDATE mod_outbox SET state = $2, outcome = $3, done_at = $4 WHERE id = $1`, o.id, state, outcome, now)
			return err
		}
		// A decision its target moved past (a previous build changed it, or
		// this build decided again) says nothing true any more: never an
		// "open again" while the account is closed, a "restored" while the
		// comment is held.
		if ev.State == modevents.StateRetracted || ev.State == modevents.StateClosed || ev.Rev != o.rev || !current {
			return finish("cancelled", "moved_on")
		}
		// A day from the row's creation, whatever its retries' times: never
		// a first try, nor a retry, later than that.
		if now.Sub(o.created) > retryFor {
			if o.tries > 0 {
				return finish("failed", "expired")
			}
			return finish("cancelled", "stale")
		}
		// From the first try on the person may be told: --mistake no longer
		// retracts, even after these rows are gone.
		tried := func() error {
			_, err := tx.Exec(ctx, `UPDATE mod_events SET told_at = coalesce(told_at, $2) WHERE id = $1`, ev.ID, now)
			return err
		}
		reaches, err := s.reaches(ctx, tx, o, ev, pushedTo, now)
		if err != nil {
			return err
		}
		if mark {
			// Before anything leaves: told_at, committed, when the send
			// would reach a device or an address.
			if !reaches {
				return nil
			}
			return tried()
		}
		// Nothing leaves unless told_at was committed first (by this row's
		// mark or another's): a device or an address that came after the
		// mark waits for the next run, which marks first; with none, the row
		// ends as having nobody to tell, and push() and email() are never
		// called.
		if ev.ToldAt == nil && reaches {
			return nil
		}
		unmarked := ev.ToldAt == nil
		var sendErr error
		var outcome string
		var took []ids.ID
		switch o.channel {
		case "push":
			var sent int
			// The day's pushes: every row a device took, finished or still
			// retrying the devices that missed it; a retry of this row is
			// not another push.
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM mod_outbox WHERE account_id = $1 AND channel = 'push'
				AND first_pushed_at > $2 AND id <> $3`, o.account, now.Add(-24*time.Hour), o.id).Scan(&sent); err != nil {
				return err
			}
			if sent >= pushesPerDay && len(pushedTo) == 0 {
				return finish("cancelled", "day_limit")
			}
			if unmarked {
				outcome = "no_device"
				if s.Push == nil {
					outcome = "no_push"
				}
				break
			}
			outcome, took, tokensGone, sendErr = s.push(ctx, tx, o.account, pushedTo, now)
		case "email":
			if unmarked {
				outcome = s.noEmail(ev)
				break
			}
			outcome, sendErr = s.email(ctx, tx, ev, now)
		default:
			return finish("cancelled", "unknown_channel")
		}
		if sendErr != nil || outcome == "sent" {
			if err := tried(); err != nil {
				return err
			}
		}
		if len(pushedTo) == 0 && len(took) > 0 {
			if _, err := tx.Exec(ctx, `UPDATE mod_outbox SET first_pushed_at = $2 WHERE id = $1`, o.id, now); err != nil {
				return err
			}
		}
		pushedTo = append(pushedTo, took...)
		switch {
		case sendErr == nil && outcome == "sent":
			return finish("sent", "sent")
		case sendErr == nil && len(pushedTo) > 0:
			// The devices left are gone or refuse it: the ones that took it
			// count.
			return finish("sent", "sent")
		case sendErr == nil:
			return finish("cancelled", outcome)
		case now.Sub(o.created) > retryFor:
			return finish("failed", outcome)
		}
		// A device that could not take it is tried again, the ones that
		// did are not: 1, 4, 16, 64 minutes, then every 4 hours, for a day.
		wait := min(time.Minute<<(2*min(o.tries, 4)), 4*time.Hour)
		_, err = tx.Exec(ctx, `UPDATE mod_outbox SET tries = tries + 1, not_before = $2, outcome = $3, pushed_to = $4 WHERE id = $1`,
			o.id, now.Add(wait), "retry:"+outcome, pushedTo)
		return err
	})
	// A token APNs called gone is forgotten after the commit, only if it is
	// still the one used (no device lock while the decision is held). The
	// activity token and tag follow the push token's environment, so they go too.
	for _, g := range tokensGone {
		if _, err := s.Pool.Exec(ctx, `UPDATE devices SET push_token = NULL, push_environment = NULL, push_secret = NULL, push_filtering = false,
			activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
			WHERE device_id = $1 AND push_token = $2`, g.device, g.token); err != nil {
			s.Log.Error("mod notices", slog.String("kind", "token_gone"))
		}
	}
	if err != nil {
		s.Log.Error("mod notices", slog.String("kind", "send"))
	}
	return err
}

// reaches says whether the row's send would go to anyone now: a device
// left to push to (under the day's limit), or an email address.
func (s *Service) reaches(ctx context.Context, tx pgx.Tx, o outRow, ev *modevents.Event, done []ids.ID, now time.Time) (bool, error) {
	var yes bool
	switch o.channel {
	case "push":
		if s.Push == nil {
			return false, nil
		}
		err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices
			WHERE account_id = $1 AND in_list AND signed_out_at IS NULL AND push_token IS NOT NULL AND push_environment IS NOT NULL
				AND NOT (device_id = ANY($2)))
			AND (cardinality($2::uuid[]) > 0 OR (SELECT count(*) FROM mod_outbox WHERE account_id = $1 AND channel = 'push'
				AND first_pushed_at > $3 AND id <> $4) < $5)`, o.account, done, now.Add(-24*time.Hour), o.id, pushesPerDay).Scan(&yes)
		return yes, err
	case "email":
		if ev.Kind != modevents.KindBan || s.Mail == nil {
			return false, nil
		}
		if _, off := s.Mail.(mail.Off); off {
			return false, nil
		}
		err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $1)`, ev.Account).Scan(&yes)
		return yes, err
	}
	return false, nil
}

// push sends the plain alert to every signed-in device of the account
// with a push token, except the ones in done (they took it on an earlier
// try). It returns the devices that took it now. "sent" when every device
// left took it, or was gone or refused it with at least one taking it;
// "no_device" when there is none left; an error when a device failed and a
// retry may help (the ones that took it are returned all the same).
func (s *Service) push(ctx context.Context, tx pgx.Tx, account ids.ID, done []ids.ID, now time.Time) (string, []ids.ID, []gone, error) {
	if s.Push == nil {
		return "no_push", nil, nil, nil
	}
	rows, err := tx.Query(ctx, `SELECT device_id, push_token, push_environment FROM devices
		WHERE account_id = $1 AND in_list AND signed_out_at IS NULL AND push_token IS NOT NULL AND push_environment IS NOT NULL
			AND NOT (device_id = ANY($2))
		ORDER BY device_id`, account, done)
	if err != nil {
		return "", nil, nil, err
	}
	type dev struct {
		id         ids.ID
		token, env string
	}
	devs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (dev, error) {
		var d dev
		return d, r.Scan(&d.id, &d.token, &d.env)
	})
	if err != nil {
		return "", nil, nil, err
	}
	if len(devs) == 0 {
		return "no_device", nil, nil, nil
	}
	// mutable-content: the app's notification extension sees it, so a phone signed out since
	// shows Plain's quiet signed-out row instead (review 117-2, app NotificationPresenter).
	payload, _ := json.Marshal(map[string]any{"aps": map[string]any{"alert": map[string]any{"loc-key": PushKey}, "mutable-content": 1}})
	var tokensGone []gone
	var took []ids.ID
	retry := false
	// One 10-second limit for all the account's devices: the decision's
	// lock is held while they go. They go at once, so a device whose
	// provider never answers cannot use the limit up for the others (review
	// 98-1); the answers are read in device order.
	sctx, cancel := context.WithTimeout(ctx, s.sendTimeout())
	defer cancel()
	type answer struct {
		res apns.Result
		err error
	}
	answers := make([]answer, len(devs))
	var wg sync.WaitGroup
	for i, d := range devs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			res, err := s.Push.Send(sctx, apns.Environment(d.env), apns.Notification{Token: d.token, Topic: s.Topic, PushType: "alert",
				Priority: 10, CollapseID: collapseAccount, Expiration: now.Add(24 * time.Hour), Payload: payload})
			answers[i] = answer{res, err}
		}()
	}
	wg.Wait()
	for i, d := range devs {
		res, err := answers[i].res, answers[i].err
		switch {
		case err != nil:
			retry = true
		case res.OK():
			took = append(took, d.id)
		case res.TokenGone():
			tokensGone = append(tokensGone, gone{d.id, d.token})
		case res.Retryable() || res.AuthFailed():
			retry = true
		}
	}
	switch {
	case retry:
		return "apns", took, tokensGone, errors.New("push: a device could not take it")
	case len(took) > 0:
		return "sent", took, tokensGone, nil
	}
	return "rejected", took, tokensGone, nil
}

// noEmail is why an email row with nobody to tell sends nothing, as
// email() would say it.
func (s *Service) noEmail(ev *modevents.Event) string {
	if ev.Kind != modevents.KindBan || s.Mail == nil {
		return "no_email"
	}
	if _, off := s.Mail.(mail.Off); off {
		return "mail_off"
	}
	return "no_address"
}

// email sends the ban, unban or ban-answer email, text only, to the
// account's email sign-in address. "no_address" for an account that signs
// in with Apple or passkeys only; a comment decision never mails.
func (s *Service) email(ctx context.Context, tx pgx.Tx, ev *modevents.Event, now time.Time) (string, error) {
	if ev.Kind != modevents.KindBan || s.Mail == nil {
		return "no_email", nil
	}
	if _, off := s.Mail.(mail.Off); off {
		return "mail_off", nil
	}
	var to string
	var handle *string
	err := tx.QueryRow(ctx, `SELECT e.email, a.handle FROM email_identities e JOIN accounts a ON a.id = e.account_id WHERE e.account_id = $1`, ev.Account).Scan(&to, &handle)
	if errors.Is(err, pgx.ErrNoRows) {
		return "no_address", nil
	}
	if err != nil {
		return "", err
	}
	ap, err := modevents.AppealOf(ctx, tx, ev.ID, modevents.PhaseBan, false)
	if err != nil {
		return "", err
	}
	m := BanEmail(ev, ap, handle, s.WebHost)
	m.To = to
	m.IdempotencyKey = fmt.Sprintf("plain-mod-%s-%d", ev.ID, ev.Rev)
	sctx, cancel := context.WithTimeout(ctx, s.sendTimeout())
	defer cancel()
	if err := s.Mail.Send(sctx, m); err != nil {
		return "mail", err
	}
	return "sent", nil
}

// BanEmail is the text of a ban's email: closed, reopened, or the answer
// to an appeal. It names the rule, never a report or a message, and holds
// no link that signs in.
func BanEmail(ev *modevents.Event, ap *modevents.Appeal, handle *string, webHost string) mail.Message {
	who := "your account"
	if handle != nil {
		who = "your account @" + *handle
	}
	rule := "Plain's rules"
	if ev.Rule != nil {
		if name, ok := RuleNames[*ev.Rule]; ok {
			rule = name
		}
	}
	if webHost == "" {
		webHost = "plainbrowser.com"
	}
	rules := "The rules: https://" + webHost + "/terms"
	safety := "Plain never asks you to sign in from an email."
	switch {
	case ev.State == modevents.StateReversed:
		return mail.Message{Subject: "Your Plain account is open again",
			Text: fmt.Sprintf("Plain reopened %s. Messages and Site Comments work again.\n\nOpen Plain to see more. %s\n\n%s\n", who, safety, rules)}
	case ap != nil && ap.State == modevents.AppealUpheld:
		return mail.Message{Subject: "Plain answered your appeal",
			Text: fmt.Sprintf("Plain looked at your appeal and kept its decision to close %s for breaking this rule: %s.\n\nTo see the answer, open Plain and go to Messages. %s\n\n%s\n", who, rule, safety, rules)}
	}
	return mail.Message{Subject: "Your Plain account was closed",
		Text: fmt.Sprintf("Plain closed %s for breaking this rule: %s.\n\nTo see more or to appeal, open Plain and go to Messages. %s\n\n%s\n", who, rule, safety, rules)}
}
