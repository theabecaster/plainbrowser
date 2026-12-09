package devices

// Countdowns, tier B (docs/research/chat-timer-plan.md §5.3, §14.7, §14.8 R7,
// R13, R15; wire §5 and §13): a countdown message's bundle may carry
// `countdown` or `countdown_change`. The server never refuses the bundle for
// them (R13): metadata it does not take is skipped, the answer says so, and
// the message is delivered and pushed as any other. A taken start puts a Live
// Activity on its recipients' Lock Screens by push-to-start, bound to one
// APNs broadcast channel per push environment; changes go on the channel.
//
// Logging: nothing here logs a key, a token, a channel id or an account id
// (operations §8, plan §14 V4). The worker logs only "countdown" and a kind.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/countdowns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Answers of POST /v1/bundles' "countdown" member.
const (
	countdownAccepted = "accepted"
	countdownSkipped  = "skipped"
)

const (
	countdownLease       = 60 * time.Second
	countdownBatch       = 16
	countdownMaxAttempts = 5
	// countdownWait is how long a channel job waits for the countdown's
	// pending start job (which creates the channels) before looking again.
	countdownWait = 5 * time.Second
	// countdownJobLife keeps finished jobs this long for the ops view.
	countdownJobLife = 24 * time.Hour
	// countdownUsageLife keeps the daily counters for the status.
	countdownUsageLife = 90 * 24 * time.Hour
)

// countdownMeta is a bundle's countdown members, read beside the bundle.
type countdownMeta struct {
	start  *countdowns.Start
	change *countdowns.Change
	bad    bool // a member out of shape, or both members
}

// parseCountdownMembers reads `countdown` and `countdown_change` from a
// bundle body that already passed the wire's JSON checks. nil: neither is
// present (or both are JSON null). Member names match exactly (wire §3).
func parseCountdownMembers(body []byte) *countdownMeta {
	if !bytes.Contains(body, []byte(`"countdown`)) {
		return nil
	}
	var top map[string]json.RawMessage
	if json.Unmarshal(body, &top) != nil {
		return nil
	}
	present := func(name string) (json.RawMessage, bool) {
		raw, ok := top[name]
		return raw, ok && string(bytes.TrimSpace(raw)) != "null"
	}
	start, hasStart := present("countdown")
	change, hasChange := present("countdown_change")
	switch {
	case !hasStart && !hasChange:
		return nil
	case hasStart && hasChange:
		return &countdownMeta{bad: true}
	case hasStart:
		st, ok := countdowns.ParseStart(start)
		if !ok {
			return &countdownMeta{bad: true}
		}
		return &countdownMeta{start: &st}
	default:
		ch, ok := countdowns.ParseChange(change)
		if !ok {
			return &countdownMeta{bad: true}
		}
		return &countdownMeta{change: &ch}
	}
}

// countdownRow is a locked countdowns row.
type countdownRow struct {
	Key          string
	Conversation ids.ID
	Sender       ids.ID
	Seq          int64
	At           time.Time
	Extensions   int
	EndsAt       time.Time
	State        string
	ExpiresAt    time.Time
}

