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
	"fmt"
	"log/slog"
	"net/http"
	"slices"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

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
	countdownCallTimeout = 10 * time.Second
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

// Countdown advisory lock classes live in internal/db/advisorylocks.go
// (db.AdvisoryClassCountdownChannel, db.AdvisoryClassCountdownPublish).
//
// Lock order everywhere (§13.5):
//  1. accounts / account_guard / conversations / account_identity / prekeys / device_queues (wire locks)
//  2. push_token -> activity_token advisory locks (HandlePutPush only)
//  3. per-environment channel lock (db.AdvisoryClassCountdownChannel, ascending env, xact)
//  4. countdown publish locks (db.AdvisoryClassCountdownPublish, ascending key;
//     session-level in publisher outside-call cycles, xact-level in deletion,
//     expiry, channel reservation/conversion, and fenced target triage)
//  5. countdown row locks (ascending key, FOR UPDATE), then countdown_channels
//     rows (ascending id) / countdown_targets rows (ascending device_id)
//  6. devices rows (FOR SHARE in start fence/triage; UPDATE in token/sign-out paths)
//
// Every eligibility-changing path (HandlePutPush, HandleDeletePush, 410 token
// clears, endDevices/sign-out, HandleCommit removals, HandleBlock, setMute,
// BanCountdowns) takes affected countdowns row locks in ascending key order
// before modifying eligibility or devices rows. No path ever acquires the
// channel lock while already holding a session publish lock: channel
// creation/conversion (channelFor, storeChannel) runs in short transactions
// before the start loop, each taking channel -> publish (xact) -> row and
// committing before any APNs call, while publisher outside call cycles
// (sendCountdownStartOne, sendCountdownChannelOne, sendCountdownPurgeBroadcast,
// and deleteChannel) take only the session publish lock and run separate short
// fence and record transactions on that connection so no row lock is held
// across APNs calls. Account deletion (row 9) and expiry/sweep (row 10) take
// channel -> publish (xact) -> rows, so they wait for at most the one outside
// call in flight and never invert the order against any publisher or channel
// path.

// countdownEnvs lists every push environment in ascending order, for paths
// that take the per-environment channel lock across environments before
// taking publish and row locks.
var countdownEnvs = []string{string(apns.Production), string(apns.Sandbox)}

// lockCountdownChannelEnv takes the per-environment channel advisory lock for
// the duration of tx (plan §13.5).
func lockCountdownChannelEnv(ctx context.Context, tx pgx.Tx, env string) error {
	if err := db.XactLock(ctx, tx, db.AdvisoryClassCountdownChannel, env); err != nil {
		return fmt.Errorf("countdown channel lock: %w", err)
	}
	return nil
}

// lockCountdownPublish takes the countdown's publish advisory lock for the
// duration of tx (plan §13.5: taken as a transaction lock by account deletion
// row 9, expiry row 10, channel reservation/conversion, and non-call publish
// state transitions; conflicts with withCountdownPublishLock's session lock).
func lockCountdownPublish(ctx context.Context, tx pgx.Tx, key string) error {
	if err := db.XactLock(ctx, tx, db.AdvisoryClassCountdownPublish, key); err != nil {
		return fmt.Errorf("countdown publish lock: %w", err)
	}
	return nil
}

// countdownPublishCap returns the concurrency cap on in-flight countdown
// publish calls holding a session advisory lock (and pooled connection) across
// an outside APNs call. When CountdownPublishConcurrency is unset (<= 0), it
// defaults to max(1, poolMax/4). The defensive clamp to poolMax-2 (or poolMax-1
// when poolMax == 2) is kept only for tests that build a Service directly:
// startup (app.go) refuses any configuration the clamp would change, so in
// production the clamp never fires.
func (s *Service) countdownPublishCap() int {
	var poolMax int
	if s.Pool != nil {
		poolMax = int(s.Pool.Config().MaxConns)
	}
	capN := s.CountdownPublishConcurrency
	if capN <= 0 {
		capN = max(1, poolMax/4)
	}
	if poolMax > 2 && capN > poolMax-2 {
		capN = poolMax - 2
	} else if poolMax > 1 && capN >= poolMax {
		capN = poolMax - 1
	}
	return max(1, capN)
}

func (s *Service) countdownPublishSemaphore() chan struct{} {
	s.countdownPublishSemOnce.Do(func() {
		s.countdownPublishSem = make(chan struct{}, s.countdownPublishCap())
	})
	return s.countdownPublishSem
}

func (s *Service) callTimeout() time.Duration {
	if s.countdownCallTimeoutOverride > 0 {
		return s.countdownCallTimeoutOverride
	}
	return countdownCallTimeout
}

// withCountdownPublishLock acquires a publish concurrency slot (leaving DB
// pool headroom for normal traffic), then delegates to
// db.WithSessionAdvisoryLock on db.AdvisoryClassCountdownPublish so fn can
// commit its fence transaction before making an outside APNs call and run a
// second short transaction to record the result without holding any database
// transaction or row lock during the call (plan §13.5). All database work
// inside fn must use conn (never s.Pool) so one call cycle never consumes a
// second pooled connection, and fn must never acquire
// db.AdvisoryClassCountdownChannel (which precedes the publish lock in
// §13.5's lock order). fn returns discard=true when a child call context timed
// out or was cancelled, instructing WithSessionAdvisoryLock to destroy conn
// after unlocking while preserving fn's returned error.
func (s *Service) withCountdownPublishLock(ctx context.Context, key string, fn func(conn *pgxpool.Conn) (discard bool, err error)) error {
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("countdown publish lock: %w", err)
	}
	sem := s.countdownPublishSemaphore()
	select {
	case sem <- struct{}{}:
		defer func() { <-sem }()
	case <-ctx.Done():
		return fmt.Errorf("countdown publish lock: %w", ctx.Err())
	}
	return db.WithSessionAdvisoryLock(ctx, s.Pool, db.AdvisoryClassCountdownPublish, key, fn)
}

// lockCountdownPublishKeys takes the publish advisory locks for keys in
// ascending key order for the duration of tx.
func lockCountdownPublishKeys(ctx context.Context, tx pgx.Tx, keys []string) error {
	sorted := append([]string(nil), keys...)
	slices.Sort(sorted)
	sorted = slices.Compact(sorted)
	for _, k := range sorted {
		if err := lockCountdownPublish(ctx, tx, k); err != nil {
			return err
		}
	}
	return nil
}

// lockTargetCountdownsForDevices locks every countdowns row targeting any
// device in deviceIDs in ascending key order (plan §13.5 "The start's fence").
func lockTargetCountdownsForDevices(ctx context.Context, tx pgx.Tx, deviceIDs []ids.ID) ([]string, error) {
	if len(deviceIDs) == 0 {
		return nil, nil
	}
	rows, err := tx.Query(ctx, `SELECT key FROM countdowns
		WHERE key IN (SELECT DISTINCT key FROM countdown_targets WHERE device_id = ANY($1))
		ORDER BY key FOR UPDATE`, deviceIDs)
	if err != nil {
		return nil, fmt.Errorf("lock target countdowns for devices: %w", err)
	}
	keys, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, fmt.Errorf("collect target countdowns for devices: %w", err)
	}
	return keys, nil
}

// hasUnlockedTargetCountdowns reports whether any countdown_targets row for
// deviceIDs now references a live countdown key absent from lockedKeys.
func hasUnlockedTargetCountdowns(ctx context.Context, tx pgx.Tx, deviceIDs []ids.ID, lockedKeys []string) (bool, error) {
	if len(deviceIDs) == 0 {
		return false, nil
	}
	if lockedKeys == nil {
		lockedKeys = []string{}
	}
	var extra bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM countdown_targets t
		JOIN countdowns c ON c.key = t.key
		WHERE t.device_id = ANY($1) AND NOT (t.key = ANY($2::text[]))
	)`, deviceIDs, lockedKeys).Scan(&extra)
	if err != nil {
		return false, fmt.Errorf("check unlocked target countdowns: %w", err)
	}
	return extra, nil
}

// clearGonePushTokenTx forgets a device's push token (and its dependent
// activity_token/activity_tag) when push_token still matches token, locking
// affected countdowns rows in ascending key order before modifying the devices
// row and returning errRestart if a new target countdown appeared meanwhile
// (§13.5 "The start's fence").
func clearGonePushTokenTx(ctx context.Context, tx pgx.Tx, device ids.ID, token string) error {
	devs := []ids.ID{device}
	lockedKeys, err := lockTargetCountdownsForDevices(ctx, tx, devs)
	if err != nil {
		return err
	}
	// The activity token and tag follow the push token's environment, so they go too.
	if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = NULL, push_environment = NULL, push_secret = NULL, push_filtering = false,
		activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
		WHERE device_id = $1 AND push_token = $2`, device, token); err != nil {
		return fmt.Errorf("clear gone push token: %w", err)
	}
	extra, err := hasUnlockedTargetCountdowns(ctx, tx, devs, lockedKeys)
	if err != nil {
		return err
	}
	if extra {
		return errRestart
	}
	return nil
}

// ClearGonePushToken forgets a push token APNs called gone (410) along with
// its activity token and tag, only if push_token still equals token, inside a
// transaction that takes affected countdowns row locks in ascending key order
// first (§13.5 "The start's fence"). Used by out-of-package push senders such
// as moderation notices so every token-removal path shares one lock protocol.
func ClearGonePushToken(ctx context.Context, pool db.Beginner, device ids.ID, token string) error {
	return db.Tx(ctx, pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		return clearGonePushTokenTx(ctx, tx, device, token)
	})
}

// lockTargetCountdownsForConversationAccounts locks every countdowns row in
// conv targeting any device of accounts in ascending key order (§13.5 "The
// start's fence").
func lockTargetCountdownsForConversationAccounts(ctx context.Context, tx pgx.Tx, conv ids.ID, accounts []ids.ID) error {
	if len(accounts) == 0 {
		return nil
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM countdowns
		WHERE conversation_id = $1
		  AND key IN (
			SELECT DISTINCT t.key FROM countdown_targets t
			JOIN devices d ON d.device_id = t.device_id
			WHERE d.account_id = ANY($2)
		  )
		ORDER BY key FOR UPDATE`, conv, accounts); err != nil {
		return fmt.Errorf("lock target countdowns for conversation accounts: %w", err)
	}
	return nil
}

// lockTargetCountdownsBetweenAccounts locks every countdowns row sent by one
// of (a, b) targeting any device of the other in ascending key order (§13.5
// "The start's fence").
func lockTargetCountdownsBetweenAccounts(ctx context.Context, tx pgx.Tx, a, b ids.ID) error {
	if _, err := tx.Exec(ctx, `SELECT 1 FROM countdowns c
		WHERE (c.sender = $1 AND EXISTS (
				SELECT 1 FROM countdown_targets t JOIN devices d ON d.device_id = t.device_id
				WHERE t.key = c.key AND d.account_id = $2
			))
		   OR (c.sender = $2 AND EXISTS (
				SELECT 1 FROM countdown_targets t JOIN devices d ON d.device_id = t.device_id
				WHERE t.key = c.key AND d.account_id = $1
			))
		ORDER BY c.key FOR UPDATE`, a, b); err != nil {
		return fmt.Errorf("lock target countdowns between accounts: %w", err)
	}
	return nil
}

// checkJobFenceTx reports whether j's claim is still the active, non-expired
// owner of its countdown_jobs row (plan §13.5).
func checkJobFenceTx(ctx context.Context, tx pgx.Tx, j countdownJob, now time.Time) (bool, error) {
	var ok bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM countdown_jobs
		WHERE id = $1 AND claim = $2 AND done_at IS NULL
		  AND claimed_at IS NOT NULL AND claimed_at >= $3
	)`, j.ID, j.Claim, now.Add(-countdownLease)).Scan(&ok)
	if err != nil {
		return false, fmt.Errorf("countdown job fence: %w", err)
	}
	return ok, nil
}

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
	PublishedEnd bool
	// Inherits is the replaced countdown whose channel this one took (a
	// sender's replace moved the recipients' cards in place); nil otherwise.
	Inherits *string
}

// shownKey is what a channel push carries as "k": this countdown's key when
// it inherited a channel (cards started for the old key show it), else "".
func (r *countdownRow) shownKey() string {
	if r.Inherits == nil {
		return ""
	}
	return r.Key
}

