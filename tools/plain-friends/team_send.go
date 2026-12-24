package main

// The sender (review round 2): the outbox is sent by a worker, never by
// the receive loop. The protocol state has one owner lock (Friend.mu); the
// sender takes it only for state work: reading a conversation, pinning
// lists it has already read, sealing, applying commits. Every request it
// makes itself (devices reads, posting a bundle or a commit, reading a
// DM's commits) runs without the lock, with a client that carries a copy
// of the session. The rare reads the state's own rules make while sealing
// (a device list's history after a gap) still run under it.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// sendTimeout bounds one row's send (an answer's by its deadline).
const sendTimeout = 15 * time.Second

// netClient is a client with the current session, for requests made
// without the lock. The caller holds f.mu.
func (f *Friend) netClient() *api.Client {
	return &api.Client{Base: f.c.Base, Token: f.c.Token, HTTP: f.c.HTTP}
}

// runOutbox sends what is due: lane 0 first; welcomes only when no lane 0
// row is due, within 20 a minute. With replication on, a row goes only
// once the replica holds it, so a restore can never forget a message that
// went (and send it again under another id); answers are the exception:
// they live 5 s, and the app drops a second answer to the same question.
func (t *Team) runOutbox(ctx context.Context, f *Friend) {
	now := t.now()
	due, err := t.loadOutbox(`WHERE state = 'pending' AND next_at <= ? ORDER BY lane, created LIMIT 20`, now.UnixMilli())
	if err != nil {
		t.log.Printf("outbox: %v", err)
		return
	}
	var confirmed int64
	if t.gate != nil {
		confirmed = t.gate.Confirmed().UnixMilli()
	}
	for _, r := range due {
		if ctx.Err() != nil || fatal.isStopping() {
			return
		}
		if t.gate != nil && r.Kind != "answer" && r.Kind != "eval" && r.Wall > confirmed {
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

// finish records a row's end: sent (with its seq), skipped or failed.
func (t *Team) finish(key, state string, seq int64, note string) {
	if _, err := t.db.Exec(`UPDATE outbox SET state = ?, seq = ?, done_at = ?, note = ?, bundle = NULL WHERE key = ?`,
		state, seq, t.ms(), note, key); err != nil {
		t.fatal(fmt.Errorf("outbox: %w", err))
	}
}

// retryLater backs a row off: 2^tries seconds, at most 10 minutes; past 3
// days it fails (its client id expires at 30 days anyway).
func (t *Team) retryLater(r outboxRow, err error) {
	if t.now().UnixMilli()-r.Created > (3 * 24 * time.Hour).Milliseconds() {
		t.finish(r.Key, "failed", 0, clip(err.Error(), 300))
		t.log.Printf("outbox %s: gave up: %v", r.Key, err)
		return
	}
	wait := min(time.Duration(1<<min(r.Tries, 10))*time.Second, 10*time.Minute)
	if _, dberr := t.db.Exec(`UPDATE outbox SET tries = tries + 1, next_at = ?, note = ? WHERE key = ?`,
		t.now().Add(wait).UnixMilli(), clip(err.Error(), 300), r.Key); dberr != nil {
		t.fatal(fmt.Errorf("outbox: %w", dberr))
	}
	t.log.Printf("outbox %s: %v", r.Key, err)
}

// stillPending reports whether the outbox still holds key as pending.
func (t *Team) stillPending(key string) (bool, error) {
	var n int
	err := t.db.QueryRow(`SELECT count(*) FROM outbox WHERE key = ? AND state = 'pending'`, key).Scan(&n)
	return n == 1, err
}

// errNoAudience: nobody to send to (the device or account has gone).
var errNoAudience = errors.New("nobody to send to")

// sendRow sends one outbox row; it reports whether it was sent.
func (t *Team) sendRow(ctx context.Context, f *Friend, r outboxRow) bool {
	if r.Expires != 0 && t.now().UnixMilli() >= r.Expires {
		t.finish(r.Key, "skipped", 0, "expired")
		if r.Kind == "answer" || r.Kind == "eval" {
			t.log.Printf("outbox %s: dropped: its deadline passed before delivery", r.Key)
		}
		return false
	}
	limit := sendTimeout
	if r.Expires != 0 {
		// An answer's delivery ends with its question's deadline.
		limit = min(limit, time.Duration(r.Expires-t.now().UnixMilli())*time.Millisecond)
	}
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	// A delete of the chat (team_forget.go) removes its rows and stops its
	// account's sends under way. Registered first, then the row is read
	// again: a delete either finds this send to stop, or has already removed
	// the row this pass loaded before it.
	defer t.sending.add(r.Account.String(), cancel)()
	if pending, err := t.stillPending(r.Key); err != nil || !pending {
		if err != nil {
			t.log.Printf("outbox %s: %v", r.Key, err)
		}
		return false
	}
	if r.Kind == "welcome" && t.wrote(r.Account) {
		t.finish(r.Key, "skipped", 0, "they wrote first")
		return false
	}
	f.mu.Lock()
	bound, c := f.st.Bound, f.netClient()
	dm := proto.DMConversationID(f.st.AccountID, r.Account)
	have := f.conv(dm).Head() != nil
	profiled := f.conv(dm).Profiled
	f.mu.Unlock()
	if !bound {
		return false // signing in: the next pass
	}
	if !have {
		if err := t.openDM(ctx, f, c, r.Account, r.Kind == "welcome" || r.Kind == kindNotice2); err != nil {
			if errors.Is(err, errNoAudience) {
				t.finish(r.Key, "skipped", 0, err.Error())
				return false
			}
			t.retryLater(r, err)
			return false
		}
	}
	s := Send{Conv: dm, Body: r.Body, To: func(a proto.ID) bool { return a == r.Account }}
	if r.Kind == "answer" || r.Kind == "eval" {
		s.Class = proto.ClassControl
		// One device (an answer), or every device of the account (the news
		// of an AI choice, sendConsentState).
		if !r.Device.IsZero() {
			dev := r.Device
			s.Device = &dev
		}
	} else {
		s.Class = proto.ClassMessage
		s.Notify = func(proto.ID) uint8 { return proto.NotifyNormal }
		if !profiled {
			t.sendProfile(ctx, f, c, dm)
		}
	}
	seq, err := t.post(ctx, f, c, s, r.ClientID, r.Key, r.Bundle)
	switch {
	case err == nil:
		t.finish(r.Key, "sent", seq, "")
		t.log.Printf("sent %s (seq %d)", r.Key, seq)
		return true
	case errors.Is(err, errNoAudience):
		t.finish(r.Key, "skipped", 0, err.Error())
	case r.Kind == "welcome" && api.Code(err) == "not_allowed":
		// The server cancelled this person's greeting (a ban, a block, a
		// deletion): done, never tried again.
		t.finish(r.Key, "skipped", 0, "greeting cancelled by the server")
	case api.Transient(err) || errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded):
		t.retryLater(r, err)
	default:
		switch api.Code(err) {
		case "not_member", "not_found", "expired", "account_banned", "blocked", "not_allowed":
			t.finish(r.Key, "failed", 0, err.Error())
			t.log.Printf("outbox %s: %v", r.Key, err)
		default:
			t.retryLater(r, err)
		}
	}
	return false
}

// sendProfile sends Plain Team's name to a DM once, before its first
// message (talk.go's persona). It is not an outbox row: sent again after a
// crash it says the same name.
func (t *Team) sendProfile(ctx context.Context, f *Friend, c *api.Client, dm proto.ID) {
	body := mustJSON(map[string]any{"t": "profile", "name": persona(teamName).Display})
	s := Send{Conv: dm, Body: body, Class: proto.ClassControl, SelfCopy: true}
	if _, err := t.post(ctx, f, c, s, proto.NewV7(time.Now()), "", nil); err != nil {
		t.log.Printf("profile: %v", err)
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.conv(dm).Profiled = true
	if err := f.st.save(); err != nil {
		t.fatal(fmt.Errorf("profile: %w", err))
	}
}

// readDevices reads the devices of every account a bundle to conv seals
// to (its members), without the lock.
func (t *Team) readDevices(ctx context.Context, f *Friend, c *api.Client, conv proto.ID) (map[proto.ID]*api.Devices, error) {
	f.mu.Lock()
	var accounts []proto.ID
	if head := f.conv(conv).Head(); head != nil {
		for _, m := range head.Members {
			accounts = append(accounts, m.Account)
		}
	}
	f.mu.Unlock()
	out := map[proto.ID]*api.Devices{}
	for _, a := range accounts {
		d, err := c.Devices(ctx, a)
		if err != nil {
			return nil, err
		}
		out[a] = d
	}
	return out, nil
}

// post seals (or reuses the saved bundle) and posts, resealing after a
// refusal that proves nothing was written (messages-api §5, §14). With a
// key, the sealed bundle is saved to that outbox row before it is posted,
// so a retry after a crash posts the same bytes; `id_reused` means an
// earlier try landed.
func (t *Team) post(ctx context.Context, f *Friend, c *api.Client, s Send, client proto.ID, key string, stored []byte) (int64, error) {
	var last error
	for attempt := 0; attempt < 4; attempt++ {
		var b api.Bundle
		if stored != nil && json.Unmarshal(stored, &b) == nil && b.ClientID == client {
			// the bundle of an earlier try, posted again as it was
		} else {
			devs, err := t.readDevices(ctx, f, c, s.Conv)
			if err != nil {
				return 0, err
			}
			s.Devices = devs
			f.mu.Lock()
			sealed, err := f.seal(ctx, f.conv(s.Conv), client, s)
			f.mu.Unlock()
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
			if key != "" {
				// Saved before it is posted: a crash after the post sends these bytes again.
				if _, err := t.db.Exec(`UPDATE outbox SET bundle = ? WHERE key = ?`, raw, key); err != nil {
					t.fatal(fmt.Errorf("outbox: %w", err))
					return 0, err
				}
			}
			b, stored = *sealed, raw
		}
		res, err := c.SendBundle(ctx, &b)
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
			f.mu.Lock()
			cerr := f.catchUp(ctx, s.Conv, err)
			f.mu.Unlock()
			if cerr != nil {
				return 0, cerr
			}
			stored = nil
		case "devices_changed", "prekey_stale":
			stored = nil // the devices are read again
		default:
			return 0, err
		}
	}
	return 0, last
}

// openDM makes sure the bot holds the DM's chain: the server's commits if
// the DM exists (the person or an earlier try opened it), else the bot's
// own signed create (§7.1 step 3). Its reads and posts run without the
// lock; the person's and the bot's lists are pinned first, so applying the
// commits needs no request.
func (t *Team) openDM(ctx context.Context, f *Friend, c *api.Client, account proto.ID, create bool) error {
	f.mu.Lock()
	self := f.st.AccountID
	f.mu.Unlock()
	dm := proto.DMConversationID(self, account)
	devs := map[proto.ID]*api.Devices{}
	for _, a := range []proto.ID{self, account} {
		d, err := c.Devices(ctx, a)
		if err != nil {
			return err
		}
		devs[a] = d
	}
	if devs[account].Deleted || devs[account].List == nil {
		return errNoAudience
	}
	apply := func(list []api.CommitEntry) error {
		f.mu.Lock()
		defer f.mu.Unlock()
		for a, d := range devs {
			if _, err := f.recipientsWith(ctx, a, d); err != nil {
				return err
			}
		}
		for _, e := range list {
			if err := f.applyCommit(ctx, dm, e.Commit, e.Sig, e.Seq); err != nil {
				return err
			}
		}
		return f.st.save()
	}
	list, err := c.Commits(ctx, dm, 0, 0)
	if err == nil && len(list) > 0 {
		return apply(list)
	}
	if err != nil && api.Code(err) != "not_found" && api.Code(err) != "not_member" {
		return err
	}
	if !create {
		return errNoAudience // the bot answers only in a DM the person has
	}
	// Sign the create under the lock, post it without.
	f.mu.Lock()
	members := []proto.Member{{Account: self, Role: proto.RoleAdmin}, {Account: account, Role: proto.RoleAdmin}}
	proto.SortMembers(members)
	cm := &proto.Commit{ConversationID: dm, Kind: proto.KindDM, NewVersion: 1, Op: proto.OpCreate,
		ActorAccount: self, ActorDevice: f.st.DeviceID, IssuedAt: uint64(time.Now().UnixMilli()), Members: members}
	cb, sig := proto.SignCommit(cm, f.st.deviceKey())
	f.mu.Unlock()
	seq, err := c.PostCommit(ctx, dm, cb, sig, nil)
	if err != nil {
		if api.Code(err) == "exists" {
			list, lerr := c.Commits(ctx, dm, 0, 0)
			if lerr != nil {
				return lerr
			}
			return apply(list)
		}
		return err
	}
	if err := apply([]api.CommitEntry{{Seq: seq, Commit: cb, Sig: sig}}); err != nil {
		return err
	}
	t.log.Printf("opened the DM %s", dm)
	return nil
}