func lockCountdown(ctx context.Context, tx pgx.Tx, key string) (*countdownRow, error) {
	r := countdownRow{Key: key}
	err := tx.QueryRow(ctx, `SELECT conversation_id, sender, seq, at, extensions, ends_at, state, expires_at
		FROM countdowns WHERE key = $1 FOR UPDATE`, key).
		Scan(&r.Conversation, &r.Sender, &r.Seq, &r.At, &r.Extensions, &r.EndsAt, &r.State, &r.ExpiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return &r, err
}

// countUsage adds n to one of the day's cost counters.
func countUsage(ctx context.Context, q db.Querier, now time.Time, column string, n int) error {
	switch column {
	case "starts", "start_pushes", "channel_pushes", "channel_calls", "skipped":
	default:
		return errors.New("countdown: unknown counter")
	}
	if n == 0 {
		return nil
	}
	_, err := q.Exec(ctx, `INSERT INTO countdown_usage (day, `+column+`) VALUES ($1, $2)
		ON CONFLICT (day) DO UPDATE SET `+column+` = countdown_usage.`+column+` + $2`, now.UTC().Format("2006-01-02"), n)
	return err
}

// applyCountdown runs in the accepting transaction, after the bundle's rows
// and before its pushes (wire §5 step 5). It returns the devices whose
// message push goes passive (they get the push-to-start instead, §5.3) and
// the answer. Any refusal is "skipped" and changes nothing it already did
// for the bundle; errors are only database errors.
func (s *Service) applyCountdown(ctx context.Context, tx pgx.Tx, c *conversation, b *bundle, d *delivery, sender ids.ID,
	owner map[ids.ID]ids.ID, seq int64, now time.Time) (map[ids.ID]bool, string, error) {
	m := b.cd
	skip := func() (map[ids.ID]bool, string, error) {
		return nil, countdownSkipped, countUsage(ctx, tx, now, "skipped", 1)
	}
	switch {
	case m.bad:
		return skip()
	case m.change != nil:
		ok, err := s.applyCountdownChange(ctx, tx, c, b, sender, seq, now)
		if err != nil || !ok {
			if err != nil {
				return nil, "", err
			}
			return skip()
		}
		return nil, countdownAccepted, nil
	}
	st := m.start
	// The bundle: a message (never a reaction: every envelope to another
	// account is normal or ping), not an unsend, from the key's own sender.
	if b.class != protocol.ClassMessage || b.retract != nil {
		return skip()
	}
	for _, e := range b.Envelopes {
		if e.Class == protocol.ClassMessage && e.Notify != protocol.NotifyNormal && e.Notify != protocol.NotifyPing {
			return skip()
		}
	}
	if st.Key != countdowns.Key(c.ID, sender, b.ClientID) {
		return skip()
	}
	var exists bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdowns WHERE key = $1)`, st.Key).Scan(&exists); err != nil {
		return nil, "", err
	}
	if exists {
		return skip()
	}
	// The phones' own per-chat cap (§13.1, R12): a fifth countdown in an hour
	// is void everywhere, so it replaces nothing.
	var inChat int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM countdown_starts WHERE sender = $1 AND conversation_id = $2 AND at > $3`,
		sender, c.ID, now.Add(-time.Hour)).Scan(&inChat); err != nil {
		return nil, "", err
	}
	if inChat >= countdowns.StartsPerChatHour {
		return skip()
	}
	// A valid newer countdown by the same sender in the same chat ends the
	// older one (§13.1, L1), whatever the server decides about this one, so
	// the Lock Screen follows the bubbles. Cleanup runs with the flag off too.
	rows, err := tx.Query(ctx, `SELECT key FROM countdowns WHERE sender = $1 AND conversation_id = $2 AND state = 'running' AND ends_at > $3
		ORDER BY key FOR UPDATE`, sender, c.ID, now)
	if err != nil {
		return nil, "", err
	}
	older, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, "", err
	}
	for _, k := range older {
		if err := endCountdown(ctx, tx, k, "replaced", now); err != nil {
			return nil, "", err
		}
	}
	logStart := func(started bool) error {
		_, err := tx.Exec(ctx, `INSERT INTO countdown_starts (sender, conversation_id, at, started) VALUES ($1, $2, $3, $4)`,
			sender, c.ID, now, started)
		return err
	}
	if !s.Countdowns {
		// The flag off (S18): no new starts; the log still counts it, as a phone would.
		if err := logStart(false); err != nil {
			return nil, "", err
		}
		return skip()
	}
	var today, running int
	if err := tx.QueryRow(ctx, `SELECT (SELECT count(*) FROM countdown_starts WHERE sender = $1 AND started AND at > $2),
		(SELECT count(*) FROM countdowns WHERE sender = $1 AND state = 'running' AND ends_at > $3)`,
		sender, now.Add(-24*time.Hour), now).Scan(&today, &running); err != nil {
		return nil, "", err
	}
	if today >= countdowns.StartsPerDay || running >= countdowns.RunningPerSender {
		if err := logStart(false); err != nil {
			return nil, "", err
		}
		return skip()
	}
	// Fan-out (§5.3): the devices the bundle itself was addressed to, of
	// accounts that would get a push for a normal message now (accepted, not
	// muted, not blocked, not banned), never the sender's own, with a
	// push-to-start token, each under its hourly cap.
	var candidates []ids.ID
	for _, e := range b.Envelopes {
		acct := owner[e.Device]
		if acct == sender || e.Class != protocol.ClassMessage || d.blocked[acct] || d.request[acct] || d.muted[acct] {
			continue
		}
		candidates = append(candidates, e.Device)
	}
	var targets []ids.ID
	if len(candidates) > 0 {
		rows, err := tx.Query(ctx, `SELECT d.device_id FROM devices d JOIN accounts a ON a.id = d.account_id
			WHERE d.device_id = ANY($1) AND d.in_list AND d.signed_out_at IS NULL AND a.banned_at IS NULL
			  AND d.activity_token IS NOT NULL AND d.push_environment IS NOT NULL
			  AND (SELECT count(*) FROM countdown_targets t WHERE t.device_id = d.device_id AND t.created_at > $2) < $3
			ORDER BY d.device_id`, candidates, now.Add(-time.Hour), countdowns.DeviceStartsPerHour)
		if err != nil {
			return nil, "", err
		}
		if targets, err = pgx.CollectRows(rows, pgx.RowTo[ids.ID]); err != nil {
			return nil, "", err
		}
	}
	if len(targets) > 0 {
		// The breaker: no new channels above 8,000 live ones.
		var live int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&live); err != nil {
			return nil, "", err
		}
		if live >= countdowns.ChannelBreaker {
			if err := logStart(false); err != nil {
				return nil, "", err
			}
			return skip()
		}
	}
	if err := logStart(true); err != nil {
		return nil, "", err
	}
	end := now.Add(time.Duration(st.Duration) * time.Second)
	expires := now.Add(countdowns.Life)
	if _, err := tx.Exec(ctx, `INSERT INTO countdowns (key, conversation_id, sender, seq, at, duration_s, ends_at, expires_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, st.Key, c.ID, sender, seq, now, st.Duration, end, expires); err != nil {
		return nil, "", err
	}
	if err := countUsage(ctx, tx, now, "starts", 1); err != nil {
		return nil, "", err
	}
	if len(targets) == 0 {
		// No recipient device can show it: no channel, no jobs (§5.3).
		return nil, countdownAccepted, nil
	}
	if _, err := tx.Exec(ctx, `INSERT INTO countdown_targets (key, device_id, created_at) SELECT $1, unnest($2::uuid[]), $3`,
		st.Key, targets, now); err != nil {
		return nil, "", err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES
		($1, 'start', $2, $3), ($1, 'zero', $3, $4), ($1, 'end', $5, $4)`,
		st.Key, now, end, expires, end.Add(countdowns.Settle)); err != nil {
		return nil, "", err
	}
	if _, err := tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush); err != nil {
		return nil, "", err
	}
	passive := map[ids.ID]bool{}
	for _, t := range targets {
		passive[t] = true
	}
	return passive, countdownAccepted, nil
}

