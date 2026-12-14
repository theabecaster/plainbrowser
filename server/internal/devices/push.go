package devices

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"log/slog"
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
		if _, err := tx.Exec(ctx, `DELETE FROM push_jobs WHERE conversation_id = $1 AND seq = $2 AND kind IN ('m', 'p') AND done_at IS NULL`,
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
	inserted := false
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
		if kind == "m" && busy {
			// Updates of a busy group coalesce into one job per device, due
			// 60 s after its first change, never postponed.
			// The predicate is checked again on the row itself: a worker
			// that claimed the job while this waited keeps its payload, and
			// this message gets a job of its own.
			tag, err := tx.Exec(ctx, `UPDATE push_jobs SET seq = $3, q = $4, sender = $5, quiet = quiet AND $6
				WHERE id = (SELECT id FROM push_jobs WHERE device_id = $1 AND conversation_id = $2 AND kind = 'm'
					AND done_at IS NULL AND claimed_at IS NULL ORDER BY id LIMIT 1)
				AND done_at IS NULL AND claimed_at IS NULL`, t.device, c.ID, jobSeq, t.q, sender, quiet)
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 1 {
				continue
			}
			due = now.Add(busyUpdateEvery)
		}
		if _, err := tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, conversation_id, kind, seq, q, sender, quiet, created_at, due_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`, t.device, t.account, c.ID, kind, jobSeq, t.q, sender, quiet, now, due); err != nil {
			return err
		}
		inserted = true
	}
	if inserted {
		_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	}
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
	Body   string `json:"body,omitempty"`
	LocKey string `json:"loc-key,omitempty"`
	Title  string `json:"title,omitempty"`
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
	Attempts int
}

// outgoing is a claimed job ready to send.
type outgoing struct {
	job pushJob
	env apns.Environment
	n   apns.Notification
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
		rows, err := tx.Query(ctx, `SELECT id, device_id, account_id, conversation_id, kind, seq, q, sender, quiet, body, attempts FROM push_jobs
			WHERE done_at IS NULL AND due_at <= $1 AND (claimed_at IS NULL OR claimed_at < $2)
			ORDER BY due_at, id LIMIT $3 FOR UPDATE SKIP LOCKED`, now, now.Add(-pushLease), pushBatch)
		if err != nil {
			return err
		}
		jobs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (pushJob, error) {
			var j pushJob
			err := r.Scan(&j.ID, &j.Device, &j.Account, &j.Conv, &j.Kind, &j.Seq, &j.Q, &j.Sender, &j.Quiet, &j.Body, &j.Attempts)
			return j, err
		})
		if err != nil {
			return err
		}
		for _, j := range jobs {
			o, drop, err := s.preparePush(ctx, tx, j, now)
			if err != nil {
				return err
			}
			if drop != "" {
				if _, err := tx.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = $3 WHERE id = $1`, j.ID, now, drop); err != nil {
					return err
				}
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE push_jobs SET attempts = attempts + 1, claimed_at = $2 WHERE id = $1`, j.ID, now); err != nil {
				return err
			}
			out = append(out, *o)
		}
		return nil
	})
	return out, err
}

// preparePush rechecks one job and builds its push. drop, when not empty,
// is why the job ends without a push.
func (s *Service) preparePush(ctx context.Context, tx pgx.Tx, j pushJob, now time.Time) (o *outgoing, drop string, err error) {
	var token, environment *string
	var secret []byte
	var filtering, banned bool
	err = tx.QueryRow(ctx, `SELECT d.push_token, d.push_environment, d.push_secret, d.push_filtering, a.banned_at IS NOT NULL
		FROM devices d JOIN accounts a ON a.id = d.account_id
		WHERE d.device_id = $1 AND d.in_list AND d.signed_out_at IS NULL`, j.Device).Scan(&token, &environment, &secret, &filtering, &banned)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && (token == nil || environment == nil)) {
		return nil, "no_token", nil
	}
	if err != nil {
		return nil, "", err
	}
	if banned {
		return nil, "banned", nil
	}
	var badge int64
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM unread_items u WHERE u.account_id = $1
		AND u.seq > coalesce((SELECT r.seq FROM account_reads r WHERE r.account_id = u.account_id AND r.conversation_id = u.conversation_id), 0)`,
		j.Account).Scan(&badge); err != nil {
		return nil, "", err
	}
	n := apns.Notification{Token: *token, Topic: s.PushTopic, PushType: "alert", Priority: 10}
	payload := pushPayload{APS: pushAPS{Badge: badge}}
	if j.Kind == "o" {
		// The owner push (moderation 6.1): no user data, no mutable-content.
		payload.APS.Alert = pushAlert{Title: "Plain", Body: *j.Body}
		n.CollapseID = "report"
		n.Expiration = now.Add(alertLife)
		payload.APS.Sound = "default"
		n.Payload, err = json.Marshal(payload)
		return &outgoing{job: j, env: apns.Environment(*environment), n: n}, "", err
	}
	if j.Kind == "r" {
		// A friend request (request_push.go): its own recheck and payload.
		return s.prepareRequestPush(ctx, tx, j, n, payload, secret, apns.Environment(*environment), now)
	}
	conv := *j.Conv
	// The state the job was made under, again (wire §8).
	var kind, state string
	var muted *int64
	var read int64
	var blocked bool
	err = tx.QueryRow(ctx, `SELECT c.kind, m.state, m.muted_until,
			coalesce((SELECT r.seq FROM account_reads r WHERE r.account_id = $2 AND r.conversation_id = $1), 0),
			$3::uuid IS NOT NULL AND `+blockedBetweenSQL("$2", "$3")+`
		FROM conversations c JOIN conversation_members m ON m.conversation_id = c.id AND m.account_id = $2
		WHERE c.id = $1`, conv, j.Account, j.Sender).Scan(&kind, &state, &muted, &read, &blocked)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, "not_member", nil
	}
	if err != nil {
		return nil, "", err
	}
	isMuted := muted != nil && *muted > now.UnixMilli()
	switch {
	case blocked:
		return nil, "blocked", nil
	case state != "accepted":
		return nil, "request", nil
	case j.Kind == "c" || j.Kind == "x":
		if !filtering {
			return nil, "no_filtering", nil
		}
	case read >= j.Seq:
		return nil, "read", nil
	case isMuted && (kind == "dm" || j.Kind == "m"):
		return nil, "muted", nil
	}
	ref := PushRef(secret, conv)
	p := &pushP{K: j.Kind, R: ref, RS: read, S: j.Seq}
	payload.P = p
	payload.APS.Alert = pushAlert{LocKey: "NEW_MESSAGE"}
	payload.APS.Category, payload.APS.Mutable, payload.APS.Target, payload.APS.Thread = "msg", 1, ref, ref
	payload.APS.Level = "passive"
	n.CollapseID = "m." + ref
	sound := false
	switch j.Kind {
	case "m", "p":
		row, gate, relevance := "m", dmSoundGate, 0.8
		if kind == "group" {
			gate = groupSoundGate
			var busy bool
			if err := tx.QueryRow(ctx, `SELECT busy FROM conversations WHERE id = $1`, conv).Scan(&busy); err != nil {
				return nil, "", err
			}
			if busy {
				gate = busyGroupGate
			}
		}
		if j.Kind == "p" {
			row, gate, relevance = "p", pingSoundGate, 1
			n.CollapseID = "p." + ref
		}
		payload.APS.Relevance = &relevance
		// The row's count and its other senders.
		var count, others int64
		if err := tx.QueryRow(ctx, `SELECT count(*), count(DISTINCT sender) FILTER (WHERE sender IS DISTINCT FROM $5)
			FROM unread_items WHERE account_id = $1 AND conversation_id = $2 AND seq > $3 AND (ping OR NOT $4)`,
			j.Account, conv, read, j.Kind == "p", j.Sender).Scan(&count, &others); err != nil {
			return nil, "", err
		}
		p.N, p.W = &count, &others
		// The sound: only on a first attempt, only when the row's gate
		// allows it; the reservation is written here, before sending.
		if j.Attempts == 0 && !j.Quiet {
			// The row is created first and then locked, so two workers
			// with two jobs of one row decide one after the other.
			if _, err := tx.Exec(ctx, `INSERT INTO push_rows (device_id, conversation_id, row, seq, at) VALUES ($1, $2, $3, 0, 'epoch')
				ON CONFLICT (device_id, conversation_id, row) DO NOTHING`, j.Device, conv, row); err != nil {
				return nil, "", err
			}
			var lastSeq int64
			var lastAt time.Time
			err := tx.QueryRow(ctx, `SELECT seq, at FROM push_rows WHERE device_id = $1 AND conversation_id = $2 AND row = $3 FOR UPDATE`,
				j.Device, conv, row).Scan(&lastSeq, &lastAt)
			switch {
			case err != nil:
				return nil, "", err
			case lastSeq == 0:
				sound = true // no reservation yet
			case lastAt.After(now):
				// The clock went back: never a second sound.
			case now.Sub(lastAt) >= gate:
				sound = true
			case row == "m" && read >= lastSeq:
				sound = true // the account read past the last reserved seq
			}
			if sound {
				if _, err := tx.Exec(ctx, `UPDATE push_rows SET seq = $4, at = $5 WHERE device_id = $1 AND conversation_id = $2 AND row = $3`,
					j.Device, conv, row, j.Seq, now); err != nil {
					return nil, "", err
				}
			}
		}
		if !sound && j.Kind == "m" {
			n.Priority = 5 // a passive update
		}
	case "c":
		// A clear carries the read position the rows are removed up to.
		p.S = read
	}
	if sound {
		payload.APS.Sound, payload.APS.Level = "default", "active"
		n.Expiration = now.Add(alertLife)
	}
	// The envelope: in the push when it is small, else its queue number.
	if j.Kind != "c" {
		if j.Q == nil {
			return nil, "no_row", nil
		}
		var body []byte
		err := tx.QueryRow(ctx, `SELECT body FROM queue_rows WHERE device_id = $1 AND q = $2 AND kind = 'envelope'`, j.Device, *j.Q).Scan(&body)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, "acknowledged", nil // the device has the row already, or it was withdrawn
		}
		if err != nil {
			return nil, "", err
		}
		var env struct {
			PrekeyID B64 `json:"prekey_id"`
			Enc      B64 `json:"enc"`
			CT       B64 `json:"ct"`
		}
		if err := json.Unmarshal(body, &env); err != nil {
			return nil, "", err
		}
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
	return &outgoing{job: j, env: apns.Environment(*environment), n: n}, "", nil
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
			// Plan §13.5 "The start's fence": lock affected countdowns rows in
			// ascending key order before clearing the device's tokens.
			devs := []ids.ID{o.job.Device}
			lockedKeys, err := lockTargetCountdownsForDevices(ctx, tx, devs)
			if err != nil {
				return err
			}
			// The activity token and tag follow the push token's environment, so they go too.
			if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = NULL, push_environment = NULL, push_secret = NULL, push_filtering = false,
				activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
				WHERE device_id = $1 AND push_token = $2`, o.job.Device, o.n.Token); err != nil {
				return err
			}
			extra, err := hasUnlockedTargetCountdowns(ctx, tx, devs, lockedKeys)
			if err != nil {
				return err
			}
			if extra {
				return errRestart
			}
			_, err = tx.Exec(ctx, `UPDATE push_jobs SET done_at = $2, outcome = 'token_gone' WHERE id = $1`, o.job.ID, now)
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
