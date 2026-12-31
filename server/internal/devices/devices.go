// Package devices implements the wire's §4 and §6: account identity and
// device lists (hash chain, versions, rollback refusal), prekeys (upload,
// windows, retirement watermark), each device's queue with its numbers and
// acknowledgement, and the "device signed out" operation auth runs when a
// bound session ends.
package devices

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Service is the devices layer.
type Service struct {
	Pool  *pgxpool.Pool
	Clock clock.Clock
	Log   *slog.Logger
	Auth  *auth.Service

	// Hub fans notifications out to the open event streams; Shutdown ends
	// when the server begins to stop. Stream holds the stream's timings.
	// Push sends notifications; nil: none are sent and the jobs wait.
	// PushTopic is the environment's bundle id.
	Push      apns.Sender
	PushTopic string
	// ClaimsDelete is site claims' Delete Account step (claims.DeleteAccountTx),
	// run after Site Comments'. Nil: none.
	ClaimsDelete   func(ctx context.Context, tx pgx.Tx, account ids.ID) error
	pushAuthFailed atomic.Bool
	// JoinBase is the web origin of invite links ("https://plainbrowser.com");
	// a link is JoinBase + "/join#" + code.
	JoinBase string
	// Bucket is the object store for attachments.
	Bucket bucket.Store
	// StorageBudget caps the attachment bytes the bucket holds at once
	// (wire §9). 0: no cap.
	StorageBudget int64
	parts         partBodies
	// PartsWhole is called when an upload's last part is in (the assemble
	// job's wake), PartsDone when its parts can go. Neither blocks. Nil: nothing.
	PartsWhole func()
	PartsDone  func()
	Assembly   AssemblyTimes

	assembleFailed failedAssemblies

	Hub      *Hub
	Shutdown context.Context
	Stream   StreamConfig
	// History caps the history log's size (zero: the defaults, history_log.go).
	History HistoryCaps
	// Broadcast manages channels and sends on them. Nil: Push's, when it
	// implements apns.Broadcaster.
	Broadcast apns.Broadcaster
	// OnReplaced runs after an account-key replacement commits (it wakes
	// the start_fresh_mail job); nil: nothing.
	OnReplaced func()
	// ReportStored is called after a report commits (the alert job's
	// wake). It must not block. Nil: nothing.
	ReportStored func()
	// CountdownPublishConcurrency caps how many countdown publish calls may
	// hold a session advisory lock (and pooled DB connection) across an
	// outside APNs call at once. Zero defaults to max(1, min(poolMax/4, poolMax-2))
	// and runtime clamping never exceeds poolMax-2 (for poolMax > 2) so the
	// scheduler's job-lock connection plus at least one normal query keep
	// headroom.
	CountdownPublishConcurrency int
	countdownPublishSemOnce     sync.Once
	countdownPublishSem         chan struct{}
	// countdownStartBeforeTargets, when set by internal tests, runs right
	// before runCountdownStart's per-target publish loop (outside any publish
	// lock).
	countdownStartBeforeTargets func(ctx context.Context, key string)
	// countdownPurgeBeforeSend, when set by internal tests, runs after
	// runCountdownPurge reads the channel row and before entering its
	// publish-locked calls (outside any publish lock).
	countdownPurgeBeforeSend func(ctx context.Context, chanID int64)
	// countdownCallTimeoutOverride, when > 0 in internal tests, overrides
	// countdownCallTimeout for outside APNs calls.
	countdownCallTimeoutOverride time.Duration
	// countdownPutPushAfterRowLock, when set by internal tests, runs inside
	// HandlePutPush's transaction right after locking affected countdowns rows.
	countdownPutPushAfterRowLock func(ctx context.Context, keys []string)
	// countdownPutPushSkipUnlockedCheck, when set by internal tests, skips
	// HandlePutPush's post-update hasUnlockedTargetCountdowns restart check so
	// tests can isolate lockTargetCountdownsForDevices from its secondary
	// restart defence.
	countdownPutPushSkipUnlockedCheck bool
	// countdownStartAfterRowLock, when set by internal tests, runs inside
	// sendCountdownStartOne's fence transaction right after locking the
	// countdowns row FOR UPDATE.
	countdownStartAfterRowLock func(ctx context.Context, key string)
	// countdownStartBeforePreliminaryOutcome, when set by internal tests, runs
	// right before runCountdownStart records preliminary triage outcomes
	// ('ineligible', 'no_token', 'no_tag').
	countdownStartBeforePreliminaryOutcome func(ctx context.Context, key string)
	// countdownStartBeforeRejectOutcome, when set by internal tests, runs
	// right before recording a non-retryable channel refusal outcome in
	// runCountdownStart.
	countdownStartBeforeRejectOutcome func(ctx context.Context, key string)
}

var b64 = base64.RawURLEncoding.Strict()

// B64 is a base64url value without padding (wire §3).
type B64 []byte

// UnmarshalText decodes strictly.
func (b *B64) UnmarshalText(text []byte) error {
	out, err := b64.DecodeString(string(text))
	if err != nil {
		return err
	}
	*b = out
	return nil
}

// MarshalText encodes without padding.
func (b B64) MarshalText() ([]byte, error) { return []byte(b64.EncodeToString(b)), nil }

// Signed is a signed object on the wire: {dl, sig} or {pk, sig}.
type SignedList struct {
	DL  B64 `json:"dl"`
	Sig B64 `json:"sig"`
}

// SignedPrekey is {pk, sig}.
type SignedPrekey struct {
	PK  B64 `json:"pk"`
	Sig B64 `json:"sig"`
}

// Refusals of wire §4 (all 400 unless stated).
func bad(code string) *httpx.Error { return httpx.E(http.StatusBadRequest, code, code) }

