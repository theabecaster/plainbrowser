package db

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// Advisory lock key spaces and registry for the entire server.
//
// PostgreSQL advisory locks live in two disjoint lock spaces (PostgreSQL
// documentation, "Explicit Locking — Advisory Locks"):
//
//   - Two-key form (objsubid = 2): pg_advisory_*lock(classid int4, objid int4).
//     Identified by (database, classid, objid, objsubid=2).
//   - Single-key form (objsubid = 1): pg_advisory_*lock(key bigint).
//     Identified by (database, key_hi, key_lo, objsubid=1).
//
// Because PostgreSQL uses different lock tags (objsubid = 1 vs objsubid = 2)
// for the two forms, a single-key bigint lock can NEVER collide with a two-key
// (int4, int4) lock. However, session-level (pg_advisory_lock) and
// transaction-level (pg_advisory_xact_lock) calls of the SAME form share the
// same lock tag space and WILL collide if given the same key.
//
// Rule for adding a new advisory lock:
//
//  1. Always use the two-key form with the next unused AdvisoryClass* constant
//     below, and acquire it through the helpers in this file (never raw
//     pg_advisory_* SQL outside this file).
//  2. Do not add new single-key locks; the single-key constants below exist
//     only to preserve existing deployed lock keys bit-for-bit.
//  3. Any SQL migration or trigger that calls pg_advisory_* directly in SQL
//     must reserve its class id here and note the migration file.
//
// Taken two-key class ids (objsubid = 2):
//
//   - 31031 (AdvisoryClassModLog): modevents (LockLogShared, ClearAccountLog),
//     xact shared/exclusive, objid = hashtext(account_uuid).
//   - 31032 (AdvisoryClassModFloor): modevents (LockFloor) AND RESERVED by SQL
//     migration 0032_mod_notices.sql (trigger mod_events_keep_rev hardcodes
//     pg_advisory_xact_lock(31032, 0)), xact exclusive, objid = 0.
//   - 31033 (AdvisoryClassSanction): auth (lockForSanction, deleted account
//     sanctions), xact exclusive, objid = hashtext(account_uuid).
//   - 31034 (AdvisoryClassOpsToken): ops (withOp, --op CLI write tokens),
//     session exclusive (pg_advisory_lock / pg_advisory_unlock),
//     objid = hashtext(token).
//   - 31035 (AdvisoryClassCountdownPublish): devices (withCountdownPublishLock
//     via WithSessionAdvisoryLock session exclusive; lockCountdownPublish xact
//     exclusive), objid = hashtext(countdown_key).
//   - 31036 (AdvisoryClassCountdownChannel): devices (lockCountdownChannelEnv),
//     xact exclusive, objid = hashtext(push_environment).
//
// Taken single-key values and prefixes (objsubid = 1, legacy — do not change):
//
//   - AdvisoryKeyMigrate (0x706c61696e6d6967, "plainmig"): db (Migrate),
//     session exclusive. Outside int32 range, so disjoint from hashtext().
//   - AdvisoryPrefixAppleSub ("apple-sub\x00"): auth (withSubLock), SHA-256
//     first 8 bytes of "apple-sub\x00" || env || "\x00" || sub, session exclusive.
//   - AdvisoryPrefixChallengeAddr ("challenge-address\x00"): auth
//     (storeChallenge), SHA-256 first 8 bytes of prefix || addrKey, xact exclusive.
//   - AdvisoryPrefixJob ("plain-job\x00"): jobs (runJob), SHA-256 first 8 bytes
//     of prefix || jobName, session try-lock / unlock.
//   - AdvisoryPrefixIdentity ("plain.identity\x00"): devices (lockIdentity,
//     lockIdentities) and auth (Plain Team sign-in, shared), SHA-256 first 8 bytes of prefix || accountID[16],
//     xact exclusive/shared.
//   - AdvisoryPrefixHistory ("history\x00"): devices (HandleHistoryPost,
//     HandleHistoryForget), SHA-256 first 8 bytes of prefix || accountID[16],
//     xact exclusive.
//   - AdvisoryPrefixSettings ("settings\x00"): devices (HandleSettingsPut),
//     SHA-256 first 8 bytes of prefix || accountID[16], xact exclusive.
//   - AdvisoryPrefixIdempotency ("idem\x00"): devices (idempotent), SHA-256
//     first 8 bytes of prefix || accountID[16] || keyID[16], xact try-lock.
//   - AdvisoryPrefixPushToken ("push_token:"): devices (HandlePutPush),
//     hashtextextended(prefix || token, 0), xact exclusive.
//   - AdvisoryPrefixActivityToken ("activity_token:"): devices (HandlePutPush),
//     hashtextextended(prefix || activityToken, 0), xact exclusive.
//   - AdvisoryPrefixRequestPush ("plain.request_push:"): devices (pushRequest),
//     hashtextextended(prefix || recipientUUID, 0), xact exclusive.
//   - AdvisoryKeyAutoHold ("plain-auto-hold"): comments (AutoHold),
//     hashtext(key) widened to bigint, xact exclusive.
//
// All single-key prefixes are distinct; SHA-256 prefixes are NUL-terminated
// and hashtextextended prefixes are colon-terminated.
const (
	AdvisoryClassModLog           int32 = 31031
	AdvisoryClassModFloor         int32 = 31032 // also hardcoded in migration 0032_mod_notices.sql
	AdvisoryClassSanction         int32 = 31033
	AdvisoryClassOpsToken         int32 = 31034
	AdvisoryClassCountdownPublish int32 = 31035
	AdvisoryClassCountdownChannel int32 = 31036
)

