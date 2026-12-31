package devices

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

var kindNames = map[uint8]string{protocol.KindDM: "dm", protocol.KindGroup: "group"}
var roleNames = map[uint8]string{protocol.RoleMember: "member", protocol.RoleAdmin: "admin"}

// commitResult is the answer of POST …/commits.
type commitResult struct {
	Seq               int64  `json:"seq"`
	MembershipVersion uint64 `json:"membership_version"`
	BundleSeq         *int64 `json:"bundle_seq"`
	Duplicate         bool   `json:"duplicate"`
}

// HandleCommit is POST /v1/conversations/{id}/commits.
func (s *Service) HandleCommit(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	var req struct {
		Commit B64         `json:"commit"`
		Sig    B64         `json:"sig"`
		Bundle *wireBundle `json:"bundle"`
	}
	if err := httpx.Body(w, r, bundleBodyLimit, &req); err != nil {
		return err
	}
	k, err := protocol.ParseCommit(req.Commit)
	if err != nil || len(req.Sig) != 64 || k.Conversation != conv {
		return httpx.ErrMalformed
	}
	// The actor is the caller: its account and its bound device.
	if k.ActorAccount != sess.Account || k.ActorDevice != *sess.Device {
		return httpx.ErrForbidden
	}
	hash := protocol.CommitHash(req.Commit, req.Sig)
	// The companion bundle: class control, at the commit's new version.
	var b *bundle
	var companion []byte
	if req.Bundle != nil {
		if b, err = parseBundle(req.Bundle); err != nil {
			return err
		}
		if b.class != protocol.ClassControl || b.Conversation != conv || b.MembershipVersion != k.NewVersion || b.MembershipHash != hash {
			return httpx.ErrMalformed
		}
		companion = b.hash[:]
	}
	var out commitResult
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		out = commitResult{}
		// Lock 1: the actor's guard and every added account's, in id order.
		guards := []ids.ID{sess.Account}
		if k.Op == protocol.OpCreate {
			for _, m := range k.Members {
				if m.Account != sess.Account {
					guards = append(guards, m.Account)
				}
			}
		} else if k.Op == protocol.OpAdd {
			guards = append(guards, k.Targets...)
		}
		sortIDs(guards)
		for _, g := range guards {
			if err := guard(ctx, tx, g); err != nil {
				return err
			}
		}
		if err := checkSanction(ctx, tx, sess.Account); err != nil {
			return err
		}
		// Lock 2.
		c, err := lockConversation(ctx, tx, conv)
		if err != nil {
			return err
		}
		var old []protocol.Member
		var kind uint8
		if c != nil {
			// A repeat of an applied commit answers its first result,
			// before the freshness check.
			var prevCompanion []byte
			var version int64
			err := tx.QueryRow(ctx, `SELECT version, seq, companion_hash, bundle_seq FROM commits WHERE conversation_id = $1 AND commit_hash = $2`,
				conv, hash[:]).Scan(&version, &out.Seq, &prevCompanion, &out.BundleSeq)
			if err == nil {
				if string(prevCompanion) != string(companion) {
					return httpx.E(http.StatusConflict, "idempotency_conflict", "this commit was applied with another companion bundle")
				}
				out.MembershipVersion, out.Duplicate = uint64(version), true
				return nil
			}
			if !errors.Is(err, pgx.ErrNoRows) {
				return err
			}
			// The answers below carry commits: only a current member gets
			// them. For anyone else the conversation does not exist.
			var isMember bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM conversation_members WHERE conversation_id = $1 AND account_id = $2)`,
				conv, sess.Account).Scan(&isMember); err != nil {
				return err
			}
			if !isMember {
				return httpx.ErrNotFound
			}
			if k.Op == protocol.OpCreate || k.PredVersion == 0 {
				// The id is taken: the existing version 1 commit.
				first, err := commitsAbove(ctx, tx, conv, 0, 1, 1)
				if err != nil || len(first) != 1 {
					return errors.Join(err, errors.New("devices: a conversation without its first commit"))
				}
				return httpx.E(http.StatusConflict, "exists", "the conversation exists").
					With("commit", first[0].Commit).With("sig", first[0].Sig)
			}
			// The commit must extend the head.
			if k.PredVersion != c.Version || string(k.PredHash[:]) != string(c.Hash) {
				return membershipStale(ctx, tx, c, k.PredVersion)
			}
			if old, err = membersOf(ctx, tx, conv); err != nil {
				return err
			}
			kind = protocol.KindGroup
			if c.Kind == "dm" {
				kind = protocol.KindDM
			}
		} else if k.Op != protocol.OpCreate {
			return httpx.ErrNotFound
		}
		// The companion's client id time, for a commit not yet applied.
		if b != nil {
			if err := b.checkTime(now); err != nil {
				return err
			}
		}
		// The validity table (protocol §10).
		if err := protocol.CheckCommit(k, old, kind); err != nil {
			return httpx.ErrMalformed
		}
		issued := time.UnixMilli(int64(k.IssuedAt))
		if issued.After(now.Add(clockSkew)) || issued.Before(now.Add(-clockSkew)) {
			return errClockAhead
		}
		// Lock 3 for old and new members.
		every := map[ids.ID]bool{}
		for _, m := range old {
			every[m.Account] = true
		}
		var added []ids.ID
		for _, m := range k.Members {
			if !every[m.Account] {
				added = append(added, m.Account)
			}
			every[m.Account] = true
		}
		all := make([]ids.ID, 0, len(every))
		for a := range every {
			all = append(all, a)
		}
		sortIDs(all)
		if err := lockIdentities(ctx, tx, all); err != nil {
			return err
		}
		// The caller again, under lock 3.
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		// actor_device is in the actor's accepted list and sig verifies.
		var key []byte
		err = tx.QueryRow(ctx, `SELECT device_key FROM devices WHERE device_id = $1 AND account_id = $2 AND in_list AND signed_out_at IS NULL`,
			k.ActorDevice, k.ActorAccount).Scan(&key)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrSessionInvalid
		}
		if err != nil {
			return err
		}
		var dk [32]byte
		copy(dk[:], key)
		if !protocol.VerifyCommit(dk, req.Commit, req.Sig) {
			return errBadSignature
		}
		// Every account a create or add names is a live account.
		if len(added) > 0 {
			var n int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM accounts WHERE id = ANY($1)`, added).Scan(&n); err != nil {
				return err
			}
			if n != len(added) {
				return httpx.ErrNotFound
			}
		}
		// Plain Team never joins a group, nor opens a DM with a banned account (team.go).
		if err := s.teamCommitRules(ctx, tx, sess.Account, k, added); err != nil {
			return err
		}
		// Blocks, request limits and moderation's limits for a group
		// create or add.
		requests := map[ids.ID]bool{}
		if k.Kind == protocol.KindGroup && (k.Op == protocol.OpCreate || k.Op == protocol.OpAdd) {
			if requests, err = checkAdds(ctx, tx, sess.Account, k.Op == protocol.OpCreate, added, now); err != nil {
				return err
			}
		}
		// A new DM is a request for the other member from its creation, unless it accepted the
		// creator before (wire §8): a phone that reads the DM before its first message then
		// lists it as one, and never as an accepted conversation it can't take back
		// (add-friends-redesign §3.2). The first message is the request's one allowed message.
		if k.Kind == protocol.KindDM && k.Op == protocol.OpCreate && c == nil {
			for _, m := range k.Members {
				if m.Account == sess.Account {
					continue
				}
				acc, err := hasAccepted(ctx, tx, m.Account, sess.Account)
				if err != nil {
					return err
				}
				if !acc {
					if err := countNewRequest(ctx, tx, sess.Account, 1, now); err != nil {
						return err
					}
					requests[m.Account] = true
				}
			}
		}
		// Apply: the next seq, the head, the members.
		if c == nil {
			// A new conversation starts at the restore floor (operations 7.4
			// step 7), so a DM made again after a restore is numbered above
			// everything its members hold.
			tag, err := tx.Exec(ctx, `INSERT INTO conversations (id, kind, membership_version, membership_hash, last_seq, created_at)
				VALUES ($1, $2, 0, $3, coalesce((SELECT seq_floor FROM server_state), 0), $4) ON CONFLICT DO NOTHING`, conv, kindNames[k.Kind], hash[:], now)
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				return errRestart // another create took the id: run again and answer exists
			}
			c = &conversation{ID: conv, Kind: kindNames[k.Kind]}
		}
		if err := tx.QueryRow(ctx, `UPDATE conversations SET last_seq = last_seq + 1, membership_version = $2, membership_hash = $3
			WHERE id = $1 RETURNING last_seq`, conv, int64(k.NewVersion), hash[:]).Scan(&out.Seq); err != nil {
			return err
		}
		c.Version, c.Hash, c.LastSeq = k.NewVersion, hash[:], out.Seq
		// A group request its member deletes (a leave while still a request)
		// is counted against the account that asked: after dmRequestMax, that
		// account cannot add it to a group again (checkAdds; review round 2,
		// as M17 did for DMs).
		if k.Kind == protocol.KindGroup && k.Op == protocol.OpLeave {
			if err := countDecline(ctx, tx, conv, sess.Account); err != nil {
				return err
			}
		}
		inNew := map[ids.ID]bool{}
		for _, m := range k.Members {
			inNew[m.Account] = true
		}
		var removedAccounts []ids.ID
		for _, m := range old {
			if !inNew[m.Account] {
				removedAccounts = append(removedAccounts, m.Account)
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM conversation_members WHERE conversation_id = $1 AND NOT (account_id = ANY($2))`,
			conv, memberIDs(k.Members)); err != nil {
			return err
		}
		for _, m := range k.Members {
			// A member added by someone it has not accepted starts as a
			// request (wire §8). An existing member keeps its state.
			state, by, gen := "accepted", (*ids.ID)(nil), (*int64)(nil)
			if requests[m.Account] {
				state, by = "request", &sess.Account
				// A DM request counts its generations from 1 (§8).
				if k.Kind == protocol.KindDM {
					one := int64(1)
					gen = &one
				}
			}
			if _, err := tx.Exec(ctx, `INSERT INTO conversation_members (conversation_id, account_id, role, state, requested_by, generation) VALUES ($1, $2, $3, $4, $5, $6)
				ON CONFLICT (conversation_id, account_id) DO UPDATE SET role = $3`, conv, m.Account, roleNames[m.Role], state, by, gen); err != nil {
				return err
			}
		}
		if k.Kind == protocol.KindDM && k.Op == protocol.OpCreate {
			// Creating a DM with someone accepts them.
			for _, m := range k.Members {
				if m.Account != sess.Account {
					if err := setAccepted(ctx, tx, sess.Account, m.Account, now); err != nil {
						return err
					}
				}
			}
		}
		// Who left: they may still read the chain through this commit.
		for _, m := range old {
			if !inNew[m.Account] {
				// Its counting rows, request message and visible signals go
				// with its membership.
				for _, q := range []string{
					`DELETE FROM unread_items WHERE conversation_id = $1 AND account_id = $2`,
					`DELETE FROM visible WHERE conversation_id = $1 AND account_id = $2`,
				} {
					if _, err := tx.Exec(ctx, q, conv, m.Account); err != nil {
						return err
					}
				}
				if _, err := tx.Exec(ctx, `INSERT INTO former_members (conversation_id, account_id, through_version, removed_at) VALUES ($1, $2, $3, $4)
					ON CONFLICT (conversation_id, account_id) DO UPDATE SET through_version = $3, removed_at = $4`, conv, m.Account, int64(k.NewVersion), now); err != nil {
					return err
				}
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM former_members WHERE conversation_id = $1 AND account_id = ANY($2)`, conv, added); err != nil {
			return err
		}
		// Lock 4 for the companion's prekeys, before any queue (lock 5).
		if b != nil {
			if err := lockPrekeys(ctx, tx, b); err != nil {
				return err
			}
		}
		// A commit row for every device of every account in the old or new
		// member list, so a removed member learns of its removal.
		rows, err := tx.Query(ctx, `SELECT device_id FROM device_queues WHERE account_id = ANY($1)`, all)
		if err != nil {
			return err
		}
		targets, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
		if err != nil {
			return err
		}
		seq := out.Seq
		if err := s.Enqueue(ctx, tx, targets, Row{Kind: "commit", At: now, Conversation: &conv, Seq: &seq,
			Body: map[string]any{"commit": req.Commit, "sig": req.Sig}}); err != nil {
			return err
		}
		// A new request's one notification (request_push.go): after lock 5 on the recipients'
		// queues, as a bundle's is, and in id order, so two transactions take the recipients'
		// request locks in one order.
		var asked []ids.ID
		for a := range requests {
			asked = append(asked, a)
		}
		sortIDs(asked)
		for _, a := range asked {
			if err := s.pushRequest(ctx, tx, conv, a, sess.Account, now); err != nil {
				return err
			}
		}
		// Then the bundle, at the new version.
		if b != nil {
			bseq, _, dup, err := s.accept(ctx, tx, sess, c, b, now)
			if err != nil {
				return err
			}
			if dup {
				// The bundle's client id was accepted before this commit
				// existed: it cannot be this commit's companion.
				return httpx.E(http.StatusConflict, "idempotency_conflict", "the companion bundle was already sent")
			}
			out.BundleSeq = &bseq
		}
		if len(removedAccounts) > 0 {
			// Plan §13.5 "The start's fence": after every wire lock (guard,
			// conversation, identities, prekeys, device_queues), lock affected
			// countdowns rows in ascending key order so removed members'
			// membership change serializes with any start fence.
			if err := lockTargetCountdownsForConversationAccounts(ctx, tx, conv, removedAccounts); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO commits (conversation_id, version, seq, commit, sig, commit_hash, at, companion_hash, bundle_seq)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)`, conv, int64(k.NewVersion), out.Seq, []byte(req.Commit), []byte(req.Sig),
			hash[:], now, companion, out.BundleSeq); err != nil {
			return err
		}
		out.MembershipVersion = k.NewVersion
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

func memberIDs(list []protocol.Member) []ids.ID {
	out := make([]ids.ID, len(list))
	for i, m := range list {
		out[i] = m.Account
	}
	return out
}

// HandleConversations is GET /v1/conversations: every conversation the
// account is in.
func (s *Service) HandleConversations(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT c.id, c.kind, c.membership_version, m.state, m.muted_until
		FROM conversation_members m JOIN conversations c ON c.id = m.conversation_id
		WHERE m.account_id = $1 ORDER BY c.id`, sess.Account)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (map[string]any, error) {
		var id ids.ID
		var kind, state string
		var version int64
		var muted *int64
		err := r.Scan(&id, &kind, &version, &state, &muted)
		return map[string]any{"id": id, "kind": kind, "membership_version": version, "state": state, "muted_until": muted}, err
	})
	if err != nil {
		return err
	}
	if list == nil {
		list = []map[string]any{}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"conversations": list})
	return nil
}