var (
	errBadSignature   = bad("bad_signature")
	errBadVersion     = bad("bad_version")
	errBadWindow      = bad("bad_window")
	errDeviceReused   = bad("device_id_reused")
	errTooManyDevices = bad("too_many_devices")
	errClockAhead     = bad("clock_ahead")
	errAckAhead       = bad("ack_ahead")
	errIdentityExists = httpx.E(http.StatusConflict, "identity_exists", "the account already has a key")
)

const (
	clockSkew       = 10 * time.Minute
	maxPrekeyUpload = 10
)

func (s *Service) now() time.Time { return s.Clock.Now() }

// versionConflict is 409 version_conflict with the current list.
func versionConflict(dl, sig []byte) *httpx.Error {
	return httpx.E(http.StatusConflict, "version_conflict", "the list is not the next version").
		With("list", SignedList{DL: dl, Sig: sig})
}

// identity is an account_identity row.
type identity struct {
	Key     []byte
	Version uint64
	Hash    []byte
	Deleted bool
}

// lockIdentity takes lock 3 on the account's identity row: FOR UPDATE to
// publish, FOR SHARE to read lists and dormancy. nil: no identity yet.
//
// An account without an identity yet has no row to lock, so lock 3 is, for
// every account, an advisory lock on its id first (shared to read,
// exclusive to publish), then the row. That serializes a first enrollment
// with a commit that adds the account to a conversation.
func lockIdentity(ctx context.Context, tx pgx.Tx, account ids.ID, forUpdate bool) (*identity, error) {
	mode := " FOR SHARE"
	var err error
	if forUpdate {
		mode = " FOR UPDATE"
		err = db.XactLockKey(ctx, tx, identityGate(account))
	} else {
		err = db.XactLockKeyShared(ctx, tx, identityGate(account))
	}
	if err != nil {
		return nil, err
	}
	var id identity
	var version int64
	err = tx.QueryRow(ctx, `SELECT account_key, list_version, list_hash, deleted_at IS NOT NULL
		FROM account_identity WHERE account_id = $1`+mode, account).Scan(&id.Key, &version, &id.Hash, &id.Deleted)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	id.Version = uint64(version)
	return &id, err
}

// identityGate is the advisory lock key of an account's lock 3.
func identityGate(account ids.ID) int64 {
	return db.AdvisoryKey(db.AdvisoryPrefixIdentity, account[:])
}

func currentList(ctx context.Context, q db.Querier, account ids.ID, version uint64) (dl, sig []byte, err error) {
	err = q.QueryRow(ctx, `SELECT dl, sig FROM device_lists WHERE account_id = $1 AND version = $2`, account, int64(version)).Scan(&dl, &sig)
	return dl, sig, err
}

// publishKind says which endpoint is publishing.
type publishKind int

const (
	publishIdentity publishKind = iota // POST /v1/account/identity
	publishEnroll                      // POST /v1/devices
	publishReplace                     // POST /v1/account/identity/replace
	publishUpdate                      // PUT /v1/account/devices
)

type publication struct {
	kind       publishKind
	sess       *auth.Session
	deviceID   ids.ID // the enrolling device (not publishUpdate)
	accountKey []byte // identity and replace
	list       SignedList
	prekeys    []SignedPrekey
	ended      []string // replace: proof for one more (replaceAllowed)
}

// deviceCountOffset is where DL's device count sits: label, account id,
// account key, version, prev_hash, issued_at.
const deviceCountOffset = 1 + 19 + 16 + 32 + 8 + 32 + 8