func lockCountdown(ctx context.Context, tx pgx.Tx, key string) (*countdownRow, error) {
	r := countdownRow{Key: key}
	err := tx.QueryRow(ctx, `SELECT conversation_id, sender, seq, at, extensions, ends_at, state, expires_at,
		published_e, published_z, published_w, published_end, inherits
		FROM countdowns WHERE key = $1 FOR UPDATE`, key).
		Scan(&r.Conversation, &r.Sender, &r.Seq, &r.At, &r.Extensions, &r.EndsAt, &r.State, &r.ExpiresAt,
			&r.PublishedE, &r.PublishedZ, &r.PublishedW, &r.PublishedEnd, &r.Inherits)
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

// publishEndStampInTx stores or reuses the countdown's final end tuple
// (e, z, w) while row is locked FOR UPDATE (§13.5 "The publisher"): once an
// end is stored (published_end = true), it is final and reused unchanged on
// every retry; storing the end takes a strictly higher monotonic stamp w =
// max(now, published_w + 1) and invalidates all pending zero/update jobs so no
// non-end publish can follow.
func publishEndStampInTx(ctx context.Context, tx pgx.Tx, row *countdownRow, end time.Time, zero bool, now time.Time) (countdownStamp, error) {
	have := row.PublishedE != nil && row.PublishedZ != nil && row.PublishedW != nil
	if row.PublishedEnd && have {
		return countdownStamp{
			End:  time.Unix(*row.PublishedE, 0).UTC(),
			Zero: *row.PublishedZ != 0,
			W:    *row.PublishedW,
		}, nil
	}
	e := end.Unix()
	var z int16
	if zero {
		z = 1
	}
	w := now.Unix()
	if row.PublishedW != nil && *row.PublishedW >= w {
		w = *row.PublishedW + 1
	}
	if _, err := tx.Exec(ctx, `UPDATE countdowns SET published_e = $2, published_z = $3, published_w = $4, published_end = true WHERE key = $1`,
		row.Key, e, z, w); err != nil {
		return countdownStamp{}, fmt.Errorf("countdown store end stamp: %w", err)
	}
	if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped'
		WHERE key = $1 AND kind IN ('zero', 'update', 'redraw') AND done_at IS NULL`, row.Key, now); err != nil {
		return countdownStamp{}, fmt.Errorf("countdown drop pending non-end jobs: %w", err)
	}
	row.PublishedE = &e
	row.PublishedZ = &z
	row.PublishedW = &w
	row.PublishedEnd = true
	return countdownStamp{End: time.Unix(e, 0).UTC(), Zero: zero, W: w}, nil
}

// publishCountdownStamp runs publishStampInTx in a transaction that takes
// key's publish lock and locks its countdowns row. When key is nil or the row
// is already gone (as in a channel purge after account deletion), it falls
// back to now.Unix() and returns found = false.
func (s *Service) publishCountdownStamp(ctx context.Context, key *string, end time.Time, zero bool, now time.Time, reuseCurrent bool) (countdownStamp, bool, error) {
	if key == nil {
		return countdownStamp{End: end, Zero: zero, W: now.Unix()}, false, nil
	}
	var st countdownStamp
	var found bool
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		st, found = countdownStamp{}, false
		if err := lockCountdownPublish(ctx, tx, *key); err != nil {
			return err
		}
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

// detachChannelFinalSetSQL returns the SQL SET clause that detaches
// countdown_channels cc from countdowns c and persists the complete final end
// content tuple (final_e, final_z, final_w) across all environments before c
// is deleted (§13.5 rows 9-10): if c already stored an end (published_end),
// reuse its stored (published_e, published_z, published_w) unchanged; else
// store (ends_at, zeroReached, max(nowSec, published_w + 1)).
func detachChannelFinalSetSQL(nowParam, nowSecParam string) string {
	return `key = NULL,
		publish_key = coalesce(cc.publish_key, cc.key),
		final_e = coalesce(cc.final_e, CASE
			WHEN c.published_end AND c.published_e IS NOT NULL AND c.published_z IS NOT NULL AND c.published_w IS NOT NULL
			THEN c.published_e
			ELSE floor(extract(epoch from c.ends_at))::bigint
		END),
		final_z = coalesce(cc.final_z, CASE
			WHEN c.published_end AND c.published_e IS NOT NULL AND c.published_z IS NOT NULL AND c.published_w IS NOT NULL
			THEN c.published_z
			WHEN c.state = 'ended' OR (c.state = 'running' AND ` + nowParam + `::timestamptz >= c.ends_at)
			THEN 1::smallint
			ELSE 0::smallint
		END),
		final_w = coalesce(cc.final_w, CASE
			WHEN c.published_end AND c.published_e IS NOT NULL AND c.published_z IS NOT NULL AND c.published_w IS NOT NULL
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
// for the bundle (a running-cap or breaker skip still records a
// card-less countdown row so phones and server agree on which countdowns are
// running); errors are only database errors.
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
	// Phones see the accept time in whole milliseconds (queue rows carry
	// at.UnixMilli()), and their fold decides which countdowns are real at
	// that precision. So both checks below compare at milliseconds too, or a
	// start within the same millisecond as an end would be judged one way here
	// and the other way on every phone. "Its millisecond is after nowMs" is
	// written as ">= nowMs + 1 ms" so the columns stay plain for their indexes.
	nowMs := now.Truncate(time.Millisecond)
	// One running countdown per conversation (owner, 2026-12-14), and a
	// sender replaces their own (owner, 2026-12-15: "you should be able to
	// replace your own countdowns but not others in a group chat"): while
	// another sender's countdown in this chat is still running (ends_at > now,
	// in milliseconds as the phones see it), a newer start is skipped; while
	// the sender's own runs, the new one replaces it, so the Lock Screen
	// follows the bubbles (§13.1, L1). No hourly cap per chat (owner,
	// 2026-12-15). Two starts in one chat cannot both pass: the bundle already
	// holds the conversation's lock (bundles.go), which serializes them. FOR
	// UPDATE then keeps a running row from changing under this check (lock
	// order step 5).
	//
	// The same query takes the sender's own countdowns in this chat whose
	// card is still up though they no longer run: past zero (the card shows
	// Now until the end job, 15 minutes on). A cancelled one is not taken: its
	// end push is already due, and its phones may have ended the card. The new countdown takes that card too (TestFlight b84: a
	// replace 76 s after zero left two cards), in place where every holder can
	// follow, else that card ends at once when every holder gets the new one's
	// card (lingering, below). Their state and the chat stay as they are. Not
	// one past settle (its phones dismissed the card), nor one a later start
	// of the sender came after (some phones may have ended its card for that
	// one's): the new countdown's start ends those (endLingeringAfterStart).
	rows, err := tx.Query(ctx, `SELECT key, sender, ends_at >= $2 AND state = 'running' FROM countdowns c
		WHERE conversation_id = $1 AND ((state = 'running' AND ends_at >= $2)
		  OR (sender = $3 AND state IN ('running', 'ended') AND NOT published_end AND ends_at > $4
		    AND EXISTS (SELECT 1 FROM countdown_jobs j WHERE j.key = c.key AND j.kind = 'end' AND j.done_at IS NULL)
		    AND NOT EXISTS (SELECT 1 FROM countdowns l WHERE l.conversation_id = c.conversation_id AND l.sender = c.sender AND l.seq > c.seq)))
		ORDER BY key FOR UPDATE`, c.ID, nowMs.Add(time.Millisecond), sender, now.Add(-countdowns.Settle))
	if err != nil {
		return nil, "", err
	}
	type runningRow struct {
		Key     string
		Sender  ids.ID
		Running bool
	}
	runningInChat, err := pgx.CollectRows(rows, pgx.RowToStructByPos[runningRow])
	if err != nil {
		return nil, "", err
	}
	for _, r := range runningInChat {
		if r.Running && r.Sender != sender {
			return skip()
		}
	}
	var replaced, lingering []string
	for _, r := range runningInChat {
		if !r.Running {
			lingering = append(lingering, r.Key)
			continue
		}
		if err := endCountdown(ctx, tx, r.Key, "replaced", now); err != nil {
			return nil, "", err
		}
		replaced = append(replaced, r.Key)
	}
	if len(lingering) > 0 {
		// The nearest card first: the latest of them (a fallback ended the
		// earlier ones' channels, or they end now).
		if err := sortByStart(ctx, tx, lingering); err != nil {
			return nil, "", err
		}
	}
	logStart := func(started bool) error {
		_, err := tx.Exec(ctx, `INSERT INTO countdown_starts (sender, conversation_id, at, started) VALUES ($1, $2, $3, $4)`,
			sender, c.ID, now, started)
		return err
	}
	end := now.Add(time.Duration(st.Duration) * time.Second)
	expires := now.Add(countdowns.Life)
	insertRow := func() error {
		_, err := tx.Exec(ctx, `INSERT INTO countdowns (key, conversation_id, sender, seq, at, duration_s, ends_at, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, st.Key, c.ID, sender, seq, now, st.Duration, end, expires)
		return err
	}
	// The per-sender running cap and channel breaker only decide whether the
	// server starts cards, never whether the countdown is real: phones accept
	// any countdown that passes the per-chat hourly cap and one-running-per-chat
	// rule. The running cap counts only rows that started cards (at least one
	// countdown_targets row) so card-less rows do not use up the 2-card
	// allowance. No daily cap (owner, 2026-12-15).
	var running int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM countdowns c WHERE c.sender = $1 AND c.state = 'running' AND c.ends_at > $2
			AND EXISTS (SELECT 1 FROM countdown_targets t WHERE t.key = c.key)`,
		sender, now).Scan(&running); err != nil {
		return nil, "", err
	}
	if running >= countdowns.RunningPerSender {
		if err := logStart(false); err != nil {
			return nil, "", err
		}
		if err := insertRow(); err != nil {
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
	// A sender's replace moves the replaced countdown's cards in place (owner,
	// 2026-12-15): its channel goes to the new countdown, and the devices that
	// hold its card get an update on it, never an end and a new start. Those
	// devices are not started again (nor counted by the per-device cap).
	var handedFrom string
	var handed []ids.ID
	// Only the nearest card is tried: the running one replaced, else the
	// latest lingering one. A phone keeps that card for the move and ends the
	// others once a newer card is there, so moving any other one could leave
	// it with none.
	if nearest := append(append([]string(nil), replaced...), lingering...); len(nearest) > 0 {
		movable := true
		if len(replaced) == 0 {
			// A card past zero moves only well before its phones dismiss it at
			// settle, judged by the clock now (this bundle may have waited on
			// the conversation's lock), with room for the move's update and its
			// own retries.
			if err := tx.QueryRow(ctx, `SELECT ends_at > $2 FROM countdowns WHERE key = $1`,
				nearest[0], s.now().Add(-countdowns.Settle+8*time.Minute)).Scan(&movable); err != nil {
				return nil, "", err
			}
		}
		if movable {
			// The moved activity must outlive the new countdown's longest end and
			// its settle (a Live Activity lives 8 hours from its start).
			until := end.Add(countdowns.Settle + time.Duration(countdowns.MaxExtensions*countdowns.ExtendStep)*time.Second)
			devs, err := handOffCountdownChannel(ctx, tx, nearest[0], candidates, until)
			if err != nil {
				return nil, "", err
			}
			if len(devs) > 0 {
				handedFrom, handed = nearest[0], devs
			}
		}
	}
	if len(handed) > 0 {
		isHanded := make(map[ids.ID]bool, len(handed))
		for _, d := range handed {
			isHanded[d] = true
		}
		kept := targets[:0]
		for _, t := range targets {
			if !isHanded[t] {
				kept = append(kept, t)
			}
		}
		targets = kept
	}
	if len(targets) > 0 {
		// The breaker: no new channels above 8,000 live ones (the countdown
		// row is still recorded card-less so +5/Cancel/one-per-chat agree).
		var live int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&live); err != nil {
			return nil, "", err
		}
		if live >= countdowns.ChannelBreaker {
			if err := logStart(false); err != nil {
				return nil, "", err
			}
			if err := insertRow(); err != nil {
				return nil, "", err
			}
			return skip()
		}
	}
	// A lingering card not handed on ends once every device that may hold it
	// shows the new countdown: at once when they all got the moved card, else
	// after the new countdown's push-to-start went to them
	// (endLingeringAfterStart). A device the new one cannot reach (its hourly
	// start cap, no token) keeps it to its own end, so no phone is left with
	// none.
	for _, k := range lingering {
		if k == handedFrom {
			continue
		}
		if err := endLingeringCountdown(ctx, tx, k, handedFrom, now); err != nil {
			return nil, "", err
		}
	}
	if err := logStart(true); err != nil {
		return nil, "", err
	}
	if err := insertRow(); err != nil {
		return nil, "", err
	}
	if err := countUsage(ctx, tx, now, "starts", 1); err != nil {
		return nil, "", err
	}
	if len(handed) > 0 {
		// The new countdown takes the old one's channel, its targets and its
		// stamp floor (a push on the channel must carry a higher stamp than any
		// before it, or the card keeps the old content). The old one's end job
		// goes: its end push would end the moved cards. Channel rows after the
		// countdown rows (lock order step 5).
		if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'handed'
			WHERE key = $1 AND kind = 'end' AND done_at IS NULL`, handedFrom, now); err != nil {
			return nil, "", err
		}
		// A countdown past zero handed on: none of its other jobs may reach
		// the channel either (a replaced one's went with endCountdown).
		if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped'
			WHERE key = $1 AND kind IN ('zero', 'update', 'redraw') AND done_at IS NULL`, handedFrom, now); err != nil {
			return nil, "", err
		}
		// The stamp floor goes up by one at each hand-off, so a chain of
		// replaces (A by B by C) keeps every push above the last one the
		// moved cards took.
		if _, err := tx.Exec(ctx, `UPDATE countdowns SET inherits = $2,
				published_w = (SELECT published_w + 1 FROM countdowns WHERE key = $2)
			WHERE key = $1`, st.Key, handedFrom); err != nil {
			return nil, "", err
		}
		if _, err := tx.Exec(ctx, `UPDATE countdown_channels SET key = $2, publish_key = $2, expires_at = greatest(expires_at, $3)
			WHERE key = $1`, handedFrom, st.Key, expires); err != nil {
			return nil, "", err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_targets (key, device_id, created_at, sent_at, outcome)
			SELECT $2, device_id, created_at, sent_at, outcome FROM countdown_targets WHERE key = $1 AND device_id = ANY($3)`,
			handedFrom, st.Key, handed); err != nil {
			return nil, "", err
		}
	}
	if len(targets) == 0 && len(handed) == 0 {
		// No recipient device can show it: no channel, no jobs (§5.3).
		return nil, countdownAccepted, nil
	}
	if len(targets) > 0 {
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_targets (key, device_id, created_at) SELECT $1, unnest($2::uuid[]), $3`,
			st.Key, targets, now); err != nil {
			return nil, "", err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_device_starts (device_id, at) SELECT unnest($1::uuid[]), $2`, targets, now); err != nil {
			return nil, "", err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'start', $2, $3)`,
			st.Key, now, end); err != nil {
			return nil, "", err
		}
	}
	// One redraw after the cards first show this countdown, started or moved here in place: a
	// card that drew it before its phone wrote the words draws them then (countdown-card-closed).
	if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'redraw', $2, $3)`,
		st.Key, now.Add(countdowns.RedrawAfterStart), end); err != nil {
		return nil, "", err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES
		($1, 'zero', $2, $3), ($1, 'end', $4, $3)`,
		st.Key, end, expires, end.Add(countdowns.Settle)); err != nil {
		return nil, "", err
	}
	if len(handed) > 0 {
		// The moved cards change to the new countdown now (an update of a
		// countdown that inherited a channel does not wait for its start job).
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at) VALUES ($1, 'update', $2, $3)`,
			st.Key, now, expires); err != nil {
			return nil, "", err
		}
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

// handOffCountdownChannel decides whether the replaced countdown from's
// channel can go to its replacement (owner, 2026-12-15): only when every
// phone that may hold from's card can follow it, since a channel push reaches
// every card on it. from's start job finished, every channel of from exists
// at APNs and has not ended, every device its start may have reached (sent,
// or no answer: APNs may have delivered it) registered activity_in_place
// (b77 on) and is among candidates (the new countdown's fan-out: still
// accepted, not muted, not blocked), and no publisher of from is in flight
// (its publish lock is free now and held to the end of this transaction;
// taken without waiting, since this transaction already holds countdown rows
// that publishers lock after it). It returns the devices that may hold from's
// card, or nil (from ends as before and the new countdown starts its own
// cards). It changes nothing else: applyCountdown moves the channel. Runs in
// applyCountdown's transaction after endCountdown(from), holding from's row
// lock.
func handOffCountdownChannel(ctx context.Context, tx pgx.Tx, from string, candidates []ids.ID, until time.Time) ([]ids.ID, error) {
	var ok bool
	if err := tx.QueryRow(ctx, `SELECT
			NOT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1 AND kind = 'start' AND done_at IS NULL)
			AND NOT EXISTS (SELECT 1 FROM countdowns WHERE key = $1 AND published_end)
			AND EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1)
			AND NOT EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1 AND (channel_id IS NULL OR ended_at IS NOT NULL))
			AND NOT EXISTS (SELECT 1 FROM countdown_targets WHERE key = $1 AND outcome = 'sending')
			AND NOT EXISTS (SELECT 1 FROM countdown_targets t LEFT JOIN devices d ON d.device_id = t.device_id
				WHERE t.key = $1 AND (t.sent_at IS NOT NULL OR t.outcome = 'no_answer')
				  AND (NOT coalesce(d.activity_in_place, false) OR NOT coalesce(t.device_id = ANY($2), false)))
			AND NOT EXISTS (SELECT 1 FROM countdown_targets WHERE key = $1 AND (sent_at IS NOT NULL OR outcome IN ('no_answer', 'sending'))
				AND coalesce(sent_at, created_at) + $3::interval <= $4)`,
		from, candidates, fmt.Sprintf("%d seconds", int64(countdowns.Life/time.Second)), until).Scan(&ok); err != nil {
		return nil, fmt.Errorf("countdown hand-off check: %w", err)
	}
	if !ok {
		return nil, nil
	}
	var free bool
	if err := tx.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock($1, hashtext($2::text))`,
		db.AdvisoryClassCountdownPublish, from).Scan(&free); err != nil {
		return nil, fmt.Errorf("countdown hand-off publish lock: %w", err)
	}
	if !free {
		return nil, nil
	}
	rows, err := tx.Query(ctx, `SELECT device_id FROM countdown_targets
		WHERE key = $1 AND (sent_at IS NOT NULL OR outcome = 'no_answer') ORDER BY device_id`, from)
	if err != nil {
		return nil, fmt.Errorf("countdown hand-off targets: %w", err)
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// sortByStart orders keys latest first (conversation seq; ties by key).
func sortByStart(ctx context.Context, tx pgx.Tx, keys []string) error {
	rows, err := tx.Query(ctx, `SELECT key FROM countdowns WHERE key = ANY($1) ORDER BY seq DESC, key`, keys)
	if err != nil {
		return err
	}
	sorted, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	copy(keys, sorted)
	return nil
}

// endLingeringCountdown sends the end push of a countdown past zero whose sender started a new one in the chat and whose card did not
// move to it (TestFlight b84), at once instead of at its own end time, when
// every device its card may be on (sent, or no answer) took a push of by, the
// countdown whose card moved to the new one (sent: APNs accepted it; no
// answer is not proof of a card; a target with no answer or still sending
// counts as a holder of the old card). Its state stays: the chat still shows
// it ended.
func endLingeringCountdown(ctx context.Context, tx pgx.Tx, key, by string, now time.Time) error {
	if by == "" {
		return nil
	}
	tag, err := tx.Exec(ctx, `UPDATE countdown_jobs SET due_at = $3
		WHERE key = $1 AND kind = 'end' AND done_at IS NULL AND due_at > $3
		  AND NOT EXISTS (SELECT 1 FROM countdown_targets t WHERE t.key = $1
		    AND (t.sent_at IS NOT NULL OR t.outcome IN ('no_answer', 'sending'))
		    AND NOT EXISTS (SELECT 1 FROM countdown_targets u WHERE u.key = $2 AND u.device_id = t.device_id
		      AND u.sent_at IS NOT NULL))`, key, by, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// endLingeringAfterStart runs after the push-to-start job of key: the
// sender's own earlier countdowns in the chat that no longer run but whose end
// push has not gone (past zero; TestFlight b84) and whose every
// holder now has key's card (APNs accepted its push-to-start or the push of
// the countdown whose card moved to it; no answer is no proof) end at once,
// while key still runs. Their state stays. It reads only what is stored, so
// a retried or resumed start job finishes it too.
func endLingeringAfterStart(ctx context.Context, q db.Querier, key string, now time.Time) error {
	tag, err := q.Exec(ctx, `UPDATE countdown_jobs j SET due_at = $2
		FROM countdowns b, countdowns a
		WHERE b.key = $1 AND b.state = 'running' AND b.ends_at > $2
		  AND a.conversation_id = b.conversation_id AND a.sender = b.sender AND a.key <> b.key AND a.seq < b.seq
		  AND NOT a.published_end AND (a.state = 'ended'
		    OR (a.state = 'running' AND a.ends_at < date_trunc('milliseconds', b.at) + interval '1 millisecond'))
		  AND j.key = a.key AND j.kind = 'end' AND j.done_at IS NULL AND j.due_at > $2
		  AND EXISTS (SELECT 1 FROM countdown_targets t WHERE t.key = a.key AND (t.sent_at IS NOT NULL OR t.outcome IN ('no_answer', 'sending')))
		  AND NOT EXISTS (SELECT 1 FROM countdown_targets t WHERE t.key = a.key AND (t.sent_at IS NOT NULL OR t.outcome IN ('no_answer', 'sending'))
		    AND NOT EXISTS (SELECT 1 FROM countdown_targets u WHERE u.key = b.key AND u.device_id = t.device_id
		      AND u.sent_at IS NOT NULL))`, key, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = q.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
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
	running := row.State == "running" && !row.PublishedEnd && now.Before(row.EndsAt)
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
	// row when it runs). Only when the countdown has targets (channels). Never
	// folded into a moved card's first update, which does not wait for the
	// start job: a +5 must also reach a channel that start makes.
	tag, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (key, kind, due_at, expires_at)
		SELECT $1, 'update', $2, $3 WHERE EXISTS (SELECT 1 FROM countdown_targets WHERE key = $1)
		  AND NOT EXISTS (SELECT 1 FROM countdown_jobs w WHERE w.key = $1 AND w.kind = 'update' AND w.done_at IS NULL AND w.claimed_at IS NULL
		    AND NOT (EXISTS (SELECT 1 FROM countdowns WHERE key = $1 AND inherits IS NOT NULL)
		      AND w.id = (SELECT min(id) FROM countdown_jobs WHERE key = $1 AND kind = 'update')))`,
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
// replaced by its sender's newer one, unsent): its zero job is dropped and
// its end push goes at once.
func endCountdown(ctx context.Context, tx pgx.Tx, key, state string, now time.Time) error {
	if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = $2 WHERE key = $1`, key, state); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = 'dropped'
		WHERE key = $1 AND kind IN ('zero', 'update', 'redraw') AND done_at IS NULL`, key, now); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `UPDATE countdown_jobs SET due_at = $2 WHERE key = $1 AND kind = 'end' AND done_at IS NULL`, key, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// deleteAccountCountdowns runs in Delete Account (§5.3 retention, §13.5 row 9,
// P10): the account's countdowns are deleted at once; each of their channels
// loses its key, persists its complete final end tuple (final_e, final_z,
// final_w) computed before the countdown row goes, and gets a purge job, which
// ends it and deletes it at APNs.
func deleteAccountCountdowns(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	return deleteAccountCountdownsWithTargets(ctx, tx, account, nil, now)
}

// deleteAccountCountdownsWithTargets performs deleteAccountCountdowns and also
// locks any countdowns rows targeting targetDevices in the same ascending key
// order (after channel and publish locks), so DeleteAccountData can lock all
// affected countdown rows before endDevices updates the account's devices rows
// without inverting the global lock order.
func deleteAccountCountdownsWithTargets(ctx context.Context, tx pgx.Tx, account ids.ID, targetDevices []ids.ID, now time.Time) error {
	rows, err := tx.Query(ctx, `SELECT key FROM countdowns WHERE sender = $1 ORDER BY key`, account)
	if err != nil {
		return fmt.Errorf("delete account countdowns read keys: %w", err)
	}
	senderKeys, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return fmt.Errorf("delete account countdowns collect keys: %w", err)
	}
	var targetKeys []string
	if len(targetDevices) > 0 {
		trows, err := tx.Query(ctx, `SELECT DISTINCT key FROM countdown_targets WHERE device_id = ANY($1) ORDER BY key`, targetDevices)
		if err != nil {
			return fmt.Errorf("delete account countdowns read target keys: %w", err)
		}
		targetKeys, err = pgx.CollectRows(trows, pgx.RowTo[string])
		if err != nil {
			return fmt.Errorf("delete account countdowns collect target keys: %w", err)
		}
	}
	var purgeCount int64
	if len(senderKeys) > 0 {
		for _, env := range countdownEnvs {
			if err := lockCountdownChannelEnv(ctx, tx, env); err != nil {
				return err
			}
		}
		if err := lockCountdownPublishKeys(ctx, tx, senderKeys); err != nil {
			return err
		}
	}
	allKeys := make([]string, 0, len(senderKeys)+len(targetKeys))
	allKeys = append(allKeys, senderKeys...)
	allKeys = append(allKeys, targetKeys...)
	slices.Sort(allKeys)
	allKeys = slices.Compact(allKeys)
	if len(allKeys) > 0 {
		lockedRows, err := tx.Query(ctx, `SELECT key, sender = $1 FROM countdowns WHERE key = ANY($2) ORDER BY key FOR UPDATE`, account, allKeys)
		if err != nil {
			return fmt.Errorf("delete account countdowns lock rows: %w", err)
		}
		type lockedKey struct {
			Key      string
			IsSender bool
		}
		lockedAll, err := pgx.CollectRows(lockedRows, pgx.RowToStructByPos[lockedKey])
		if err != nil {
			return fmt.Errorf("delete account countdowns collect locked: %w", err)
		}
		var locked []string
		for _, lk := range lockedAll {
			if lk.IsSender {
				locked = append(locked, lk.Key)
			}
		}
		if len(locked) > 0 {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE key = ANY($1) ORDER BY id FOR UPDATE`, locked); err != nil {
				return fmt.Errorf("delete account countdowns lock channels: %w", err)
			}
			tag, err := tx.Exec(ctx, `WITH ch AS (
					UPDATE countdown_channels cc
					SET `+detachChannelFinalSetSQL("$2", "$3")+`
					FROM countdowns c
					WHERE cc.key = c.key AND c.key = ANY($1)
					RETURNING cc.id, cc.channel_id, cc.expires_at)
				INSERT INTO countdown_jobs (channel, kind, due_at, expires_at)
				SELECT id, 'purge', $2, greatest(expires_at, $2::timestamptz + interval '1 hour') FROM ch WHERE channel_id IS NOT NULL`,
				locked, now, now.Unix())
			if err != nil {
				return fmt.Errorf("delete account countdowns detach channels: %w", err)
			}
			purgeCount = tag.RowsAffected()
			if _, err := tx.Exec(ctx, `DELETE FROM countdowns WHERE key = ANY($1)`, locked); err != nil {
				return fmt.Errorf("delete account countdowns delete rows: %w", err)
			}
		}
	}
	if _, err := tx.Exec(ctx, `DELETE FROM countdown_starts WHERE sender = $1`, account); err != nil {
		return fmt.Errorf("delete account countdowns delete starts: %w", err)
	}
	if purgeCount > 0 {
		if _, err := tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush); err != nil {
			return fmt.Errorf("delete account countdowns notify: %w", err)
		}
	}
	return nil
}