// HandleConversation is GET /v1/conversations/{id}. A former member gets
// what formerConversation says; anyone else who is no member gets 404.
func (s *Service) HandleConversation(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	var out map[string]any
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		var kind string
		var version, lastSeq int64
		var muted, generation *int64
		err := tx.QueryRow(ctx, `SELECT c.kind, c.membership_version, c.last_seq, m.muted_until, m.generation
			FROM conversations c JOIN conversation_members m ON m.conversation_id = c.id AND m.account_id = $2
			WHERE c.id = $1`, conv, sess.Account).Scan(&kind, &version, &lastSeq, &muted, &generation)
		if errors.Is(err, pgx.ErrNoRows) {
			out, err = formerConversation(ctx, tx, conv, sess.Account)
			return err
		}
		if err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT account_id, role, state, accept_ap, accept_sig FROM conversation_members WHERE conversation_id = $1 ORDER BY account_id`, conv)
		if err != nil {
			return err
		}
		members, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (map[string]any, error) {
			var id ids.ID
			var role, state string
			var ap, sig []byte
			err := r.Scan(&id, &role, &state, &ap, &sig)
			m := map[string]any{"account_id": id, "role": role, "state": state}
			// The accepting device's statement (api §8): the reader checks it.
			if ap != nil && sig != nil {
				m["proof"] = map[string]any{"ap": B64(ap), "sig": B64(sig)}
			}
			return m, err
		})
		if err != nil {
			return err
		}
		out = map[string]any{"id": conv, "kind": kind, "membership_version": version, "last_seq": lastSeq,
			"members": members, "muted_until": muted, "generation": generation}
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// formerConversation is what an account that a commit took out may read: the
// conversation as of that commit, with its own entry only, so a phone that was
// away can build the chat the commit then closes. 404 if it was never a member.
//
// The state is always `request`: the real one went with the membership, and a
// request must never read as accepted.
func formerConversation(ctx context.Context, tx pgx.Tx, conv, account ids.ID) (map[string]any, error) {
	var kind string
	var through, lastSeq int64
	var before []byte
	err := tx.QueryRow(ctx, `SELECT c.kind, f.through_version, k.seq, p.commit FROM former_members f
		JOIN conversations c ON c.id = f.conversation_id
		JOIN commits k ON k.conversation_id = f.conversation_id AND k.version = f.through_version
		JOIN commits p ON p.conversation_id = f.conversation_id AND p.version = f.through_version - 1
		WHERE f.conversation_id = $1 AND f.account_id = $2`, conv, account).Scan(&kind, &through, &lastSeq, &before)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, httpx.ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	last, err := protocol.ParseCommit(before)
	if err != nil {
		return nil, err
	}
	role := roleNames[protocol.RoleMember]
	for _, m := range last.Members {
		if m.Account == account {
			role = roleNames[m.Role]
		}
	}
	return map[string]any{"id": conv, "kind": kind, "membership_version": through, "last_seq": lastSeq,
		"members":     []map[string]any{{"account_id": account, "role": role, "state": "request"}},
		"muted_until": nil, "generation": nil}, nil
}

// queryThrough reads the optional `through`: a version number past the limit,
// of any length, counts as the limit.
func queryThrough(r *http.Request) (int64, bool) {
	v := r.URL.Query().Get("through")
	if v != "" && v[0] != '0' && strings.Trim(v, "0123456789") == "" {
		// Digits only: the one possible error is a number past int64.
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n > httpx.MaxSafeInt {
			return httpx.MaxSafeInt, true
		}
	}
	return queryInt(r, "through", httpx.MaxSafeInt, 0, httpx.MaxSafeInt)
}

// HandleCommits is GET /v1/conversations/{id}/commits?after=v&through=w&limit=n.
func (s *Service) HandleCommits(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	conv, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	after, ok1 := queryInt(r, "after", 0, 0, httpx.MaxSafeInt)
	through, ok2 := queryThrough(r)
	limit, ok3 := queryInt(r, "limit", commitsPageLimit, 1, commitsPageLimit)
	if !ok1 || !ok2 || !ok3 {
		return httpx.ErrMalformed
	}
	var version int64
	var permitted *int64
	var commits []SeqCommit
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		// Members read the chain; so does an account a commit removed, up
		// to the commit that removed it (it got that commit's row).
		err := tx.QueryRow(ctx, `SELECT CASE WHEN EXISTS (
				SELECT 1 FROM conversation_members m WHERE m.conversation_id = c.id AND m.account_id = $2)
			THEN c.membership_version
			ELSE (SELECT f.through_version FROM former_members f WHERE f.conversation_id = c.id AND f.account_id = $2) END
			FROM conversations c WHERE c.id = $1`, conv, sess.Account).Scan(&permitted)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && permitted == nil) {
			return httpx.ErrNotFound
		}
		if err != nil {
			return err
		}
		version = *permitted
		if through > version {
			through = version
		}
		commits, err = commitsAbove(ctx, tx, conv, uint64(after), uint64(through), int(limit))
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"membership_version": version, "commits": commits})
	return nil
}