// publish runs protocol §5 "Publishing" and wire §4 in tx. It returns the
// new version.
func (s *Service) publish(ctx context.Context, tx pgx.Tx, p publication, now time.Time) (uint64, error) {
	if len(p.list.DL) > deviceCountOffset && p.list.DL[deviceCountOffset] > protocol.MaxDevices {
		return 0, errTooManyDevices
	}
	l, err := protocol.ParseDeviceList(p.list.DL)
	if err != nil {
		return 0, httpx.ErrMalformed
	}
	account := p.sess.Account
	if l.Account != account {
		return 0, httpx.ErrForbidden
	}
	if !protocol.VerifyDeviceList(l, p.list.DL, p.list.Sig) {
		return 0, errBadSignature
	}
	// Lock 3, then recheck the caller under it.
	id, err := lockIdentity(ctx, tx, account, true)
	if err != nil {
		return 0, err
	}
	if err := auth.SessionStillLive(ctx, tx, p.sess, now); err != nil {
		return 0, err
	}
	if id != nil && id.Deleted {
		return 0, httpx.ErrSessionInvalid
	}

	// extra: this Start Fresh is the one more a day (replaceAllowed).
	var extra bool

	// 1. The signing key.
	switch p.kind {
	case publishIdentity:
		if id != nil {
			return 0, errIdentityExists
		}
		if string(p.accountKey) != string(l.AccountKey[:]) {
			return 0, errBadSignature
		}
	case publishReplace:
		if id == nil {
			return 0, httpx.ErrNotFound
		}
		if string(p.accountKey) != string(l.AccountKey[:]) || string(l.AccountKey[:]) == string(id.Key) {
			return 0, errBadSignature
		}
	default:
		if id == nil {
			return 0, httpx.ErrNotFound
		}
		if string(l.AccountKey[:]) != string(id.Key) {
			return 0, errBadSignature
		}
	}
	// A retired key signs nothing ever again, for any account.
	var retired bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM retired_account_keys WHERE account_key = $1)`, l.AccountKey[:]).Scan(&retired); err != nil {
		return 0, err
	}
	if retired {
		return 0, errBadSignature
	}

	// 2. Version and prev_hash: compare-and-set.
	var old *protocol.DeviceList
	if id == nil {
		if l.Version != 1 {
			return 0, errBadVersion
		}
	} else {
		dl, sig, err := currentList(ctx, tx, account, id.Version)
		if err != nil {
			return 0, err
		}
		if l.Version != id.Version+1 || string(l.PrevHash[:]) != string(id.Hash) {
			return 0, versionConflict(dl, sig)
		}
		if old, err = protocol.ParseDeviceList(dl); err != nil {
			return 0, err
		}
	}
	// 3. issued_at within 10 minutes of server time.
	issued := time.UnixMilli(int64(l.IssuedAt))
	if issued.After(now.Add(clockSkew)) || issued.Before(now.Add(-clockSkew)) {
		return 0, errClockAhead
	}

	// 4, 5. Kept devices keep their key and added_in; new ones are added in
	// this version, with ids no device row of any account ever held.
	var added, removed []ids.ID
	for _, d := range l.Devices {
		var prev protocol.Device
		kept := false
		if old != nil {
			prev, kept = old.Device(d.ID)
		}
		if kept {
			if prev.Key != d.Key || prev.AddedIn != d.AddedIn {
				return 0, errBadVersion
			}
			continue
		}
		if d.AddedIn != l.Version {
			return 0, errBadVersion
		}
		added = append(added, d.ID)
	}
	if old != nil {
		for _, d := range old.Devices {
			if _, ok := l.Device(d.ID); !ok {
				removed = append(removed, d.ID)
			}
		}
	}
	if len(added) > 0 {
		var reused bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices WHERE device_id = ANY($1))`, added).Scan(&reused); err != nil {
			return 0, err
		}
		if reused {
			return 0, errDeviceReused
		}
	}

	// 6. Who may publish what.
	removesOwn := false
	if p.sess.Device != nil {
		for _, d := range removed {
			if d == *p.sess.Device {
				removesOwn = true
			}
		}
	}
	moveSession, bindSession := false, false
	switch p.kind {
	case publishIdentity:
		// Version 1, this device only; an unbound session.
		if p.sess.Bound() || len(l.Devices) != 1 || l.Devices[0].ID != p.deviceID {
			return 0, httpx.ErrForbidden
		}
		bindSession = true
	case publishEnroll:
		// The device it enrolls is the one new device of the list. A bound
		// session may enroll only when the list removes its own device.
		if len(added) != 1 || added[0] != p.deviceID {
			return 0, httpx.ErrForbidden
		}
		if p.sess.Bound() {
			if !removesOwn {
				return 0, httpx.ErrForbidden
			}
			moveSession = true
		} else {
			bindSession = true
		}
	case publishReplace:
		// One device with a new id and key; every device of the old list
		// goes, the replacing phone's old id included.
		if len(l.Devices) != 1 || len(added) != 1 || added[0] != p.deviceID {
			return 0, errBadVersion
		}
		// The daily limit is checked before the grant is spent, so a
		// refusal leaves the re-authentication for tomorrow's try.
		if extra, err = replaceAllowed(ctx, tx, account, p.ended, now); err != nil {
			return 0, err
		}
		if err := auth.ConsumeReauth(ctx, tx, p.sess.ID, account, now); err != nil {
			return 0, err
		}
		if p.sess.Bound() {
			moveSession = true
		} else {
			bindSession = true
		}
	case publishUpdate:
		// A bound device changes the list: it stays in it, unless the change
		// removes exactly that device (Sign Out with the account key).
		if len(added) != 0 {
			return 0, httpx.ErrForbidden
		}
		if _, in := l.Device(*p.sess.Device); !in {
			if !(len(removed) == 1 && removesOwn) {
				return 0, httpx.ErrForbidden
			}
		}
	}

	// The whole lock set of the change, once and in order: lock 4 on the
	// removed devices' prekeys, then lock 5 on every queue it touches (the
	// removed devices' and the audience's), sorted together.
	audience, err := s.audienceOf(ctx, tx, account)
	if err != nil {
		return 0, err
	}
	// Plain Team's greeting (team.go): the first identity only. Its queues
	// join the change's lock set.
	locked := audience
	greet, greetTo := false, []ids.ID(nil)
	if p.kind == publishIdentity {
		if greet, greetTo, err = s.greetPlan(ctx, tx, account, now); err != nil {
			return 0, err
		}
		locked = append(append([]ids.ID(nil), audience...), greetTo...)
	}
	if len(removed) > 0 {
		sorted := append([]ids.ID(nil), removed...)
		sortIDs(sorted)
		if _, err := tx.Exec(ctx, `SELECT 1 FROM prekeys WHERE device_id = ANY($1) ORDER BY device_id, prekey_id FOR UPDATE`, sorted); err != nil {
			return 0, err
		}
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, locked); err != nil {
		return 0, err
	}
	// The change. Removed devices are revoked at once: sessions, push
	// tokens, prekeys and queue rows.
	if err := s.endDevices(ctx, tx, removed, "removed_at", now); err != nil {
		return 0, err
	}
	keep := ids.Nil
	if moveSession {
		keep = p.sess.ID
	}
	if !(p.kind == publishUpdate && removesOwn) {
		// A device that removes itself (Sign Out with the account key) is
		// revoked at once like any removed device, its own session
		// included: its Sign Out call then finds the session gone.
		keep = p.sess.ID
	}
	// The phones that lose their place learn why (auth §7.6): replaced by a
	// new account key, or removed by a list change.
	reason := auth.EndRemoved
	if p.kind == publishReplace {
		reason = auth.EndReplaced
	}
	if err := auth.EndDeviceSessions(ctx, tx, removed, keep, reason, now); err != nil {
		return 0, err
	}
	if p.kind == publishReplace {
		// A replacement ends every other session of the account, unbound
		// ones too (a phone still setting up, a sign-in elsewhere), so a
		// recovery is clean (key-recovery-design §7.1). The account's
		// address hears of it once (§0.2).
		if err := auth.EndOtherSessions(ctx, tx, account, p.sess.ID, auth.EndReplaced, now); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO start_fresh_mail (account_id, started_at) VALUES ($1, $2)
			ON CONFLICT DO NOTHING`, account, now); err != nil {
			return 0, err
		}
		// Joins wait for the old key: none can be answered any more.
		if _, err := tx.Exec(ctx, `DELETE FROM device_joins WHERE account_id = $1`, account); err != nil {
			return 0, err
		}
	}
	hash := protocol.ListHash(p.list.DL, p.list.Sig)
	if _, err := tx.Exec(ctx, `INSERT INTO device_lists (account_id, version, dl, sig, published_at) VALUES ($1, $2, $3, $4, $5)`,
		account, int64(l.Version), []byte(p.list.DL), []byte(p.list.Sig), now); err != nil {
		return 0, err
	}
	if id == nil {
		_, err = tx.Exec(ctx, `INSERT INTO account_identity (account_id, account_key, list_version, list_hash) VALUES ($1, $2, $3, $4)`,
			account, l.AccountKey[:], int64(l.Version), hash[:])
	} else {
		if p.kind == publishReplace {
			if _, err := tx.Exec(ctx, `INSERT INTO retired_account_keys (account_key, account_id, retired_at, extra) VALUES ($1, $2, $3, $4)
				ON CONFLICT DO NOTHING`, id.Key, account, now, extra); err != nil {
				return 0, err
			}
		}
		_, err = tx.Exec(ctx, `UPDATE account_identity SET account_key = $2, list_version = $3, list_hash = $4 WHERE account_id = $1`,
			account, l.AccountKey[:], int64(l.Version), hash[:])
	}
	if err != nil {
		if db.IsUnique(err, "") {
			return 0, errIdentityExists
		}
		return 0, err
	}
	for _, d := range l.Devices {
		isNew := false
		for _, a := range added {
			isNew = isNew || a == d.ID
		}
		if !isNew {
			continue
		}
		if _, err := tx.Exec(ctx, `INSERT INTO devices (device_id, account_id, device_key, added_in) VALUES ($1, $2, $3, $4)`,
			d.ID, account, d.Key[:], int64(d.AddedIn)); err != nil {
			if db.IsUnique(err, "") {
				return 0, errDeviceReused
			}
			return 0, err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO device_queues (device_id, account_id) VALUES ($1, $2)`, d.ID, account); err != nil {
			return 0, err
		}
	}
	// The session follows the device.
	switch {
	case bindSession:
		if err := auth.BindSession(ctx, tx, p.sess.ID, p.deviceID, now); err != nil {
			return 0, err
		}
		// A device that came in by a code is in: its joins end.
		if err := endSessionJoins(ctx, tx, account, p.sess.ID); err != nil {
			return 0, err
		}
	case moveSession:
		if err := auth.MoveSession(ctx, tx, p.sess.ID, p.deviceID, now); err != nil {
			return 0, err
		}
	}
	// The enrolling device's prekeys.
	if p.kind != publishUpdate {
		dev, _ := l.Device(p.deviceID)
		if _, err := s.storePrekeys(ctx, tx, account, dev, l.Version, p.prekeys, now); err != nil {
			return 0, err
		}
	}
	// The list reaches the account's own remaining devices and every device
	// of every account that shares a conversation with it.
	// Not the device that published it: it holds the list already.
	self := p.deviceID
	if p.kind == publishUpdate {
		self = *p.sess.Device
	}
	targets := audience[:0]
	for _, d := range audience {
		if d != self {
			targets = append(targets, d)
		}
	}
	if err := s.Enqueue(ctx, tx, targets, Row{Kind: "device_list", At: now, Body: map[string]any{
		"account_id": account, "list": p.list}}); err != nil {
		return 0, err
	}
	// Bootstrap: the head commit of every conversation of the account goes
	// to the new device (protocol §10).
	if p.kind != publishUpdate {
		if err := s.enqueueHeads(ctx, tx, account, p.deviceID, now); err != nil {
			return 0, err
		}
	}
	if greet {
		if _, err := s.greet(ctx, tx, account, greetTo, "identity", now); err != nil {
			return 0, err
		}
	}
	return l.Version, nil
}

