package devices

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// The notifications spec's fixed choices (§5) and the wire's push rules
// (§13).
const (
	dmSoundGate        = 2 * time.Minute
	groupSoundGate     = 10 * time.Minute
	pingSoundGate      = 30 * time.Second
	busyGroupGate      = 30 * time.Minute
	busyGroupWindow    = 10 * time.Minute
	busyGroupThreshold = 20
	busyGroupEnd       = 5
	busyUpdateEvery    = 60 * time.Second
	visibleHold        = 3 * time.Second
	alertLife          = 7 * 24 * time.Hour
	pushLease          = 60 * time.Second
	pushMaxAttempts    = 5
	pushBatch          = 32
	pushJobLife        = 24 * time.Hour
	// pushInlineCT: an envelope travels in the push only when its ct is at
	// most this long and the whole payload stays within 4,096 bytes.
	pushInlineCT = 2064
)

// PushRef is base64url(HMAC-SHA256(push_secret, label("plain.pushref.v1")
// || conversation_id)[0:16]) (wire §13, protocol vector push_ref).
func PushRef(secret []byte, conv ids.ID) string {
	const label = "plain.pushref.v1"
	m := hmac.New(sha256.New, secret)
	m.Write([]byte{byte(len(label))})
	m.Write([]byte(label))
	m.Write(conv[:])
	return b64.EncodeToString(m.Sum(nil)[:16])
}

// pushKind is the precedence table (notifications spec §5) for one
// envelope: which row it pushes to, if any. unread says whether the
// account has anything unread in the conversation.
func pushKind(class, notify uint8, dm, muted, request, unread bool) (kind string, quiet bool) {
	switch {
	case request:
		// A request's envelopes never push: its one notification is kind r, queued once
		// when the request starts (pushRequest), and never shows the message.
		return "", false
	case class == protocol.ClassControl && notify == protocol.NotifyRetract:
		return "x", false
	case class != protocol.ClassMessage || notify == protocol.NotifyNone:
		return "", false
	case dm && muted:
		return "", false
	case notify == protocol.NotifyPing:
		return "p", false
	case muted:
		return "", false
	case notify == protocol.NotifyNormal:
		return "m", false
	case notify == protocol.NotifyQuiet && !unread:
		return "m", true
	}
	return "", false
}

// pushTarget is one envelope row a bundle queued to another account's
// device.
type pushTarget struct {
	device  ids.ID
	account ids.ID
	notify  uint8
	q       int64
}

