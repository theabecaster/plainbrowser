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
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"sync"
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
	countdownBatch       = 4
	countdownMaxBackoff  = 5 * time.Minute
	countdownSweepBatch  = 200
	countdownSweepBudget = 2 * time.Minute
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
	PublishedE   *int64
	PublishedZ   *int16
	PublishedW   *int64
}

func lockCountdown(ctx context.Context, tx pgx.Tx, key string) (*countdownRow, error) {
	r := countdownRow{Key: key}
	err := tx.QueryRow(ctx, `SELECT conversation_id, sender, seq, at, extensions, ends_at, state, expires_at,
		published_e, published_z, published_w
		FROM countdowns WHERE key = $1 FOR UPDATE`, key).
		Scan(&r.Conversation, &r.Sender, &r.Seq, &r.At, &r.Extensions, &r.EndsAt, &r.State, &r.ExpiresAt,
			&r.PublishedE, &r.PublishedZ, &r.PublishedW)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return &r, err
}

// countdownStamp is a published content state (e, z) and its monotonic stamp w
// (§13.4, §13.5 The publisher).
type countdownStamp struct {
	End  time.Time
	Zero bool
	W    int64
}

// publishStampInTx allocates or reuses the countdown's monotonic stamp w while
// row is locked FOR UPDATE (§13.4, §13.5 The publisher). When reuseCurrent is
// true (push-to-start), an already-published (e, z, w) is returned as is so
// starts carry the current published content and retries reuse the stamp; on
// the first publish it allocates for (row.EndsAt, false). Otherwise, if (e, z)
// equals the published (e, z), published_w is reused; if content changed,
// w = max(now in whole seconds, published_w + 1) and (e, z, w) is stored.
func publishStampInTx(ctx context.Context, tx pgx.Tx, row *countdownRow, end time.Time, zero bool, now time.Time, reuseCurrent bool) (countdownStamp, error) {
	have := row.PublishedE != nil && row.PublishedZ != nil && row.PublishedW != nil
	if reuseCurrent {
		if have {
			return countdownStamp{
				End:  time.Unix(*row.PublishedE, 0).UTC(),
				Zero: *row.PublishedZ != 0,
				W:    *row.PublishedW,
			}, nil
		}
		end = row.EndsAt
		zero = false
	}
	e := end.Unix()
	var z int16
	if zero {
		z = 1
	}
	if have && *row.PublishedE == e && *row.PublishedZ == z {
		return countdownStamp{End: time.Unix(e, 0).UTC(), Zero: zero, W: *row.PublishedW}, nil
	}
	w := now.Unix()
	if row.PublishedW != nil && *row.PublishedW >= w {
		w = *row.PublishedW + 1
	}
	if _, err := tx.Exec(ctx, `UPDATE countdowns SET published_e = $2, published_z = $3, published_w = $4 WHERE key = $1`,
		row.Key, e, z, w); err != nil {
		return countdownStamp{}, err
	}
	row.PublishedE = &e
	row.PublishedZ = &z
	row.PublishedW = &w
	return countdownStamp{End: time.Unix(e, 0).UTC(), Zero: zero, W: w}, nil
}

// publishCountdownStamp runs publishStampInTx in a transaction that locks
// key's countdowns row. When key is nil or the row is already gone (as in a
// channel purge after account deletion), it falls back to now.Unix() and
// returns found = false.
func (s *Service) publishCountdownStamp(ctx context.Context, key *string, end time.Time, zero bool, now time.Time, reuseCurrent bool) (countdownStamp, bool, error) {
	if key == nil {
		return countdownStamp{End: end, Zero: zero, W: now.Unix()}, false, nil
	}
	var st countdownStamp
	var found bool
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		st, found = countdownStamp{}, false
		row, err := lockCountdown(ctx, tx, *key)
		if err != nil {
			return err
		}
		if row == nil {
			st = countdownStamp{End: end, Zero: zero, W: now.Unix()}
			return nil
		}
		found = true
		st, err = publishStampInTx(ctx, tx, row, end, zero, now, reuseCurrent)
		return err
	})
	return st, found, err
}