// endDevices revokes devices: prekeys retired with the watermark, push
// token and queue deleted. column is removed_at (a list removed them) or
// signed_out_at (their session ended).
func (s *Service) endDevices(ctx context.Context, tx pgx.Tx, devices []ids.ID, column string, now time.Time) error {
	return s.endDevicesOpts(ctx, tx, devices, column, now, true)
}

func (s *Service) endDevicesOpts(ctx context.Context, tx pgx.Tx, devices []ids.ID, column string, now time.Time, lockCountdowns bool) error {
	if len(devices) == 0 {
		return nil
	}
	sorted := append([]ids.ID(nil), devices...)
	sortIDs(sorted)
	// Lock 4 (prekeys), then lock 5 (queues), each by ascending id.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM prekeys WHERE device_id = ANY($1) ORDER BY device_id, prekey_id FOR UPDATE`, sorted); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, sorted); err != nil {
		return err
	}
	if lockCountdowns {
		// Plan §13.5 "The start's fence": lock affected countdowns rows in
		// ascending key order before clearing devices' tokens or marking them
		// signed out/removed.
		if _, err := lockTargetCountdownsForDevices(ctx, tx, sorted); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(ctx, `UPDATE prekeys p SET retired_at = $2,
			watermark = coalesce((SELECT last_q FROM device_queues q WHERE q.device_id = p.device_id), 0)
		WHERE p.device_id = ANY($1) AND p.retired_at IS NULL`, sorted, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM queue_rows WHERE device_id = ANY($1)`, sorted); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM device_queues WHERE device_id = ANY($1)`, sorted); err != nil {
		return err
	}
	// Its pushes, its sound reservations and its read positions go with it.
	for _, q := range []string{
		`DELETE FROM push_jobs WHERE device_id = ANY($1)`,
		`DELETE FROM push_rows WHERE device_id = ANY($1)`,
		`DELETE FROM device_reads WHERE device_id = ANY($1)`,
		`DELETE FROM visible WHERE device_id = ANY($1)`,
	} {
		if _, err := tx.Exec(ctx, q, sorted); err != nil {
			return err
		}
	}
	set := `signed_out_at = coalesce(signed_out_at, $2)`
	if column == "removed_at" {
		set = `removed_at = $2, in_list = false`
	}
	_, err := tx.Exec(ctx, `UPDATE devices SET `+set+`, push_token = NULL, push_environment = NULL, push_secret = NULL,
		activity_token = NULL, activity_token_at = NULL, activity_tag = NULL WHERE device_id = ANY($1)`, sorted, now)
	return err
}