// BanCountdowns runs in the ban's transaction (moderation 7.1, plan P10,
// §13.5 "The start's fence"): the banned account's running countdowns are
// cancelled so live cards end at once, and any countdowns targeting the banned
// account's devices are locked in the same ascending key order so concurrent
// start fences see the ban.
func (s *Service) BanCountdowns(ctx context.Context, tx pgx.Tx, account ids.ID, already bool) error {
	// Ended ones too: their "Now" cards stay until settle, so their end moves
	// to now as well (they stay "ended").
	rows, err := tx.Query(ctx, `SELECT key, sender = $1, state FROM countdowns
		WHERE (sender = $1 AND state IN ('running', 'ended'))
		   OR key IN (
			SELECT DISTINCT t.key FROM countdown_targets t
			JOIN devices d ON d.device_id = t.device_id
			WHERE d.account_id = $1
		   )
		ORDER BY key FOR UPDATE`, account)
	if err != nil {
		return fmt.Errorf("ban countdowns lock rows: %w", err)
	}
	type row struct {
		Key      string
		IsSender bool
		State    string
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[row])
	if err != nil {
		return fmt.Errorf("ban countdowns collect rows: %w", err)
	}
	for _, r := range list {
		if !r.IsSender || (r.State != "running" && r.State != "ended") {
			continue
		}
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
		return s.finishStartTx(ctx, j, now, func(q db.Querier) error {
			_, err := q.Exec(ctx, `UPDATE countdown_jobs SET claimed_at = NULL, due_at = $2, outcome = $3 WHERE id = $1 AND claim = $4 AND done_at IS NULL`,
				j.ID, due, "retry:"+outcome, j.Claim)
			return err
		})
	}
	if retry {
		outcome = "failed:" + outcome
	}
	return s.finishStartTx(ctx, j, now, func(q db.Querier) error {
		_, err := q.Exec(ctx, `UPDATE countdown_jobs SET done_at = $2, outcome = $3 WHERE id = $1 AND claim = $4 AND done_at IS NULL`,
			j.ID, now, outcome, j.Claim)
		return err
	})
}

// finishStartTx writes a job's outcome; for a start job, in one transaction
// with endLingeringAfterStart, since what the start stored may prove the new
// card on every holder of the sender's card past zero (TestFlight b84), and a
// finished job is never claimed again.
func (s *Service) finishStartTx(ctx context.Context, j countdownJob, now time.Time, write func(db.Querier) error) error {
	if j.Kind != "start" || j.Key == nil {
		return write(s.Pool)
	}
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if err := write(tx); err != nil {
			return err
		}
		return endLingeringAfterStart(ctx, tx, *j.Key, now)
	})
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
	device  ids.ID
	account ids.ID
	token   string
	tag     string
	env     string
}