// finalWExpr returns the SQL expression that computes a detached channel's
// final end stamp w from its countdown row c and nowSec (whole Unix seconds):
// reuse published_w when the final content (e = nowSec, z = 0) equals the
// published content, else max(nowSec, published_w + 1).
func finalWExpr(nowSecParam string) string {
	return `coalesce(cc.final_w, CASE
		WHEN c.published_e IS NOT NULL AND c.published_z IS NOT NULL AND c.published_w IS NOT NULL
			AND c.published_e = ` + nowSecParam + `::bigint AND c.published_z = 0
		THEN c.published_w
		WHEN c.published_w IS NOT NULL AND c.published_w >= ` + nowSecParam + `::bigint
		THEN c.published_w + 1
		ELSE ` + nowSecParam + `::bigint
	END)`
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
	// the Lock Screen follows the bubbles.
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
	// push-to-start token and account tag, each under its hourly cap.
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
			  AND d.activity_token IS NOT NULL AND d.activity_token <> ''
			  AND d.activity_tag IS NOT NULL AND d.activity_tag <> ''
			  AND d.push_environment IS NOT NULL
			  AND EXISTS (SELECT 1 FROM conversation_members m WHERE m.conversation_id = $4 AND m.account_id = d.account_id AND m.state = 'accepted')
			  AND (SELECT count(*) FROM countdown_device_starts t WHERE t.device_id = d.device_id AND t.at > $2) < $3
			ORDER BY d.device_id`, candidates, now.Add(-time.Hour), countdowns.DeviceStartsPerHour, c.ID)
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
	if _, err := tx.Exec(ctx, `INSERT INTO countdown_device_starts (device_id, at) SELECT unnest($1::uuid[]), $2`, targets, now); err != nil {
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
	// A change is a message (a reply), never a reaction: as for a start.
	for _, e := range b.Envelopes {
		if e.Class == protocol.ClassMessage && e.Notify != protocol.NotifyNormal && e.Notify != protocol.NotifyPing {
			return false, nil
		}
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
// key, stores its monotonic final end stamp (final_w) computed before the
// countdown row goes, and gets a purge job, which ends it and deletes it at
// APNs. The rows are locked first, in the order a channel's creation takes
// them, so a channel stored meanwhile is either detached here or finds its
// countdown gone and purges itself (storeChannel).
func deleteAccountCountdowns(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	if _, err := tx.Exec(ctx, `SELECT 1 FROM countdowns WHERE sender = $1 ORDER BY key FOR UPDATE`, account); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE key IN (SELECT key FROM countdowns WHERE sender = $1) ORDER BY id FOR UPDATE`,
		account); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `WITH ch AS (
			UPDATE countdown_channels cc
			SET key = NULL, final_w = `+finalWExpr("$3")+`
			FROM countdowns c
			WHERE cc.key = c.key AND c.sender = $1
			RETURNING cc.id, cc.channel_id, cc.expires_at)
		INSERT INTO countdown_jobs (channel, kind, due_at, expires_at)
		SELECT id, 'purge', $2, greatest(expires_at, $2::timestamptz + interval '1 hour') FROM ch WHERE channel_id IS NOT NULL`,
		account, now, now.Unix())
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