func sortIDs(list []ids.ID) {
	sort.Slice(list, func(i, j int) bool { return string(list[i][:]) < string(list[j][:]) })
}

// audienceOf returns the live devices that learn of the account's list:
// its own, and those of every account sharing a conversation with it.
func (s *Service) audienceOf(ctx context.Context, tx pgx.Tx, account ids.ID) ([]ids.ID, error) {
	rows, err := tx.Query(ctx, `SELECT device_id FROM device_queues WHERE account_id = $1
		UNION
		SELECT q.device_id FROM conversation_members mine
		JOIN conversation_members theirs ON theirs.conversation_id = mine.conversation_id
		JOIN device_queues q ON q.account_id = theirs.account_id
		WHERE mine.account_id = $1`, account)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// enqueueHeads queues each of the account's conversations' head commit to
// one device.
func (s *Service) enqueueHeads(ctx context.Context, tx pgx.Tx, account, device ids.ID, now time.Time) error {
	rows, err := tx.Query(ctx, `SELECT c.id, k.seq, k.commit, k.sig FROM conversation_members m
		JOIN conversations c ON c.id = m.conversation_id
		JOIN commits k ON k.conversation_id = c.id AND k.version = c.membership_version
		WHERE m.account_id = $1 ORDER BY c.id`, account)
	if err != nil {
		return err
	}
	type head struct {
		conv        ids.ID
		seq         int64
		commit, sig []byte
	}
	heads, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (head, error) {
		var h head
		return h, r.Scan(&h.conv, &h.seq, &h.commit, &h.sig)
	})
	if err != nil {
		return err
	}
	for _, h := range heads {
		conv, seq := h.conv, h.seq
		if err := s.Enqueue(ctx, tx, []ids.ID{device}, Row{Kind: "commit", At: now, Conversation: &conv, Seq: &seq,
			Body: map[string]any{"commit": B64(h.commit), "sig": B64(h.sig)}}); err != nil {
			return err
		}
	}
	return nil
}

// storePrekeys checks and stores signed prekeys of one device (protocol
// §7 rule 2): signature, owner, the 7-day window, no overlap with another
// stored window of the device. An identical prekey is a no-op. It returns
// how many windows lie ahead.
func (s *Service) storePrekeys(ctx context.Context, tx pgx.Tx, account ids.ID, dev protocol.Device, listVersion uint64, prekeys []SignedPrekey, now time.Time) (int, error) {
	if len(prekeys) < 1 || len(prekeys) > maxPrekeyUpload {
		return 0, httpx.ErrMalformed
	}
	// Lock 4: the device's prekey rows, so two uploads cannot both pass the
	// overlap check.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM prekeys WHERE device_id = $1 ORDER BY prekey_id FOR UPDATE`, dev.ID); err != nil {
		return 0, err
	}
	for _, sp := range prekeys {
		pk, err := protocol.ParsePrekey(sp.PK)
		if errors.Is(err, protocol.ErrBadWindow) {
			return 0, errBadWindow
		}
		if err != nil {
			return 0, httpx.ErrMalformed
		}
		if pk.Account != account || pk.Device != dev.ID {
			return 0, httpx.ErrForbidden
		}
		if !protocol.VerifyPrekey(dev.Key, sp.PK, sp.Sig) {
			return 0, errBadSignature
		}
		if pk.ListVersion > listVersion {
			return 0, errBadVersion
		}
		id := pk.ID()
		var same bool
		err = tx.QueryRow(ctx, `SELECT pk = $3 FROM prekeys WHERE device_id = $1 AND prekey_id = $2`, dev.ID, id[:], []byte(sp.PK)).Scan(&same)
		if err == nil {
			if same {
				continue // identical to a stored one: a no-op
			}
			return 0, errBadWindow
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return 0, err
		}
		var overlaps bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM prekeys WHERE device_id = $1 AND not_before < $3 AND not_after > $2)`,
			dev.ID, int64(pk.NotBefore), int64(pk.NotAfter)).Scan(&overlaps); err != nil {
			return 0, err
		}
		if overlaps {
			return 0, errBadWindow
		}
		if _, err := tx.Exec(ctx, `INSERT INTO prekeys (device_id, prekey_id, account_id, pk, sig, not_before, not_after)
			VALUES ($1, $2, $3, $4, $5, $6, $7)`, dev.ID, id[:], account, []byte(sp.PK), []byte(sp.Sig), int64(pk.NotBefore), int64(pk.NotAfter)); err != nil {
			return 0, err
		}
	}
	var ahead int
	err := tx.QueryRow(ctx, `SELECT count(*) FROM prekeys WHERE device_id = $1 AND retired_at IS NULL AND not_after > $2`,
		dev.ID, now.UnixMilli()).Scan(&ahead)
	return ahead, err
}

// Row is a queue row to insert. Body holds the kind's members other than
// q, at, kind, conversation_id and seq.
type Row struct {
	Kind         string
	At           time.Time
	Conversation *ids.ID
	Seq          *int64
	Sender       *ids.ID
	Body         map[string]any
}

// Enqueue appends row to each device's queue: lock 5 on every counter in
// ascending device id order, the next number from each, the rows, and
// NOTIFY queue per device. Because each counter stays locked until commit,
// a queue's numbers become visible in increasing order with no gaps. A
// device without a queue (signed out or removed) gets nothing.
func (s *Service) Enqueue(ctx context.Context, tx pgx.Tx, devices []ids.ID, row Row) error {
	_, err := s.enqueue(ctx, tx, devices, row)
	return err
}

// enqueue is Enqueue, returning each device's queue number of the row.
func (s *Service) enqueue(ctx context.Context, tx pgx.Tx, devices []ids.ID, row Row) (map[ids.ID]int64, error) {
	numbers := map[ids.ID]int64{}
	if len(devices) == 0 {
		return numbers, nil
	}
	sorted := append([]ids.ID(nil), devices...)
	sortIDs(sorted)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, sorted); err != nil {
		return nil, err
	}
	body, err := json.Marshal(row.Body)
	if err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `WITH n AS (
			UPDATE device_queues SET last_q = last_q + 1 WHERE device_id = ANY($1) RETURNING device_id, last_q)
		INSERT INTO queue_rows (device_id, q, kind, at, conversation_id, seq, sender_account, body)
		SELECT device_id, last_q, $2, $3, $4, $5, $6, $7::jsonb FROM n RETURNING device_id, q`,
		sorted, row.Kind, row.At, row.Conversation, row.Seq, row.Sender, string(body))
	if err != nil {
		return nil, err
	}
	var d ids.ID
	var q int64
	if _, err := pgx.ForEachRow(rows, []any{&d, &q}, func() error {
		numbers[d] = q
		return nil
	}); err != nil {
		return nil, err
	}
	if len(numbers) > 0 {
		notify := make([]string, 0, len(numbers))
		for d := range numbers {
			notify = append(notify, d.String())
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('queue', d) FROM unnest($1::text[]) AS d`, notify); err != nil {
			return nil, err
		}
	}
	return numbers, nil
}

