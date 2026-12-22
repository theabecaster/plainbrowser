package devices

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/ratelimit"
)

// Limits of wire §5 and §15.
const (
	bundleBodyLimit = 4 << 20
	clientIDAhead   = 10 * time.Minute
	clientIDLife    = 30 * 24 * time.Hour
	dedupLife       = 37 * 24 * time.Hour
	retractWindow   = 24 * time.Hour
	prekeySlack     = 10 * time.Minute
	messagesPerMin  = 30
	otherPerMin     = 120
	pingsPerMin     = 3
	// pingsPerHour caps the messages one sender's pings can break a mute with, per conversation
	// and per clock hour (group mentions, docs/research/group-mentions-design.md §4.6).
	pingsPerHour     = 10
	teamRateFactor   = 10
	commitsPageLimit = 100
)

var (
	errBadClassNotify = bad("bad_class_notify")
	errBadLength      = bad("bad_length")
	errHashMismatch   = bad("hash_mismatch")
	errBadRetract     = bad("bad_retract")
	errExpired        = httpx.E(http.StatusGone, "expired", "client id older than 30 days")
	errNotMember      = httpx.E(http.StatusForbidden, "not_member", "not a member of the conversation")
)

// wireEnvelope is one envelope of a bundle on the wire.
type wireEnvelope struct {
	DeviceID ids.ID `json:"device_id"`
	PrekeyID B64    `json:"prekey_id"`
	Class    string `json:"class"`
	Notify   string `json:"notify"`
	Enc      B64    `json:"enc"`
	CT       B64    `json:"ct"`
}

// wireBundle is the bundle object of wire §5.
type wireBundle struct {
	ClientID          ids.ID         `json:"client_id"`
	ConversationID    ids.ID         `json:"conversation_id"`
	MembershipVersion uint64         `json:"membership_version"`
	MembershipHash    B64            `json:"membership_hash"`
	Excluded          []ids.ID       `json:"excluded"`
	RetractSeq        *uint64        `json:"retract_seq"`
	Hash              B64            `json:"hash"`
	Envelopes         []wireEnvelope `json:"envelopes"`
}

// bundle is a bundle that passed checks 1 to 3.
type bundle struct {
	protocol.Bundle
	hash    [32]byte
	class   uint8 // the bundle's class: that of its non-self envelopes, else self
	retract *uint64
	// cd is the bundle's countdown members (POST /v1/bundles only; nil:
	// none); countdownAnswer is what accept decided about them, or what the
	// first accept decided for a duplicate ("" when it carried none).
	cd              *countdownMeta
	countdownAnswer string
}