// BanCountdowns runs in the ban's transaction (moderation 7.1, plan P10):
// the banned account's running countdowns are cancelled, so a start not yet
// sent never goes and live cards end at once.
func (s *Service) BanCountdowns(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error {
	// Ended ones too: their "Now" cards stay until settle, so their end moves
	// to now as well (they stay "ended").
	rows, err := tx.Query(ctx, `SELECT key, state FROM countdowns WHERE sender = $1 AND state IN ('running', 'ended') ORDER BY key FOR UPDATE`, account)
	if err != nil {
		return err
	}
	type row struct {
		Key   string
		State string
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[row])
	if err != nil {
		return err
	}
	for _, r := range list {
		state := "cancelled"
		if r.State == "ended" {
			state = "ended"
		}
		if err := endCountdown(ctx, tx, r.Key, state, s.now()); err != nil {
			return err
		}
	}
	return nil
}

// countdownJob is a claimed job.
type countdownJob struct {
	ID        int64
	Key       *string
	Channel   *int64
	Kind      string
	ExpiresAt time.Time
	Attempts  int   // before this claim
	Claim     int64 // this claim's fence: every write back names it
}

// newClaim is a random fence for one claim.
func newClaim() int64 {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return int64(binary.BigEndian.Uint64(b[:]) >> 1)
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
			j.Claim = newClaim()
			if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET attempts = attempts + 1, claimed_at = $2, claim = $3 WHERE id = $1`,
				j.ID, now, j.Claim); err != nil {
				return err
			}
			out = append(out, j)
		}
		return nil
	})
	return out, err
}

// countdownBackoff is 5 s, 20 s, 80 s, then 5 minutes, after attempt n
// (0-based).
func countdownBackoff(n int) time.Duration {
	if n >= 3 {
		return countdownMaxBackoff
	}
	return 5 * time.Second << (2 * n)
}

// finishCountdownJob ends a job, or with retry sets it due again. A start is
// retried at most countdownMaxAttempts times (it is worthless after its
// end); a change, zero, end or purge is retried until its expiry (§5.3: "a
// job retried until then"). A write that names a claim no longer held does
// nothing.
func (s *Service) finishCountdownJob(ctx context.Context, j countdownJob, outcome string, retry bool, due time.Time) error {
	now := s.now()
	if retry && due.Before(j.ExpiresAt) && (j.Kind != "start" || j.Attempts+1 < countdownMaxAttempts) {
		_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET claimed_at = NULL, due_at = $2, outcome = $3 WHERE id = $1 AND claim = $4 AND done_at IS NULL`,
			j.ID, due, "retry:"+outcome, j.Claim)
		return err
	}
	if retry {
		outcome = "failed:" + outcome
	}
	_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = $3 WHERE id = $1 AND claim = $4 AND done_at IS NULL`,
		j.ID, now, outcome, j.Claim)
	return err
}

// waitAgain sets a job due again without spending an attempt.
func (s *Service) waitAgain(ctx context.Context, j countdownJob, due time.Time) error {
	_, err := s.Pool.Exec(ctx, `UPDATE countdown_jobs SET claimed_at = NULL, due_at = $2, attempts = greatest(attempts - 1, 0)
		WHERE id = $1 AND claim = $3 AND done_at IS NULL`, j.ID, due, j.Claim)
	return err
}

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

// RunCountdowns is the countdown worker: its own loop, so a large fan-out
// never holds up message pushes. It runs until ctx ends, woken by NOTIFY
// push and at least every 2 seconds.
func (s *Service) RunCountdowns(ctx context.Context) {
	if s.Push == nil {
		return
	}
	for ctx.Err() == nil {
		n, err := s.CountdownOnce(ctx)
		if err != nil {
			s.Log.Error("countdown", slog.String("kind", "worker"))
		}
		if n == countdownBatch && err == nil {
			continue
		}
		select {
		case <-ctx.Done():
		case <-s.Hub.countdownWake:
		case <-time.After(2 * time.Second):
		}
	}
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
	tag    string
	env    string
}

// channelFor returns the countdown's channel in env, creating it if this
// worker is the first to ask. "" with wait true: another worker is creating
// it (try again shortly); "" with wait false: it could not be made now
// (reason says why; retry tells whether later may work).
func (s *Service) channelFor(ctx context.Context, bc apns.Broadcaster, key, env string, expires, now time.Time) (id string, wait, retry bool, reason string, err error) {
	var row int64
	var have *string
	var since time.Time
	err = s.Pool.QueryRow(ctx, `SELECT id, channel_id, created_at FROM countdown_channels WHERE key = $1 AND environment = $2`, key, env).
		Scan(&row, &have, &since)
	switch {
	case err == nil && have != nil:
		return *have, false, false, "", nil
	case err == nil:
		if now.Sub(since) < countdownLease {
			return "", true, false, "", nil
		}
		// A stale intent: its creator died. The reconcile job deletes the
		// channel at APNs if one was made; this worker tries again.
		if _, err := s.Pool.Exec(ctx, `DELETE FROM countdown_channels WHERE id = $1 AND channel_id IS NULL`, row); err != nil {
			return "", false, false, "", err
		}
	case !errors.Is(err, pgx.ErrNoRows):
		return "", false, false, "", err
	}
	// The breaker, then the intent: one row per countdown and environment.
	var live int
	if err := s.Pool.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&live); err != nil {
		return "", false, false, "", err
	}
	if live >= countdowns.ChannelBreaker {
		return "", false, false, "breaker", nil
	}
	err = s.Pool.QueryRow(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at)
		SELECT $1, $2, NULL, $3, $4 WHERE EXISTS (SELECT 1 FROM countdowns WHERE key = $1)
		ON CONFLICT (key, environment) WHERE key IS NOT NULL DO NOTHING RETURNING id`, key, env, now, expires).Scan(&row)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", true, false, "", nil // another worker won, or the countdown went
	}
	if err != nil {
		return "", false, false, "", err
	}
	created, res, cerr := bc.CreateChannel(ctx, apns.Environment(env), s.PushTopic, countdowns.StoragePolicy)
	if created == "" {
		if cerr == nil {
			if err := s.countPushes(ctx, &key, "channel_calls", 1); err != nil {
				return "", false, false, "", err
			}
		}
		if _, err := s.Pool.Exec(ctx, `DELETE FROM countdown_channels WHERE id = $1 AND channel_id IS NULL`, row); err != nil {
			return "", false, false, "", err
		}
		if res.AuthFailed() {
			s.pushAuthFailed.Store(true)
		}
		return "", false, cerr != nil || res.Retryable() || res.AuthFailed(), "create:" + res.Reason, nil
	}
	if err := s.storeChannel(ctx, row, env, created, now); err != nil {
		// The channel exists at APNs but not here: delete it there now (the
		// reconcile job catches what this misses).
		_, _ = bc.DeleteChannel(context.WithoutCancel(ctx), apns.Environment(env), s.PushTopic, created)
		return "", false, false, "", err
	}
	// Counted once it is stored, so a failed count never leaks the channel.
	if err := s.countPushes(ctx, &key, "channel_calls", 1); err != nil {
		return "", false, false, "", err
	}
	return created, false, false, "", nil
}