// applyCountdownChange applies a `countdown_change` (§14.7 amendments, R13):
// only by the countdown's sender, in its conversation; add and cancel ride a
// message bundle while it runs (the bundle's own time before the end the row
// holds: the conversation lock orders them by seq); unsend rides the sender's
// unsend of the countdown message, in any state, within the retract window
// (wire §5 check 9 already held it to 24 h). false: skipped.
func (s *Service) applyCountdownChange(ctx context.Context, tx pgx.Tx, c *conversation, b *bundle, sender ids.ID, seq int64, now time.Time) (bool, error) {
	ch := b.cd.change
	row, err := lockCountdown(ctx, tx, ch.Key)
	if err != nil || row == nil {
		return false, err
	}
	if row.Conversation != c.ID || row.Sender != sender {
		return false, nil
	}
	if ch.Unsend {
		if b.retract == nil || int64(*b.retract) != row.Seq || row.State == "unsent" {
			return false, nil
		}
		return true, endCountdown(ctx, tx, row.Key, "unsent", now)
	}
	if b.class != protocol.ClassMessage || b.retract != nil {
		return false, nil
	}
	running := row.State == "running" && now.Before(row.EndsAt)
	if !running {
		return false, nil
	}
	if ch.Cancel {
		return true, endCountdown(ctx, tx, row.Key, "cancelled", now)
	}
	// +5 Min.
	if row.Extensions >= countdowns.MaxExtensions {
		return false, nil
	}
	end := row.EndsAt.Add(countdowns.ExtendStep * time.Second)
	if _, err := tx.Exec(ctx, `UPDATE countdowns SET ends_at = $2, extensions = extensions + 1 WHERE key = $1`, row.Key, end); err != nil {
		return false, err
	}
	// The zero moves with it, and the end 15 minutes after it.
	if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET due_at = CASE kind WHEN 'zero' THEN $2::timestamptz ELSE $3::timestamptz END
		WHERE key = $1 AND kind IN ('zero', 'end') AND done_at IS NULL`, row.Key, end, end.Add(countdowns.Settle)); err != nil {
		return false, err
	}
	// One update on the channels, unless one is already waiting (it reads the
	// row when it runs). Only when the countdown has targets (channels).
	tag, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
		SELECT $1, 'update', $2, $3 WHERE EXISTS (SELECT 1 FROM countdown_targets WHERE key = $1)
		  AND NOT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1 AND kind = 'update' AND done_at IS NULL AND claimed_at IS NULL)`,
		row.Key, now, row.ExpiresAt)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() > 0 {
		if _, err := tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush); err != nil {
			return false, err
		}
	}
	return true, nil
}