// parseBundle runs checks 1 and 2 of wire §5: shape and hash. checkTime
// is check 3.
func parseBundle(w *wireBundle) (*bundle, error) {
	// 1. Shape.
	if len(w.Envelopes) < 1 || len(w.Envelopes) > protocol.MaxEnvelopes || len(w.MembershipHash) != 32 ||
		len(w.Hash) != 32 || len(w.Excluded) > protocol.MaxMembers || w.MembershipVersion < 1 || w.MembershipVersion > httpx.MaxSafeInt {
		return nil, httpx.ErrMalformed
	}
	b := &bundle{retract: w.RetractSeq}
	b.ClientID, b.Conversation, b.MembershipVersion = w.ClientID, w.ConversationID, w.MembershipVersion
	copy(b.MembershipHash[:], w.MembershipHash)
	b.Excluded = append(b.Excluded, w.Excluded...)
	if w.RetractSeq != nil {
		if *w.RetractSeq < 1 || *w.RetractSeq > httpx.MaxSafeInt {
			return nil, httpx.ErrMalformed
		}
		b.RetractSeq = *w.RetractSeq
	}
	b.class = protocol.ClassSelf
	retracts := false
	for _, e := range w.Envelopes {
		class, okClass := protocol.ClassNames[e.Class]
		notify, okNotify := protocol.NotifyNames[e.Notify]
		if !okClass || !okNotify || len(e.PrekeyID) != 16 || len(e.Enc) != 32 {
			return nil, httpx.ErrMalformed
		}
		// Ephemeral envelopes are not queued: they go to the typing
		// endpoint only.
		if class == protocol.ClassEphemeral || !protocol.NotifyAllowed(class, notify) {
			return nil, errBadClassNotify
		}
		if class != protocol.ClassSelf {
			// The non-self envelopes of one bundle all have one class.
			if b.class != protocol.ClassSelf && b.class != class {
				return nil, errBadClassNotify
			}
			b.class = class
		}
		retracts = retracts || notify == protocol.NotifyRetract
		env := protocol.Envelope{Device: e.DeviceID, Class: class, Notify: notify, CT: e.CT}
		copy(env.Prekey[:], e.PrekeyID)
		copy(env.Enc[:], e.Enc)
		b.Envelopes = append(b.Envelopes, env)
	}
	for _, e := range b.Envelopes {
		// 32784 only in a control bundle of exactly one envelope.
		resend := len(b.Envelopes) == 1 && e.Class == protocol.ClassControl
		if !protocol.LegalCT(len(e.CT), resend) {
			return nil, errBadLength
		}
	}
	if retracts && w.RetractSeq == nil {
		return nil, httpx.ErrMalformed
	}
	if !b.Canonical() {
		return nil, httpx.ErrMalformed
	}
	// 2. The hash.
	b.hash = b.Hash()
	if string(b.hash[:]) != string(w.Hash) {
		return nil, errHashMismatch
	}
	if _, ok := b.ClientID.V7Time(); !ok {
		return nil, httpx.ErrMalformed
	}
	return b, nil
}

// checkTime is check 3: client_id is a UUIDv7 at most 10 minutes ahead and
// at most 30 days behind.
func (b *bundle) checkTime(now time.Time) error {
	at, _ := b.ClientID.V7Time()
	if at.After(now.Add(clientIDAhead)) {
		return errClockAhead
	}
	if at.Before(now.Add(-clientIDLife)) {
		return errExpired
	}
	return nil
}