// storeChannel records the channel APNs made for an intent row. If the
// countdown went meanwhile (its sender's account was deleted, which
// detached the row), the channel is purged at once.
func (s *Service) storeChannel(ctx context.Context, row int64, env, id string, now time.Time) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var key *string
		err := tx.QueryRow(ctx, `UPDATE countdown_channels SET channel_id = $2 WHERE id = $1 RETURNING key`, row, id).Scan(&key)
		if errors.Is(err, pgx.ErrNoRows) {
			// The intent row went (the sweep): keep the channel only to purge it.
			if err := tx.QueryRow(ctx, `INSERT INTO countdown_channels (key, environment, channel_id, created_at, expires_at, final_w)
				VALUES (NULL, $1, $2, $3, $3, $4) RETURNING id`, env, id, now, now.Unix()).Scan(&row); err != nil {
				return err
			}
			key = nil
		} else if err != nil {
			return err
		}
		if key != nil {
			return nil
		}
		_, err = tx.Exec(ctx, `INSERT INTO countdown_jobs (channel, kind, due_at, expires_at) VALUES ($1, 'purge', $2, $3)`,
			row, now, now.Add(time.Hour))
		return err
	})
}

// runCountdownStart sends the push-to-start to each pending target (§5.3),
// creating the countdown's channel for each environment its targets use.
// Each target is claimed before its push, so two workers never alert one
// phone twice; a phone whose push got no answer is not tried again (an
// alert at most once).
//
// Target outcomes: 'sending' (in flight), 'sent', 'retry', 'no_token',
// 'no_tag' (activity_token set without activity_tag: a card without "a"
// would be ended at once, plan §13.4 row 8a, so no push is sent),
// 'ineligible', 'token_gone', 'no_answer', 'invalid', 'rejected:<reason>'.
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
	if state != "running" || end.Sub(now) < countdowns.MinLead {
		return s.finishCountdownJob(ctx, j, "over", false, now)
	}
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, now)
	}
	// Who may still get it is asked again now, as a message's push would be:
	// a ban, a block either way, a leave or a mute since the bundle was taken
	// (a retry can come minutes later) means no card.
	rows, err := s.Pool.Query(ctx, `SELECT t.device_id, coalesce(d.activity_token, ''), coalesce(d.activity_tag, ''), coalesce(d.push_environment, ''),
			a.banned_at IS NULL AND NOT `+blockedBetweenSQL("d.account_id", "c.sender")+`
			  AND EXISTS (SELECT 1 FROM conversation_members m WHERE m.conversation_id = c.conversation_id AND m.account_id = d.account_id
			    AND m.state = 'accepted' AND (m.muted_until IS NULL OR m.muted_until <= $2))
		FROM countdown_targets t JOIN devices d ON d.device_id = t.device_id JOIN accounts a ON a.id = d.account_id
		  JOIN countdowns c ON c.key = t.key
		WHERE t.key = $1 AND t.sent_at IS NULL AND (t.outcome IS NULL OR t.outcome = 'retry')
		  AND d.in_list AND d.signed_out_at IS NULL ORDER BY t.device_id`, key, now.UnixMilli())
	if err != nil {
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
	var targets []startTarget
	var ineligible []ids.ID
	var dev ids.ID
	var tok, tag, env string
	var eligible bool
	if _, err := pgx.ForEachRow(rows, []any{&dev, &tok, &tag, &env, &eligible}, func() error {
		if !eligible {
			ineligible = append(ineligible, dev)
			return nil
		}
		targets = append(targets, startTarget{device: dev, token: tok, tag: tag, env: env})
		return nil
	}); err != nil {
		return err
	}
	for _, d := range ineligible {
		if err := setOutcome(d, "ineligible", false); err != nil {
			return err
		}
	}
	// The channels first, one per environment used.
	channels := map[string]string{}
	retry := false
	var errs error
	byEnv := map[string][]startTarget{}
	for _, t := range targets {
		if t.token == "" || (t.env != string(apns.Sandbox) && t.env != string(apns.Production)) {
			errs = errors.Join(errs, setOutcome(t.device, "no_token", false))
			continue
		}
		if t.tag == "" {
			// A card without attributes.a would be ended by the phone at once
			// (plan §13.4 row 8a), so sending the alert would be wasted.
			errs = errors.Join(errs, setOutcome(t.device, "no_tag", false))
			continue
		}
		byEnv[t.env] = append(byEnv[t.env], t)
	}
	var send []startTarget
	for env, list := range byEnv {
		id, wait, again, reason, err := s.channelFor(ctx, bc, key, env, expires, now)
		if err != nil {
			return errors.Join(errs, err)
		}
		switch {
		case id != "":
			channels[env] = id
			send = append(send, list...)
		case wait || again:
			retry = true // the targets stay pending
		default:
			for _, t := range list {
				errs = errors.Join(errs, setOutcome(t.device, "rejected:"+reason, false))
			}
		}
	}
	// Allocate the start's published content and stamp once per run, before
	// any target claim, so no target waits on the countdowns row lock between
	// its claim and its APNs send.
	var stamp countdownStamp
	if len(send) > 0 {
		var found bool
		stamp, found, err = s.publishCountdownStamp(ctx, &key, end, false, s.now(), true)
		if err != nil {
			return errors.Join(errs, err)
		}
		if !found {
			if errs != nil {
				return errs
			}
			return s.finishCountdownJob(ctx, j, "gone", false, now)
		}
	}
	// The pushes, 8 at a time, each target claimed atomically with a full
	// re-check of eligibility, device status, token, tag and environment.
	// Acquire a send slot before claiming so nothing can block between a
	// target's claim and its send except building the payload.
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	pushes := 0
	for _, t := range send {
		sem <- struct{}{}
		claimed, ok, err := s.claimCountdownTarget(ctx, key, t, s.now())
		if err != nil {
			<-sem
			mu.Lock()
			errs = errors.Join(errs, err)
			mu.Unlock()
			continue
		}
		if !ok {
			<-sem
			continue // another worker has it, or re-check rejected it
		}
		wg.Add(1)
		go func(t startTarget, st countdownStamp) {
			defer wg.Done()
			defer func() { <-sem }()
			n := apns.Notification{Token: t.token, Topic: s.PushTopic + ".push-type.liveactivity", PushType: "liveactivity", Priority: 10,
				Expiration: st.End, Payload: countdowns.StartPayload(key, t.tag, st.End, st.Zero, st.W, channels[t.env])}
			res, sendErr := s.Push.Send(ctx, apns.Environment(t.env), n)
			var err error
			ctx := context.WithoutCancel(ctx)
			switch {
			case errors.Is(sendErr, apns.ErrInvalid):
				err = setOutcome(t.device, "invalid", false)
			case sendErr != nil:
				// No answer: it may have been delivered. Never a second alert.
				err = setOutcome(t.device, "no_answer", false)
			case res.OK():
				s.pushAuthFailed.Store(false)
				err = setOutcome(t.device, "sent", true)
			case res.Retryable(), res.AuthFailed():
				if res.AuthFailed() {
					s.pushAuthFailed.Store(true)
				}
				err = setOutcome(t.device, "retry", false)
				mu.Lock()
				retry = true
				mu.Unlock()
			case res.TokenGone():
				// Only the activity token and tag, and only if the token is still the one that failed (S16).
				if _, e := s.Pool.Exec(ctx, `UPDATE devices SET activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
					WHERE device_id = $1 AND activity_token = $2`, t.device, t.token); e != nil {
					err = e
				} else {
					err = setOutcome(t.device, "token_gone", false)
				}
			default:
				err = setOutcome(t.device, "rejected:"+res.Reason, false)
			}
			mu.Lock()
			if sendErr == nil {
				pushes++
			}
			errs = errors.Join(errs, err)
			mu.Unlock()
		}(claimed, stamp)
	}
	wg.Wait()
	errs = errors.Join(errs, s.countPushes(ctx, j.Key, "start_pushes", pushes))
	if errs != nil {
		return errs
	}
	due := now.Add(countdownBackoff(j.Attempts))
	if retry && end.Sub(due) < countdowns.MinLead {
		retry = false // no start worth sending is left
	}
	return s.finishCountdownJob(ctx, j, "sent", retry, due)
}