// pushForBundle inserts the notification jobs of an accepted bundle, in
// the accepting transaction (wire §5 step 5): one per recipient row whose
// precedence allows a push.
func (s *Service) pushForBundle(ctx context.Context, tx pgx.Tx, c *conversation, b *bundle, d *delivery, sender ids.ID,
	seq int64, targets []pushTarget, now time.Time) error {
	if b.retract != nil {
		// The message is gone before its push went: its pending jobs go too.
		// A busy group's job is shared: it shows the newest message, and the
		// earlier unread ones were folded into it. Where one has no job of its
		// own, it takes the newest of them, with the due time kept.
		if _, err := tx.Exec(ctx, `WITH gone AS (
				DELETE FROM push_jobs WHERE conversation_id = $1 AND seq = $2 AND kind IN ('m', 'p') AND done_at IS NULL
				RETURNING device_id, account_id, kind, quiet, created_at, due_at)
			INSERT INTO push_jobs (device_id, account_id, conversation_id, kind, seq, q, sender, quiet, created_at, due_at)
			SELECT DISTINCT ON (g.device_id) g.device_id, g.account_id, $1, 'm', u.seq, qr.q, u.sender, g.quiet, g.created_at, g.due_at
			FROM gone g
			JOIN unread_items u ON u.account_id = g.account_id AND u.conversation_id = $1 AND u.seq < $2 AND NOT u.ping AND u.at >= g.created_at
				AND u.seq > coalesce((SELECT r.seq FROM account_reads r WHERE r.account_id = g.account_id AND r.conversation_id = $1), 0)
			JOIN queue_rows qr ON qr.device_id = g.device_id AND qr.conversation_id = $1 AND qr.seq = u.seq AND qr.kind = 'envelope'
			WHERE g.kind = 'm' AND NOT EXISTS (SELECT 1 FROM push_jobs p
				WHERE p.device_id = g.device_id AND p.conversation_id = $1 AND p.seq = u.seq AND p.kind IN ('m', 'p'))
			ORDER BY g.device_id, u.seq DESC`,
			c.ID, int64(*b.retract)); err != nil {
			return err
		}
	}
	if len(targets) == 0 {
		return nil
	}
	// A busy group: 20 or more counted messages in the trailing 10 minutes;
	// it ends below 5.
	busy := false
	if c.Kind == "group" && b.class == protocol.ClassMessage {
		var was bool
		var recent int
		if err := tx.QueryRow(ctx, `SELECT busy, (SELECT count(*) FROM sent_bundles WHERE conversation_id = $1 AND counted AND accepted_at > $2)
			FROM conversations WHERE id = $1`, c.ID, now.Add(-busyGroupWindow)).Scan(&was, &recent); err != nil {
			return err
		}
		busy = was
		if !was && recent >= busyGroupThreshold {
			busy = true
		} else if was && recent < busyGroupEnd {
			busy = false
		}
		if busy != was {
			if _, err := tx.Exec(ctx, `UPDATE conversations SET busy = $2 WHERE id = $1`, c.ID, busy); err != nil {
				return err
			}
		}
	}
	devs := make([]ids.ID, len(targets))
	for i, t := range targets {
		devs[i] = t.device
	}
	// Which devices can be pushed to: a token, an account that is not
	// banned (moderation 7.2); and whether another device of the account
	// shows the conversation now.
	type info struct {
		filtering, visible, unread bool
	}
	infos := map[ids.ID]info{}
	rows, err := tx.Query(ctx, `SELECT d.device_id, d.push_filtering,
			EXISTS (SELECT 1 FROM visible v WHERE v.account_id = d.account_id AND v.conversation_id = $2 AND v.device_id <> d.device_id AND v.expires_at > $3),
			EXISTS (SELECT 1 FROM unread_items u WHERE u.account_id = d.account_id AND u.conversation_id = $2 AND u.seq < $4
				AND u.seq > coalesce((SELECT r.seq FROM account_reads r WHERE r.account_id = d.account_id AND r.conversation_id = $2), 0))
		FROM devices d JOIN accounts a ON a.id = d.account_id
		WHERE d.device_id = ANY($1) AND d.push_token IS NOT NULL AND a.banned_at IS NULL`, devs, c.ID, now, seq)
	if err != nil {
		return err
	}
	var dev ids.ID
	var in info
	if _, err := pgx.ForEachRow(rows, []any{&dev, &in.filtering, &in.visible, &in.unread}, func() error {
		infos[dev] = in
		return nil
	}); err != nil {
		return err
	}
	type plannedJob struct {
		device  ids.ID
		account ids.ID
		kind    string
		seq     int64
		q       int64
		quiet   bool
		due     time.Time
		busyM   bool
	}
	var planned []plannedJob
	var busyDevs []ids.ID
	var busySeqs, busyQs []int64
	var busyQuiets []bool
	for _, t := range targets {
		in, ok := infos[t.device]
		if !ok || d.blocked[t.account] {
			continue
		}
		kind, quiet := pushKind(b.class, t.notify, c.Kind == "dm", d.muted[t.account], d.request[t.account], in.unread)
		if kind == "" || (kind == "x" && !in.filtering) {
			continue
		}
		// A device that gets the countdown's push-to-start gets the message's
		// own push passive: list only, no sound (plan §5.3, the HIG's one alert).
		quiet = quiet || d.passive[t.device]
		jobSeq, due := seq, now
		switch {
		case kind == "x":
			jobSeq = int64(*b.retract)
		case in.visible:
			// Another device shows the conversation: hold the alert up to
			// 3 s; a read position covering it cancels it.
			due = now.Add(visibleHold)
		}
		isBusyM := kind == "m" && busy
		if isBusyM {
			busyDevs = append(busyDevs, t.device)
			busySeqs = append(busySeqs, jobSeq)
			busyQs = append(busyQs, t.q)
			busyQuiets = append(busyQuiets, quiet)
		}
		planned = append(planned, plannedJob{
			device: t.device, account: t.account, kind: kind,
			seq: jobSeq, q: t.q, quiet: quiet, due: due, busyM: isBusyM,
		})
	}
	if len(planned) == 0 {
		return nil
	}
	coalesced := map[ids.ID]bool{}
	if len(busyDevs) > 0 {
		// Updates of a busy group coalesce into one job per device, due
		// 60 s after its first change, never postponed.
		// The predicate is checked again on the row itself: a worker
		// that claimed the job while this waited keeps its payload, and
		// this message gets a job of its own. A job that already failed a
		// send is not reused: it keeps its backoff and its attempts, and the
		// message gets a fresh job.
		rows, err := tx.Query(ctx, `WITH inp AS (
				SELECT device_id, seq, q, quiet
				FROM unnest($1::uuid[], $2::bigint[], $3::bigint[], $4::boolean[]) AS t(device_id, seq, q, quiet)),
			cand AS (
				SELECT DISTINCT ON (p.device_id) p.id, i.seq, i.q, i.quiet
				FROM inp i
				JOIN push_jobs p ON p.device_id = i.device_id AND p.conversation_id = $5 AND p.kind = 'm'
					AND p.done_at IS NULL AND p.claimed_at IS NULL AND p.attempts = 0
				ORDER BY p.device_id, p.id)
			UPDATE push_jobs p SET seq = c.seq, q = c.q, sender = $6, quiet = p.quiet AND c.quiet
			FROM cand c
			WHERE p.id = c.id AND p.done_at IS NULL AND p.claimed_at IS NULL AND p.attempts = 0
			RETURNING p.device_id`, busyDevs, busySeqs, busyQs, busyQuiets, c.ID, sender)
		if err != nil {
			return err
		}
		var dev ids.ID
		if _, err := pgx.ForEachRow(rows, []any{&dev}, func() error {
			coalesced[dev] = true
			return nil
		}); err != nil {
			return err
		}
	}
	var insDevs, insAccts []ids.ID
	var insKinds []string
	var insSeqs, insQs []int64
	var insQuiets []bool
	var insDues []time.Time
	for _, p := range planned {
		if p.busyM {
			if coalesced[p.device] {
				continue
			}
			p.due = now.Add(busyUpdateEvery)
		}
		insDevs = append(insDevs, p.device)
		insAccts = append(insAccts, p.account)
		insKinds = append(insKinds, p.kind)
		insSeqs = append(insSeqs, p.seq)
		insQs = append(insQs, p.q)
		insQuiets = append(insQuiets, p.quiet)
		insDues = append(insDues, p.due)
	}
	if len(insDevs) == 0 {
		return nil
	}
	if _, err := tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, conversation_id, kind, seq, q, sender, quiet, created_at, due_at)
		SELECT t.device_id, t.account_id, $7, t.kind, t.seq, t.q, $8, t.quiet, $9, t.due_at
		FROM unnest($1::uuid[], $2::uuid[], $3::text[], $4::bigint[], $5::bigint[], $6::boolean[], $10::timestamptz[])
			AS t(device_id, account_id, kind, seq, q, quiet, due_at)`,
		insDevs, insAccts, insKinds, insSeqs, insQs, insQuiets, c.ID, sender, now, insDues); err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// pushRead runs when the account's read position moved to read: alerts it
// covers are cancelled, and the account's other devices that registered
// filtering get a clear push (notifications spec §5 "Clearing").
func (s *Service) pushRead(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, read int64, now time.Time) error {
	if _, err := tx.Exec(ctx, `DELETE FROM push_jobs WHERE account_id = $1 AND conversation_id = $2 AND done_at IS NULL
		AND ((kind IN ('m', 'p') AND seq <= $3) OR kind = 'c')`, sess.Account, c.ID, read); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, conversation_id, kind, seq, created_at, due_at)
		SELECT d.device_id, d.account_id, $2, 'c', $3, $4, $4 FROM devices d JOIN accounts a ON a.id = d.account_id
		WHERE d.account_id = $1 AND d.device_id <> $5 AND d.push_token IS NOT NULL AND d.push_filtering
			AND d.in_list AND d.signed_out_at IS NULL AND a.banned_at IS NULL`, sess.Account, c.ID, read, now, *sess.Device)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// dropPushBetween deletes pending pushes between two accounts (a block).