// lockPrekeys takes lock 4 FOR SHARE on the prekeys the bundle seals to.
func lockPrekeys(ctx context.Context, tx pgx.Tx, b *bundle) error {
	devs := make([]ids.ID, len(b.Envelopes))
	pks := make([][]byte, len(b.Envelopes))
	for i, e := range b.Envelopes { // sorted by device id
		devs[i], pks[i] = e.Device, e.Prekey[:]
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM prekeys p
		JOIN unnest($1::uuid[], $2::bytea[]) AS u(device_id, prekey_id) ON p.device_id = u.device_id AND p.prekey_id = u.prekey_id
		ORDER BY p.device_id, p.prekey_id FOR SHARE OF p`, devs, pks)
	return err
}

// conversation is a locked conversations row.
type conversation struct {
	ID      ids.ID
	Kind    string
	Version uint64
	Hash    []byte
	LastSeq int64
}

// lockConversation takes lock 2. nil: no such conversation.
func lockConversation(ctx context.Context, tx pgx.Tx, id ids.ID) (*conversation, error) {
	c := conversation{ID: id}
	var version int64
	err := tx.QueryRow(ctx, `SELECT kind, membership_version, membership_hash, last_seq FROM conversations WHERE id = $1 FOR UPDATE`, id).
		Scan(&c.Kind, &version, &c.Hash, &c.LastSeq)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	c.Version = uint64(version)
	return &c, err
}

// membersOf reads a conversation's member list, sorted by account.
func membersOf(ctx context.Context, q db.Querier, conv ids.ID) ([]protocol.Member, error) {
	rows, err := q.Query(ctx, `SELECT account_id, role FROM conversation_members WHERE conversation_id = $1 ORDER BY account_id`, conv)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (protocol.Member, error) {
		var m protocol.Member
		var role string
		err := r.Scan(&m.Account, &role)
		m.Role = protocol.RoleMember
		if role == "admin" {
			m.Role = protocol.RoleAdmin
		}
		return m, err
	})
}

// SeqCommit is a commit with its conversation seq.
type SeqCommit struct {
	Seq    int64 `json:"seq"`
	Commit B64   `json:"commit"`
	Sig    B64   `json:"sig"`
}

func commitsAbove(ctx context.Context, q db.Querier, conv ids.ID, after, through uint64, limit int) ([]SeqCommit, error) {
	rows, err := q.Query(ctx, `SELECT seq, commit, sig FROM commits WHERE conversation_id = $1 AND version > $2 AND version <= $3
		ORDER BY version LIMIT $4`, conv, int64(after), int64(through), limit)
	if err != nil {
		return nil, err
	}
	out, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (SeqCommit, error) {
		var c SeqCommit
		var commit, sig []byte
		err := r.Scan(&c.Seq, &commit, &sig)
		c.Commit, c.Sig = commit, sig
		return c, err
	})
	if out == nil {
		out = []SeqCommit{}
	}
	return out, err
}

// membershipStale is 409 membership_stale: the head's version and the
// commits above the caller's version; when the caller's version is the
// head's or higher, the head commit alone.
func membershipStale(ctx context.Context, tx pgx.Tx, c *conversation, callerVersion uint64) error {
	after := callerVersion
	if after >= c.Version {
		after = c.Version - 1
	}
	commits, err := commitsAbove(ctx, tx, c.ID, after, c.Version, protocol.MaxMembers*8)
	if err != nil {
		return err
	}
	return httpx.E(http.StatusConflict, "membership_stale", "the membership version is not current").
		With("membership_version", c.Version).With("commits", commits)
}

// lockIdentities takes lock 3 FOR SHARE on every account's identity row,
// in ascending id order.
func lockIdentities(ctx context.Context, tx pgx.Tx, accounts []ids.ID) error {
	if len(accounts) == 0 {
		return nil
	}
	sorted := append([]ids.ID(nil), accounts...)
	sortIDs(sorted)
	gates := make([]int64, 0, len(sorted))
	dedup := sorted[:0]
	for i, a := range sorted {
		if i > 0 && a == dedup[len(dedup)-1] {
			continue
		}
		dedup = append(dedup, a)
		gates = append(gates, identityGate(a))
	}
	// The gates first, in ascending account id order: they exist for accounts
	// with no identity row yet.
	if err := db.XactLockKeysShared(ctx, tx, gates); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_identity WHERE account_id = ANY($1) ORDER BY account_id FOR SHARE`, dedup)
	return err
}

// changedAccount is one entry of devices_changed.
type changedAccount struct {
	AccountID ids.ID        `json:"account_id"`
	List      *SignedList   `json:"list"`
	Devices   []DeviceEntry `json:"devices"`
}