type channelResult struct {
	id        string
	wait      bool
	retry     bool
	gone      bool
	expired   bool
	over      bool
	fenceLost bool
	reason    string
}

// channelFor returns the countdown's channel in env, creating it if this
// worker is the first to ask. Every database step that reads, reserves,
// converts or releases a channel reservation runs in its own short
// transaction (never holding any lock or transaction across APNs calls) in
// §13.5's lock order: per-environment channel lock -> publish lock (xact) ->
// countdown row (re-read after all three). It does NOT hold a session publish
// lock across CreateChannel because the reservation and conversion
// transactions require the per-environment channel lock, which precedes the
// publish lock in §13.5's order (taking the channel lock after a session
// publish lock would invert the order against account deletion and sweep);
// instead the intent row (channel_id IS NULL) serializes channel creation and
// storeChannel reconciles any concurrent deletion or expiry under channel ->
// publish -> row.
func (s *Service) channelFor(ctx context.Context, bc apns.Broadcaster, j countdownJob, key, env string) (channelResult, error) {
	var res channelResult
	var rowID int64
	var needCreate bool
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		res, rowID, needCreate = channelResult{}, 0, false
		if err := lockCountdownChannelEnv(ctx, tx, env); err != nil {
			return err
		}
		if err := lockCountdownPublish(ctx, tx, key); err != nil {
			return err
		}
		cdRow, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return fmt.Errorf("countdown channel reserve lock row: %w", err)
		}
		if cdRow == nil {
			res.gone = true
			return nil
		}
		callNow := s.now()
		fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
		if err != nil {
			return err
		}
		if !fenced {
			res.fenceLost = true
			return nil
		}
		if !callNow.Before(j.ExpiresAt) || !callNow.Before(cdRow.ExpiresAt) {
			res.expired = true
			return nil
		}
		if cdRow.State != "running" || cdRow.PublishedEnd || cdRow.EndsAt.Sub(callNow) < countdowns.MinLead {
			res.over = true
			return nil
		}
		var existingID int64
		var have *string
		var since time.Time
		err = tx.QueryRow(ctx, `SELECT id, channel_id, created_at FROM countdown_channels WHERE key = $1 AND environment = $2 FOR UPDATE`, key, env).
			Scan(&existingID, &have, &since)
		switch {
		case err == nil && have != nil:
			res.id = *have
			return nil
		case err == nil:
			if callNow.Sub(since) < countdownLease {
				res.wait = true
				return nil
			}
			// A stale intent: its creator died. The reconcile job deletes the
			// channel at APNs if one was made; this worker tries again.
			if _, err := tx.Exec(ctx, `DELETE FROM countdown_channels WHERE id = $1 AND channel_id IS NULL`, existingID); err != nil {
				return fmt.Errorf("countdown channel delete stale intent: %w", err)
			}
		case !errors.Is(err, pgx.ErrNoRows):
			return fmt.Errorf("countdown channel lookup: %w", err)
		}
		// The breaker, then the intent: one row per countdown and environment.
		var live int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM countdown_channels`).Scan(&live); err != nil {
			return fmt.Errorf("countdown channel count: %w", err)
		}
		if live >= countdowns.ChannelBreaker {
			res.reason = "breaker"
			return nil
		}
		if err := tx.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at)
			VALUES ($1, $1, $2, NULL, $3, $4) RETURNING id`, key, env, callNow, cdRow.ExpiresAt).Scan(&rowID); err != nil {
			return fmt.Errorf("countdown channel reserve: %w", err)
		}
		needCreate = true
		return nil
	})
	if err != nil || !needCreate {
		return res, err
	}
	callCtx, cancel := context.WithTimeout(ctx, s.callTimeout())
	created, apnsRes, cerr := bc.CreateChannel(callCtx, apns.Environment(env), s.PushTopic, countdowns.StoragePolicy)
	cancel()
	if created == "" {
		if cerr == nil {
			if err := s.countPushes(ctx, &key, "channel_calls", 1); err != nil {
				return channelResult{}, err
			}
		}
		rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer rcancel()
		if err := db.Tx(rctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if err := lockCountdownChannelEnv(rctx, tx, env); err != nil {
				return err
			}
			if err := lockCountdownPublish(rctx, tx, key); err != nil {
				return err
			}
			if _, err := lockCountdown(rctx, tx, key); err != nil {
				return fmt.Errorf("countdown channel release lock row: %w", err)
			}
			if _, err := tx.Exec(rctx, `DELETE FROM countdown_channels WHERE id = $1 AND channel_id IS NULL`, rowID); err != nil {
				return fmt.Errorf("countdown channel release intent: %w", err)
			}
			return nil
		}); err != nil {
			return channelResult{}, err
		}
		if apnsRes.AuthFailed() {
			s.pushAuthFailed.Store(true)
		}
		return channelResult{
			retry:  cerr != nil || apnsRes.Retryable() || apnsRes.AuthFailed(),
			reason: "create:" + apnsRes.Reason,
		}, nil
	}
	attached, err := s.storeChannel(ctx, rowID, key, env, created)
	if err != nil {
		// The channel exists at APNs but not here: delete it there now (the
		// reconcile job catches what this misses).
		dctx, dcancel := context.WithTimeout(context.WithoutCancel(ctx), s.callTimeout())
		_, _ = bc.DeleteChannel(dctx, apns.Environment(env), s.PushTopic, created)
		dcancel()
		return channelResult{}, err
	}
	// Counted once it is stored, so a failed count never leaks the channel.
	countKey := &key
	if !attached {
		countKey = nil
	}
	if err := s.countPushes(ctx, countKey, "channel_calls", 1); err != nil {
		return channelResult{}, err
	}
	if !attached {
		return channelResult{gone: true}, nil
	}
	return channelResult{id: created}, nil
}

// storeChannel records the channel APNs made for an intent row, converting
// the reservation into a lease in §13.5 lock order: per-environment channel
// lock first, then publish lock, then countdown row (re-read after all three).
// If the countdown went meanwhile (account deletion or expiry detached the
// row), the channel is queued for purge at once and attached is false.
func (s *Service) storeChannel(ctx context.Context, row int64, key, env, id string) (bool, error) {
	attached := false
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		attached = false
		if err := lockCountdownChannelEnv(ctx, tx, env); err != nil {
			return err
		}
		if err := lockCountdownPublish(ctx, tx, key); err != nil {
			return err
		}
		cdRow, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return fmt.Errorf("store channel lock row: %w", err)
		}
		now := s.now()
		var storedKey *string
		err = tx.QueryRow(ctx, `UPDATE countdown_channels SET channel_id = $2, publish_key = coalesce(publish_key, $3) WHERE id = $1 RETURNING key`, row, id, key).Scan(&storedKey)
		if errors.Is(err, pgx.ErrNoRows) {
			// The intent row went (the sweep): keep the channel only to purge it.
			if err := tx.QueryRow(ctx, `INSERT INTO countdown_channels (key, publish_key, environment, channel_id, created_at, expires_at, final_e, final_z, final_w)
				VALUES (NULL, $1, $2, $3, $4, $4, $5, 0, $5) RETURNING id`, key, env, id, now, now.Unix()).Scan(&row); err != nil {
				return fmt.Errorf("store channel insert detached: %w", err)
			}
			storedKey = nil
		} else if err != nil {
			return fmt.Errorf("store channel update: %w", err)
		}
		if storedKey != nil && cdRow != nil {
			attached = true
			return nil
		}
		if storedKey != nil && cdRow == nil {
			if _, err := tx.Exec(ctx, `UPDATE countdown_channels
				SET key = NULL, publish_key = coalesce(publish_key, key, $3),
				    final_e = coalesce(final_e, $2), final_z = coalesce(final_z, 0), final_w = coalesce(final_w, $2)
				WHERE id = $1`, row, now.Unix(), key); err != nil {
				return fmt.Errorf("store channel detach: %w", err)
			}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO countdown_jobs (channel, kind, due_at, expires_at) VALUES ($1, 'purge', $2, $3)`,
			row, now, now.Add(time.Hour)); err != nil {
			return fmt.Errorf("store channel queue purge: %w", err)
		}
		return nil
	})
	return attached, err
}

// runCountdownStart sends the push-to-start to each pending target (§5.3,
// §13.5 The publisher), creating the countdown's channel for each environment
// its targets use. Each start push runs one outside call at a time under the
// countdown's publish lock with a 10 s timeout, re-reading the row and its
// current published content (e, z, w) and re-checking both the job fence and
// the target's start fence before sending.
//
// Target outcomes: 'sending' (in flight), 'sent', 'retry', 'no_token',
// 'no_tag' (activity_token set without activity_tag: a card without "a"
// would be ended at once, plan §13.4 row 8a, so no push is sent),
// 'ineligible', 'token_gone', 'no_answer', 'invalid', 'rejected:<reason>'.
type startTargetsPrep struct {
	targets    []startTarget
	ineligible []ids.ID
	noToken    []ids.ID
	noTag      []ids.ID
	endsAt     time.Time
	fenceLost  bool
	stop       string
}

// prepareCountdownStartTargets triages pending start targets inside a fenced
// transaction (publish xact lock -> countdowns FOR UPDATE -> countdown_targets
// FOR UPDATE -> devices FOR SHARE -> post-lock clock -> job fence ->
// expiry/state check). Preliminary outcomes ('ineligible', 'no_token',
// 'no_tag') are returned for runCountdownStart to record via
// markCountdownTargetsOutcomeFenced, which re-checks the job fence and writes
// only to still-pending targets (sent_at IS NULL and outcome NULL or 'retry').
func (s *Service) prepareCountdownStartTargets(ctx context.Context, j countdownJob, key string) (startTargetsPrep, error) {
	var prep startTargetsPrep
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		prep = startTargetsPrep{}
		if err := lockCountdownPublish(ctx, tx, key); err != nil {
			return err
		}
		row, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return fmt.Errorf("countdown start triage lock row: %w", err)
		}
		if row == nil {
			prep.stop = "gone"
			return nil
		}
		trows, err := tx.Query(ctx, `SELECT device_id FROM countdown_targets
			WHERE key = $1 AND sent_at IS NULL AND (outcome IS NULL OR outcome = 'retry')
			ORDER BY device_id FOR UPDATE`, key)
		if err != nil {
			return fmt.Errorf("countdown start triage lock targets: %w", err)
		}
		pendingDevs, err := pgx.CollectRows(trows, pgx.RowTo[ids.ID])
		if err != nil {
			return fmt.Errorf("countdown start triage collect targets: %w", err)
		}
		type devInfo struct {
			acct     ids.ID
			inList   bool
			signedIn bool
			tok      string
			tag      string
			env      string
			memberOK bool
			muted    *int64
		}
		byDev := make(map[ids.ID]devInfo, len(pendingDevs))
		if len(pendingDevs) > 0 {
			drows, err := tx.Query(ctx, `SELECT d.device_id, d.account_id, d.in_list, d.signed_out_at IS NULL,
					coalesce(d.activity_token, ''), coalesce(d.activity_tag, ''), coalesce(d.push_environment, ''),
					d.account_id <> $3 AND coalesce((
						SELECT a.banned_at IS NULL
						  AND NOT `+blockedBetweenSQL("a.id", "$3")+`
						  AND EXISTS (
							SELECT 1 FROM conversation_members m
							WHERE m.conversation_id = $2
							  AND m.account_id = a.id
							  AND m.state = 'accepted'
						  )
						FROM accounts a WHERE a.id = d.account_id
					), false),
					(SELECT m.muted_until FROM conversation_members m
					 WHERE m.conversation_id = $2 AND m.account_id = d.account_id)
				FROM devices d
				WHERE d.device_id = ANY($1)
				ORDER BY d.device_id
				FOR SHARE`, pendingDevs, row.Conversation, row.Sender)
			if err != nil {
				return fmt.Errorf("countdown start triage read devices: %w", err)
			}
			var devID ids.ID
			var info devInfo
			if _, err := pgx.ForEachRow(drows, []any{&devID, &info.acct, &info.inList, &info.signedIn, &info.tok, &info.tag, &info.env, &info.memberOK, &info.muted}, func() error {
				byDev[devID] = info
				return nil
			}); err != nil {
				return fmt.Errorf("countdown start triage scan devices: %w", err)
			}
		}
		callNow := s.now()
		fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
		if err != nil {
			return err
		}
		if !fenced {
			prep.fenceLost = true
			return nil
		}
		prep.endsAt = row.EndsAt
		if !callNow.Before(j.ExpiresAt) || !callNow.Before(row.ExpiresAt) {
			prep.stop = "expired"
			return nil
		}
		if row.State != "running" || row.PublishedEnd || row.EndsAt.Sub(callNow) < countdowns.MinLead {
			prep.stop = "over"
			return nil
		}
		var anyEnded bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1 AND ended_at IS NOT NULL)`, key).Scan(&anyEnded); err != nil {
			return fmt.Errorf("countdown start triage check ended: %w", err)
		}
		if anyEnded {
			prep.stop = "over"
			return nil
		}
		nowMs := callNow.UnixMilli()
		for _, d := range pendingDevs {
			di, ok := byDev[d]
			eligible := ok && di.inList && di.signedIn && di.memberOK && (di.muted == nil || *di.muted <= nowMs)
			switch {
			case !eligible:
				prep.ineligible = append(prep.ineligible, d)
			case di.tok == "" || (di.env != string(apns.Sandbox) && di.env != string(apns.Production)):
				prep.noToken = append(prep.noToken, d)
			case di.tag == "":
				// A card without attributes.a would be ended by the phone at once
				// (plan §13.4 row 8a), so sending the alert would be wasted.
				prep.noTag = append(prep.noTag, d)
			default:
				prep.targets = append(prep.targets, startTarget{
					device:  d,
					account: di.acct,
					token:   di.tok,
					tag:     di.tag,
					env:     di.env,
				})
			}
		}
		return nil
	})
	return prep, err
}