func (s *Service) dropPushBetween(ctx context.Context, tx pgx.Tx, a, b ids.ID) error {
	_, err := tx.Exec(ctx, `DELETE FROM push_jobs WHERE done_at IS NULL AND ((account_id = $1 AND sender = $2) OR (account_id = $2 AND sender = $1))`, a, b)
	return err
}

// The payload (wire §13). Members are in the order every JSON answer has.
type pushAlert struct {
	Body    string   `json:"body,omitempty"`
	LocArgs []string `json:"loc-args,omitempty"`
	LocKey  string   `json:"loc-key,omitempty"`
	Title   string   `json:"title,omitempty"`
}

type pushAPS struct {
	Alert     pushAlert `json:"alert"`
	Badge     int64     `json:"badge"`
	Category  string    `json:"category,omitempty"`
	Level     string    `json:"interruption-level,omitempty"`
	Mutable   int       `json:"mutable-content,omitempty"`
	Relevance *float64  `json:"relevance-score,omitempty"`
	Sound     string    `json:"sound,omitempty"`
	Target    string    `json:"target-content-id,omitempty"`
	Thread    string    `json:"thread-id,omitempty"`
}

type pushP struct {
	E  string `json:"e,omitempty"`
	F  *int64 `json:"f,omitempty"`
	H  string `json:"h,omitempty"`
	K  string `json:"k"`
	N  *int64 `json:"n,omitempty"`
	R  string `json:"r"`
	RS int64  `json:"rs"`
	S  int64  `json:"s"`
	W  *int64 `json:"w,omitempty"`
}

type pushPayload struct {
	APS pushAPS `json:"aps"`
	P   *pushP  `json:"p,omitempty"`
	// Site is the site a claim's alert is about: a tap opens its comments.
	Site string `json:"site,omitempty"`
}

// pushJob is a claimed job.
type pushJob struct {
	ID       int64
	Device   ids.ID
	Account  ids.ID
	Conv     *ids.ID
	Kind     string
	Seq      int64
	Q        *int64
	Sender   *ids.ID
	Quiet    bool
	Body     *string
	Site     *string
	Attempts int
}

// outgoing is a claimed job ready to send.
type outgoing struct {
	job pushJob
	env apns.Environment
	n   apns.Notification
}

type pushDeviceInfo struct {
	token       *string
	environment *string
	secret      []byte
	filtering   bool
	banned      bool
}

type convMemberKey struct {
	conv    ids.ID
	account ids.ID
}

type pushConvMember struct {
	kind  string
	busy  bool
	state string
	muted *int64
	read  int64
}

type accountSenderKey struct {
	account ids.ID
	sender  ids.ID
}

type queueBodyKey struct {
	device ids.ID
	q      int64
}

type unreadRowKey struct {
	account   ids.ID
	conv      ids.ID
	isPing    bool
	hasSender bool
	sender    ids.ID
}

type unreadRowCount struct {
	count  int64
	others int64
}