// accept runs checks 4 to 10 and the accepting transaction's writes for a
// bundle whose conversation row c the caller holds FOR UPDATE, with the
// sender's account_guard. It returns the bundle's seq, or the first
// answer's seq with duplicate true.
func (s *Service) accept(ctx context.Context, tx pgx.Tx, sess *auth.Session, c *conversation, b *bundle, now time.Time) (seq int64, at time.Time, duplicate bool, err error) {
	sender, device := sess.Account, *sess.Device
	// 4. The dedup key.
	var prevHash []byte
	var prevCountdown *string
	err = tx.QueryRow(ctx, `SELECT hash, seq, accepted_at, countdown FROM sent_bundles WHERE account_id = $1 AND device_id = $2 AND client_id = $3`,
		sender, device, b.ClientID).Scan(&prevHash, &seq, &at, &prevCountdown)
	if err == nil {
		if string(prevHash) == string(b.hash[:]) {
			if prevCountdown != nil {
				b.countdownAnswer = *prevCountdown
			}
			return seq, at, true, nil
		}
		return 0, at, false, httpx.E(http.StatusConflict, "id_reused", "client id already accepted with another hash").With("seq", seq)
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return 0, at, false, err
	}
	fail := func(err error) (int64, time.Time, bool, error) { return 0, now, false, err }
	// 6. The conversation, the sender's membership, the head.
	if c == nil {
		return fail(httpx.ErrNotFound)
	}
	members, err := membersOf(ctx, tx, c.ID)
	if err != nil {
		return fail(err)
	}
	isMember := map[ids.ID]bool{}
	accounts := make([]ids.ID, 0, len(members))
	for _, m := range members {
		isMember[m.Account] = true
		accounts = append(accounts, m.Account)
	}
	if !isMember[sender] {
		return fail(errNotMember)
	}
	if b.MembershipVersion != c.Version || string(b.MembershipHash[:]) != string(c.Hash) {
		return fail(membershipStale(ctx, tx, c, b.MembershipVersion))
	}
	// 7. Audience, under lock 3 on every member's identity.
	if err := lockIdentities(ctx, tx, accounts); err != nil {
		return fail(err)
	}
	// 5, and the sender itself, read again under lock 3: a sign-out or a
	// list that removed the device takes that lock FOR UPDATE, so from here
	// the sender cannot be revoked before this commits.
	if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
		return fail(err)
	}
	var senderLive bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM devices WHERE device_id = $1 AND account_id = $2 AND in_list AND signed_out_at IS NULL)`,
		device, sender).Scan(&senderLive); err != nil {
		return fail(err)
	}
	if !senderLive {
		return fail(httpx.ErrSessionInvalid)
	}
	differs := map[ids.ID]bool{}
	excluded := map[ids.ID]bool{}
	for _, e := range b.Excluded {
		// excluded names only member accounts, never the sender: anything
		// else is an audience the server does not accept (check 7).
		if !isMember[e] || e == sender {
			differs[sender] = true
			continue
		}
		excluded[e] = true
	}
	owner, live, err := listedDevices(ctx, tx, accounts, now)
	if err != nil {
		return fail(err)
	}
	sealed := map[ids.ID]bool{}
	for _, e := range b.Envelopes {
		acct, known := owner[e.Device]
		if !known {
			// Not a listed device of any member. If it belongs to a member
			// whose list dropped it, that member's devices changed.
			var of ids.ID
			err := tx.QueryRow(ctx, `SELECT account_id FROM devices WHERE device_id = $1`, e.Device).Scan(&of)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return fail(err)
			}
			if err == nil && isMember[of] {
				differs[of] = true
			} else {
				differs[sender] = true // a device of no member
			}
			continue
		}
		sealed[e.Device] = true
		switch {
		case e.Class == protocol.ClassSelf && acct != sender:
			differs[acct] = true // self goes to the sender's own devices only
		case excluded[acct], !live[e.Device]:
			differs[acct] = true // a dormant device is never sealed to
		}
	}
	if b.class == protocol.ClassMessage {
		// Exactly the required devices: every non-dormant listed device of
		// every member not excluded, the sender's own included.
		for d, acct := range owner {
			if live[d] && !excluded[acct] && !sealed[d] {
				differs[acct] = true
			}
		}
	}
	if len(differs) > 0 {
		changed, err := s.changedAccounts(ctx, tx, differs, now)
		if err != nil {
			return fail(err)
		}
		return fail(httpx.E(http.StatusConflict, "devices_changed", "recipient devices differ").With("accounts", changed))
	}
	// 8. Prekeys, under lock 4 FOR SHARE, against the transaction's time.
	devs := make([]ids.ID, len(b.Envelopes))
	pks := make([][]byte, len(b.Envelopes))
	for i, e := range b.Envelopes { // sorted by device id
		devs[i], pks[i] = e.Device, e.Prekey[:]
	}
	ms := now.UnixMilli()
	rows, err := tx.Query(ctx, `SELECT p.device_id FROM prekeys p
		JOIN unnest($1::uuid[], $2::bytea[]) AS u(device_id, prekey_id) ON p.device_id = u.device_id AND p.prekey_id = u.prekey_id
		WHERE p.retired_at IS NULL AND p.not_before - $4 <= $3 AND p.not_after + $4 > $3
		ORDER BY p.device_id, p.prekey_id FOR SHARE OF p`, devs, pks, ms, prekeySlack.Milliseconds())
	if err != nil {
		return fail(err)
	}
	good, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return fail(err)
	}
	if len(good) != len(devs) {
		ok := map[ids.ID]bool{}
		for _, d := range good {
			ok[d] = true
		}
		stale := []DeviceEntry{}
		for _, d := range devs {
			if ok[d] {
				continue
			}
			entries, err := DevicesOf(ctx, tx, owner[d], now)
			if err != nil {
				return fail(err)
			}
			for _, e := range entries {
				if e.DeviceID == d {
					stale = append(stale, e)
				}
			}
		}
		return fail(httpx.E(http.StatusConflict, "prekey_stale", "a prekey is not current").With("devices", stale))
	}
	// 9. retract_seq names a message of this conversation sent by this
	// account within 24 hours.
	if b.retract != nil {
		var found bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM sent_bundles WHERE conversation_id = $1 AND seq = $2
			AND account_id = $3 AND class = $4 AND accepted_at > $5)`, c.ID, int64(*b.retract), sender, protocol.ClassMessage,
			now.Add(-retractWindow)).Scan(&found); err != nil {
			return fail(err)
		}
		if !found {
			return fail(errBadRetract)
		}
	}
	// 10. Rates (wire §15).
	kind, limit := "bundle_message", messagesPerMin
	if b.class != protocol.ClassMessage {
		kind, limit = "bundle_other", otherPerMin
	}
	// Plain Team answers every asker from one account: its rates are ten
	// times a person's, so a launch burst at ten times today's sign-ups (200
	// answers a minute, design §8.5) never meets them. It signs in only with
	// its own secret (team.go).
	if team := s.team(); team != ids.Nil && sender == team {
		limit *= teamRateFactor
	}
	if err := ratelimit.Count(ctx, tx, now, sender, kind, limit, 1, ratelimit.Minute); err != nil {
		return fail(err)
	}
	// The ping cap: 3 a minute and 10 a clock hour per sender per conversation; the
	// rest become normal on the row. The minute is checked first: a message it caps
	// does not count toward the hour.
	pings := false
	for _, e := range b.Envelopes {
		pings = pings || e.Notify == protocol.NotifyPing
	}
	capped := false
	if pings {
		for _, w := range []struct {
			kind  string
			limit int
			win   ratelimit.Window
		}{{"ping:", pingsPerMin, ratelimit.Minute}, {"pingh:", pingsPerHour, ratelimit.Hour}} {
			err := ratelimit.Count(ctx, tx, now, sender, w.kind+c.ID.String(), w.limit, 1, w.win)
			var he *httpx.Error
			if errors.As(err, &he) && he.Status == http.StatusTooManyRequests {
				capped = true
				break
			} else if err != nil {
				return fail(err)
			}
		}
	}

	// Requests and blocks (wire §8), under lock 3.
	plan, err := s.planDelivery(ctx, tx, c, b, sender, device, accounts, owner, capped, now)
	if err != nil {
		return fail(err)
	}

	// The writes: seq, the dedup key, then each recipient's row.
	if err := tx.QueryRow(ctx, `UPDATE conversations SET last_seq = last_seq + 1 WHERE id = $1 RETURNING last_seq`, c.ID).Scan(&seq); err != nil {
		return fail(err)
	}
	c.LastSeq = seq
	counted := false
	for _, e := range b.Envelopes {
		counted = counted || (e.Class == protocol.ClassMessage && (e.Notify == protocol.NotifyNormal || e.Notify == protocol.NotifyPing))
	}
	if _, err := tx.Exec(ctx, `INSERT INTO sent_bundles (account_id, device_id, client_id, hash, conversation_id, seq, class, accepted_at, counted)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)`, sender, device, b.ClientID, b.hash[:], c.ID, seq, int16(b.class), now, counted); err != nil {
		return fail(err)
	}
	if err := plan.apply(ctx, tx, c, b, sender, seq, now); err != nil {
		return fail(err)
	}
	// Lock 5 for every recipient device, in id order, then the rows.
	classNames, notifyNames := names(protocol.ClassNames), names(protocol.NotifyNames)
	conv := c.ID
	items := make([]enqueueItem, 0, len(b.Envelopes))
	type queuedEnv struct {
		device ids.ID
		notify uint8
	}
	queuedEnvs := make([]queuedEnv, 0, len(b.Envelopes))
	for _, e := range b.Envelopes {
		if plan.blocked[owner[e.Device]] {
			continue // content stops both ways between blocked accounts
		}
		notify := e.Notify
		if capped && notify == protocol.NotifyPing {
			notify = protocol.NotifyNormal
		}
		items = append(items, enqueueItem{
			Device: e.Device,
			Body: map[string]any{
				"sender_device": device, "client_id": b.ClientID, "class": classNames[e.Class], "notify": notifyNames[notify],
				"retract_seq": b.retract, "prekey_id": B64(e.Prekey[:]), "enc": B64(e.Enc[:]), "ct": B64(e.CT),
			},
		})
		queuedEnvs = append(queuedEnvs, queuedEnv{device: e.Device, notify: notify})
	}
	numbers, err := s.enqueueMany(ctx, tx, Row{Kind: "envelope", At: now, Conversation: &conv, Seq: &seq, Sender: &sender}, items)
	if err != nil {
		return fail(err)
	}
	var pushes []pushTarget
	for _, e := range queuedEnvs {
		if q, queued := numbers[e.device]; queued && owner[e.device] != sender {
			pushes = append(pushes, pushTarget{device: e.device, account: owner[e.device], notify: e.notify, q: q})
		}
	}
	// A countdown's metadata (countdowns.go): never a refusal of the bundle.
	if b.cd != nil {
		passive, answer, err := s.applyCountdown(ctx, tx, c, b, plan, sender, owner, seq, now)
		if err != nil {
			return fail(err)
		}
		plan.passive, b.countdownAnswer = passive, answer
		if _, err := tx.Exec(ctx, `UPDATE sent_bundles SET countdown = $4 WHERE account_id = $1 AND device_id = $2 AND client_id = $3`,
			sender, device, b.ClientID, answer); err != nil {
			return fail(err)
		}
	}
	// Plain Team's message bundle in a DM (team.go): its first is not
	// pushed, and it completes the other member's greeting.
	if team := s.team(); team != ids.Nil && sender == team && c.Kind == "dm" && b.class == protocol.ClassMessage {
		first, err := s.teamBundle(ctx, tx, c.ID, accounts, now)
		if err != nil {
			return fail(err)
		}
		if first {
			pushes = nil
		}
	} else if team != ids.Nil && sender != team && c.Kind == "dm" && b.class == protocol.ClassMessage && slices.Contains(accounts, team) {
		if err := s.teamPersonWrote(ctx, tx, sender, now); err != nil {
			return fail(err)
		}
	}
	// One notification job per recipient row whose precedence allows a push.
	if err := s.pushForBundle(ctx, tx, c, b, plan, sender, seq, pushes, now); err != nil {
		return fail(err)
	}
	return seq, now, false, nil
}