// markCountdownTargetsOutcomeFenced records outcome on pending targets inside
// a fenced transaction (publish xact lock -> countdowns FOR UPDATE ->
// post-lock clock -> job fence). Writes are restricted to targets still
// pending (sent_at IS NULL and outcome NULL or 'retry') so a stale worker can
// never overwrite an accepted start.
func (s *Service) markCountdownTargetsOutcomeFenced(ctx context.Context, j countdownJob, key string, devIDs []ids.ID, outcome string) (fenceLost bool, err error) {
	if len(devIDs) == 0 {
		return false, nil
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		fenceLost = false
		if err := lockCountdownPublish(ctx, tx, key); err != nil {
			return err
		}
		row, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return fmt.Errorf("countdown target outcome lock row: %w", err)
		}
		if row == nil {
			return nil
		}
		callNow := s.now()
		fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
		if err != nil {
			return err
		}
		if !fenced {
			fenceLost = true
			return nil
		}
		if _, err := tx.Exec(ctx, `UPDATE countdown_targets SET outcome = $3
			WHERE key = $1 AND device_id = ANY($2)
			  AND sent_at IS NULL AND (outcome IS NULL OR outcome = 'retry')`,
			key, devIDs, outcome); err != nil {
			return fmt.Errorf("countdown target outcome update: %w", err)
		}
		return nil
	})
	return fenceLost, err
}

func (s *Service) runCountdownStart(ctx context.Context, j countdownJob) error {
	key := *j.Key
	prep, err := s.prepareCountdownStartTargets(ctx, j, key)
	if err != nil {
		return err
	}
	if prep.fenceLost {
		return nil
	}
	if prep.stop != "" {
		return s.finishCountdownJob(ctx, j, prep.stop, false, s.now())
	}
	if len(prep.ineligible) > 0 || len(prep.noToken) > 0 || len(prep.noTag) > 0 {
		if s.countdownStartBeforePreliminaryOutcome != nil {
			s.countdownStartBeforePreliminaryOutcome(ctx, key)
		}
		for _, batch := range []struct {
			outcome string
			devs    []ids.ID
		}{
			{"ineligible", prep.ineligible},
			{"no_token", prep.noToken},
			{"no_tag", prep.noTag},
		} {
			if len(batch.devs) == 0 {
				continue
			}
			lost, ferr := s.markCountdownTargetsOutcomeFenced(ctx, j, key, batch.devs, batch.outcome)
			if ferr != nil {
				return ferr
			}
			if lost {
				return nil
			}
		}
	}
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, s.now())
	}
	end := prep.endsAt
	// The channels first, one per environment used (in ascending env order).
	retry := false
	var errs error
	byEnv := map[string][]startTarget{}
	for _, t := range prep.targets {
		byEnv[t.env] = append(byEnv[t.env], t)
	}
	envs := make([]string, 0, len(byEnv))
	for e := range byEnv {
		envs = append(envs, e)
	}
	slices.Sort(envs)
	var send []startTarget
	for _, env := range envs {
		list := byEnv[env]
		cres, err := s.channelFor(ctx, bc, j, key, env)
		if err != nil {
			return errors.Join(errs, err)
		}
		switch {
		case cres.fenceLost:
			return errs
		case cres.gone:
			if errs != nil {
				return errs
			}
			return s.finishCountdownJob(ctx, j, "gone", false, s.now())
		case cres.expired:
			if errs != nil {
				return errs
			}
			return s.finishCountdownJob(ctx, j, "expired", false, s.now())
		case cres.over:
			if errs != nil {
				return errs
			}
			return s.finishCountdownJob(ctx, j, "over", false, s.now())
		case cres.id != "":
			send = append(send, list...)
		case cres.wait || cres.retry:
			retry = true // the targets stay pending
		default:
			if s.countdownStartBeforeRejectOutcome != nil {
				s.countdownStartBeforeRejectOutcome(ctx, key)
			}
			devIDs := make([]ids.ID, len(list))
			for i, t := range list {
				devIDs[i] = t.device
			}
			lost, ferr := s.markCountdownTargetsOutcomeFenced(ctx, j, key, devIDs, "rejected:"+cres.reason)
			if ferr != nil {
				errs = errors.Join(errs, ferr)
			}
			if lost {
				return errs
			}
		}
	}
	if len(send) > 0 && s.countdownStartBeforeTargets != nil {
		s.countdownStartBeforeTargets(ctx, key)
	}
	// Send one push-to-start at a time, each under the countdown's publish lock.
	pushes := 0
	fenceLost := false
	stopOutcome := ""
	for _, t := range send {
		step, err := s.sendCountdownStartOne(ctx, j, key, t)
		if err != nil {
			errs = errors.Join(errs, err)
			continue
		}
		if step.pushed {
			pushes++
		}
		if step.retry {
			retry = true
		}
		if step.clearToken != "" {
			// Clear the gone activity token outside the publish lock so the
			// publish transaction never acquires a devices row lock (S16),
			// locking affected countdowns rows in ascending key order first
			// (§13.5 "The start's fence").
			cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			if e := db.Tx(cctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				devs := []ids.ID{t.device}
				lockedKeys, err := lockTargetCountdownsForDevices(cctx, tx, devs)
				if err != nil {
					return err
				}
				if _, err := tx.Exec(cctx, `UPDATE devices SET activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
					WHERE device_id = $1 AND activity_token = $2`, t.device, step.clearToken); err != nil {
					return fmt.Errorf("countdown clear gone activity token: %w", err)
				}
				extra, err := hasUnlockedTargetCountdowns(cctx, tx, devs, lockedKeys)
				if err != nil {
					return err
				}
				if extra {
					return errRestart
				}
				return nil
			}); e != nil {
				errs = errors.Join(errs, fmt.Errorf("countdown clear gone activity token: %w", e))
			}
			cancel()
		}
		if step.fenceLost {
			fenceLost = true
			break
		}
		if step.stop != "" {
			stopOutcome = step.stop
			break
		}
		if !step.endsAt.IsZero() {
			end = step.endsAt
		}
	}
	errs = errors.Join(errs, s.countPushes(ctx, j.Key, "start_pushes", pushes))
	if errs != nil {
		return errs
	}
	if fenceLost {
		return nil
	}
	if stopOutcome != "" {
		return s.finishCountdownJob(ctx, j, stopOutcome, false, s.now())
	}
	due := s.now().Add(countdownBackoff(j.Attempts))
	if retry && end.Sub(due) < countdowns.MinLead {
		retry = false // no start worth sending is left
	}
	return s.finishCountdownJob(ctx, j, "sent", retry, due)
}

type startCallStep struct {
	pushed     bool
	retry      bool
	fenceLost  bool
	stop       string
	clearToken string
	endsAt     time.Time
}

// sendCountdownStartOne sends at most one push-to-start for target t under the
// countdown's publish lock (plan §13.5): take the session publish lock on a
// dedicated connection, run the fence transaction (lock row FOR UPDATE, re-read
// row and current published content (e, z, w), check the job fence and target
// start fence, record the 'sending' intent) and commit, make the one APNs call
// (10 s timeout) with no database transaction or row lock held, then record
// the result in a second short transaction before unlocking.
func (s *Service) sendCountdownStartOne(ctx context.Context, j countdownJob, key string, t startTarget) (startCallStep, error) {
	var step startCallStep
	err := s.withCountdownPublishLock(ctx, key, func(conn *pgxpool.Conn) (bool, error) {
		var (
			ready     bool
			callNow   time.Time
			channelID string
			claimed   startTarget
			stamp     countdownStamp
		)
		if err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			step = startCallStep{}
			ready = false
			channelID = ""
			claimed = startTarget{}
			stamp = countdownStamp{}

			row, err := lockCountdown(ctx, tx, key)
			if err != nil {
				return fmt.Errorf("countdown start lock row: %w", err)
			}
			if row == nil {
				step.stop = "gone"
				return nil
			}
			if s.countdownStartAfterRowLock != nil {
				s.countdownStartAfterRowLock(ctx, key)
			}
			var chanEndedAt *time.Time
			var chanExpiresAt time.Time
			err = tx.QueryRow(ctx, `SELECT channel_id, ended_at, expires_at FROM countdown_channels
				WHERE key = $1 AND environment = $2 AND channel_id IS NOT NULL`,
				key, t.env).Scan(&channelID, &chanEndedAt, &chanExpiresAt)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return fmt.Errorf("countdown start read channel: %w", err)
			}
			missingChan := errors.Is(err, pgx.ErrNoRows)
			locked, err := lockCountdownTarget(ctx, tx, row.Key, t.device)
			if err != nil {
				return fmt.Errorf("countdown start claim target: %w", err)
			}
			// Read the authoritative clock and run the final job/lease, expiry
			// and minimum-lead checks AFTER acquiring countdowns,
			// countdown_targets and devices FOR SHARE locks, on every tx attempt
			// (§13.5).
			callNow = s.now()
			fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
			if err != nil {
				return err
			}
			if !fenced {
				step.fenceLost = true
				return nil
			}
			step.endsAt = row.EndsAt
			if !callNow.Before(j.ExpiresAt) || !callNow.Before(row.ExpiresAt) {
				step.stop = "expired"
				return nil
			}
			if row.State != "running" || row.PublishedEnd || row.EndsAt.Sub(callNow) < countdowns.MinLead {
				step.stop = "over"
				return nil
			}
			if missingChan {
				step.stop = "gone"
				return nil
			}
			if !callNow.Before(chanExpiresAt) {
				step.stop = "expired"
				return nil
			}
			if chanEndedAt != nil {
				step.stop = "over"
				return nil
			}
			if !locked.pending {
				return nil // another worker has it, or it is no longer pending
			}
			var ok bool
			claimed, ok, err = claimCountdownTarget(ctx, tx, row, t, locked, callNow)
			if err != nil {
				return fmt.Errorf("countdown start claim target: %w", err)
			}
			if !ok {
				return nil // another worker has it, or re-check recorded its outcome
			}
			// Re-read (or allocate on first publish) the current published (e, z, w)
			// under the publish lock, never reusing a stamp taken earlier in the run.
			stamp, err = publishStampInTx(ctx, tx, row, row.EndsAt, false, callNow, true)
			if err != nil {
				return fmt.Errorf("countdown start publish stamp: %w", err)
			}
			ready = true
			return nil
		}); err != nil {
			return false, err
		}
		if !ready {
			return false, nil
		}

		// Outside call under the session publish lock only: no DB transaction
		// or row lock is held while waiting on APNs.
		callCtx, cancel := context.WithTimeout(ctx, s.callTimeout())
		n := apns.Notification{
			Token:      claimed.token,
			Topic:      s.PushTopic + ".push-type.liveactivity",
			PushType:   "liveactivity",
			Priority:   10,
			Expiration: stamp.End,
			Payload:    countdowns.StartPayload(key, claimed.tag, stamp.End, stamp.Zero, stamp.W, channelID),
		}
		res, sendErr := s.Push.Send(callCtx, apns.Environment(claimed.env), n)
		discard := callCtx.Err() != nil
		cancel()

		var outcome string
		var sent bool
		if sendErr == nil {
			step.pushed = true
		}
		switch {
		case errors.Is(sendErr, apns.ErrInvalid):
			outcome = "invalid"
		case sendErr != nil:
			// No answer: it may have been delivered. Never a second alert.
			outcome = "no_answer"
		case res.OK():
			s.pushAuthFailed.Store(false)
			outcome, sent = "sent", true
		case res.Retryable(), res.AuthFailed():
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
			step.retry = true
			outcome = "retry"
		case res.TokenGone():
			step.clearToken = claimed.token
			outcome = "token_gone"
		default:
			outcome = "rejected:" + res.Reason
		}

		// Record the result in a second short transaction on the same
		// connection while still holding the session publish lock.
		rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer rcancel()
		recErr := db.Tx(rctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			row, err := lockCountdown(rctx, tx, key)
			if err != nil {
				return fmt.Errorf("countdown start record lock row: %w", err)
			}
			if row == nil {
				// Cannot happen while holding the publish lock (deletion and
				// expiry wait on it); guard defensively.
				step.stop = "gone"
				return nil
			}
			step.endsAt = row.EndsAt
			recordNow := s.now()
			fenced, err := checkJobFenceTx(rctx, tx, j, recordNow)
			if err != nil {
				return err
			}
			step.fenceLost = !fenced
			var at *time.Time
			if sent {
				at = &callNow
			}
			if _, err := tx.Exec(rctx, `UPDATE countdown_targets SET outcome = $3, sent_at = $4
				WHERE key = $1 AND device_id = $2 AND outcome = 'sending' AND sent_at IS NULL`,
				key, claimed.device, outcome, at); err != nil {
				return fmt.Errorf("countdown start record outcome: %w", err)
			}
			return nil
		})
		return discard, recErr
	})
	return step, err
}

type lockedCountdownTarget struct {
	pending  bool
	devFound bool
	acct     ids.ID
	inList   bool
	signedIn bool
	tok      string
	tag      string
	env      string
}

// lockCountdownTarget locks one pending countdown_targets row FOR UPDATE and,
// when pending, locks its devices row FOR SHARE and reads its current
// registration. Callers must hold countdowns FOR UPDATE and read the
// authoritative clock and check the job fence AFTER this returns (§13.5).
func lockCountdownTarget(ctx context.Context, tx pgx.Tx, key string, device ids.ID) (lockedCountdownTarget, error) {
	var pending int
	err := tx.QueryRow(ctx, `SELECT 1 FROM countdown_targets
		WHERE key = $1 AND device_id = $2
		  AND sent_at IS NULL AND (outcome IS NULL OR outcome = 'retry')
		FOR UPDATE`, key, device).Scan(&pending)
	if errors.Is(err, pgx.ErrNoRows) {
		return lockedCountdownTarget{}, nil
	}
	if err != nil {
		return lockedCountdownTarget{}, fmt.Errorf("claim countdown target lock target: %w", err)
	}
	out := lockedCountdownTarget{pending: true}
	err = tx.QueryRow(ctx, `SELECT account_id, in_list, signed_out_at IS NULL,
			coalesce(activity_token, ''), coalesce(activity_tag, ''), coalesce(push_environment, '')
		FROM devices WHERE device_id = $1 FOR SHARE`, device).
		Scan(&out.acct, &out.inList, &out.signedIn, &out.tok, &out.tag, &out.env)
	if errors.Is(err, pgx.ErrNoRows) {
		return out, nil
	}
	if err != nil {
		return lockedCountdownTarget{}, fmt.Errorf("claim countdown target read device: %w", err)
	}
	out.devFound = true
	return out, nil
}