// Legacy single-key advisory lock constants and domain prefixes (objsubid = 1).
// Their numeric values and byte layouts are preserved unchanged for rolling-deploy
// compatibility. New locks must use the two-key AdvisoryClass* space above.
const (
	AdvisoryKeyMigrate int64 = 0x706c61696e6d6967 // "plainmig"

	AdvisoryPrefixAppleSub      = "apple-sub\x00"
	AdvisoryPrefixChallengeAddr = "challenge-address\x00"
	AdvisoryPrefixJob           = "plain-job\x00"
	AdvisoryPrefixIdentity      = "plain.identity\x00"
	AdvisoryPrefixHistory       = "history\x00"
	AdvisoryPrefixSettings      = "settings\x00"
	AdvisoryPrefixIdempotency   = "idem\x00"

	AdvisoryPrefixPushToken     = "push_token:"
	AdvisoryPrefixActivityToken = "activity_token:"
	AdvisoryPrefixRequestPush   = "plain.request_push:"

	AdvisoryKeyAutoHold = "plain-auto-hold"
)

// AdvisoryKey derives a legacy single-key bigint advisory lock key as the
// big-endian int64 of the first 8 bytes of SHA-256(prefix || parts...).
func AdvisoryKey(prefix string, parts ...[]byte) int64 {
	h := sha256.New()
	h.Write([]byte(prefix))
	for _, p := range parts {
		h.Write(p)
	}
	var sum [sha256.Size]byte
	h.Sum(sum[:0])
	return int64(binary.BigEndian.Uint64(sum[:8]))
}

// XactLock acquires a transaction-scoped exclusive two-key advisory lock for
// (class, hashtext(key)).
func XactLock(ctx context.Context, q Querier, class int32, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock($1, hashtext($2::text))`, class, key)
	return err
}

// XactLockShared acquires a transaction-scoped shared two-key advisory lock
// for (class, hashtext(key)).
func XactLockShared(ctx context.Context, q Querier, class int32, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock_shared($1, hashtext($2::text))`, class, key)
	return err
}

// XactLockID acquires a transaction-scoped exclusive two-key advisory lock for
// the explicit integer pair (class, id).
func XactLockID(ctx context.Context, q Querier, class, id int32) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock($1, $2)`, class, id)
	return err
}

// SessionLock acquires a session-scoped exclusive two-key advisory lock for
// (class, hashtext(key)) on q (which must be a dedicated connection).
func SessionLock(ctx context.Context, q Querier, class int32, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_lock($1, hashtext($2::text))`, class, key)
	return err
}