// claimCountdownTarget atomically claims one pending start target for sending
// after re-checking eligibility (running countdown, accepted non-muted member,
// not blocked either way, not banned, device in_list and signed in) and that
// activity_token, activity_tag and push_environment still match expected. On
// failure it records 'ineligible', 'no_token' or 'no_tag' and returns ok false.
func (s *Service) claimCountdownTarget(ctx context.Context, key string, expected startTarget, now time.Time) (startTarget, bool, error) {
	var outcome, tok, tag, env string
	err := s.Pool.QueryRow(ctx, `UPDATE countdown_targets t
		SET outcome = CASE
			WHEN NOT (
				c.state = 'running'
				AND d.device_id IS NOT NULL AND coalesce(d.in_list, false) AND d.signed_out_at IS NULL
				AND a.id IS NOT NULL AND a.banned_at IS NULL
				AND NOT `+blockedBetweenSQL("d.account_id", "c.sender")+`
				AND EXISTS (
					SELECT 1 FROM conversation_members m
					WHERE m.conversation_id = c.conversation_id
					  AND m.account_id = d.account_id
					  AND m.state = 'accepted'
					  AND (m.muted_until IS NULL OR m.muted_until <= $3)
				)
			) THEN 'ineligible'
			WHEN d.activity_token IS NULL OR d.activity_token = ''
				OR d.push_environment IS NULL OR d.push_environment NOT IN ('sandbox', 'production')
			THEN 'no_token'
			WHEN d.activity_tag IS NULL OR d.activity_tag = ''
			THEN 'no_tag'
			WHEN d.activity_token <> $4 OR d.activity_tag <> $5 OR d.push_environment <> $6
			THEN 'ineligible'
			ELSE 'sending'
		END
		FROM countdowns c
		LEFT JOIN devices d ON d.device_id = $2
		LEFT JOIN accounts a ON a.id = d.account_id
		WHERE t.key = $1 AND t.device_id = $2 AND c.key = t.key
		  AND t.sent_at IS NULL AND (t.outcome IS NULL OR t.outcome = 'retry')
		RETURNING t.outcome, coalesce(d.activity_token, ''), coalesce(d.activity_tag, ''), coalesce(d.push_environment, '')`,
		key, expected.device, now.UnixMilli(), expected.token, expected.tag, expected.env).Scan(&outcome, &tok, &tag, &env)
	if errors.Is(err, pgx.ErrNoRows) {
		return startTarget{}, false, nil
	}
	if err != nil {
		return startTarget{}, false, err
	}
	if outcome != "sending" {
		return startTarget{}, false, nil
	}
	return startTarget{device: expected.device, token: tok, tag: tag, env: env}, true, nil
}