func names(m map[string]uint8) map[uint8]string {
	out := map[uint8]string{}
	for k, v := range m {
		out[v] = k
	}
	return out
}

// listedDevices returns, for the accounts, each listed device's account
// and whether it is live (not dormant).
func listedDevices(ctx context.Context, q db.Querier, accounts []ids.ID, now time.Time) (owner map[ids.ID]ids.ID, live map[ids.ID]bool, err error) {
	owner, live = map[ids.ID]ids.ID{}, map[ids.ID]bool{}
	ms := now.UnixMilli()
	rows, err := q.Query(ctx, `SELECT d.device_id, d.account_id, d.signed_out_at IS NULL AND EXISTS (
			SELECT 1 FROM prekeys p WHERE p.device_id = d.device_id AND p.retired_at IS NULL AND p.not_before <= $2 AND p.not_after > $2)
		FROM devices d WHERE d.account_id = ANY($1) AND d.in_list`, accounts, ms)
	if err != nil {
		return nil, nil, err
	}
	var d, a ids.ID
	var ok bool
	_, err = pgx.ForEachRow(rows, []any{&d, &a, &ok}, func() error {
		owner[d], live[d] = a, ok
		return nil
	})
	return owner, live, err
}

// changedAccounts builds the devices_changed entries.
func (s *Service) changedAccounts(ctx context.Context, q db.Querier, accounts map[ids.ID]bool, now time.Time) ([]changedAccount, error) {
	list := make([]ids.ID, 0, len(accounts))
	for a := range accounts {
		list = append(list, a)
	}
	sortIDs(list)
	out := make([]changedAccount, 0, len(list))
	for _, a := range list {
		entry := changedAccount{AccountID: a, Devices: []DeviceEntry{}}
		var version int64
		err := q.QueryRow(ctx, `SELECT list_version FROM account_identity WHERE account_id = $1`, a).Scan(&version)
		if err == nil {
			dl, sig, err := currentList(ctx, q, a, uint64(version))
			if err != nil {
				return nil, err
			}
			entry.List = &SignedList{DL: dl, Sig: sig}
			if entry.Devices, err = DevicesOf(ctx, q, a, now); err != nil {
				return nil, err
			}
		} else if !errors.Is(err, pgx.ErrNoRows) {
			return nil, err
		}
		out = append(out, entry)
	}
	return out, nil
}