// SessionUnlock releases a session-scoped exclusive two-key advisory lock for
// (class, hashtext(key)) on q.
func SessionUnlock(ctx context.Context, q Querier, class int32, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_unlock($1, hashtext($2::text))`, class, key)
	return err
}

// sessionUnlockTimeout bounds unlocking and closing a discarded connection in
// WithSessionAdvisoryLock when the caller's context may already be done.
const sessionUnlockTimeout = 5 * time.Second

// WithSessionAdvisoryLock acquires a dedicated connection from pool, takes the
// session-scoped exclusive two-key advisory lock (class, hashtext(key)) on it,
// runs fn(conn), and unlocks before returning the connection.
//
// Because a PostgreSQL session advisory lock survives returning a connection to
// pgxpool, cleanup runs in a defer with context.WithoutCancel and a short
// timeout. If taking the lock fails, unlocking fails (or reports the lock was
// not held), fn panics, fn reports discard (for example, a child call context
// timed out or was cancelled while the lock was held), or ctx was cancelled or
// timed out while the lock was held, the connection is destroyed (Hijack +
// Close) rather than returned to the pool, while preserving fn's returned
// error (if any).
func WithSessionAdvisoryLock(ctx context.Context, pool *pgxpool.Pool, class int32, key string, fn func(conn *pgxpool.Conn) (discard bool, err error)) error {
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("db: session advisory lock: %w", err)
	}
	conn, err := pool.Acquire(ctx)
	if err != nil {
		return fmt.Errorf("db: session advisory lock acquire: %w", err)
	}
	if err := SessionLock(ctx, conn, class, key); err != nil {
		destroyConn(ctx, conn)
		return fmt.Errorf("db: session advisory lock: %w", err)
	}
	finished := false
	discard := false
	defer func() {
		uctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), sessionUnlockTimeout)
		unlocked, unlockErr := sessionUnlockChecked(uctx, conn, class, key)
		cancel()
		if unlockErr != nil || !unlocked || ctx.Err() != nil || discard || !finished {
			destroyConn(ctx, conn)
			return
		}
		conn.Release()
	}()
	discard, err = fn(conn)
	finished = true
	return err
}

func sessionUnlockChecked(ctx context.Context, q Querier, class int32, key string) (bool, error) {
	var unlocked bool
	err := q.QueryRow(ctx, `SELECT pg_advisory_unlock($1, hashtext($2::text))`, class, key).Scan(&unlocked)
	return unlocked, err
}

func destroyConn(ctx context.Context, conn *pgxpool.Conn) {
	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), sessionUnlockTimeout)
	defer cancel()
	raw := conn.Hijack()
	_ = raw.Close(cctx)
}

// XactLockKey acquires a transaction-scoped exclusive single-key advisory lock.
func XactLockKey(ctx context.Context, q Querier, key int64) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, key)
	return err
}

// XactLockKeyShared acquires a transaction-scoped shared single-key advisory lock.
func XactLockKeyShared(ctx context.Context, q Querier, key int64) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock_shared($1)`, key)
	return err
}

// XactLockKeysShared acquires transaction-scoped shared single-key advisory
// locks for every key in keys, in slice order, in one round trip.
func XactLockKeysShared(ctx context.Context, q Querier, keys []int64) error {
	if len(keys) == 0 {
		return nil
	}
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock_shared(k) FROM unnest($1::bigint[]) AS k`, keys)
	return err
}

// TryXactLockKey attempts to acquire a transaction-scoped exclusive single-key
// advisory lock without waiting.
func TryXactLockKey(ctx context.Context, q Querier, key int64) (bool, error) {
	var got bool
	err := q.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock($1)`, key).Scan(&got)
	return got, err
}

// XactLockText acquires a transaction-scoped exclusive single-key advisory lock
// keyed by PostgreSQL's 64-bit hashtextextended(key, 0).
func XactLockText(ctx context.Context, q Querier, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, key)
	return err
}

// XactLockText32 acquires a transaction-scoped exclusive single-key advisory
// lock keyed by PostgreSQL's 32-bit hashtext(key) widened to bigint.
func XactLockText32(ctx context.Context, q Querier, key string) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext($1))`, key)
	return err
}

// SessionLockKey acquires a session-scoped exclusive single-key advisory lock
// on q (which must be a dedicated connection).
func SessionLockKey(ctx context.Context, q Querier, key int64) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_lock($1)`, key)
	return err
}

// TrySessionLockKey attempts to acquire a session-scoped exclusive single-key
// advisory lock on q without waiting.
func TrySessionLockKey(ctx context.Context, q Querier, key int64) (bool, error) {
	var got bool
	err := q.QueryRow(ctx, `SELECT pg_try_advisory_lock($1)`, key).Scan(&got)
	return got, err
}

// SessionUnlockKey releases a session-scoped exclusive single-key advisory
// lock on q.
func SessionUnlockKey(ctx context.Context, q Querier, key int64) error {
	_, err := q.Exec(ctx, `SELECT pg_advisory_unlock($1)`, key)
	return err
}