type channelRow struct {
	id      int64
	env     string
	channel string
}

// runCountdownChannel runs an update (+5), zero or end job on the
// countdown's channels (§5.3, R15): priority 10, apns-expiration at the
// start + 8 h, no alert. Each is retried until the start + 8 h.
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
			st, err := publishStampInTx(ctx, tx, row, row.EndsAt, false, now, false)
			if err != nil {
				return err
			}
			payload = countdowns.UpdatePayload(st.End, st.Zero, st.W)
		case "zero":
			switch {
			case row.State == "ended":
				// A retry: zero was reached on an earlier attempt.
			case row.State != "running":
				done = "dropped"
				return nil
			case now.Before(row.EndsAt):
				done = "moved" // an extension moved zero; waitAgain below
				return nil
			default:
				if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, key); err != nil {
					return err
				}
			}
			st, err := publishStampInTx(ctx, tx, row, row.EndsAt, true, now, false)
			if err != nil {
				return err
			}
			payload = countdowns.UpdatePayload(st.End, st.Zero, st.W)
		case "end":
			if row.State == "running" && zeroReached {
				if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, key); err != nil {
					return err
				}
			}
			st, err := publishStampInTx(ctx, tx, row, row.EndsAt, zeroReached, now, false)
			if err != nil {
				return err
			}
			payload = countdowns.EndPayload(now, st.End, st.Zero, st.W)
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
	q := `SELECT id, environment, channel_id FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL ORDER BY id`
	if j.Kind == "end" {
		q = `SELECT id, environment, channel_id FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL AND ended_at IS NULL ORDER BY id`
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
	return s.finishCountdownJob(ctx, j, "sent", retry, now.Add(countdownBackoff(j.Attempts)))
}