// HandleBundle is POST /v1/bundles.
func (s *Service) HandleBundle(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req wireBundle
	body, err := httpx.ReadBody(w, r, bundleBodyLimit)
	if err != nil {
		return err
	}
	// Any number may stand in the countdown members, so a countdown's bad
	// number skips the countdown and never refuses the message (R13).
	if err := httpx.DecodeJSON(body, &req, "/countdown", "/countdown_change"); err != nil {
		return err
	}
	b, err := parseBundle(&req)
	if err != nil {
		return err
	}
	b.cd = parseCountdownMembers(body)
	if err := b.checkTime(s.now()); err != nil {
		return err
	}
	var seq int64
	var at time.Time
	var duplicate bool
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if err := guard(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := checkSanction(ctx, tx, sess.Account); err != nil {
			return err
		}
		c, err := lockConversation(ctx, tx, b.Conversation)
		if err != nil {
			return err
		}
		seq, at, duplicate, err = s.accept(ctx, tx, sess, c, b, now)
		return err
	})
	if err != nil {
		return err
	}
	answer := map[string]any{"seq": seq, "accepted_at": at.UnixMilli(), "duplicate": duplicate}
	if b.countdownAnswer != "" {
		answer["countdown"] = b.countdownAnswer
	}
	httpx.WriteJSON(w, http.StatusOK, answer)
	return nil
}

// ExpireDedup deletes dedup keys after 37 days (part of expire_keys).
func (s *Service) ExpireDedup(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM sent_bundles WHERE accepted_at < $1`, s.now().Add(-dedupLife))
	return err
}
