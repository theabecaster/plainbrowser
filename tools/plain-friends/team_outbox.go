package main

// The outbox (§7.1 step 3, §8.3): every message Plain Team sends is a row
// with a fixed dedup key and client id, written before the first try. The
// sealed bundle is saved before it is posted, so a retry after a crash
// posts the same bytes and the server answers `duplicate`; a bundle the
// server refused (it then wrote nothing) is sealed again under the same
// client id. An `id_reused` answer means an earlier try landed.
//
// Lane 0 (answers, Abe's replies, "fixed" lines) always goes before lane 1
// (welcomes), and at most 20 welcomes go a minute (§7.2).

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

const (
	laneNow   = 0
	laneGreet = 1
)

// outboxRow is one message to send.
type outboxRow struct {
	Key      string
	ClientID proto.ID
	Account  proto.ID
	Device   proto.ID // set: only this device (team_a)
	Kind     string   // welcome, answer, reply, fixed, notice
	Lane     int
	Body     []byte
	Bundle   []byte
	Expires  int64 // unix ms, 0: none
	Tries    int
	Created  int64
	Wall     int64 // the real clock when written (the replica gate)
}

// enqueue writes a row; a row with the same key is kept as it is.
func (t *Team) enqueue(r outboxRow) error {
	if r.ClientID.IsZero() {
		r.ClientID = proto.NewV7(t.now())
	}
	dev := ""
	if !r.Device.IsZero() {
		dev = r.Device.String()
	}
	_, err := t.db.Exec(`INSERT INTO outbox (key, client_id, account, device, kind, lane, body, state, created, expires, wall)
		VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?, ?) ON CONFLICT (key) DO NOTHING`,
		r.Key, r.ClientID.String(), r.Account.String(), dev, r.Kind, r.Lane, r.Body, t.ms(), r.Expires, time.Now().UnixMilli())
	return err
}

func (t *Team) hasOutbox(key string) bool {
	var n int
	t.db.QueryRow(`SELECT count(*) FROM outbox WHERE key = ?`, key).Scan(&n)
	return n > 0
}