type pushRowKey struct {
	device ids.ID
	conv   ids.ID
	row    string
}

type pushRowState struct {
	seq   int64
	at    time.Time
	dirty bool
}

// pushBatchData holds state loaded for a claimed batch after sound-gate locks
// are held.
type pushBatchData struct {
	devices     map[ids.ID]pushDeviceInfo
	badges      map[ids.ID]int64
	convMembers map[convMemberKey]pushConvMember
	blocked     map[accountSenderKey]bool
	queueBodies map[queueBodyKey][]byte
	unreadRows  map[unreadRowKey]unreadRowCount
	pushRows    map[pushRowKey]pushRowState
}

func comparePushRowKey(a, b pushRowKey) int {
	if c := bytes.Compare(a.device[:], b.device[:]); c != 0 {
		return c
	}
	if c := bytes.Compare(a.conv[:], b.conv[:]); c != 0 {
		return c
	}
	if a.row < b.row {
		return -1
	}
	if a.row > b.row {
		return 1
	}
	return 0
}

// lockPushRows ensures and locks every sound-gate row that first-attempt
// non-quiet message/ping jobs in the batch may touch, in canonical key order.
// Running this before loadPushBatch guarantees that any wait on another
// worker's push_rows lock finishes before mutable eligibility (tokens, bans,
// mutes, blocks, reads) and envelope rows are read in READ COMMITTED.
func lockPushRows(ctx context.Context, tx pgx.Tx, jobs []pushJob) (map[pushRowKey]pushRowState, error) {
	seen := make(map[pushRowKey]bool)
	var keys []pushRowKey
	for _, j := range jobs {
		if (j.Kind != "m" && j.Kind != "p") || j.Attempts != 0 || j.Quiet || j.Conv == nil {
			continue
		}
		rk := pushRowKey{device: j.Device, conv: *j.Conv, row: j.Kind}
		if !seen[rk] {
			seen[rk] = true
			keys = append(keys, rk)
		}
	}
	out := make(map[pushRowKey]pushRowState, len(keys))
	if len(keys) == 0 {
		return out, nil
	}
	sort.Slice(keys, func(i, j int) bool { return comparePushRowKey(keys[i], keys[j]) < 0 })
	devs := make([]ids.ID, len(keys))
	convs := make([]ids.ID, len(keys))
	rowKinds := make([]string, len(keys))
	for i, k := range keys {
		devs[i] = k.device
		convs[i] = k.conv
		rowKinds[i] = k.row
	}
	// Create missing rows only for live devices and conversations so a
	// signed-out device or deleted conversation never gets an orphan row.
	if _, err := tx.Exec(ctx, `INSERT INTO push_rows (device_id, conversation_id, row, seq, at)
		SELECT u.device_id, u.conversation_id, u.row, 0, 'epoch'
		FROM unnest($1::uuid[], $2::uuid[], $3::text[]) AS u(device_id, conversation_id, row)
		WHERE EXISTS (SELECT 1 FROM devices d WHERE d.device_id = u.device_id AND d.in_list AND d.signed_out_at IS NULL)
		  AND EXISTS (SELECT 1 FROM conversations c WHERE c.id = u.conversation_id)
		ORDER BY u.device_id, u.conversation_id, u.row
		ON CONFLICT (device_id, conversation_id, row) DO NOTHING`, devs, convs, rowKinds); err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `SELECT p.device_id, p.conversation_id, p.row, p.seq, p.at
		FROM push_rows p
		JOIN unnest($1::uuid[], $2::uuid[], $3::text[]) AS u(device_id, conversation_id, row)
		  ON p.device_id = u.device_id AND p.conversation_id = u.conversation_id AND p.row = u.row
		ORDER BY p.device_id, p.conversation_id, p.row
		FOR UPDATE OF p`, devs, convs, rowKinds)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var k pushRowKey
		var st pushRowState
		if err := rows.Scan(&k.device, &k.conv, &k.row, &st.seq, &st.at); err != nil {
			rows.Close()
			return nil, err
		}
		out[k] = st
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func loadPushBatch(ctx context.Context, tx pgx.Tx, jobs []pushJob, pushRows map[pushRowKey]pushRowState) (*pushBatchData, error) {
	b := &pushBatchData{
		devices:     make(map[ids.ID]pushDeviceInfo, len(jobs)),
		badges:      make(map[ids.ID]int64),
		convMembers: make(map[convMemberKey]pushConvMember),
		blocked:     make(map[accountSenderKey]bool),
		queueBodies: make(map[queueBodyKey][]byte),
		unreadRows:  make(map[unreadRowKey]unreadRowCount),
		pushRows:    pushRows,
	}
	// 1. Device tokens, secrets, filtering, and account ban state.
	seenDev := make(map[ids.ID]bool, len(jobs))
	devs := make([]ids.ID, 0, len(jobs))
	for _, j := range jobs {
		if !seenDev[j.Device] {
			seenDev[j.Device] = true
			devs = append(devs, j.Device)
		}
	}
	rows, err := tx.Query(ctx, `SELECT d.device_id, d.push_token, d.push_environment, d.push_secret, d.push_filtering, a.banned_at IS NOT NULL
		FROM devices d JOIN accounts a ON a.id = d.account_id
		WHERE d.device_id = ANY($1) AND d.in_list AND d.signed_out_at IS NULL`, devs)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var devID ids.ID
		var info pushDeviceInfo
		if err := rows.Scan(&devID, &info.token, &info.environment, &info.secret, &info.filtering, &info.banned); err != nil {
			rows.Close()
			return nil, err
		}
		b.devices[devID] = info
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	// Collect unique accounts, (conv, account), (account, sender), and (device, q)
	// keys for jobs whose device passed the token and ban checks.
	seenAcct := make(map[ids.ID]bool)
	var badgeAccts []ids.ID
	seenCM := make(map[convMemberKey]bool)
	var cmConvs, cmAccts []ids.ID
	seenBlk := make(map[accountSenderKey]bool)
	var blkAccts, blkSenders []ids.ID
	seenQB := make(map[queueBodyKey]bool)
	var qbDevs []ids.ID
	var qbQs []int64
	for _, j := range jobs {
		dev, ok := b.devices[j.Device]
		if !ok || dev.token == nil || dev.environment == nil || dev.banned {
			continue
		}
		if !seenAcct[j.Account] {
			seenAcct[j.Account] = true
			badgeAccts = append(badgeAccts, j.Account)
		}
		if j.Kind == "o" || j.Kind == "r" {
			continue
		}
		if j.Conv != nil {
			k := convMemberKey{conv: *j.Conv, account: j.Account}
			if !seenCM[k] {
				seenCM[k] = true
				cmConvs = append(cmConvs, k.conv)
				cmAccts = append(cmAccts, k.account)
			}
		}
		if j.Sender != nil {
			k := accountSenderKey{account: j.Account, sender: *j.Sender}
			if !seenBlk[k] {
				seenBlk[k] = true
				blkAccts = append(blkAccts, k.account)
				blkSenders = append(blkSenders, k.sender)
			}
		}
		if j.Kind != "c" && j.Q != nil {
			k := queueBodyKey{device: j.Device, q: *j.Q}
			if !seenQB[k] {
				seenQB[k] = true
				qbDevs = append(qbDevs, k.device)
				qbQs = append(qbQs, k.q)
			}
		}
	}

	// 2. Per-account badge counts, deduplicated across the batch.
	if len(badgeAccts) > 0 {
		rows, err := tx.Query(ctx, `SELECT u.account_id, count(*)
			FROM unread_items u
			WHERE u.account_id = ANY($1)
			  AND u.seq > coalesce((SELECT r.seq FROM account_reads r WHERE r.account_id = u.account_id AND r.conversation_id = u.conversation_id), 0)
			GROUP BY u.account_id`, badgeAccts)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var acct ids.ID
			var n int64
			if err := rows.Scan(&acct, &n); err != nil {
				rows.Close()
				return nil, err
			}
			b.badges[acct] = n
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}

	// 3. Conversation (including busy), membership, and read position.
	if len(cmConvs) > 0 {
		rows, err := tx.Query(ctx, `SELECT u.conv_id, u.account_id, c.kind, c.busy, m.state, m.muted_until, coalesce(r.seq, 0)
			FROM unnest($1::uuid[], $2::uuid[]) AS u(conv_id, account_id)
			JOIN conversations c ON c.id = u.conv_id
			JOIN conversation_members m ON m.conversation_id = c.id AND m.account_id = u.account_id
			LEFT JOIN account_reads r ON r.account_id = u.account_id AND r.conversation_id = u.conv_id`, cmConvs, cmAccts)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var k convMemberKey
			var cm pushConvMember
			if err := rows.Scan(&k.conv, &k.account, &cm.kind, &cm.busy, &cm.state, &cm.muted, &cm.read); err != nil {
				rows.Close()
				return nil, err
			}
			b.convMembers[k] = cm
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}

	// 4. Blocks between recipient and sender.
	if len(blkAccts) > 0 {
		rows, err := tx.Query(ctx, `SELECT u.account_id, u.sender_id
			FROM unnest($1::uuid[], $2::uuid[]) AS u(account_id, sender_id)
			WHERE `+blockedBetweenSQL("u.account_id", "u.sender_id"), blkAccts, blkSenders)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var k accountSenderKey
			if err := rows.Scan(&k.account, &k.sender); err != nil {
				rows.Close()
				return nil, err
			}
			b.blocked[k] = true
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}

	// 5. Envelope queue rows.
	if len(qbDevs) > 0 {
		rows, err := tx.Query(ctx, `SELECT q.device_id, q.q, q.body
			FROM queue_rows q
			JOIN unnest($1::uuid[], $2::bigint[]) AS u(device_id, q) ON q.device_id = u.device_id AND q.q = u.q
			WHERE q.kind = 'envelope'`, qbDevs, qbQs)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var k queueBodyKey
			var body []byte
			if err := rows.Scan(&k.device, &k.q, &body); err != nil {
				rows.Close()
				return nil, err
			}
			b.queueBodies[k] = append([]byte(nil), body...)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}

	return b, nil
}