// enqueueItem is one per-device body for enqueueMany.
type enqueueItem struct {
	Device ids.ID
	Body   map[string]any
}

// enqueueMany appends one row with a per-device body to each distinct
// device's queue, sharing Kind, At, Conversation, Seq and Sender. Lock 5
// is taken in ascending device id order.
func (s *Service) enqueueMany(ctx context.Context, tx pgx.Tx, meta Row, items []enqueueItem) (map[ids.ID]int64, error) {
	numbers := map[ids.ID]int64{}
	if len(items) == 0 {
		return numbers, nil
	}
	sorted := append([]enqueueItem(nil), items...)
	sort.Slice(sorted, func(i, j int) bool { return string(sorted[i].Device[:]) < string(sorted[j].Device[:]) })
	devs := make([]ids.ID, len(sorted))
	bodies := make([]string, len(sorted))
	for i, it := range sorted {
		raw, err := json.Marshal(it.Body)
		if err != nil {
			return nil, err
		}
		devs[i] = it.Device
		bodies[i] = string(raw)
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, devs); err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `WITH pairs AS (
			SELECT device_id, body FROM unnest($1::uuid[], $2::text[]) AS t(device_id, body)),
		n AS (
			UPDATE device_queues dq SET last_q = dq.last_q + 1 FROM pairs p
			WHERE dq.device_id = p.device_id RETURNING dq.device_id, dq.last_q, p.body)
		INSERT INTO queue_rows (device_id, q, kind, at, conversation_id, seq, sender_account, body)
		SELECT device_id, last_q, $3, $4, $5, $6, $7, body::jsonb FROM n
		RETURNING device_id, q`,
		devs, bodies, meta.Kind, meta.At, meta.Conversation, meta.Seq, meta.Sender)
	if err != nil {
		return nil, err
	}
	var d ids.ID
	var q int64
	if _, err := pgx.ForEachRow(rows, []any{&d, &q}, func() error {
		numbers[d] = q
		return nil
	}); err != nil {
		return nil, err
	}
	if len(numbers) > 0 {
		notify := make([]string, 0, len(numbers))
		for d := range numbers {
			notify = append(notify, d.String())
		}
		if _, err := tx.Exec(ctx, `SELECT pg_notify('queue', d) FROM unnest($1::text[]) AS d`, notify); err != nil {
			return nil, err
		}
	}
	return numbers, nil
}

// DevicesSignedOut implements auth.Hooks: the wire's "device signed out"
// (§4), in the transaction that ended the device's bound session. Its
// prekeys are retired, it is dormant for good, its push token and queue
// are deleted. The device id stays in the list until a list removes it.
func (s *Service) DevicesSignedOut(ctx context.Context, tx pgx.Tx, account ids.ID, devices []ids.ID, now time.Time) error {
	// Lock 3 first, in the wire's order.
	if _, err := lockIdentity(ctx, tx, account, true); err != nil {
		return err
	}
	// endDevices takes lock 4 for the whole set, then lock 5 for the whole
	// set, each sorted.
	return s.endDevices(ctx, tx, devices, "signed_out_at", now)
}