// claimCountdownTarget atomically claims one already-locked pending start
// target for sending inside sendCountdownStartOne's fenced transaction (which
// holds countdowns FOR UPDATE, countdown_targets FOR UPDATE, and devices FOR
// SHARE, and has verified the post-lock clock and job fence). It re-checks the
// device's current registration and eligibility against now, sending only if
// the registration still belongs exclusively to the target device of the target
// account and matches expected. On failure it records 'ineligible', 'no_token'
// or 'no_tag' (only on still-pending rows) and returns ok false.
func claimCountdownTarget(ctx context.Context, tx pgx.Tx, row *countdownRow, expected startTarget, locked lockedCountdownTarget, now time.Time) (startTarget, bool, error) {
	if !locked.pending {
		return startTarget{}, false, nil
	}
	mark := func(outcome string) (startTarget, bool, error) {
		if _, err := tx.Exec(ctx, `UPDATE countdown_targets SET outcome = $3
			WHERE key = $1 AND device_id = $2
			  AND sent_at IS NULL AND (outcome IS NULL OR outcome = 'retry')`,
			row.Key, expected.device, outcome); err != nil {
			return startTarget{}, false, fmt.Errorf("claim countdown target record %s: %w", outcome, err)
		}
		return startTarget{}, false, nil
	}
	if !locked.devFound {
		return mark("ineligible")
	}
	acct, inList, signedIn, tok, tag, env := locked.acct, locked.inList, locked.signedIn, locked.tok, locked.tag, locked.env
	if row.State != "running" || row.PublishedEnd || !inList || !signedIn || acct == row.Sender ||
		(expected.account != ids.Nil && acct != expected.account) {
		return mark("ineligible")
	}
	var eligible bool
	err := tx.QueryRow(ctx, `SELECT a.banned_at IS NULL
		  AND NOT `+blockedBetweenSQL("a.id", "$3")+`
		  AND EXISTS (
			SELECT 1 FROM conversation_members m
			WHERE m.conversation_id = $2
			  AND m.account_id = a.id
			  AND m.state = 'accepted'
			  AND (m.muted_until IS NULL OR m.muted_until <= $4)
		  )
		FROM accounts a WHERE a.id = $1`, acct, row.Conversation, row.Sender, now.UnixMilli()).Scan(&eligible)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && !eligible) {
		return mark("ineligible")
	}
	if err != nil {
		return startTarget{}, false, fmt.Errorf("claim countdown target check eligibility: %w", err)
	}
	if tok == "" || (env != string(apns.Sandbox) && env != string(apns.Production)) {
		return mark("no_token")
	}
	if tag == "" {
		return mark("no_tag")
	}
	if tok != expected.token || tag != expected.tag || env != expected.env {
		return mark("ineligible")
	}
	var movedToOther bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices WHERE activity_token = $1 AND device_id <> $2)`,
		tok, expected.device).Scan(&movedToOther); err != nil {
		return startTarget{}, false, fmt.Errorf("claim countdown target verify token owner: %w", err)
	}
	if movedToOther {
		return mark("ineligible")
	}
	tagExec, err := tx.Exec(ctx, `UPDATE countdown_targets SET outcome = 'sending'
		WHERE key = $1 AND device_id = $2
		  AND sent_at IS NULL AND (outcome IS NULL OR outcome = 'retry')`,
		row.Key, expected.device)
	if err != nil {
		return startTarget{}, false, fmt.Errorf("claim countdown target set sending: %w", err)
	}
	if tagExec.RowsAffected() != 1 {
		return startTarget{}, false, nil
	}
	return startTarget{device: expected.device, account: acct, token: tok, tag: tag, env: env}, true, nil
}

type channelRow struct {
	id         int64
	env        string
	channel    string
	publishKey *string
}

type channelCallStep struct {
	pushed    bool
	retry     bool
	fenceLost bool
	stop      string
	movedTo   time.Time
}

// buildChannelPayloadTx applies any row state transition for kind and
// allocates or reuses the monotonic stamp w while row is locked FOR UPDATE
// under the publish lock. Once an end is stored (row.PublishedEnd), every
// non-end publish is suppressed and retries of the end reuse its stored
// (e, z, w) tuple unchanged (§13.5 "The publisher").
func buildChannelPayloadTx(ctx context.Context, tx pgx.Tx, row *countdownRow, kind string, now time.Time) (payload []byte, stop string, movedTo time.Time, err error) {
	zeroReached := row.State == "ended" || (row.State == "running" && !now.Before(row.EndsAt))
	switch kind {
	case "redraw":
		// The same content with a new stamp (a card draws an update only when its stamp is
		// newer): w = max(now, published_w + 1), stored so every later publish stays above it.
		if row.PublishedEnd || row.State != "running" || !now.Before(row.EndsAt) {
			return nil, "superseded", time.Time{}, nil
		}
		// Checked again here, under the publish lock and the row lock: a +5 or move waiting to go
		// (whatever its due time), or any update, zero or end sent since the start, redraws the
		// card itself (zero and end wait as timers for every countdown, so only sent ones count), and the
		// redraw only ever repeats the published (e, z), never content a change has not sent.
		var changed bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_jobs j WHERE j.key = $1
			AND j.kind IN ('update', 'zero', 'end')
			AND ((j.done_at IS NULL AND j.kind = 'update') OR (j.outcome = 'sent' AND j.done_at >= coalesce(
				(SELECT min(s.done_at) FROM countdown_jobs s WHERE s.key = $1 AND s.kind IN ('start', 'update') AND s.done_at IS NOT NULL), j.done_at)
				AND j.done_at > (SELECT min(s.done_at) FROM countdown_jobs s WHERE s.key = $1 AND s.kind IN ('start', 'update') AND s.done_at IS NOT NULL))))`,
			row.Key).Scan(&changed); err != nil {
			return nil, "", time.Time{}, err
		}
		if changed || row.PublishedE == nil || *row.PublishedE != row.EndsAt.Unix() || (row.PublishedZ != nil && *row.PublishedZ != 0) {
			return nil, "superseded", time.Time{}, nil
		}
		w := now.Unix()
		if row.PublishedW != nil && *row.PublishedW >= w {
			w = *row.PublishedW + 1
		}
		e, z := row.EndsAt.Unix(), int16(0)
		if _, err := tx.Exec(ctx, `UPDATE countdowns SET published_e = $2, published_z = $3, published_w = $4 WHERE key = $1`,
			row.Key, e, z, w); err != nil {
			return nil, "", time.Time{}, err
		}
		row.PublishedE, row.PublishedZ, row.PublishedW = &e, &z, &w
		return countdowns.UpdatePayload(row.EndsAt, false, w, row.shownKey()), "", time.Time{}, nil
	case "update":
		if row.PublishedEnd || row.State != "running" || !now.Before(row.EndsAt) {
			return nil, "superseded", time.Time{}, nil
		}
		st, err := publishStampInTx(ctx, tx, row, row.EndsAt, false, now, false)
		if err != nil {
			return nil, "", time.Time{}, err
		}
		return countdowns.UpdatePayload(st.End, st.Zero, st.W, row.shownKey()), "", time.Time{}, nil
	case "zero":
		if row.PublishedEnd {
			return nil, "dropped", time.Time{}, nil
		}
		switch {
		case row.State == "ended":
			// A retry or second channel: zero was reached on an earlier attempt.
		case row.State != "running":
			return nil, "dropped", time.Time{}, nil
		case now.Before(row.EndsAt):
			return nil, "moved", row.EndsAt, nil
		default:
			if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, row.Key); err != nil {
				return nil, "", time.Time{}, err
			}
			row.State = "ended"
		}
		st, err := publishStampInTx(ctx, tx, row, row.EndsAt, true, now, false)
		if err != nil {
			return nil, "", time.Time{}, err
		}
		return countdowns.UpdatePayload(st.End, st.Zero, st.W, row.shownKey()), "", time.Time{}, nil
	case "end":
		if row.PublishedEnd && row.PublishedE != nil && row.PublishedZ != nil && row.PublishedW != nil {
			st := countdownStamp{
				End:  time.Unix(*row.PublishedE, 0).UTC(),
				Zero: *row.PublishedZ != 0,
				W:    *row.PublishedW,
			}
			return countdowns.EndPayload(now, st.End, st.Zero, st.W, row.shownKey()), "", time.Time{}, nil
		}
		if row.State == "running" && zeroReached {
			if _, err := tx.Exec(ctx, `UPDATE countdowns SET state = 'ended' WHERE key = $1`, row.Key); err != nil {
				return nil, "", time.Time{}, err
			}
			row.State = "ended"
		}
		st, err := publishEndStampInTx(ctx, tx, row, row.EndsAt, zeroReached, now)
		if err != nil {
			return nil, "", time.Time{}, err
		}
		return countdowns.EndPayload(now, st.End, st.Zero, st.W, row.shownKey()), "", time.Time{}, nil
	default:
		return nil, "", time.Time{}, fmt.Errorf("countdown channel: unknown job kind %q", kind)
	}
}

// runCountdownChannel runs an update (+5), zero or end job on the
// countdown's channels (§5.3, §13.5 The publisher, R15): priority 10,
// apns-expiration at the start + 8 h, no alert. Each channel send runs one
// outside call at a time under the countdown's publish lock with a 10 s
// timeout, re-reading the row and re-checking the job fence before each call.
func (s *Service) runCountdownChannel(ctx context.Context, j countdownJob) error {
	now := s.now()
	key := *j.Key
	// The start job makes the channels: a change waits for it, so it is
	// never sent before the channel it belongs on exists. An update of a
	// countdown that inherited a channel, its first update job (the move,
	// through its retries too; a later +5 waits as before), goes at once on the
	// channels there are: the moved cards must change now, not after the start job's
	// retries for other phones (TestFlight b84; a card past zero would be
	// dismissed at settle meanwhile). A channel the start makes later starts
	// with the current content.
	var starting bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1 AND kind = 'start' AND done_at IS NULL)
		AND NOT ($2 = 'update' AND EXISTS (SELECT 1 FROM countdowns WHERE key = $1 AND inherits IS NOT NULL)
		  AND NOT EXISTS (SELECT 1 FROM countdown_jobs u WHERE u.key = $1 AND u.kind = 'update' AND u.id < $3)
		  AND EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL))`,
		key, j.Kind, j.ID).Scan(&starting); err != nil {
		return fmt.Errorf("countdown channel check start: %w", err)
	}
	if starting {
		if !now.Before(j.ExpiresAt) {
			return s.finishCountdownJob(ctx, j, "expired", false, now)
		}
		return s.waitAgain(ctx, j, now.Add(countdownWait))
	}
	if j.Kind == "redraw" {
		if stop, due, err := s.redrawGate(ctx, j, key, now); err != nil {
			return err
		} else if !due.IsZero() {
			return s.waitAgain(ctx, j, due)
		} else if stop != "" {
			return s.finishCountdownJob(ctx, j, stop, false, now)
		}
	}
	q := `SELECT id FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL ORDER BY id`
	if j.Kind == "end" {
		q = `SELECT id FROM countdown_channels WHERE key = $1 AND channel_id IS NOT NULL AND ended_at IS NULL ORDER BY id`
	}
	rows, err := s.Pool.Query(ctx, q, key)
	if err != nil {
		return fmt.Errorf("countdown channel list: %w", err)
	}
	chanIDs, err := pgx.CollectRows(rows, pgx.RowTo[int64])
	if err != nil {
		return fmt.Errorf("countdown channel collect: %w", err)
	}
	bc := s.broadcaster()
	if bc == nil || len(chanIDs) == 0 {
		step, err := s.prepareCountdownChannelState(ctx, j, key)
		if err != nil {
			return err
		}
		if step.fenceLost {
			return nil
		}
		if step.stop == "moved" {
			return s.waitAgain(ctx, j, step.movedTo)
		}
		if step.stop != "" {
			return s.finishCountdownJob(ctx, j, step.stop, false, s.now())
		}
		return s.finishCountdownJob(ctx, j, "no_channel", false, s.now())
	}
	retry, pushes := false, 0
	for _, chanID := range chanIDs {
		step, err := s.sendCountdownChannelOne(ctx, bc, j, key, chanID)
		if err != nil {
			return err
		}
		if step.pushed {
			pushes++
		}
		if step.retry {
			retry = true
		}
		if step.fenceLost {
			if err := s.countPushes(ctx, j.Key, "channel_pushes", pushes); err != nil {
				return err
			}
			return nil
		}
		if step.stop == "moved" {
			if err := s.countPushes(ctx, j.Key, "channel_pushes", pushes); err != nil {
				return err
			}
			return s.waitAgain(ctx, j, step.movedTo)
		}
		if step.stop != "" {
			if err := s.countPushes(ctx, j.Key, "channel_pushes", pushes); err != nil {
				return err
			}
			return s.finishCountdownJob(ctx, j, step.stop, false, s.now())
		}
	}
	if err := s.countPushes(ctx, j.Key, "channel_pushes", pushes); err != nil {
		return err
	}
	// A redraw is one try: never a second send, not even after a failed call (then said so).
	if j.Kind == "redraw" {
		outcome := "sent"
		if retry {
			outcome = "failed"
		}
		return s.finishCountdownJob(ctx, j, outcome, false, s.now())
	}
	return s.finishCountdownJob(ctx, j, "sent", retry, s.now().Add(countdownBackoff(j.Attempts)))
}

// channelPriority is 10 for every channel push, the redraw included: the
// person is looking at a bare ring until it lands. Measured on the test
// iPhone (2026-12-15 21:34, dev): a priority-5 redraw sent on time
// (21:34:15.8) was still not drawn at 21:35:00 (Apple delivers priority 5
// "based on power considerations" [PUSH]). One more budgeted push per
// countdown or move.
func channelPriority(string) int { return 10 }

// redrawGate decides a redraw job (countdown-card-closed): once only (a
// claim taken before, lost to a restart, sends nothing more), not before
// RedrawAfterStart after the start job finished, and not at all when an
// update, zero or end push was sent since (it already redrew the card). It
// answers a stop outcome, or a time to wait until, or neither (send).
func (s *Service) redrawGate(ctx context.Context, j countdownJob, key string, now time.Time) (stop string, due time.Time, err error) {
	if j.Attempts > 0 {
		return "once", time.Time{}, nil
	}
	// The moment the cards first showed this countdown: its start, or the update that moved a
	// replaced countdown's cards to it in place (whichever went first).
	var shown *time.Time
	if err := s.Pool.QueryRow(ctx, `SELECT min(done_at) FROM countdown_jobs WHERE key = $1 AND kind IN ('start', 'update')
		AND done_at IS NOT NULL AND outcome = 'sent'`, key).Scan(&shown); err != nil {
		return "", time.Time{}, fmt.Errorf("countdown redraw shown: %w", err)
	}
	if shown == nil {
		var waiting bool
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1 AND kind IN ('start', 'update')
			AND done_at IS NULL)`, key).Scan(&waiting); err != nil {
			return "", time.Time{}, fmt.Errorf("countdown redraw waiting: %w", err)
		}
		if waiting {
			return "", now.Add(countdownWait), nil
		}
		return "no_card", time.Time{}, nil
	}
	if at := shown.Add(countdowns.RedrawAfterStart); now.Before(at) {
		return "", at, nil
	}
	// A change sent after that moment, or one waiting to go, redraws the card itself.
	var updated bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_jobs WHERE key = $1
		AND kind IN ('update', 'zero', 'end')
		AND ((done_at > $2 AND outcome = 'sent') OR (done_at IS NULL AND kind = 'update')))`, key, *shown).Scan(&updated); err != nil {
		return "", time.Time{}, fmt.Errorf("countdown redraw updated: %w", err)
	}
	if updated {
		return "superseded", time.Time{}, nil
	}
	return "", time.Time{}, nil
}

// prepareCountdownChannelState applies row state transitions under the publish
// lock when there are no channels (or no broadcaster) to send to.
func (s *Service) prepareCountdownChannelState(ctx context.Context, j countdownJob, key string) (channelCallStep, error) {
	var step channelCallStep
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		step = channelCallStep{}
		if err := lockCountdownPublish(ctx, tx, key); err != nil {
			return err
		}
		row, err := lockCountdown(ctx, tx, key)
		if err != nil {
			return fmt.Errorf("countdown channel lock row: %w", err)
		}
		if row == nil {
			step.stop = "gone"
			return nil
		}
		callNow := s.now()
		fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
		if err != nil {
			return err
		}
		if !fenced {
			step.fenceLost = true
			return nil
		}
		if !callNow.Before(j.ExpiresAt) || !callNow.Before(row.ExpiresAt) {
			step.stop = "expired"
			return nil
		}
		if j.Kind != "end" {
			var anyEnded bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1 AND ended_at IS NOT NULL)`, key).Scan(&anyEnded); err != nil {
				return fmt.Errorf("countdown channel check ended: %w", err)
			}
			if row.PublishedEnd || anyEnded {
				if j.Kind == "zero" {
					step.stop = "dropped"
				} else {
					step.stop = "superseded"
				}
				return nil
			}
		}
		_, stop, movedTo, err := buildChannelPayloadTx(ctx, tx, row, j.Kind, callNow)
		if err != nil {
			return fmt.Errorf("countdown channel state: %w", err)
		}
		step.stop = stop
		step.movedTo = movedTo
		return nil
	})
	return step, err
}