// claimPush claims due jobs. For each, in one transaction and before
// anything is sent: the job is rechecked against blocks, mutes, requests,
// bans and the read position and dropped if they changed (wire §8); the
// sound is decided and its reservation recorded; the payload is built.
// Only a job's first attempt may carry a sound.
func (s *Service) claimPush(ctx context.Context) ([]outgoing, error) {
	var out []outgoing
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		out = out[:0]
		now := s.now()
		rows, err := tx.Query(ctx, `SELECT id, device_id, account_id, conversation_id, kind, seq, q, sender, quiet, body, site, attempts FROM push_jobs
			WHERE done_at IS NULL AND due_at <= $1 AND (claimed_at IS NULL OR claimed_at < $2)
			ORDER BY due_at, id LIMIT $3 FOR UPDATE SKIP LOCKED`, now, now.Add(-pushLease), pushBatch)
		if err != nil {
			return err
		}
		jobs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (pushJob, error) {
			var j pushJob
			err := r.Scan(&j.ID, &j.Device, &j.Account, &j.Conv, &j.Kind, &j.Seq, &j.Q, &j.Sender, &j.Quiet, &j.Body, &j.Site, &j.Attempts)
			return j, err
		})
		if err != nil || len(jobs) == 0 {
			return err
		}
		pushRows, err := lockPushRows(ctx, tx, jobs)
		if err != nil {
			return err
		}
		now = s.now()
		batch, err := loadPushBatch(ctx, tx, jobs, pushRows)
		if err != nil {
			return err
		}
		var droppedIDs []int64
		var droppedOutcomes []string
		var claimedIDs []int64
		for _, j := range jobs {
			o, drop, err := s.preparePush(ctx, tx, j, batch, now)
			if err != nil {
				return err
			}
			if drop != "" {
				droppedIDs = append(droppedIDs, j.ID)
				droppedOutcomes = append(droppedOutcomes, drop)
				continue
			}
			claimedIDs = append(claimedIDs, j.ID)
			out = append(out, *o)
		}
		var dirtyKeys []pushRowKey
		for k, st := range batch.pushRows {
			if st.dirty {
				dirtyKeys = append(dirtyKeys, k)
			}
		}
		if len(dirtyKeys) > 0 {
			sort.Slice(dirtyKeys, func(i, j int) bool { return comparePushRowKey(dirtyKeys[i], dirtyKeys[j]) < 0 })
			updDevs := make([]ids.ID, len(dirtyKeys))
			updConvs := make([]ids.ID, len(dirtyKeys))
			updRows := make([]string, len(dirtyKeys))
			updSeqs := make([]int64, len(dirtyKeys))
			updAts := make([]time.Time, len(dirtyKeys))
			for i, k := range dirtyKeys {
				st := batch.pushRows[k]
				updDevs[i] = k.device
				updConvs[i] = k.conv
				updRows[i] = k.row
				updSeqs[i] = st.seq
				updAts[i] = st.at
			}
			if _, err := tx.Exec(ctx, `UPDATE push_rows p SET seq = u.seq, at = u.at
				FROM unnest($1::uuid[], $2::uuid[], $3::text[], $4::bigint[], $5::timestamptz[])
					AS u(device_id, conversation_id, row, seq, at)
				WHERE p.device_id = u.device_id AND p.conversation_id = u.conversation_id AND p.row = u.row`,
				updDevs, updConvs, updRows, updSeqs, updAts); err != nil {
				return err
			}
		}
		if len(droppedIDs) > 0 {
			if _, err := tx.Exec(ctx, `UPDATE push_jobs p SET done_at = $1, outcome = u.outcome
				FROM unnest($2::bigint[], $3::text[]) AS u(id, outcome) WHERE p.id = u.id`,
				now, droppedIDs, droppedOutcomes); err != nil {
				return err
			}
		}
		if len(claimedIDs) > 0 {
			if _, err := tx.Exec(ctx, `UPDATE push_jobs SET attempts = attempts + 1, claimed_at = $1 WHERE id = ANY($2)`,
				now, claimedIDs); err != nil {
				return err
			}
		}
		return nil
	})
	return out, err
}