// PreserveForReports implements auth.Hooks (moderation 7.5): when an
// account that an open report names deletes itself, its tombstone tags are
// kept as a pending case, so a ban can still stand on that report.
func (s *Service) PreserveForReports(ctx context.Context, tx pgx.Tx, account ids.ID, tags [][]byte, handleTag []byte, now time.Time) error {
	var open bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM reports WHERE state = 'open' AND reported @> ARRAY[$1]::uuid[])`, account).Scan(&open); err != nil {
		return err
	}
	if !open {
		// An open comment report naming the account counts the same.
		var err error
		if open, err = comments.OpenReportNames(ctx, tx, account); err != nil || !open {
			return err
		}
	}
	if tags == nil {
		tags = [][]byte{} // an account without a sign-in method: an empty list, not NULL
	}
	// The handle only as its keyed hash (review round 2): never the text.
	_, err := tx.Exec(ctx, `INSERT INTO pending_cases (account_id, tags, handle, handle_tag, created_at) VALUES ($1, $2, NULL, $3, $4)
		ON CONFLICT (account_id) DO UPDATE SET tags = $2, handle = NULL, handle_tag = $3`, account, tags, handleTag, now)
	return err
}

// DeleteAccountData implements auth.Hooks: operations 5.1's step for the
// tables this layer owns.
func (s *Service) DeleteAccountData(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	// Locks in the wire's order: guard (1), identity (3), prekeys (4), own
	// queues (5). No conversation row is taken.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account); err != nil {
		return err
	}
	if _, err := lockIdentity(ctx, tx, account, true); err != nil {
		return err
	}
	rows, err := tx.Query(ctx, `SELECT device_id FROM devices WHERE account_id = $1 ORDER BY device_id`, account)
	if err != nil {
		return err
	}
	own, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	// Lock 5 on its own queues only, in id order (operations 5.1). The
	// account_deleted rows for everyone who shared a conversation with it
	// go out after the commit, in finish_deletes (NotifyDeletes), so this
	// transaction never holds other people's queues.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM prekeys WHERE device_id = ANY($1) ORDER BY device_id, prekey_id FOR UPDATE`, own); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, own); err != nil {
		return err
	}
	// Countdowns (plan §5.3, §13.5 row 9 & "The start's fence", P10): lock
	// channel -> publish -> countdowns (both sender and own target keys in one
	// ascending key order) -> countdown_channels before endDevices updates the
	// account's devices rows, so no lock order inversion occurs.
	if err := deleteAccountCountdownsWithTargets(ctx, tx, account, own, now); err != nil {
		return err
	}
	if err := s.endDevicesOpts(ctx, tx, own, "signed_out_at", now, false); err != nil {
		return err
	}
	// Plain Team never greets a deleted account (team.go): its queued rows
	// are voided and its greeting row goes with its data.
	if err := auth.CancelTeamGreeting(ctx, tx, s.team(), account, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM team_greetings WHERE account_id = $1`, account); err != nil {
		return err
	}
	// Withdraw what it sent: every envelope row it sent that still sits in
	// another device's queue becomes a void row in place. It keeps q and
	// at, so no queue number disappears.
	if _, err := tx.Exec(ctx, `UPDATE queue_rows SET kind = 'void', body = '{}'::jsonb, conversation_id = NULL, seq = NULL, sender_account = NULL
		WHERE sender_account = $1 AND kind = 'envelope'`, account); err != nil {
		return err
	}
	// Site Comments (site-comments §11), after the wire's locks: its likes
	// and replies go, and its roots go or lose their author.
	if err := comments.DeleteAccountTx(ctx, tx, account); err != nil {
		return err
	}
	// Site claims (site-claim-design §5.4): its claims end and lose the account.
	if s.ClaimsDelete != nil {
		if err := s.ClaimsDelete(ctx, tx, account); err != nil {
			return err
		}
	}
	for _, q := range []string{
		// Its read positions, counting rows, mutes, visible signals, blocks
		// and accepted pairs in both directions, and its requests; and the
		// counting rows and pending request messages of what it sent.
		`DELETE FROM device_reads WHERE device_id IN (SELECT device_id FROM devices WHERE account_id = $1)`,
		`DELETE FROM account_reads WHERE account_id = $1`,
		`DELETE FROM unread_items WHERE account_id = $1 OR sender = $1`,
		`DELETE FROM visible WHERE account_id = $1`,
		`DELETE FROM push_jobs WHERE account_id = $1 OR sender = $1`,
		`DELETE FROM blocks WHERE blocker = $1 OR blocked = $1`,
		`DELETE FROM accepted WHERE a = $1 OR b = $1`,
		`DELETE FROM group_declines WHERE account_id = $1 OR requester = $1`,
		// Request pushes: its own pairs go; as a sender its id is replaced by a random one,
		// so the recipient's daily cap still counts the push (the sweep removes it after a day).
		`DELETE FROM request_pushes WHERE recipient = $1`,
		`UPDATE request_pushes SET sender = gen_random_uuid() WHERE sender = $1`,
		`DELETE FROM request_messages WHERE sender = $1 OR conversation_id IN (
			SELECT m.conversation_id FROM conversation_members m JOIN conversations c ON c.id = m.conversation_id
			WHERE m.account_id = $1 AND c.kind = 'dm')`,
		`DELETE FROM request_controls WHERE sender = $1 OR conversation_id IN (
			SELECT m.conversation_id FROM conversation_members m JOIN conversations c ON c.id = m.conversation_id
			WHERE m.account_id = $1 AND c.kind = 'dm')`,
		// Plain Team's record of its DMs with this account (App Review 5.1.1(v), audit A12): the
		// row is the conversation id alone, but it says the two of them talked.
		`DELETE FROM team_dms WHERE conversation_id IN (
			SELECT m.conversation_id FROM conversation_members m JOIN conversations c ON c.id = m.conversation_id
			WHERE m.account_id = $1 AND c.kind = 'dm')`,
		`UPDATE conversation_members SET muted_until = NULL, state = 'accepted', requested_by = NULL WHERE account_id = $1`,
		`DELETE FROM typing_marks WHERE device_id IN (SELECT device_id FROM devices WHERE account_id = $1)`,
		`DELETE FROM rate_counters WHERE account_id = $1`,
		`DELETE FROM prekeys WHERE account_id = $1`,
		`DELETE FROM idempotency_keys WHERE account_id = $1`,
		`DELETE FROM sent_bundles WHERE account_id = $1`,
		`DELETE FROM account_guard WHERE account_id = $1`,
		`DELETE FROM start_fresh_mail WHERE account_id = $1`,
		`DELETE FROM device_joins WHERE account_id = $1`,
		// Its history log and settings record (wire §4B, §4C).
		`DELETE FROM history_records WHERE account_id = $1`,
		`DELETE FROM history_forgotten WHERE account_id = $1`,
		`DELETE FROM history_logs WHERE account_id = $1`,
		`DELETE FROM account_settings WHERE account_id = $1`,
		// People Nearby: its tokens stop now and lose the account and the card;
		// the ids stay reserved until the sweep (nearby.Keep).
		`UPDATE nearby_presence SET ended = true, card = '\x00'::bytea, account_id = '00000000-0000-0000-0000-000000000000',
			network = NULL, network_at = NULL WHERE account_id = $1`,
	} {
		if _, err := tx.Exec(ctx, q, account); err != nil {
			return err
		}
	}
	// Every attachment it reserved is failed, so the job removes its
	// objects, and loses its account id (operations 5.1).
	if _, err := tx.Exec(ctx, `UPDATE attachments SET state = 'failed', failed_at = coalesce(failed_at, $2), account_id = NULL
		WHERE account_id = $1`, account, now); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM upload_counters WHERE account_id = $1`, account); err != nil {
		return err
	}
	// The identity row is marked deleted and kept with the list history;
	// device rows stay too, so their ids never return.
	_, err = tx.Exec(ctx, `UPDATE account_identity SET deleted_at = $2 WHERE account_id = $1`, account, now)
	return err
}