// endCountdown moves a countdown to a terminal state now (cancelled,
// replaced, unsent): its zero job is dropped and its end push goes at once.
func endCountdown(ctx context.Context, tx pgx.Tx, key, state string, now time.Time) error {
	if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = $2 WHERE key = $1`, key, state); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped'
		WHERE key = $1 AND kind IN ('zero', 'update') AND done_at IS NULL`, key, now); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `UPDATE countdown_jobs SET due_at = $2 WHERE key = $1 AND kind = 'end' AND done_at IS NULL`, key, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// deleteAccountCountdowns runs in Delete Account (§5.3 retention, P10): the
// account's countdowns are deleted at once; each of their channels loses its
// key and gets a purge job, which ends it and deletes it at APNs.
func deleteAccountCountdowns(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	tag, err := tx.Exec(ctx, `WITH ch AS (
			UPDATE countdown_channels SET key = NULL WHERE key IN (SELECT key FROM countdowns WHERE sender = $1)
			RETURNING id, expires_at)
		INSERT INTO countdown_jobs (channel, kind, due_at, expires_at) SELECT id, 'purge', $2, greatest(expires_at, $2::timestamptz + interval '1 hour') FROM ch`,
		account, now)
	if err != nil {
		return err
	}
	for _, q := range []string{
		`DELETE FROM countdowns WHERE sender = $1`,
		`DELETE FROM countdown_starts WHERE sender = $1`,
	} {
		if _, err := tx.Exec(ctx, q, account); err != nil {
			return err
		}
	}
	if tag.RowsAffected() > 0 {
		_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	}
	return err
}

// countdownJob is a claimed job.
type countdownJob struct {
	ID        int64
	Key       *string
	Channel   *int64
	Kind      string
	ExpiresAt time.Time
	Attempts  int // before this claim
}

// claimCountdownJobs claims due jobs; a job past its expiry ends unsent.
func (s *Service) claimCountdownJobs(ctx context.Context) ([]countdownJob, error) {
	var out []countdownJob
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		out = out[:0]
		now := s.now()
		rows, err := tx.Query(ctx, `SELECT id, key, channel, kind, expires_at, attempts FROM countdown_jobs
			WHERE done_at IS NULL AND due_at <= $1 AND (claimed_at IS NULL OR claimed_at < $2)
			ORDER BY due_at, id LIMIT $3 FOR UPDATE SKIP LOCKED`, now, now.Add(-countdownLease), countdownBatch)
		if err != nil {
			return err
		}
		jobs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (countdownJob, error) {
			var j countdownJob
			return j, r.Scan(&j.ID, &j.Key, &j.Channel, &j.Kind, &j.ExpiresAt, &j.Attempts)
		})
		if err != nil {
			return err
		}
		for _, j := range jobs {
			if !now.Before(j.ExpiresAt) {
				if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'expired' WHERE id = $1`, j.ID, now); err != nil {
					return err
				}
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET attempts = attempts + 1, claimed_at = $2 WHERE id = $1`, j.ID, now); err != nil {
				return err
			}
			out = append(out, j)
		}
		return nil
	})
	return out, err
}

// finishCountdownJob ends a job, or with retry sets it due again.
func (s *Service) finishCountdownJob(ctx context.Context, j countdownJob, outcome string, retry bool, due time.Time) error {
	now := s.now()
	if retry && j.Attempts+1 < countdownMaxAttempts && due.Before(j.ExpiresAt) {
		_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET claimed_at = NULL, due_at = $2, outcome = $3 WHERE id = $1 AND done_at IS NULL`,
			j.ID, due, "retry:"+outcome)
		return err
	}
	if retry {
		outcome = "failed:" + outcome
	}
	_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = $3 WHERE id = $1`, j.ID, now, outcome)
	return err
}