// sendCountdownChannelOne sends one broadcast on chanID under the countdown's
// publish lock (plan §13.5): take the session publish lock on a dedicated
// connection, run the fence transaction (lock row and channel FOR UPDATE,
// re-read row and published content, check the job fence, apply any state
// transition and allocate/reuse the monotonic stamp) and commit, make the one
// APNs call (10 s timeout) with no database transaction or row lock held, then
// record the result in a second short transaction before unlocking.
func (s *Service) sendCountdownChannelOne(ctx context.Context, bc apns.Broadcaster, j countdownJob, key string, chanID int64) (channelCallStep, error) {
	var step channelCallStep
	err := s.withCountdownPublishLock(ctx, key, func(conn *pgxpool.Conn) (bool, error) {
		var (
			ready     bool
			callNow   time.Time
			env       string
			channel   string
			expiresAt time.Time
			payload   []byte
		)
		if err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			step = channelCallStep{}
			ready = false
			env, channel = "", ""
			expiresAt = time.Time{}
			payload = nil

			row, err := lockCountdown(ctx, tx, key)
			if err != nil {
				return fmt.Errorf("countdown channel lock row: %w", err)
			}
			if row == nil {
				step.stop = "gone"
				return nil
			}
			var chanPtr *string
			var endedAt *time.Time
			var chanExpiresAt time.Time
			err = tx.QueryRow(ctx, `SELECT environment, channel_id, ended_at, expires_at FROM countdown_channels WHERE id = $1 AND key = $2 FOR UPDATE`,
				chanID, key).Scan(&env, &chanPtr, &endedAt, &chanExpiresAt)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return fmt.Errorf("countdown channel lock channel: %w", err)
			}
			missingChan := errors.Is(err, pgx.ErrNoRows) || chanPtr == nil
			callNow = s.now()
			fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
			if err != nil {
				return err
			}
			if !fenced {
				step.fenceLost = true
				return nil
			}
			if missingChan {
				return nil // detached or removed meanwhile
			}
			if !callNow.Before(j.ExpiresAt) || !callNow.Before(row.ExpiresAt) || !callNow.Before(chanExpiresAt) {
				step.stop = "expired"
				return nil
			}
			if endedAt != nil {
				if j.Kind == "end" {
					return nil
				}
				if j.Kind == "zero" {
					step.stop = "dropped"
				} else {
					step.stop = "superseded"
				}
				return nil
			}
			if j.Kind != "end" {
				var anyEnded bool
				if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE key = $1 AND ended_at IS NOT NULL)`, key).Scan(&anyEnded); err != nil {
					return fmt.Errorf("countdown channel check ended: %w", err)
				}
				if row.PublishedEnd || anyEnded {
					if j.Kind == "zero" {
						step.stop = "dropped"
					} else {
						step.stop = "superseded"
					}
					return nil
				}
			}
			var stop string
			var movedTo time.Time
			payload, stop, movedTo, err = buildChannelPayloadTx(ctx, tx, row, j.Kind, callNow)
			if err != nil {
				return fmt.Errorf("countdown channel payload: %w", err)
			}
			if stop != "" {
				step.stop = stop
				step.movedTo = movedTo
				return nil
			}
			channel = *chanPtr
			expiresAt = chanExpiresAt
			if row.ExpiresAt.Before(expiresAt) {
				expiresAt = row.ExpiresAt
			}
			ready = true
			return nil
		}); err != nil {
			return false, err
		}
		if !ready {
			return false, nil
		}

		// Outside call under the session publish lock only: no DB transaction
		// or row lock is held while waiting on APNs.
		callCtx, cancel := context.WithTimeout(ctx, s.callTimeout())
		res, sendErr := bc.Broadcast(callCtx, apns.Environment(env), s.PushTopic,
			apns.Broadcast{Channel: channel, Priority: channelPriority(j.Kind), Expiration: expiresAt, Payload: payload})
		discard := callCtx.Err() != nil
		cancel()

		if errors.Is(sendErr, apns.ErrInvalid) {
			return discard, nil
		}
		if sendErr == nil {
			step.pushed = true
		}
		markEnded := false
		switch {
		case sendErr != nil, res.Retryable(), res.AuthFailed():
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
			step.retry = true
		case res.OK() || res.Reason == "ChannelNotRegistered":
			markEnded = j.Kind == "end"
		}

		// Record the result in a second short transaction on the same
		// connection while still holding the session publish lock.
		rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer rcancel()
		recErr := db.Tx(rctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			row, err := lockCountdown(rctx, tx, key)
			if err != nil {
				return fmt.Errorf("countdown channel record lock row: %w", err)
			}
			if row == nil {
				// Cannot happen while holding the publish lock (deletion and
				// expiry wait on it); guard defensively.
				step.stop = "gone"
				return nil
			}
			recordNow := s.now()
			fenced, err := checkJobFenceTx(rctx, tx, j, recordNow)
			if err != nil {
				return err
			}
			step.fenceLost = !fenced
			if markEnded {
				if _, err := tx.Exec(rctx, `UPDATE countdown_channels SET ended_at = $3
					WHERE id = $1 AND key = $2 AND ended_at IS NULL`, chanID, key, callNow); err != nil {
					return fmt.Errorf("countdown channel mark ended: %w", err)
				}
			}
			return nil
		})
		return discard, recErr
	})
	return step, err
}

// countdownChannelLockKey returns the publish-lock key for a countdown_channels
// row: its anonymous countdown key (kept in publish_key across teardown), or a
// deterministic per-row fallback for legacy rows that lack one.
func countdownChannelLockKey(chanID int64, key *string) (lockKey string, hasCountdownKey bool) {
	if key != nil && *key != "" {
		return *key, true
	}
	return fmt.Sprintf("channel:%d", chanID), false
}

// runCountdownPurge ends one channel whose countdown is gone and deletes it
// at APNs, then forgets it (its job goes with the row). Both the final end
// broadcast and the DeleteChannel call run one outside call at a time through
// withCountdownPublishLock, re-checking the job fence and channel row inside
// the fence transaction using the post-lock clock.
func (s *Service) runCountdownPurge(ctx context.Context, j countdownJob) error {
	var key *string
	var channel *string
	var ended *time.Time
	err := s.Pool.QueryRow(ctx, `SELECT coalesce(key, publish_key), channel_id, ended_at FROM countdown_channels WHERE id = $1`, *j.Channel).
		Scan(&key, &channel, &ended)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // the job went with the row
	}
	if err != nil {
		return fmt.Errorf("countdown purge read channel: %w", err)
	}
	if channel == nil {
		return s.finishCountdownJob(ctx, j, "no_channel", false, s.now())
	}
	bc := s.broadcaster()
	if bc == nil {
		return s.finishCountdownJob(ctx, j, "no_broadcast", false, s.now())
	}
	if s.countdownPurgeBeforeSend != nil {
		s.countdownPurgeBeforeSend(ctx, *j.Channel)
	}
	lockKey, hasCountdownKey := countdownChannelLockKey(*j.Channel, key)
	if ended == nil {
		step, err := s.sendCountdownPurgeBroadcast(ctx, bc, j, lockKey, hasCountdownKey, *j.Channel)
		if step.pushed {
			if cerr := s.countPushes(ctx, nil, "channel_pushes", 1); cerr != nil {
				return errors.Join(err, cerr)
			}
		}
		if err != nil {
			return err
		}
		if step.fenceLost || step.gone {
			return nil
		}
		if step.stop != "" {
			return s.finishCountdownJob(ctx, j, step.stop, false, s.now())
		}
		if step.retry {
			return s.finishCountdownJob(ctx, j, "end", true, s.now().Add(countdownBackoff(j.Attempts)))
		}
	}
	deleted, fenceLost, gone, expired, err := s.deleteChannel(ctx, bc, channelRow{id: *j.Channel, publishKey: key}, &j)
	if err != nil {
		return err
	}
	if fenceLost || gone || deleted {
		return nil
	}
	if expired {
		return s.finishCountdownJob(ctx, j, "expired", false, s.now())
	}
	return s.finishCountdownJob(ctx, j, "delete", true, s.now().Add(countdownBackoff(j.Attempts)))
}

type purgeBroadcastStep struct {
	pushed    bool
	retry     bool
	fenceLost bool
	gone      bool
	stop      string
}

// sendCountdownPurgeBroadcast sends the final end broadcast for a purge job
// under the countdown's session publish lock without holding any DB transaction
// or row lock across APNs (tx1 lock + post-lock fence + stamp -> commit ->
// Broadcast -> tx2 mark ended -> commit).
func (s *Service) sendCountdownPurgeBroadcast(ctx context.Context, bc apns.Broadcaster, j countdownJob, lockKey string, hasCountdownKey bool, chanID int64) (purgeBroadcastStep, error) {
	var step purgeBroadcastStep
	err := s.withCountdownPublishLock(ctx, lockKey, func(conn *pgxpool.Conn) (bool, error) {
		var (
			ready   bool
			callNow time.Time
			env     string
			channel string
			expires time.Time
			payload []byte
		)
		if err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			step = purgeBroadcastStep{}
			ready = false
			env, channel = "", ""
			expires = time.Time{}
			payload = nil

			var row *countdownRow
			var err error
			if hasCountdownKey {
				row, err = lockCountdown(ctx, tx, lockKey)
				if err != nil {
					return fmt.Errorf("countdown purge lock row: %w", err)
				}
			}
			var chanPtr *string
			var ended *time.Time
			var finalE, finalW *int64
			var finalZ *int16
			err = tx.QueryRow(ctx, `SELECT environment, channel_id, ended_at, expires_at, final_e, final_z, final_w FROM countdown_channels WHERE id = $1 FOR UPDATE`, chanID).
				Scan(&env, &chanPtr, &ended, &expires, &finalE, &finalZ, &finalW)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return fmt.Errorf("countdown purge lock channel: %w", err)
			}
			missing := errors.Is(err, pgx.ErrNoRows)
			callNow = s.now()
			fenced, err := checkJobFenceTx(ctx, tx, j, callNow)
			if err != nil {
				return err
			}
			if !fenced {
				step.fenceLost = true
				return nil
			}
			if missing {
				step.gone = true
				return nil
			}
			if !callNow.Before(j.ExpiresAt) {
				step.stop = "expired"
				return nil
			}
			if chanPtr == nil {
				step.stop = "no_channel"
				return nil
			}
			if ended != nil {
				return nil
			}
			// Never extend a channel's original delivery deadline: an expired
			// channel skips broadcasting and proceeds directly to cleanup.
			if !callNow.Before(expires) || (row != nil && !callNow.Before(row.ExpiresAt)) {
				return nil
			}
			var st countdownStamp
			switch {
			case finalE != nil && finalZ != nil && finalW != nil:
				st = countdownStamp{
					End:  time.Unix(*finalE, 0).UTC(),
					Zero: *finalZ != 0,
					W:    *finalW,
				}
			case row != nil:
				zeroReached := row.State == "ended" || (row.State == "running" && !callNow.Before(row.EndsAt))
				st, err = publishEndStampInTx(ctx, tx, row, row.EndsAt, zeroReached, callNow)
				if err != nil {
					return fmt.Errorf("countdown purge stamp: %w", err)
				}
				var z int16
				if st.Zero {
					z = 1
				}
				if _, err := tx.Exec(ctx, `UPDATE countdown_channels
					SET final_e = coalesce(final_e, $2), final_z = coalesce(final_z, $3), final_w = coalesce(final_w, $4)
					WHERE id = $1`, chanID, st.End.Unix(), z, st.W); err != nil {
					return fmt.Errorf("countdown purge store final tuple: %w", err)
				}
			default:
				eSec := callNow.Unix()
				if finalE != nil {
					eSec = *finalE
				}
				var z int16
				if finalZ != nil {
					z = *finalZ
				}
				w := callNow.Unix()
				if finalW != nil {
					w = *finalW
				}
				st = countdownStamp{End: time.Unix(eSec, 0).UTC(), Zero: z != 0, W: w}
				if _, err := tx.Exec(ctx, `UPDATE countdown_channels
					SET final_e = coalesce(final_e, $2), final_z = coalesce(final_z, $3), final_w = coalesce(final_w, $4)
					WHERE id = $1`, chanID, eSec, z, w); err != nil {
					return fmt.Errorf("countdown purge store final tuple: %w", err)
				}
			}
			channel = *chanPtr
			// A purged channel has lost its countdown: its card just ends.
			payload = countdowns.EndPayload(callNow, st.End, st.Zero, st.W, "")
			ready = true
			return nil
		}); err != nil {
			return false, err
		}
		if !ready {
			return false, nil
		}

		callCtx, cancel := context.WithTimeout(ctx, s.callTimeout())
		res, sendErr := bc.Broadcast(callCtx, apns.Environment(env), s.PushTopic,
			apns.Broadcast{Channel: channel, Priority: 10, Expiration: expires, Payload: payload})
		discard := callCtx.Err() != nil
		cancel()
		if sendErr == nil {
			step.pushed = true
		}
		if !errors.Is(sendErr, apns.ErrInvalid) && (sendErr != nil || res.Retryable() || res.AuthFailed()) {
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
			step.retry = true
			return discard, nil
		}

		rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer rcancel()
		recErr := db.Tx(rctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if hasCountdownKey {
				if _, err := lockCountdown(rctx, tx, lockKey); err != nil {
					return fmt.Errorf("countdown purge record lock row: %w", err)
				}
			}
			if _, err := tx.Exec(rctx, `SELECT 1 FROM countdown_channels WHERE id = $1 FOR UPDATE`, chanID); err != nil {
				return fmt.Errorf("countdown purge record lock channel: %w", err)
			}
			recordNow := s.now()
			fenced, err := checkJobFenceTx(rctx, tx, j, recordNow)
			if err != nil {
				return err
			}
			step.fenceLost = !fenced
			if _, err := tx.Exec(rctx, `UPDATE countdown_channels SET ended_at = $2 WHERE id = $1 AND ended_at IS NULL`, chanID, callNow); err != nil {
				return fmt.Errorf("countdown purge mark ended: %w", err)
			}
			return nil
		})
		return discard, recErr
	})
	return step, err
}

// deleteChannel deletes a channel at APNs and its row once APNs no longer
// has it, serialized under the countdown's session publish lock (and publish
// concurrency cap) without holding any DB transaction or row lock across APNs.
// When job is non-nil (runCountdownPurge), the fence transaction re-checks the
// job lease and expiry using the post-lock clock before calling DeleteChannel.
func (s *Service) deleteChannel(ctx context.Context, bc apns.Broadcaster, c channelRow, job *countdownJob) (deleted, fenceLost, gone, expired bool, err error) {
	lockKey, hasCountdownKey := countdownChannelLockKey(c.id, c.publishKey)
	called := false
	err = s.withCountdownPublishLock(ctx, lockKey, func(conn *pgxpool.Conn) (bool, error) {
		var (
			ready   bool
			env     string
			channel string
		)
		if err := db.Tx(ctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			deleted, fenceLost, gone, expired = false, false, false, false
			ready = false
			env, channel = "", ""

			if hasCountdownKey {
				if _, err := lockCountdown(ctx, tx, lockKey); err != nil {
					return fmt.Errorf("countdown delete lock row: %w", err)
				}
			}
			var chanPtr *string
			err := tx.QueryRow(ctx, `SELECT environment, channel_id FROM countdown_channels WHERE id = $1 FOR UPDATE`, c.id).
				Scan(&env, &chanPtr)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return fmt.Errorf("countdown delete lock channel: %w", err)
			}
			missing := errors.Is(err, pgx.ErrNoRows)
			if job != nil {
				callNow := s.now()
				fenced, err := checkJobFenceTx(ctx, tx, *job, callNow)
				if err != nil {
					return err
				}
				if !fenced {
					fenceLost = true
					return nil
				}
				if !missing && !callNow.Before(job.ExpiresAt) {
					expired = true
					return nil
				}
			}
			if missing || chanPtr == nil {
				gone = true
				return nil
			}
			channel = *chanPtr
			ready = true
			return nil
		}); err != nil {
			return false, err
		}
		if !ready {
			return false, nil
		}

		callCtx, cancel := context.WithTimeout(ctx, s.callTimeout())
		res, sendErr := bc.DeleteChannel(callCtx, apns.Environment(env), s.PushTopic, channel)
		discard := callCtx.Err() != nil
		cancel()
		if sendErr == nil {
			called = true
		}
		shouldDelete := false
		switch {
		case errors.Is(sendErr, apns.ErrInvalid):
			shouldDelete = true
		case sendErr != nil, res.Retryable(), res.AuthFailed():
			if res.AuthFailed() {
				s.pushAuthFailed.Store(true)
			}
		case res.Status == http.StatusNoContent || res.OK() || res.Reason == "ChannelNotRegistered" || res.Reason == "BadChannelId" ||
			res.Status == http.StatusNotFound:
			shouldDelete = true
		}
		if !shouldDelete {
			return discard, nil
		}

		rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer rcancel()
		recErr := db.Tx(rctx, conn, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if hasCountdownKey {
				if _, err := lockCountdown(rctx, tx, lockKey); err != nil {
					return fmt.Errorf("countdown delete record lock row: %w", err)
				}
			}
			if _, err := tx.Exec(rctx, `DELETE FROM countdown_channels WHERE id = $1`, c.id); err != nil {
				return fmt.Errorf("countdown delete remove row: %w", err)
			}
			deleted = true
			return nil
		})
		return discard, recErr
	})
	if called {
		if cerr := s.countPushes(ctx, nil, "channel_calls", 1); cerr != nil {
			return deleted, fenceLost, gone, expired, errors.Join(err, cerr)
		}
	}
	return deleted, fenceLost, gone, expired, err
}

// SweepCountdowns is the countdown_sweep job (§5.3 retention, §13.5 row 10,
// V6). The database first, in one pass that never waits on APNs: expiring rows
// are detached and deleted under the per-environment channel locks (ascending
// env) and countdown publish locks (ascending key), then the quota logs,
// bundles' countdown markers, old jobs and counters are cleaned up. Then,
// within a time budget and 8 at a time, expired channels are deleted at APNs
// (their rows hold no key by then).
func (s *Service) SweepCountdowns(ctx context.Context) error {
	now := s.now()
	// Expiry (plan §13.5 row 10): take per-environment channel locks, then
	// publish locks in ascending key order, then re-read and lock the expiring
	// countdown rows (ascending key) and their channels (ascending id) before
	// detaching with monotonic final_w and deleting the countdown rows.
	if err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT key FROM countdowns WHERE expires_at <= $1 ORDER BY key`, now)
		if err != nil {
			return fmt.Errorf("sweep countdowns read expiring: %w", err)
		}
		keys, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			return fmt.Errorf("sweep countdowns collect expiring: %w", err)
		}
		if len(keys) == 0 {
			return nil
		}
		for _, env := range countdownEnvs {
			if err := lockCountdownChannelEnv(ctx, tx, env); err != nil {
				return err
			}
		}
		if err := lockCountdownPublishKeys(ctx, tx, keys); err != nil {
			return err
		}
		lockedRows, err := tx.Query(ctx, `SELECT key FROM countdowns WHERE key = ANY($1) AND expires_at <= $2 ORDER BY key FOR UPDATE`, keys, s.now())
		if err != nil {
			return fmt.Errorf("sweep countdowns lock rows: %w", err)
		}
		expired, err := pgx.CollectRows(lockedRows, pgx.RowTo[string])
		if err != nil {
			return fmt.Errorf("sweep countdowns collect locked: %w", err)
		}
		if len(expired) == 0 {
			return nil
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM countdown_channels WHERE key = ANY($1) ORDER BY id FOR UPDATE`, expired); err != nil {
			return fmt.Errorf("sweep countdowns lock channels: %w", err)
		}
		lockNow := s.now()
		if _, err := tx.Exec(ctx, `UPDATE countdown_channels cc
			SET `+detachChannelFinalSetSQL("$2", "$3")+`
			FROM countdowns c
			WHERE cc.key = c.key AND c.key = ANY($1)`, expired, lockNow, lockNow.Unix()); err != nil {
			return fmt.Errorf("sweep countdowns detach channels: %w", err)
		}
		if _, err := tx.Exec(ctx, `DELETE FROM countdowns WHERE key = ANY($1)`, expired); err != nil {
			return fmt.Errorf("sweep countdowns delete rows: %w", err)
		}
		return nil
	}); err != nil {
		return err
	}
	// Release stale channel reservations (channel_id IS NULL) in §13.5 lock
	// order: channel lock -> publish lock -> countdown row -> channel row.
	if err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		cutoff := now.Add(-countdownLease)
		type staleIntent struct {
			id  int64
			key *string
			env string
		}
		rows, err := tx.Query(ctx, `SELECT id, key, environment FROM countdown_channels WHERE channel_id IS NULL AND created_at < $1 ORDER BY id`, cutoff)
		if err != nil {
			return fmt.Errorf("sweep countdowns read stale intents: %w", err)
		}
		stale, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (staleIntent, error) {
			var si staleIntent
			return si, r.Scan(&si.id, &si.key, &si.env)
		})
		if err != nil {
			return fmt.Errorf("sweep countdowns collect stale intents: %w", err)
		}
		if len(stale) == 0 {
			return nil
		}
		envs := make([]string, 0, len(stale))
		var keys []string
		staleIDs := make([]int64, 0, len(stale))
		for _, si := range stale {
			envs = append(envs, si.env)
			if si.key != nil {
				keys = append(keys, *si.key)
			}
			staleIDs = append(staleIDs, si.id)
		}
		slices.Sort(envs)
		envs = slices.Compact(envs)
		for _, env := range envs {
			if err := lockCountdownChannelEnv(ctx, tx, env); err != nil {
				return err
			}
		}
		if err := lockCountdownPublishKeys(ctx, tx, keys); err != nil {
			return err
		}
		if len(keys) > 0 {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM countdowns WHERE key = ANY($1) ORDER BY key FOR UPDATE`, keys); err != nil {
				return fmt.Errorf("sweep countdowns lock stale rows: %w", err)
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM countdown_channels WHERE id = ANY($1) AND channel_id IS NULL AND created_at < $2`, staleIDs, cutoff); err != nil {
			return fmt.Errorf("sweep countdowns delete stale intents: %w", err)
		}
		return nil
	}); err != nil {
		return err
	}
	for _, q := range []struct {
		sql string
		at  time.Time
	}{
		{`UPDATE countdown_starts SET conversation_id = NULL WHERE conversation_id IS NOT NULL AND at < $1`, now.Add(-time.Hour)},
		{`DELETE FROM countdown_starts WHERE at < $1`, now.Add(-time.Hour)},
		{`DELETE FROM countdown_device_starts WHERE at < $1`, now.Add(-time.Hour)},
		{`UPDATE sent_bundles SET countdown = NULL WHERE countdown IS NOT NULL AND accepted_at < $1`, now.Add(-countdowns.Life)},
		{`DELETE FROM countdown_jobs WHERE done_at < $1`, now.Add(-countdownJobLife)},
		{`DELETE FROM countdown_jobs WHERE done_at IS NULL AND expires_at < $1`, now.Add(-countdownJobLife)},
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
	rows, err := s.Pool.Query(ctx, `SELECT id, environment, channel_id, coalesce(key, publish_key) FROM countdown_channels
		WHERE expires_at <= $1 AND channel_id IS NOT NULL ORDER BY expires_at LIMIT $2`, now, countdownSweepBatch)
	if err != nil {
		return fmt.Errorf("sweep countdowns list expired channels: %w", err)
	}
	chans, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (channelRow, error) {
		var c channelRow
		return c, r.Scan(&c.id, &c.env, &c.channel, &c.publishKey)
	})
	if err != nil {
		return fmt.Errorf("sweep countdowns collect expired channels: %w", err)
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
			if _, _, _, _, err := s.deleteChannel(budget, bc, c, nil); err != nil {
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
		return fmt.Errorf("reconcile channels check in-flight: %w", err)
	}
	if inFlight {
		return nil
	}
	var errs error
	for _, env := range []apns.Environment{apns.Production, apns.Sandbox} {
		lctx, lcancel := context.WithTimeout(ctx, countdownCallTimeout)
		listed, res, err := bc.ListChannels(lctx, env, s.PushTopic)
		lcancel()
		if err != nil || !res.OK() {
			continue // a sandbox the app never used, or APNs down: next run
		}
		if err := s.countPushes(ctx, nil, "channel_calls", 1); err != nil {
			return err
		}
		// A listed channel was created after its intent row: check in-flight
		// intents and known channels atomically under the environment's
		// channel lock (§13.5).
		var known map[string]bool
		var envInFlight bool
		if err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			known, envInFlight = map[string]bool{}, false
			if err := lockCountdownChannelEnv(ctx, tx, string(env)); err != nil {
				return err
			}
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM countdown_channels WHERE environment = $1 AND channel_id IS NULL)`,
				string(env)).Scan(&envInFlight); err != nil {
				return err
			}
			if envInFlight {
				return nil
			}
			rows, err := tx.Query(ctx, `SELECT channel_id FROM countdown_channels WHERE environment = $1 AND channel_id IS NOT NULL`, string(env))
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
			return nil
		}); err != nil {
			return errors.Join(errs, fmt.Errorf("reconcile channels read known: %w", err))
		}
		if envInFlight {
			return errs
		}
		deleted := 0
		for _, id := range listed {
			if known[id] || deleted >= countdownSweepBatch {
				continue
			}
			dctx, dcancel := context.WithTimeout(ctx, countdownCallTimeout)
			res, err := bc.DeleteChannel(dctx, env, s.PushTopic, id)
			dcancel()
			if err == nil {
				deleted++
				errs = errors.Join(errs, s.countPushes(ctx, nil, "channel_calls", 1))
			}
			_ = res
		}
	}
	return errs
}