// NotifyDeletes is the fan-out half of finish_deletes (operations 5.1):
// for each deletion_list row not yet notified, one transaction locks the
// queues of every device that shares a conversation with the deleted
// account (its member rows stay, protocol §10), puts an account_deleted
// row in each and sets notified_at.
func (s *Service) NotifyDeletes(ctx context.Context) error {
	rows, err := s.Pool.Query(ctx, `SELECT account_id FROM deletion_list WHERE notified_at IS NULL ORDER BY deleted_at LIMIT 200`)
	if err != nil {
		return err
	}
	pending, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, account := range pending {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			now := s.now()
			// Everyone who shares or shared a conversation with it: a group
			// that removed it before this run still hears.
			rows, err := tx.Query(ctx, `SELECT DISTINCT q.device_id FROM (
					SELECT conversation_id FROM conversation_members WHERE account_id = $1
					UNION SELECT conversation_id FROM former_members WHERE account_id = $1) mine
				JOIN conversation_members theirs ON theirs.conversation_id = mine.conversation_id
				JOIN device_queues q ON q.account_id = theirs.account_id
				WHERE theirs.account_id <> $1`, account)
			if err != nil {
				return err
			}
			audience, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
			if err != nil {
				return err
			}
			sortIDs(audience)
			if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, audience); err != nil {
				return err
			}
			tag, err := tx.Exec(ctx, `UPDATE deletion_list SET notified_at = $2 WHERE account_id = $1 AND notified_at IS NULL`, account, now)
			if err != nil || tag.RowsAffected() == 0 {
				return err // another run notified it
			}
			return s.Enqueue(ctx, tx, audience, Row{Kind: "account_deleted", At: now, Body: map[string]any{"account_id": account}})
		})
		if err != nil {
			return err
		}
	}
	return nil
}

// DeletesCheck reports "deletes" when a deletion has waited over an hour
// for its account_deleted rows (operations 9.2).
func (s *Service) DeletesCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var late bool
		err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM deletion_list WHERE notified_at IS NULL AND deleted_at < $1)`,
			s.now().Add(-time.Hour)).Scan(&late)
		if err == nil && late {
			return []string{"deletes"}
		}
		return nil
	}
}

// RetirePrekeys is the retire_prekeys job (operations 5.4, protocol §7
// rule 4): each prekey whose not_after + 10 minutes has passed is retired
// with watermark = its device's current last_q.
func (s *Service) RetirePrekeys(ctx context.Context) error {
	now := s.now()
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// Lock 4 in its own statement. A bundle holds FOR SHARE on the
		// prekeys it seals to until it commits, so this waits for it; the
		// next statement then reads each device's last_q in a fresh
		// snapshot, after that bundle's queue numbers are committed. Every
		// envelope sealed to a prekey so has a number ≤ its watermark.
		rows, err := tx.Query(ctx, `SELECT device_id, prekey_id FROM prekeys
			WHERE retired_at IS NULL AND not_after + 600000 <= $1
			ORDER BY device_id, prekey_id FOR UPDATE`, now.UnixMilli())
		if err != nil {
			return err
		}
		var devs []ids.ID
		var pks [][]byte
		var d ids.ID
		var pk []byte
		if _, err := pgx.ForEachRow(rows, []any{&d, &pk}, func() error {
			devs, pks = append(devs, d), append(pks, append([]byte(nil), pk...))
			return nil
		}); err != nil || len(devs) == 0 {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE prekeys p SET retired_at = $3,
				watermark = coalesce((SELECT last_q FROM device_queues q WHERE q.device_id = p.device_id), 0)
			FROM unnest($1::uuid[], $2::bytea[]) AS due(device_id, prekey_id)
			WHERE p.device_id = due.device_id AND p.prekey_id = due.prekey_id AND p.retired_at IS NULL`, devs, pks, now)
		return err
	})
}