func (t *Team) loadOutbox(where string, args ...any) ([]outboxRow, error) {
	rows, err := t.db.Query(`SELECT key, client_id, account, device, kind, lane, body, bundle, expires, tries, created, wall FROM outbox `+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []outboxRow
	for rows.Next() {
		var r outboxRow
		var client, account, dev string
		var bundle []byte
		if err := rows.Scan(&r.Key, &client, &account, &dev, &r.Kind, &r.Lane, &r.Body, &bundle, &r.Expires, &r.Tries, &r.Created, &r.Wall); err != nil {
			return nil, err
		}
		r.ClientID, _ = proto.ParseID(client)
		r.Account, _ = proto.ParseID(account)
		if dev != "" {
			r.Device, _ = proto.ParseID(dev)
		}
		r.Bundle = bundle
		out = append(out, r)
	}
	return out, rows.Err()
}

// outboxSlice is the longest one outbox pass holds the receive loop; a
// send that has started may take up to sendTimeout.
const (
	outboxSlice = 2 * time.Second
	sendTimeout = 15 * time.Second
)

// runOutbox sends what is due: lane 0 first; welcomes only when no lane 0
// row is due, within 20 a minute. It runs on the receive loop, which owns
// the protocol state, so it yields as soon as a queue row is waiting and
// after outboxSlice. With replication on, a row goes only once the replica
// holds it, so a restore can never forget a message that went (and send
// it again under another id); answers are the exception: they live 5 s,
// and the app drops a second answer to the same question.
func (t *Team) runOutbox(ctx context.Context, f *Friend) {
	now := t.now()
	if now.Before(t.outboxAt) {
		return
	}
	start := time.Now()
	due, err := t.loadOutbox(`WHERE state = 'pending' AND next_at <= ? ORDER BY lane, created LIMIT 20`, now.UnixMilli())
	if err != nil {
		f.logf("outbox: %v", err)
		return
	}
	var confirmed int64
	if t.gate != nil {
		confirmed = t.gate.Confirmed().UnixMilli()
	}
	for _, r := range due {
		if ctx.Err() != nil || fatal.isStopping() || f.rowsWaiting() || time.Since(start) > outboxSlice {
			return
		}
		if t.gate != nil && r.Kind != "answer" && r.Wall > confirmed {
			continue // not in the replica yet
		}
		if r.Lane == laneGreet {
			keep := t.greetSent[:0]
			for _, at := range t.greetSent {
				if now.Sub(at) < time.Minute {
					keep = append(keep, at)
				}
			}
			t.greetSent = keep
			if len(t.greetSent) >= greetPerMinute {
				return
			}
		}
		ok := t.sendRow(ctx, f, r)
		if r.Lane == laneGreet && ok {
			t.greetSent = append(t.greetSent, t.now())
		}
	}
}

// rowsWaiting reports whether the event stream holds a row to take.
func (f *Friend) rowsWaiting() bool {
	return f.rx.sc != nil && len(f.rx.sc.events) > 0
}

// finish records a row's end: sent (with its seq), skipped or failed.
func (t *Team) finish(f *Friend, key, state string, seq int64, note string) {
	if _, err := t.db.Exec(`UPDATE outbox SET state = ?, seq = ?, done_at = ?, note = ?, bundle = NULL WHERE key = ?`,
		state, seq, t.ms(), note, key); err != nil {
		f.saveFailed(fmt.Errorf("outbox: %w", err))
	}
}

// retryLater backs a row off: 2^tries seconds, at most 10 minutes; past 3
// days it fails (its client id expires at 30 days anyway).
func (t *Team) retryLater(f *Friend, r outboxRow, err error) {
	if t.now().UnixMilli()-r.Created > (3 * 24 * time.Hour).Milliseconds() {
		t.finish(f, r.Key, "failed", 0, clip(err.Error(), 300))
		f.logf("outbox %s: gave up: %v", r.Key, err)
		return
	}
	wait := time.Duration(1<<min(r.Tries, 10)) * time.Second
	wait = min(wait, 10*time.Minute)
	if _, dberr := t.db.Exec(`UPDATE outbox SET tries = tries + 1, next_at = ?, note = ? WHERE key = ?`,
		t.now().Add(wait).UnixMilli(), clip(err.Error(), 300), r.Key); dberr != nil {
		f.saveFailed(fmt.Errorf("outbox: %w", dberr))
	}
	f.failed("outbox "+r.Key, err)
}

// errNoAudience: nobody to send to (the device or account has gone).
var errNoAudience = errors.New("nobody to send to")

// sendRow sends one outbox row; it reports whether it was sent.
func (t *Team) sendRow(ctx context.Context, f *Friend, r outboxRow) bool {
	if r.Expires != 0 && t.now().UnixMilli() >= r.Expires {
		t.finish(f, r.Key, "skipped", 0, "expired")
		return false
	}
	limit := sendTimeout
	if r.Expires != 0 {
		// An answer's delivery ends with its question's deadline.
		limit = min(limit, time.Duration(r.Expires-t.now().UnixMilli())*time.Millisecond)
	}
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	dm := proto.DMConversationID(f.st.AccountID, r.Account)
	if r.Kind == "welcome" {
		if t.wrote(r.Account) {
			t.finish(f, r.Key, "skipped", 0, "they wrote first")
			return false
		}
	}
	if f.conv(dm).Head() == nil {
		if err := t.openDM(ctx, f, r.Account, r.Kind == "welcome"); err != nil {
			if errors.Is(err, errNoAudience) {
				t.finish(f, r.Key, "skipped", 0, err.Error())
				return false
			}
			t.retryLater(f, r, err)
			return false
		}
	}
	s := Send{Conv: dm, Body: r.Body, To: func(a proto.ID) bool { return a == r.Account }}
	if r.Kind == "answer" {
		dev := r.Device
		s.Class, s.Device = proto.ClassControl, &dev
	} else {
		s.Class = proto.ClassMessage
		s.Notify = func(proto.ID) uint8 { return proto.NotifyNormal }
		f.profile(ctx, dm)
	}
	seq, err := t.post(ctx, f, s, r)
	switch {
	case err == nil:
		t.finish(f, r.Key, "sent", seq, "")
		f.logf("sent %s (seq %d)", r.Key, seq)
		return true
	case errors.Is(err, errNoAudience):
		t.finish(f, r.Key, "skipped", 0, err.Error())
	case api.Transient(err) || errors.Is(err, context.Canceled):
		t.retryLater(f, r, err)
	default:
		switch api.Code(err) {
		case "not_member", "not_found", "expired", "account_banned", "blocked", "not_allowed":
			t.finish(f, r.Key, "failed", 0, err.Error())
			f.logf("outbox %s: %v", r.Key, err)
		default:
			t.retryLater(f, r, err)
		}
	}
	return false
}

// post seals (or reuses the saved bundle) and posts, resealing after a
// refusal that proves nothing was written (messages-api §5, §14).
func (t *Team) post(ctx context.Context, f *Friend, s Send, r outboxRow) (int64, error) {
	cs := f.conv(s.Conv)
	stored := r.Bundle
	var last error
	for attempt := 0; attempt < 4; attempt++ {
		var b api.Bundle
		if stored != nil && json.Unmarshal(stored, &b) == nil && b.ClientID == r.ClientID {
			// the bundle of an earlier try, posted again as it was
		} else {
			sealed, err := f.seal(ctx, cs, r.ClientID, s)
			if err != nil {
				if err.Error() == "nobody to send to" {
					return 0, errNoAudience
				}
				return 0, err
			}
			raw, err := json.Marshal(sealed)
			if err != nil {
				return 0, err
			}
			// Saved before it is posted: a crash after the post sends these bytes again.
			if _, err := t.db.Exec(`UPDATE outbox SET bundle = ? WHERE key = ?`, raw, r.Key); err != nil {
				f.saveFailed(fmt.Errorf("outbox: %w", err))
				return 0, err
			}
			b, stored = *sealed, raw
		}
		res, err := f.c.SendBundle(ctx, &b)
		if err == nil {
			return res.Seq, nil
		}
		last = err
		switch api.Code(err) {
		case "id_reused":
			var e *api.Error
			var first struct {
				Seq int64 `json:"seq"`
			}
			if errors.As(err, &e) {
				json.Unmarshal(e.Body, &first)
			}
			return first.Seq, nil // an earlier try with this client id landed
		case "membership_stale":
			if err := f.catchUp(ctx, s.Conv, err); err != nil {
				return 0, err
			}
			stored = nil
		case "devices_changed", "prekey_stale":
			stored = nil // recipients() reads the current devices again
		default:
			return 0, err
		}
	}
	return 0, last
}

// openDM makes sure the bot holds the DM's chain: the server's commits if
// the DM exists (the person or an earlier try opened it), else the bot's
// own signed create (§7.1 step 3). A deleted account has nobody to greet.
func (t *Team) openDM(ctx context.Context, f *Friend, account proto.ID, create bool) error {
	dm := proto.DMConversationID(f.st.AccountID, account)
	err := f.fetchCommits(ctx, dm, 0, 0)
	if err == nil && f.conv(dm).Head() != nil {
		return nil
	}
	if err != nil && api.Code(err) != "not_found" && api.Code(err) != "not_member" {
		return err
	}
	if !create {
		return errNoAudience // the bot answers only in a DM the person has
	}
	devs, derr := f.c.Devices(ctx, account)
	if derr != nil {
		return derr
	}
	if devs.Deleted || devs.List == nil {
		return errNoAudience
	}
	if _, err := f.createDM(ctx, account); err != nil {
		f.st.dropConv(dm)
		if api.Code(err) == "exists" {
			return f.fetchCommits(ctx, dm, 0, 0)
		}
		return err
	}
	f.logf("opened the DM %s", dm)
	return f.st.save()
}