// waitAgain sets a job due again without spending an attempt.
func (s *Service) waitAgain(ctx context.Context, j countdownJob, due time.Time) error {
	_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET claimed_at = NULL, due_at = $2, attempts = greatest(attempts - 1, 0)
		WHERE id = $1 AND done_at IS NULL`, j.ID, due)
	return err
}

// backoff is 5 s, 20 s, 80 s, 320 s after attempt n (0-based).
func backoff(n int) time.Duration { return 5 * time.Second << (2 * n) }

// CountdownOnce claims one batch of due countdown jobs and runs them. It
// returns how many it claimed. Nothing is sent without a push provider.
func (s *Service) CountdownOnce(ctx context.Context) (int, error) {
	if s.Push == nil {
		return 0, nil
	}
	jobs, err := s.claimCountdownJobs(ctx)
	if err != nil {
		return 0, err
	}
	var errs error
	for _, j := range jobs {
		var err error
		switch j.Kind {
		case "start":
			err = s.runCountdownStart(ctx, j)
		case "purge":
			err = s.runCountdownPurge(ctx, j)
		default:
			err = s.runCountdownChannel(ctx, j)
		}
		errs = errors.Join(errs, err)
	}
	return len(jobs), errs
}

// broadcaster is the push provider's channel side, nil when it has none.
func (s *Service) broadcaster() apns.Broadcaster {
	if s.Broadcast != nil {
		return s.Broadcast
	}
	b, _ := s.Push.(apns.Broadcaster)
	return b
}

// countPushes adds n APNs requests to a countdown's count and the day's.
func (s *Service) countPushes(ctx context.Context, key *string, column string, n int) error {
	if n == 0 {
		return nil
	}
	if key != nil {
		if _, err := s.Pool.Exec(ctx, `UPDATE countdowns SET pushes = pushes + $2 WHERE key = $1`, *key, n); err != nil {
			return err
		}
	}
	return countUsage(ctx, s.Pool, s.now(), column, n)
}

type startTarget struct {
	device ids.ID
	token  string
	env    string
}

// runCountdownStart sends the push-to-start to each pending target (§5.3),
// creating the countdown's channel for each environment its targets use.
func (s *Service) runCountdownStart(ctx context.Context, j countdownJob) error {
	now := s.now()
	key := *j.Key
	var state string
	var end, expires time.Time
	err := s.Pool.QueryRow(ctx, `SELECT state, ends_at, expires_at FROM countdowns WHERE key = $1`, key).Scan(&state, &end, &expires)
	if errors.Is(err, pgx.ErrNoRows) {
		return s.finishCountdownJob(ctx, j, "gone", false, now)
	}
	if err != nil {
		return err
	}
	switch {
	case state != "running" || end.Sub(now) < countdowns.MinLead:
		return s.finishCountdownJob(ctx, j, "over", false, now)
	case !s.Countdowns:
		// The flag went off before the start went (S18): no new starts.
		return s.finishCountdownJob(ctx, j, "flag_off", false, now)
	}
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, now)
	}
	rows, err := s.Pool.Query(ctx, `SELECT t.device_id, coalesce(d.activity_token, ''), coalesce(d.push_environment, '')
		FROM countdown_targets t JOIN devices d ON d.device_id = t.device_id
		WHERE t.key = $1 AND t.sent_at IS NULL AND (t.outcome IS NULL OR t.outcome = 'retry')
		  AND d.in_list AND d.signed_out_at IS NULL ORDER BY t.device_id`, key)
	if err != nil {
		return err
	}
	var targets []startTarget
	var dev ids.ID
	var tok, env string
	if _, err := pgx.ForEachRow(rows, []any{&dev, &tok, &env}, func() error {
		targets = append(targets, startTarget{device: dev, token: tok, env: env})
		return nil
	}); err != nil {
		return err
	}
	setOutcome := func(d ids.ID, outcome string, sent bool) error {
		var at *time.Time
		if sent {
			at = &now
		}
		_, err := s.Pool.Exec(ctx, `UPDATE countdown_targets SET outcome = $3, sent_at = $4 WHERE key = $1 AND device_id = $2`, key, d, outcome, at)
		return err
	}
	channels := map[string]string{}
	rows, err = s.Pool.Query(ctx, `SELECT environment, channel_id FROM countdown_channels WHERE key = $1`, key)
	if err != nil {
		return err
	}
	if _, err := pgx.ForEachRow(rows, []any{&env, &tok}, func() error {
		channels[env] = tok
		return nil
	}); err != nil {
		return err
	}
	retry, calls, pushes := false, 0, 0
	var errs error
	for _, t := range targets {
		if t.token == "" || (t.env != string(apns.Sandbox) && t.env != string(apns.Production)) {
			errs = errors.Join(errs, setOutcome(t.device, "no_token", false))
			continue
		}
		ch, ok := channels[t.env]
		if !ok {
			var live int
			if err := s.Pool.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&live); err != nil {
				return err
			}
			if live >= countdowns.ChannelBreaker {
				errs = errors.Join(errs, setOutcome(t.device, "breaker", false))
				continue
			}
			id, res, err := bc.CreateChannel(ctx, apns.Environment(t.env), s.PushTopic, countdowns.StoragePolicy)
			calls++
			if err != nil || res.Retryable() || res.AuthFailed() {
				if res.AuthFailed() {
					s.pushAuthFailed.Store(true)
				}
				retry = true
				errs = errors.Join(errs, setOutcome(t.device, "retry", false))
				continue
			}
			if id == "" {
				errs = errors.Join(errs, setOutcome(t.device, "rejected:"+res.Reason, false))
				continue
			}
			if err := s.storeChannel(ctx, key, t.env, id, expires, now); err != nil {
				return err
			}
			channels[t.env], ch = id, id
		}
		n := apns.Notification{Token: t.token, Topic: s.PushTopic + ".push-type.liveactivity", PushType: "liveactivity", Priority: 10,
			Expiration: end, Payload: countdowns.StartPayload(now, key, end, ch)}
		res, sendErr := s.Push.Send(ctx, apns.Environment(t.env), n)
		if errors.Is(sendErr, apns.ErrInvalid) {
			errs = errors.Join(errs, setOutcome(t.device, "invalid", false))
			continue
		}
		if sendErr == nil {
			pushes++
		}
		switch {
		case sendErr != nil, res.Retryable(), res.AuthFailed():
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
			retry = true
			errs = errors.Join(errs, setOutcome(t.device, "retry", false))
		case res.OK():
			s.pushAuthFailed.Store(false)
			errs = errors.Join(errs, setOutcome(t.device, "sent", true))
		case res.TokenGone():
			// Only the activity token, and only if it is still the one that failed (S16).
			if _, err := s.Pool.Exec(ctx, `UPDATE devices SET activity_token = NULL, activity_token_at = NULL
				WHERE device_id = $1 AND activity_token = $2`, t.device, t.token); err != nil {
				return err
			}
			errs = errors.Join(errs, setOutcome(t.device, "token_gone", false))
		default:
			errs = errors.Join(errs, setOutcome(t.device, "rejected:"+res.Reason, false))
		}
	}
	errs = errors.Join(errs, s.countPushes(ctx, j.Key, "start_pushes", pushes), s.countPushes(ctx, j.Key, "channel_calls", calls))
	if errs != nil {
		return errs
	}
	due := now.Add(backoff(j.Attempts))
	if retry && end.Sub(due) < countdowns.MinLead {
		retry = false // no start worth sending is left
	}
	return s.finishCountdownJob(ctx, j, "sent", retry, due)
}

// storeChannel records a channel APNs made. If the countdown is gone by now
// (its sender's account was deleted meanwhile), the channel is kept without
// a key and purged at once.
func (s *Service) storeChannel(ctx context.Context, key, env, id string, expires, now time.Time) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var live bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdowns WHERE key = $1 FOR SHARE)`, key).Scan(&live); err != nil {
			return err
		}
		if live {
			_, err := tx.Exec(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
				VALUES ($1, $2, $3, $4, $5)`, key, env, id, now, expires)
			return err
		}
		var ch int64
		if err := tx.QueryRow(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
			VALUES (NULL, $1, $2, $3, $4) RETURNING id`, env, id, now, expires).Scan(&ch); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (channel, kind, due_at, expires_at) VALUES ($1, 'purge', $2, $3)`,
			ch, now, now.Add(time.Hour))
		return err
	})
}

type channelRow struct {
	id      int64
	env     string
	channel string
}

// runCountdownChannel runs an update (+5), zero or end job on the
// countdown's channels (§5.3, R15): priority 10, apns-expiration at the
// start + 8 h, no alert.
func (s *Service) runCountdownChannel(ctx context.Context, j countdownJob) error {
	now := s.now()
	key := *j.Key
	// The start job makes the channels: a change waits for it, so it is
	// never sent before the channel it belongs on exists.
	var starting bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1 AND kind = 'start' AND done_at IS NULL)`,
		key).Scan(&starting); err != nil {
		return err
	}
	if starting {
		return s.waitAgain(ctx, j, now.Add(countdownWait))
	}
	var payload []byte
	var expires time.Time
	done := ""
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		payload, done = nil, ""
		row, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return err
		}
		if row == nil {
			done = "gone"
			return nil
		}
		expires = row.ExpiresAt
		zeroReached := row.State == "ended" || (row.State == "running" && !now.Before(row.EndsAt))
		switch j.Kind {
		case "update":
			if row.State != "running" || !now.Before(row.EndsAt) {
				done = "superseded"
				return nil
			}
			payload = countdowns.UpdatePayload(now, row.EndsAt, false)
		case "zero":
			if row.State != "running" {
				done = "dropped"
				return nil
			}
			if now.Before(row.EndsAt) {
				done = "moved" // an extension moved zero; waitAgain below
				return nil
			}
			if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, key); err != nil {
				return err
			}
			payload = countdowns.UpdatePayload(now, row.EndsAt, true)
		case "end":
			if row.State == "running" && zeroReached {
				if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, key); err != nil {
					return err
				}
			}
			payload = countdowns.EndPayload(now, row.EndsAt, zeroReached)
		}
		return nil
	})
	if err != nil {
		return err
	}
	if done == "moved" {
		var end time.Time
		if err := s.Pool.QueryRow(ctx, `SELECT ends_at FROM countdowns WHERE key = $1`, key).Scan(&end); err != nil {
			return err
		}
		return s.waitAgain(ctx, j, end)
	}
	if done != "" {
		return s.finishCountdownJob(ctx, j, done, false, now)
	}
	q := `SELECT id, environment, channel_id FROM countdown_channels WHERE key = $1 ORDER BY id`
	if j.Kind == "end" {
		q = `SELECT id, environment, channel_id FROM countdown_channels WHERE key = $1 AND ended_at IS NULL ORDER BY id`
	}
	rows, err := s.Pool.Query(ctx, q, key)
	if err != nil {
		return err
	}
	chans, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (channelRow, error) {
		var c channelRow
		return c, r.Scan(&c.id, &c.env, &c.channel)
	})
	if err != nil {
		return err
	}
	bc := s.broadcaster()
	if bc == nil || len(chans) == 0 {
		return s.finishCountdownJob(ctx, j, "no_channel", false, now)
	}
	retry, pushes := false, 0
	for _, c := range chans {
		res, err := bc.Broadcast(ctx, apns.Environment(c.env), s.PushTopic,
			apns.Broadcast{Channel: c.channel, Priority: 10, Expiration: expires, Payload: payload})
		if errors.Is(err, apns.ErrInvalid) {
			continue
		}
		if err == nil {
			pushes++
		}
		switch {
		case err != nil, res.Retryable(), res.AuthFailed():
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
			retry = true
		case res.OK() || res.Reason == "ChannelNotRegistered":
			if j.Kind == "end" {
				if _, err := s.Pool.Exec(ctx, `UPDATE countdown_channels SET ended_at = $2 WHERE id = $1`, c.id, now); err != nil {
					return err
				}
			}
		}
	}
	if err := s.countPushes(ctx, j.Key, "channel_pushes", pushes); err != nil {
		return err
	}
	return s.finishCountdownJob(ctx, j, "sent", retry, now.Add(backoff(j.Attempts)))
}

