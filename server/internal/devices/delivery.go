package devices

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/ratelimit"
)

// delivery is what blocks, requests and mutes decide for one bundle (wire
// §7, §8; the notifications spec's precedence table).
type delivery struct {
	// blocked: recipient accounts with a block between them and the sender.
	// No envelope row is inserted for their devices.
	blocked map[ids.ID]bool
	// request: recipient accounts for whom the conversation is a request.
	// Their rows are queued; nothing is pushed or counted.
	request map[ids.ID]bool
	// counts: recipient accounts that get a counting row; the value is ping.
	counts map[ids.ID]bool
	// notify: each recipient account's strongest notify, after the ping cap.
	notify map[ids.ID]uint8
	muted  map[ids.ID]bool
	// passive: devices that get a countdown's push-to-start; their message
	// push is passive (countdowns.go).
	passive map[ids.ID]bool
	// pending, when > 0, is the DM request generation this message is the
	// one pending message of.
	pending int64
}

// notifyRank orders notify values by strength.
var notifyRank = map[uint8]int{protocol.NotifyNone: 0, protocol.NotifyRetract: 1, protocol.NotifyQuiet: 2, protocol.NotifyNormal: 3, protocol.NotifyPing: 4}

// planDelivery runs the request and block rules for a bundle the caller is
// about to accept. It holds lock 2 and lock 3 for every member, and the
// sender's account_guard. It may write request state; any later refusal
// rolls the transaction back.
func (s *Service) planDelivery(ctx context.Context, tx pgx.Tx, c *conversation, b *bundle, sender, device ids.ID,
	accounts []ids.ID, owner map[ids.ID]ids.ID, capped bool, now time.Time) (*delivery, error) {
	d := &delivery{request: map[ids.ID]bool{}, counts: map[ids.ID]bool{}, notify: map[ids.ID]uint8{}, muted: map[ids.ID]bool{}}
	var others []ids.ID
	for _, a := range accounts {
		if a != sender {
			others = append(others, a)
		}
	}
	states, err := memberRows(ctx, tx, c.ID)
	if err != nil {
		return nil, err
	}
	// Lock 5 for the whole set this bundle may write to, in id order, before
	// the first row: state rows go to devices no envelope names, and a
	// reply that accepts writes to the requester's devices, who may have
	// left the conversation since.
	queues := append([]ids.ID(nil), accounts...)
	if own := states[sender]; own.State != "accepted" && own.RequestedBy != nil {
		queues = append(queues, *own.RequestedBy)
	}
	if err := lockQueues(ctx, tx, queues...); err != nil {
		return nil, err
	}
	if d.blocked, err = blockedWith(ctx, tx, sender, others); err != nil {
		return nil, err
	}
	// A DM request its recipient deleted dmRequestMax times starts no new
	// request: every bundle of the sender's, of any class, is dropped for the
	// recipient as a block drops it, and the sender sees no difference.
	if c.Kind == "dm" && len(others) == 1 && !d.blocked[others[0]] {
		other := others[0]
		if st := states[other]; st.State == "deleted" && st.Generation != nil && *st.Generation >= dmRequestMax {
			acc, err := hasAccepted(ctx, tx, other, sender)
			if err != nil {
				return nil, err
			}
			if !acc {
				d.blocked[other] = true
			}
		}
	}
	if b.class == protocol.ClassMessage {
		// A reply accepts: the sender's own request ends.
		if own := states[sender]; own.State != "accepted" {
			if err := s.acceptRequest(ctx, tx, c, sender, own, &device, now, nil); err != nil {
				return nil, err
			}
		}
		if c.Kind == "dm" && len(others) == 1 {
			other := others[0]
			if err := setAccepted(ctx, tx, sender, other, now); err != nil {
				return nil, err
			}
			if !d.blocked[other] {
				st := states[other]
				acc, err := hasAccepted(ctx, tx, other, sender)
				if err != nil {
					return nil, err
				}
				switch {
				case acc && st.State != "accepted":
					// It accepted the sender elsewhere: no request here.
					if _, err := tx.Exec(ctx, `UPDATE conversation_members SET state = 'accepted' WHERE conversation_id = $1 AND account_id = $2`, c.ID, other); err != nil {
						return nil, err
					}
					if err := s.stateRow(ctx, tx, c.ID, other, nil, now); err != nil {
						return nil, err
					}
					st.State = "accepted"
				case !acc && st.State != "request":
					// A new request starts, with a new generation and a
					// fresh allowance of one message.
					gen := int64(1)
					if st.Generation != nil {
						gen = *st.Generation + 1
					}
					if err := countNewRequest(ctx, tx, sender, 1, now); err != nil {
						return nil, err
					}
					if _, err := tx.Exec(ctx, `UPDATE conversation_members SET state = 'request', generation = $3, requested_by = $4
						WHERE conversation_id = $1 AND account_id = $2`, c.ID, other, gen, sender); err != nil {
						return nil, err
					}
					if err := s.stateRow(ctx, tx, c.ID, other, nil, now); err != nil {
						return nil, err
					}
					// Its notification: at most once per pair, so a request asked
					// again after a delete is quiet.
					if err := s.pushRequest(ctx, tx, c.ID, other, sender, now); err != nil {
						return nil, err
					}
					st.State, st.Generation = "request", &gen
					d.pending = gen
				case !acc:
					// Still a request: one message bundle per generation.
					var has bool
					if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM request_messages WHERE conversation_id = $1 AND sender = $2 AND generation = $3)`,
						c.ID, sender, *st.Generation).Scan(&has); err != nil {
						return nil, err
					}
					if has {
						return nil, errRequestPending
					}
					d.pending = *st.Generation
				}
				states[other] = st
			}
		}
	}
	// The request's gate covers control bundles too (App Review 1.2, audit
	// A11): an edit, a profile or a group_meta is something the person
	// asked sees. A retract only takes the sender's own message back, so it
	// always goes; only a real one, where every envelope to another device
	// says retract (retract_seq alone may ride on any control bundle).
	if b.class == protocol.ClassControl && !b.onlyRetracts() && c.Kind == "dm" && len(others) == 1 && !d.blocked[others[0]] {
		if st := states[others[0]]; st.State == "request" || st.State == "deleted" {
			gen := int64(0)
			if st.Generation != nil {
				gen = *st.Generation
			}
			var n int
			if err := tx.QueryRow(ctx, `INSERT INTO request_controls (conversation_id, sender, generation, n) VALUES ($1, $2, $3, 1)
				ON CONFLICT (conversation_id, sender, generation) DO UPDATE SET n = request_controls.n + 1 RETURNING n`,
				c.ID, sender, gen).Scan(&n); err != nil {
				return nil, err
			}
			if n > requestControlMax {
				return nil, errRequestPending
			}
		}
	}
	// Each recipient account's strongest notify.
	for _, e := range b.Envelopes {
		acct := owner[e.Device]
		if acct == sender {
			continue
		}
		n := e.Notify
		if capped && n == protocol.NotifyPing {
			n = protocol.NotifyNormal
		}
		if cur, seen := d.notify[acct]; !seen || notifyRank[n] > notifyRank[cur] {
			d.notify[acct] = n
		}
	}
	// Counting: the precedence table, top to bottom.
	for acct, n := range d.notify {
		st := states[acct]
		d.muted[acct] = st.mutedAt(now)
		switch {
		case d.blocked[acct]:
		case st.State != "accepted":
			d.request[acct] = true
		case b.class != protocol.ClassMessage:
		case c.Kind == "dm" && d.muted[acct]:
		case n == protocol.NotifyPing:
			d.counts[acct] = true
		case n == protocol.NotifyNormal && !d.muted[acct]:
			d.counts[acct] = false
		}
	}
	return d, nil
}

// apply writes what the plan decided once the bundle has its seq.
func (d *delivery) apply(ctx context.Context, tx pgx.Tx, c *conversation, b *bundle, sender ids.ID, seq int64, now time.Time) error {
	if d.pending > 0 {
		if _, err := tx.Exec(ctx, `INSERT INTO request_messages (conversation_id, sender, generation, seq) VALUES ($1, $2, $3, $4)`,
			c.ID, sender, d.pending, seq); err != nil {
			return err
		}
	}
	if len(d.counts) > 0 {
		accts := make([]ids.ID, 0, len(d.counts))
		for acct := range d.counts {
			accts = append(accts, acct)
		}
		sortIDs(accts)
		pings := make([]bool, len(accts))
		for i, acct := range accts {
			pings[i] = d.counts[acct]
		}
		if _, err := tx.Exec(ctx, `INSERT INTO unread_items (account_id, conversation_id, seq, ping, sender, at)
			SELECT u.account_id, $3, $4, u.ping, $5, $6
			FROM unnest($1::uuid[], $2::boolean[]) AS u(account_id, ping)`, accts, pings, c.ID, seq, sender, now); err != nil {
			return err
		}
	}
	if b.retract != nil {
		// A retract deletes that seq's counting rows for every account.
		if _, err := tx.Exec(ctx, `DELETE FROM unread_items WHERE conversation_id = $1 AND seq = $2`, c.ID, int64(*b.retract)); err != nil {
			return err
		}
	}
	return nil
}

// checkAdds runs the rules for the accounts a group create or add names
// (wire §5, §8; moderation 4.1). It returns the accounts whose membership
// starts as a request. The caller holds the actor's and every added
// account's account_guard, and lock 3 on all of them.
func checkAdds(ctx context.Context, tx pgx.Tx, actor ids.ID, create bool, added []ids.ID, now time.Time) (map[ids.ID]bool, error) {
	var others []ids.ID
	for _, a := range added {
		if a != actor {
			others = append(others, a)
		}
	}
	if create {
		limit, err := byAge(ctx, tx, actor, now, 3, 10)
		if err != nil {
			return nil, err
		}
		if err := ratelimit.Count(ctx, tx, now, actor, "group_create", limit, 1, ratelimit.Day); err != nil {
			return nil, err
		}
	}
	requests := map[ids.ID]bool{}
	if len(others) == 0 {
		return requests, nil
	}
	blocked, err := blockedWith(ctx, tx, actor, others)
	if err != nil {
		return nil, err
	}
	if len(blocked) > 0 {
		return nil, errNotAllowed
	}
	limit, err := byAge(ctx, tx, actor, now, 30, 100)
	if err != nil {
		return nil, err
	}
	if err := ratelimit.Count(ctx, tx, now, actor, "group_add", limit, len(others), ratelimit.Day); err != nil {
		return nil, err
	}
	for _, a := range others {
		acc, err := hasAccepted(ctx, tx, a, actor)
		if err != nil {
			return nil, err
		}
		if acc {
			continue
		}
		// An account that deleted dmRequestMax of the actor's group requests
		// is not asked again: "Couldn't add @ana.", as for a block.
		var declined int
		if err := tx.QueryRow(ctx, `SELECT coalesce((SELECT n FROM group_declines WHERE account_id = $1 AND requester = $2), 0)`,
			a, actor).Scan(&declined); err != nil {
			return nil, err
		}
		if declined >= dmRequestMax {
			return nil, errNotAllowed
		}
		// At most 5 group requests from accounts it has not accepted.
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM conversation_members m JOIN conversations c ON c.id = m.conversation_id
			WHERE m.account_id = $1 AND m.state = 'request' AND c.kind = 'group'
			AND NOT EXISTS (SELECT 1 FROM accepted x WHERE x.a = m.account_id AND x.b = m.requested_by)`, a).Scan(&n); err != nil {
			return nil, err
		}
		if n >= groupRequestLimit {
			return nil, errNotAllowed
		}
		requests[a] = true
	}
	if len(requests) > 0 {
		if err := countNewRequest(ctx, tx, actor, len(requests), now); err != nil {
			return nil, err
		}
	}
	return requests, nil
}

// onlyRetracts reports whether the bundle is an unsend: it names a seq and
// every envelope that is not the sender's own copy says retract.
func (b *bundle) onlyRetracts() bool {
	if b.retract == nil {
		return false
	}
	for _, e := range b.Envelopes {
		if e.Class != protocol.ClassSelf && e.Notify != protocol.NotifyRetract {
			return false
		}
	}
	return true
}