// preparePush rechecks one job and builds its push. drop, when not empty,
// is why the job ends without a push.
func (s *Service) preparePush(ctx context.Context, tx pgx.Tx, j pushJob, batch *pushBatchData, now time.Time) (o *outgoing, drop string, err error) {
	dev, ok := batch.devices[j.Device]
	if !ok || dev.token == nil || dev.environment == nil {
		return nil, "no_token", nil
	}
	if dev.banned {
		return nil, "banned", nil
	}
	badge := batch.badges[j.Account]
	n := apns.Notification{Token: *dev.token, Topic: s.PushTopic, PushType: "alert", Priority: 10}
	payload := pushPayload{APS: pushAPS{Badge: badge}}
	if j.Kind == "o" {
		// The owner push (moderation 6.1): no user data, no mutable-content.
		payload.APS.Alert = pushAlert{Title: "Plain", Body: *j.Body}
		if j.Site != nil {
			// A site claim's alert: its body is the English words with %@ for
			// the site, and is the key of their translation in the app.
			payload.Site = *j.Site
			payload.APS.Alert = pushAlert{Title: "Plain", LocKey: *j.Body, LocArgs: []string{*j.Site}}
		}
		n.CollapseID = "report"
		if j.Seq > 0 {
			// A reminder (seq 1 and up) is its own alert on the device: never
			// collapsed into the new-report alert or another report's reminder.
			n.CollapseID = fmt.Sprintf("report.%d", j.ID)
		}
		n.Expiration = now.Add(alertLife)
		if j.Attempts == 0 {
			// After a lost answer the retry is silent: it may have been delivered.
			payload.APS.Sound = "default"
		}
		n.Payload, err = json.Marshal(payload)
		return &outgoing{job: j, env: apns.Environment(*dev.environment), n: n}, "", err
	}
	if j.Kind == "r" {
		// A friend request (request_push.go): its own recheck and payload.
		return s.prepareRequestPush(ctx, tx, j, n, payload, dev.secret, apns.Environment(*dev.environment), now)
	}
	conv := *j.Conv
	// The state the job was made under, again (wire §8).
	cm, ok := batch.convMembers[convMemberKey{conv: conv, account: j.Account}]
	if !ok {
		return nil, "not_member", nil
	}
	blocked := j.Sender != nil && batch.blocked[accountSenderKey{account: j.Account, sender: *j.Sender}]
	isMuted := cm.muted != nil && *cm.muted > now.UnixMilli()
	switch {
	case blocked:
		return nil, "blocked", nil
	case cm.state != "accepted":
		return nil, "request", nil
	case j.Kind == "c" || j.Kind == "x":
		if !dev.filtering {
			return nil, "no_filtering", nil
		}
	case cm.read >= j.Seq:
		return nil, "read", nil
	case isMuted && (cm.kind == "dm" || j.Kind == "m"):
		return nil, "muted", nil
	}
	// Check envelope existence before reserving a sound so an acknowledged or
	// missing row never consumes the sound gate.
	var env struct {
		PrekeyID B64 `json:"prekey_id"`
		Enc      B64 `json:"enc"`
		CT       B64 `json:"ct"`
	}
	if j.Kind != "c" {
		if j.Q == nil {
			return nil, "no_row", nil
		}
		body, ok := batch.queueBodies[queueBodyKey{device: j.Device, q: *j.Q}]
		if !ok {
			return nil, "acknowledged", nil // the device has the row already, or it was withdrawn
		}
		if err := json.Unmarshal(body, &env); err != nil {
			return nil, "", err
		}
	}
	ref := PushRef(dev.secret, conv)
	p := &pushP{K: j.Kind, R: ref, RS: cm.read, S: j.Seq}
	payload.P = p
	payload.APS.Alert = pushAlert{LocKey: "NEW_MESSAGE"}
	payload.APS.Category, payload.APS.Mutable, payload.APS.Target, payload.APS.Thread = "msg", 1, ref, ref
	payload.APS.Level = "passive"
	n.CollapseID = "m." + ref
	sound := false
	switch j.Kind {
	case "m", "p":
		row, gate, relevance := "m", dmSoundGate, 0.8
		if cm.kind == "group" {
			gate = groupSoundGate
			if cm.busy {
				gate = busyGroupGate
			}
		}
		if j.Kind == "p" {
			row, gate, relevance = "p", pingSoundGate, 1
			n.CollapseID = "p." + ref
		}
		payload.APS.Relevance = &relevance
		// The row's count and its other senders (cached across the batch).
		uk := unreadRowKey{account: j.Account, conv: conv, isPing: j.Kind == "p"}
		if j.Sender != nil {
			uk.hasSender = true
			uk.sender = *j.Sender
		}
		rc, cached := batch.unreadRows[uk]
		if !cached {
			if err := tx.QueryRow(ctx, `SELECT count(*), count(DISTINCT sender) FILTER (WHERE sender IS DISTINCT FROM $5)
				FROM unread_items WHERE account_id = $1 AND conversation_id = $2 AND seq > $3 AND (ping OR NOT $4)`,
				j.Account, conv, cm.read, j.Kind == "p", j.Sender).Scan(&rc.count, &rc.others); err != nil {
				return nil, "", err
			}
			batch.unreadRows[uk] = rc
		}
		count, others := rc.count, rc.others
		p.N, p.W = &count, &others
		// The sound: only on a first attempt, only when the row's gate
		// allows it; the reservation is recorded in batch.pushRows and
		// flushed before sending.
		if j.Attempts == 0 && !j.Quiet {
			rk := pushRowKey{device: j.Device, conv: conv, row: row}
			pr, locked := batch.pushRows[rk]
			if !locked {
				return nil, "", fmt.Errorf("push: missing prelocked sound gate for device=%s conv=%s row=%s", j.Device, conv, row)
			}
			switch {
			case pr.seq == 0:
				sound = true // no reservation yet
			case pr.at.After(now):
				// The clock went back: never a second sound.
			case now.Sub(pr.at) >= gate:
				sound = true
			case row == "m" && cm.read >= pr.seq:
				sound = true // the account read past the last reserved seq
			}
			if sound {
				pr.seq = j.Seq
				pr.at = now
				pr.dirty = true
			}
			batch.pushRows[rk] = pr
		}
		if !sound && j.Kind == "m" {
			n.Priority = 5 // a passive update
		}
	case "c":
		// A clear carries the read position the rows are removed up to.
		p.S = cm.read
	}
	if sound {
		payload.APS.Sound, payload.APS.Level = "default", "active"
		n.Expiration = now.Add(alertLife)
	}
	// The envelope: in the push when it is small, else its queue number.
	if j.Kind != "c" {
		p.F = j.Q
		if len(env.CT) <= pushInlineCT {
			inline := *p
			inline.F = nil
			inline.E = b64.EncodeToString(append(append(append([]byte(nil), env.PrekeyID...), env.Enc...), env.CT...))
			payload.P = &inline
			if raw, err := json.Marshal(payload); err == nil && len(raw) <= apns.MaxPayload {
				n.Payload = raw
			} else {
				payload.P = p
			}
		}
	}
	if n.Payload == nil {
		if n.Payload, err = json.Marshal(payload); err != nil {
			return nil, "", err
		}
	}
	return &outgoing{job: j, env: apns.Environment(*dev.environment), n: n}, "", nil
}

