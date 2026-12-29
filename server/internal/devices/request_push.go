package devices

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// Friend-request notifications (docs/decisions.md, "Friend-request notifications", 2026-12-07;
// wire §8, §13): one push per request, "Ana wants to add you", with a message's level and sound
// (owner, 2026-12-28), never with the request's message.
const (
	// requestPushDay: request pushes one account receives in 24 hours at most. More people
	// than this asking in a day is a pile-on, not friends; the requests still wait in Add
	// Friends. Each sender is held by moderation's new-request limit (countNewRequest).
	requestPushDay = 10
	// requestPushText: the alert when the extension cannot open the push, and what a build
	// without kind r shows. It names nobody, so nothing readable travels through APNs.
	requestPushText = "New friend request"
	// requestThread: every request row sits in one stack.
	requestThread = "requests"
	// requestCategory: no Reply action; a tap opens Add Friends.
	requestCategory  = "req"
	requestPushLabel = "plain.pushreq.v1"
)

// pushRequest queues the notification for a request recipient now holds from sender in conv
// (a DM created by someone it has not accepted, a new DM request generation, or a group add).
// Nothing is queued when either blocked the other, when the recipient reported the sender,
// when this pair already pushed once, or past the recipient's daily cap. The caller holds the
// conversation (lock 2), both identities (lock 3) and lock 5 on the recipient's queues; the
// recipient's request lock below, last of all, makes the cap's count and its reservation one
// step, whichever path asks (review: a DM asked again and a create raced to an 11th).
func (s *Service) pushRequest(ctx context.Context, tx pgx.Tx, conv, recipient, sender ids.ID, now time.Time) error {
	if recipient == sender {
		return nil
	}
	if err := db.XactLockText(ctx, tx, db.AdvisoryPrefixRequestPush+recipient.String()); err != nil {
		return err
	}
	var ok bool
	if err := tx.QueryRow(ctx, `SELECT NOT `+blockedBetweenSQL("$1", "$2")+`
			AND NOT EXISTS (SELECT 1 FROM reports WHERE reporter = $1 AND $2 = ANY(reported))
			AND (SELECT count(*) FROM request_pushes WHERE recipient = $1 AND at > $3) < $4`,
		recipient, sender, now.Add(-24*time.Hour), requestPushDay).Scan(&ok); err != nil || !ok {
		return err
	}
	// Once per pair, ever: a request deleted and asked again, or a second group add, is quiet.
	// A report leaves a row too (at the epoch, outside every day's count), so a report keeps the
	// pair quiet after its evidence expires (suppressRequestPushes).
	tag, err := tx.Exec(ctx, `INSERT INTO request_pushes (recipient, sender, at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`,
		recipient, sender, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	tag, err = tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, conversation_id, kind, seq, sender, quiet, created_at, due_at)
		SELECT d.device_id, d.account_id, $2, 'r', 0, $3, false, $4, $4 FROM devices d JOIN accounts a ON a.id = d.account_id
		WHERE d.account_id = $1 AND d.push_token IS NOT NULL AND d.in_list AND d.signed_out_at IS NULL AND a.banned_at IS NULL`,
		recipient, conv, sender, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// requestSealed is what a request push carries for its own device only (`p.h`): who asks, in
// which conversation, under which handle.
type requestSealed struct {
	Account ids.ID `json:"a"`
	Conv    ids.ID `json:"c"`
	Handle  string `json:"h"`
}

// SealRequest is base64url(nonce || AES-256-GCM(key, nonce, json, label)) with key =
// HMAC-SHA256(push_secret, label("plain.pushreq.v1")): only the device that registered the
// secret reads who asks; APNs sees neither the handle nor the account.
func SealRequest(secret []byte, account, conv ids.ID, handle string) (string, error) {
	plain, err := json.Marshal(requestSealed{Account: account, Conv: conv, Handle: handle})
	if err != nil {
		return "", err
	}
	gcm, err := requestCipher(secret)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	return b64.EncodeToString(gcm.Seal(nonce, nonce, plain, []byte(requestPushLabel))), nil
}

func requestCipher(secret []byte) (cipher.AEAD, error) {
	m := hmac.New(sha256.New, secret)
	m.Write([]byte{byte(len(requestPushLabel))})
	m.Write([]byte(requestPushLabel))
	block, err := aes.NewCipher(m.Sum(nil))
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

// prepareRequestPush rechecks a request job when it is claimed and builds its push: the
// membership is still a request from the job's sender, neither blocked the other, the recipient
// has not reported the sender, and the sender is not banned.
func (s *Service) prepareRequestPush(ctx context.Context, tx pgx.Tx, j pushJob, n apns.Notification, payload pushPayload,
	secret []byte, env apns.Environment, now time.Time) (*outgoing, string, error) {
	if j.Conv == nil || j.Sender == nil {
		return nil, "no_row", nil
	}
	var state string
	var by *ids.ID
	var blocked, reported, banned bool
	var handle *string
	err := tx.QueryRow(ctx, `SELECT m.state, m.requested_by, `+blockedBetweenSQL("$2", "$3")+`,
			EXISTS (SELECT 1 FROM reports WHERE reporter = $2 AND $3 = ANY(reported)),
			a.banned_at IS NOT NULL, a.handle
		FROM conversation_members m, accounts a
		WHERE m.conversation_id = $1 AND m.account_id = $2 AND a.id = $3`, *j.Conv, j.Account, *j.Sender).
		Scan(&state, &by, &blocked, &reported, &banned, &handle)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return nil, "not_member", nil
	case err != nil:
		return nil, "", err
	case blocked:
		return nil, "blocked", nil
	case reported:
		return nil, "reported", nil
	case banned:
		return nil, "banned", nil
	case state != "request" || by == nil || *by != *j.Sender:
		return nil, "answered", nil
	case handle == nil:
		return nil, "no_handle", nil
	}
	sealed, err := SealRequest(secret, *j.Sender, *j.Conv, *handle)
	if err != nil {
		return nil, "", err
	}
	ref := PushRef(secret, *j.Conv)
	payload.APS.Alert = pushAlert{Body: requestPushText}
	payload.APS.Category, payload.APS.Mutable, payload.APS.Thread = requestCategory, 1, requestThread
	// As a message's: active with the sound on the first attempt only. A retry may follow a push
	// that was delivered, so it is passive and silent.
	if j.Attempts == 0 && !j.Quiet {
		payload.APS.Sound, payload.APS.Level = "default", "active"
	} else {
		payload.APS.Level = "passive"
		n.Priority = 5
	}
	payload.P = &pushP{H: sealed, K: "r", R: ref}
	n.CollapseID = "r." + ref
	n.Expiration = now.Add(alertLife)
	if n.Payload, err = json.Marshal(payload); err != nil {
		return nil, "", err
	}
	return &outgoing{job: j, env: env, n: n}, "", nil
}

// suppressRequestPushes records that reporter never gets a request push from the accounts it
// reported: a pair row at the epoch, which counts in no day's cap and outlives the report's
// evidence (ExpireReports deletes reports after 90 days).
func suppressRequestPushes(ctx context.Context, tx pgx.Tx, reporter ids.ID, reported []ids.ID) error {
	_, err := tx.Exec(ctx, `INSERT INTO request_pushes (recipient, sender, at) SELECT $1, r, 'epoch' FROM unnest($2::uuid[]) r
		WHERE r <> $1 ON CONFLICT (recipient, sender) DO NOTHING`, reporter, reported)
	return err
}