// runCountdownPurge ends one channel whose countdown is gone and deletes it
// at APNs, then forgets it (its job goes with the row).
func (s *Service) runCountdownPurge(ctx context.Context, j countdownJob) error {
	now := s.now()
	var c channelRow
	var ended *time.Time
	var expires time.Time
	err := s.Pool.QueryRow(ctx, `SELECT id, environment, channel_id, ended_at, expires_at FROM countdown_channels WHERE id = $1`, *j.Channel).
		Scan(&c.id, &c.env, &c.channel, &ended, &expires)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // the job went with the row
	}
	if err != nil {
		return err
	}
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, now)
	}
	if ended == nil {
		if !expires.After(now) {
			expires = now.Add(time.Hour)
		}
		res, err := bc.Broadcast(ctx, apns.Environment(c.env), s.PushTopic,
			apns.Broadcast{Channel: c.channel, Priority: 10, Expiration: expires, Payload: countdowns.EndPayload(now, now, true)})
		if err == nil {
			if err := s.countPushes(ctx, nil, "channel_pushes", 1); err != nil {
				return err
			}
		}
		if !errors.Is(err, apns.ErrInvalid) && (err != nil || res.Retryable() || res.AuthFailed()) {
			return s.finishCountdownJob(ctx, j, "end", true, now.Add(backoff(j.Attempts)))
		}
		if _, err := s.Pool.Exec(ctx, `UPDATE countdown_channels SET ended_at = $2 WHERE id = $1`, c.id, now); err != nil {
			return err
		}
	}
	gone, err := s.deleteChannel(ctx, bc, c)
	if err != nil {
		return err
	}
	if !gone {
		return s.finishCountdownJob(ctx, j, "delete", true, now.Add(backoff(j.Attempts)))
	}
	return nil
}