// finishPush records what APNs said about one claimed job.
func (s *Service) finishPush(ctx context.Context, o outgoing, res apns.Result, sendErr error) error {
	now := s.now()
	retry := func(reason string) error {
		if o.job.Attempts+1 >= pushMaxAttempts {
			_, err := s.Pool.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = $3 WHERE id = $1`, o.job.ID, now, "failed:"+reason)
			return err
		}
		// 5 s, 20 s, 80 s, 320 s.
		wait := 5 * time.Second << (2 * o.job.Attempts)
		_, err := s.Pool.Exec(ctx, `UPDATE push_jobs SET claimed_at = NULL, due_at = $2, outcome = $3 WHERE id = $1 AND done_at IS NULL`,
			o.job.ID, now.Add(wait), "retry:"+reason)
		return err
	}
	switch {
	case sendErr != nil:
		// No answer: it may have been delivered. The retry is silent.
		return retry("no_answer")
	case res.OK():
		_, err := s.Pool.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = 'sent' WHERE id = $1`, o.job.ID, now)
		return err
	case res.TokenGone():
		// The token is forgotten, only if it is still the one that was used.
		return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			if err := clearGonePushTokenTx(ctx, tx, o.job.Device, o.n.Token); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = 'token_gone' WHERE id = $1`, o.job.ID, now)
			return err
		})
	case res.AuthFailed():
		s.pushAuthFailed.Store(true)
		return retry("auth")
	case res.Retryable():
		return retry("apns")
	}
	_, err := s.Pool.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = $3 WHERE id = $1`, o.job.ID, now, "rejected:"+res.Reason)
	return err
}