// runCountdownPurge ends one channel whose countdown is gone and deletes it
// at APNs, then forgets it (its job goes with the row).
func (s *Service) runCountdownPurge(ctx context.Context, j countdownJob) error {
	now := s.now()
	var c channelRow
	var key *string
	var channel *string
	var ended *time.Time
	var expires time.Time
	var finalW *int64
	err := s.Pool.QueryRow(ctx, `SELECT id, key, environment, channel_id, ended_at, expires_at, final_w FROM countdown_channels WHERE id = $1`, *j.Channel).
		Scan(&c.id, &key, &c.env, &channel, &ended, &expires, &finalW)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // the job went with the row
	}
	if err != nil {
		return err
	}
	if channel == nil {
		return s.finishCountdownJob(ctx, j, "no_channel", false, now)
	}
	c.channel = *channel
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, now)
	}
	if ended == nil {
		if !expires.After(now) {
			expires = now.Add(time.Hour)
		}
		var st countdownStamp
		if finalW != nil {
			st = countdownStamp{End: now, Zero: false, W: *finalW}
		} else {
			var err error
			st, _, err = s.publishCountdownStamp(ctx, key, now, false, now, false)
			if err != nil {
				return err
			}
			if key == nil {
				if _, err := s.Pool.Exec(ctx, `UPDATE countdown_channels SET final_w = $2 WHERE id = $1 AND final_w IS NULL`, c.id, st.W); err != nil {
					return err
				}
			}
		}
		res, err := bc.Broadcast(ctx, apns.Environment(c.env), s.PushTopic,
			apns.Broadcast{Channel: c.channel, Priority: 10, Expiration: expires, Payload: countdowns.EndPayload(now, st.End, st.Zero, st.W)})
		if err == nil {
			if err := s.countPushes(ctx, nil, "channel_pushes", 1); err != nil {
				return err
			}
		}
		if !errors.Is(err, apns.ErrInvalid) && (err != nil || res.Retryable() || res.AuthFailed()) {
			return s.finishCountdownJob(ctx, j, "end", true, now.Add(countdownBackoff(j.Attempts)))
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
		return s.finishCountdownJob(ctx, j, "delete", true, now.Add(countdownBackoff(j.Attempts)))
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

// SweepCountdowns is the countdown_sweep job (§5.3 retention, V6). The
// database first, in one pass that never waits on APNs: rows past their
// 8 hours, the quota logs past their windows, the bundles' countdown
// markers past 8 hours, old jobs and counters. Then, within a time budget
// and 8 at a time, expired channels are deleted at APNs (their rows hold
// no key by then).
func (s *Service) SweepCountdowns(ctx context.Context) error {
	now := s.now()
	// Detach expiring countdowns' channels with their monotonic final_w before
	// deleting the countdown rows, in one transaction under the same lock order
	// as deleteAccountCountdowns.
	if err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT 1 FROM countdowns WHERE expires_at <= $1 ORDER BY key FOR UPDATE`, now); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE key IN (SELECT key FROM countdowns WHERE expires_at <= $1) ORDER BY id FOR UPDATE`,
			now); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE countdown_channels cc
			SET key = NULL, final_w = `+finalWExpr("$2")+`
			FROM countdowns c
			WHERE cc.key = c.key AND c.expires_at <= $1`, now, now.Unix()); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM countdowns WHERE expires_at <= $1`, now)
		return err
	}); err != nil {
		return err
	}
	for _, q := range []struct {
		sql string
		at  time.Time
	}{
		{`UPDATE countdown_starts SET conversation_id = NULL WHERE conversation_id IS NOT NULL AND at < $1`, now.Add(-time.Hour)},
		{`DELETE FROM countdown_starts WHERE at < $1`, now.Add(-24 * time.Hour)},
		{`DELETE FROM countdown_device_starts WHERE at < $1`, now.Add(-time.Hour)},
		{`UPDATE sent_bundles SET countdown = NULL WHERE countdown IS NOT NULL AND accepted_at < $1`, now.Add(-countdowns.Life)},
		{`DELETE FROM countdown_jobs WHERE done_at < $1`, now.Add(-countdownJobLife)},
		{`DELETE FROM countdown_jobs WHERE done_at IS NULL AND expires_at < $1`, now.Add(-countdownJobLife)},
		{`DELETE FROM countdown_channels WHERE channel_id IS NULL AND created_at < $1`, now.Add(-countdownLease)},
		{`DELETE FROM countdown_usage WHERE day < $1::date`, now.Add(-countdownUsageLife)},
	} {
		if _, err := s.Pool.Exec(ctx, q.sql, q.at); err != nil {
			return err
		}
	}
	if s.Push == nil {
		return nil
	}
	bc := s.broadcaster()
	if bc == nil {
		return nil
	}
	rows, err := s.Pool.Query(ctx, `SELECT id, environment, channel_id FROM countdown_channels
		WHERE expires_at <= $1 AND channel_id IS NOT NULL ORDER BY expires_at LIMIT $2`, now, countdownSweepBatch)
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
	budget, cancel := context.WithTimeout(ctx, countdownSweepBudget)
	defer cancel()
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	var mu sync.Mutex
	var errs error
	for _, c := range chans {
		if budget.Err() != nil {
			break // the rest wait for the next run
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(c channelRow) {
			defer wg.Done()
			defer func() { <-sem }()
			if _, err := s.deleteChannel(budget, bc, c); err != nil {
				mu.Lock()
				errs = errors.Join(errs, err)
				mu.Unlock()
			}
		}(c)
	}
	wg.Wait()
	return errs
}