// deleteChannel deletes a channel at APNs and its row once APNs no longer
// has it. gone false: try again later.
func (s *Service) deleteChannel(ctx context.Context, bc apns.Broadcaster, c channelRow) (bool, error) {
	res, err := bc.DeleteChannel(ctx, apns.Environment(c.env), s.PushTopic, c.channel)
	if err == nil {
		if err := s.countPushes(ctx, nil, "channel_calls", 1); err != nil {
			return false, err
		}
	}
	switch {
	case errors.Is(err, apns.ErrInvalid):
	case err != nil, res.Retryable(), res.AuthFailed():
		return false, nil
	case res.Status == http.StatusNoContent || res.OK() || res.Reason == "ChannelNotRegistered" || res.Reason == "BadChannelId" ||
		res.Status == http.StatusNotFound:
	default:
		return false, nil
	}
	_, err = s.Pool.Exec(ctx, `DELETE FROM countdown_channels WHERE id = $1`, c.id)
	return true, err
}

// SweepCountdowns is the countdown_sweep job (§5.3 retention, V6): channels
// past their expiry are deleted at APNs and forgotten, rows past theirs are
// deleted, and the quota log, old jobs and old counters go.
func (s *Service) SweepCountdowns(ctx context.Context) error {
	now := s.now()
	if s.Push != nil {
		if bc := s.broadcaster(); bc != nil {
			rows, err := s.Pool.Query(ctx, `SELECT id, environment, channel_id FROM countdown_channels WHERE expires_at <= $1
				ORDER BY expires_at LIMIT 500`, now)
			if err != nil {
				return err
			}
			chans, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (channelRow, error) {
				var c channelRow
				return c, r.Scan(&c.id, &c.env, &c.channel)
			})
			if err != nil {
				return err
			}
			for _, c := range chans {
				if _, err := s.deleteChannel(ctx, bc, c); err != nil {
					return err
				}
			}
		}
	}
	for _, q := range []struct {
		sql string
		at  time.Time
	}{
		{`DELETE FROM countdowns WHERE expires_at <= $1`, now},
		{`DELETE FROM countdown_starts WHERE at < $1`, now.Add(-24 * time.Hour)},
		{`DELETE FROM countdown_jobs WHERE done_at < $1`, now.Add(-countdownJobLife)},
		{`DELETE FROM countdown_jobs WHERE done_at IS NULL AND expires_at < $1`, now.Add(-countdownJobLife)},
		{`DELETE FROM countdown_usage WHERE day < $1::date`, now.Add(-countdownUsageLife)},
	} {
		if _, err := s.Pool.Exec(ctx, q.sql, q.at); err != nil {
			return err
		}
	}
	return nil
}

// runCountdownsInPush is called by the push worker after each batch.
func (s *Service) runCountdownsInPush(ctx context.Context) int {
	n, err := s.CountdownOnce(ctx)
	if err != nil {
		s.Log.Error("countdown", slog.String("kind", "worker"))
	}
	return n
}