// PushOnce claims one batch of due jobs, sends them and records the
// answers. It returns how many jobs it claimed or dropped work for.
func (s *Service) PushOnce(ctx context.Context) (int, error) {
	if s.Push == nil {
		return 0, nil
	}
	batch, err := s.claimPush(ctx)
	if err != nil {
		return 0, err
	}
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	var mu sync.Mutex
	var firstErr error
	for _, o := range batch {
		wg.Add(1)
		sem <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			res, sendErr := s.Push.Send(ctx, o.env, o.n)
			if sendErr == nil && res.OK() {
				s.pushAuthFailed.Store(false)
			}
			// The answer is recorded even when the request's context ended.
			if err := s.finishPush(context.WithoutCancel(ctx), o, res, sendErr); err != nil {
				mu.Lock()
				firstErr = errors.Join(firstErr, err)
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	return len(batch), firstErr
}

// RunPush is the push worker: it sends due jobs until ctx ends, woken by
// NOTIFY push and at least every 2 seconds (held and retried jobs).
func (s *Service) RunPush(ctx context.Context) {
	if s.Push == nil {
		return
	}
	for ctx.Err() == nil {
		n, err := s.PushOnce(ctx)
		if err != nil {
			s.Log.Error("push", slog.String("kind", "worker"))
		}
		if n == pushBatch && err == nil {
			continue
		}
		select {
		case <-ctx.Done():
		case <-s.Hub.pushWake:
		case <-time.After(2 * time.Second):
		}
	}
}

// ExpirePush deletes jobs done more than 24 hours ago, and jobs that never
// could be sent for as long (part of expire_push).
func (s *Service) ExpirePush(ctx context.Context) error {
	cutoff := s.now().Add(-pushJobLife)
	_, err := s.Pool.Exec(ctx, `DELETE FROM push_jobs WHERE done_at < $1 OR (done_at IS NULL AND created_at < $1)`, cutoff)
	return err
}

// PushCheck reports "apns" when APNs refused the provider token, or over
// half of at least 20 pushes failed in the last 10 minutes (operations
// 9.2).
func (s *Service) PushCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		if s.pushAuthFailed.Load() {
			return []string{"apns"}
		}
		var total, failed int
		err := s.Pool.QueryRow(ctx, `SELECT count(*), count(*) FILTER (WHERE outcome LIKE 'failed:%' OR outcome LIKE 'rejected:%' OR outcome LIKE 'retry:%')
			FROM push_jobs WHERE attempts > 0 AND coalesce(done_at, claimed_at, due_at) > $1`, s.now().Add(-10*time.Minute)).Scan(&total, &failed)
		if err == nil && total >= 20 && failed*2 > total {
			return []string{"apns"}
		}
		return nil
	}
}