// ReconcileChannels is the countdown_reconcile job: a channel APNs holds for
// this app that the database does not know (a crash between APNs creating
// it and the row storing it) is deleted at APNs, so none outlives its 8
// hours or eats into Apple's 10,000. It assumes this server's bundle id
// (PLAIN_APNS_TOPIC) is used by no other server, which is how Plain's dev
// and production servers are set up. It does nothing while a creation is in
// flight.
func (s *Service) ReconcileChannels(ctx context.Context) error {
	if s.Push == nil {
		return nil
	}
	bc := s.broadcaster()
	if bc == nil {
		return nil
	}
	var inFlight bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE channel_id IS NULL)`).Scan(&inFlight); err != nil {
		return err
	}
	if inFlight {
		return nil
	}
	var errs error
	for _, env := range []apns.Environment{apns.Production, apns.Sandbox} {
		ids, res, err := bc.ListChannels(ctx, env, s.PushTopic)
		if err != nil || !res.OK() {
			continue // a sandbox the app never used, or APNs down: next run
		}
		if err := s.countPushes(ctx, nil, "channel_calls", 1); err != nil {
			return err
		}
		// A listed channel was created after its intent row: if no intent is
		// left now, every listed channel of Plain's is stored, so the known
		// ids read next include it. An intent left: the next run.
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE channel_id IS NULL)`).Scan(&inFlight); err != nil || inFlight {
			return errors.Join(errs, err)
		}
		known := map[string]bool{}
		rows, err := s.Pool.Query(ctx, `SELECT channel_id FROM countdown_channels WHERE environment = $1 AND channel_id IS NOT NULL`, string(env))
		if err != nil {
			return err
		}
		have, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			return err
		}
		for _, h := range have {
			known[h] = true
		}
		deleted := 0
		for _, id := range ids {
			if known[id] || deleted >= countdownSweepBatch {
				continue
			}
			res, err := bc.DeleteChannel(ctx, env, s.PushTopic, id)
			if err == nil {
				deleted++
				errs = errors.Join(errs, s.countPushes(ctx, nil, "channel_calls", 1))
			}
			_ = res
		}
	}
	return errs
}
