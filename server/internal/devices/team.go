package devices

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// Plain Team (docs/research/team-friend-design.md §7, §8.4, §11, §18): the
// devices layer's parts.
//
//   - The first identity publish of an account that has no greeting row
//     makes one (pending) and queues a team_greet row {q, at, account_id} to
//     Plain Team's devices only, in the same transaction. An account made
//     before Plain Team, not yet its friend, becomes one there first
//     (owner, 2026-12-16: every account has the chat), unless a block is
//     between them or it is a review account. Only the first identity: Start
//     Fresh (identity replace) and a new device never greet again.
//   - The greeting is done once the server stores a message bundle from
//     Plain Team in that DM; that first bundle is not pushed (§7.1.5).
//   - A block either way or Delete Account cancels a pending greeting in its
//     own transaction (a ban does in auth's). Plain Team's DM create toward a
//     banned account is refused, and no group may hold Plain Team.
//   - The team_greetings job queues a greeting again after an hour, at most
//     three times. A greeting that could not be done (its tries spent, or
//     nobody signed in to welcome) is expired, never cancelled, and is tried
//     again once a day while its account is live and has no message from
//     Plain Team. Only a ban, a block or Delete Account end a greeting for
//     good. The watchdog reads TeamProblems. `plain-server team backfill`,
//     and the team_backfill job each hour, greet existing accounts.

// Greeting limits.
const (
	greetRetryAfter = time.Hour
	greetRetries    = 3
	// greetRearmAfter: an expired greeting is tried again this long after
	// its last team_greet row, while its account can be welcomed.
	greetRearmAfter = 24 * time.Hour
	// backfillSeen: the backfill greets an account only when one of its
	// sessions was seen this recently, so the welcome reaches a phone well
	// inside the queue's 30 days (rows older are gone for good, wire §6);
	// an account away longer is greeted the hour it comes back.
	backfillSeen = 14 * 24 * time.Hour
	// BackfillPerDay: existing accounts greeted a UTC day (§7.4).
	BackfillPerDay = 200
	// The watchdog's lines (§8.4).
	teamQueueLate    = 15 * time.Minute
	teamGreetingLate = 2 * time.Hour
)

// team is Plain Team's account; ids.Nil when there is none.
func (s *Service) team() ids.ID {
	if s.Auth == nil {
		return ids.Nil
	}
	return s.Auth.Cfg.TeamAccount
}

// teamDevices are Plain Team's live queues, in id order.
func teamDevices(ctx context.Context, q db.Querier, team ids.ID) ([]ids.ID, error) {
	rows, err := q.Query(ctx, `SELECT device_id FROM device_queues WHERE account_id = $1 ORDER BY device_id`, team)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

// greetable reports whether account may get Plain Team's greeting now:
// Plain Team active, the two friends both ways, no block either way, the
// account not banned, and no greeting row of any state.
func greetable(ctx context.Context, q db.Querier, team, account ids.ID) (bool, error) {
	if team == ids.Nil || team == account {
		return false, nil
	}
	var ok bool
	err := q.QueryRow(ctx, `SELECT
			EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND state = 'active' AND banned_at IS NULL)
			AND EXISTS (SELECT 1 FROM accounts WHERE id = $2 AND banned_at IS NULL)
			AND EXISTS (SELECT 1 FROM accepted WHERE a = $1 AND b = $2)
			AND EXISTS (SELECT 1 FROM accepted WHERE a = $2 AND b = $1)
			AND NOT EXISTS (SELECT 1 FROM blocks WHERE (blocker = $1 AND blocked = $2) OR (blocker = $2 AND blocked = $1))
			AND NOT EXISTS (SELECT 1 FROM team_greetings WHERE account_id = $2)`, team, account).Scan(&ok)
	return ok, err
}

// befriendAtIdentity makes an account that is not Plain Team's friend yet
// (made before Plain Team existed, or while it was not active) its friend,
// accepted both ways, at its first identity: Plain Team active, the account
// active and not banned, not a review account, no block either way, and no
// greeting row of any state (a cancelled one is a block, a ban or an
// account that ended; nothing else makes one). The caller holds the
// account's identity (lock 3), which a block also takes, so a block either
// commits first and is seen here, or comes after and cancels the greeting.
func befriendAtIdentity(ctx context.Context, tx pgx.Tx, team, account ids.ID, now time.Time) error {
	if team == ids.Nil || team == account {
		return nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO accepted (a, b, at)
		SELECT x.a, x.b, $3 FROM (VALUES ($1::uuid, $2::uuid), ($2::uuid, $1::uuid)) AS x (a, b)
		WHERE EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND state = 'active' AND banned_at IS NULL)
		AND EXISTS (SELECT 1 FROM accounts WHERE id = $2 AND state = 'active' AND banned_at IS NULL)
		AND NOT EXISTS (SELECT 1 FROM email_identities WHERE account_id = $2 AND review)
		AND NOT EXISTS (SELECT 1 FROM blocks WHERE (blocker = $1 AND blocked = $2) OR (blocker = $2 AND blocked = $1))
		AND NOT EXISTS (SELECT 1 FROM team_greetings WHERE account_id = $2)
		ON CONFLICT DO NOTHING`, team, account, now)
	return err
}

// greetPlan is the first identity's part: whether to greet, and Plain
// Team's devices, which the publish locks with the rest of its queues.
func (s *Service) greetPlan(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) (bool, []ids.ID, error) {
	team := s.team()
	// The agents' account (auth.AgentHandle) is nobody's friend but the
	// owner's, by his Accept: Plain Team never befriends or greets it.
	var agent bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND handle = $2)`, account, auth.AgentHandle).Scan(&agent); err != nil {
		return false, nil, err
	}
	if agent {
		return false, nil, nil
	}
	if err := befriendAtIdentity(ctx, tx, team, account, now); err != nil {
		return false, nil, err
	}
	ok, err := greetable(ctx, tx, team, account)
	if err != nil || !ok {
		return false, nil, err
	}
	devs, err := teamDevices(ctx, tx, team)
	return true, devs, err
}

// greet stores the pending greeting and queues its team_greet row to
// Plain Team's devices, whose queues the caller locked (lock 5). A row
// that already exists makes nothing. With no device yet, the row waits for
// the team_greetings job.
func (s *Service) greet(ctx context.Context, tx pgx.Tx, account ids.ID, devices []ids.ID, source string, now time.Time) (bool, error) {
	tag, err := tx.Exec(ctx, `INSERT INTO team_greetings (account_id, state, source, tries, created_at, enqueued_at)
		VALUES ($1, 'pending', $2, 0, $3, $3) ON CONFLICT DO NOTHING`, account, source, now)
	if err != nil || tag.RowsAffected() == 0 {
		return false, err
	}
	return true, s.Enqueue(ctx, tx, devices, Row{Kind: "team_greet", At: now, Body: map[string]any{"account_id": account}})
}

// teamBundle runs for a message bundle Plain Team sends in a DM, after the
// bundle's queue locks: the conversation's first one is recorded (and the
// caller skips its push), and the other member's pending greeting is done.
//
// The first one is the welcome unless the person wrote first. A welcome the
// bot already held when the greeting was cancelled (it opened the DM, then
// the person blocked and unblocked) is refused with not_allowed. The
// greeting row is read FOR SHARE, so a ban's cancel (which updates it)
// either commits first or waits; a block takes the members' identities
// FOR UPDATE, which this bundle holds FOR SHARE.
func (s *Service) teamBundle(ctx context.Context, tx pgx.Tx, conv ids.ID, members []ids.ID, now time.Time) (first bool, err error) {
	team := s.team()
	var recorded bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM team_dms WHERE conversation_id = $1)`, conv).Scan(&recorded); err != nil {
		return false, err
	}
	if !recorded {
		for _, m := range members {
			if m == team {
				continue
			}
			var state string
			err := tx.QueryRow(ctx, `SELECT state FROM team_greetings WHERE account_id = $1 FOR SHARE`, m).Scan(&state)
			if errors.Is(err, pgx.ErrNoRows) {
				continue
			}
			if err != nil {
				return false, err
			}
			if state != "cancelled" {
				continue
			}
			var wrote bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM sent_bundles WHERE conversation_id = $1 AND account_id = $2 AND class = $3)`,
				conv, m, int16(protocol.ClassMessage)).Scan(&wrote); err != nil {
				return false, err
			}
			if !wrote {
				return false, errNotAllowed
			}
		}
	}
	// A DM whose other member deleted the account is never recorded again
	// (audit A12): a reply the bot had on its way after the delete would
	// otherwise bring back the row Delete Account removed. The member's
	// identity is held FOR SHARE by this bundle, so the delete either
	// committed (deleted_at set) or waits.
	tag, err := tx.Exec(ctx, `INSERT INTO team_dms (conversation_id, first_at)
		SELECT $1, $2 WHERE NOT EXISTS (SELECT 1 FROM conversation_members m
			WHERE m.conversation_id = $1 AND m.account_id <> $3
			  AND NOT EXISTS (SELECT 1 FROM account_identity i WHERE i.account_id = m.account_id AND i.deleted_at IS NULL))
		ON CONFLICT DO NOTHING`, conv, now, team)
	if err != nil {
		return false, err
	}
	for _, m := range members {
		if m == team {
			continue
		}
		// welcomed_at: done by Plain Team's own message (the backfill job's proof).
		if _, err := tx.Exec(ctx, `UPDATE team_greetings SET state = 'done', done_at = $2, welcomed_at = $2 WHERE account_id = $1 AND state IN ('pending', 'expired')`,
			m, now); err != nil {
			return false, err
		}
	}
	return tag.RowsAffected() == 1, nil
}

// teamPersonWrote runs for a message bundle a person sends in their DM
// with Plain Team: their greeting is done (the bot answers instead of
// welcoming, §7.1.3), and its queued team_greet rows are voided.
func (s *Service) teamPersonWrote(ctx context.Context, tx pgx.Tx, sender ids.ID, now time.Time) error {
	tag, err := tx.Exec(ctx, `UPDATE team_greetings SET state = 'done', done_at = $2 WHERE account_id = $1 AND state IN ('pending', 'expired')`, sender, now)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE queue_rows SET kind = 'void', body = '{}'::jsonb
		WHERE device_id IN (SELECT device_id FROM device_queues WHERE account_id = $1)
		AND kind = 'team_greet' AND body->>'account_id' = $2`, s.team(), sender.String())
	return err
}

// teamCommitRules refuses, with not_allowed ("Couldn't add"), a group
// create or add that names Plain Team (§11: the bot never joins groups),
// and Plain Team's DM create toward a banned account (§7.1.3) or one whose
// greeting was cancelled (a ban, a block, Delete Account). The person may
// still open the chat themselves.
func (s *Service) teamCommitRules(ctx context.Context, tx pgx.Tx, actor ids.ID, k *protocol.Commit, added []ids.ID) error {
	team := s.team()
	if team == ids.Nil || k.Op != protocol.OpCreate && k.Op != protocol.OpAdd {
		return nil
	}
	switch k.Kind {
	case protocol.KindGroup:
		for _, a := range added {
			if a == team {
				return errNotAllowed
			}
		}
	case protocol.KindDM:
		if actor != team {
			return nil
		}
		for _, m := range k.Members {
			if m.Account == team {
				continue
			}
			var refused bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND banned_at IS NOT NULL)
				OR EXISTS (SELECT 1 FROM team_greetings WHERE account_id = $1 AND state = 'cancelled')`, m.Account).Scan(&refused); err != nil {
				return err
			}
			if refused {
				return errNotAllowed
			}
		}
	}
	return nil
}

// teamBlock runs when a block is between Plain Team and someone, either
// way: the person's pending greeting is cancelled and its queued rows
// voided, and a person never greeted gets a cancelled row, so neither an
// unblock nor a backfill ever greets them (a removed or blocked Plain Team
// is never re-added, §7.4).
func (s *Service) teamBlock(ctx context.Context, tx pgx.Tx, blocker, blocked ids.ID, now time.Time) error {
	team := s.team()
	other := ids.Nil
	switch team {
	case ids.Nil:
		return nil
	case blocker:
		other = blocked
	case blocked:
		other = blocker
	default:
		return nil
	}
	if _, err := tx.Exec(ctx, `INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at, cancelled_at)
		VALUES ($1, 'cancelled', 'block', $2, $2, $2) ON CONFLICT DO NOTHING`, other, now); err != nil {
		return err
	}
	return auth.CancelTeamGreeting(ctx, tx, team, other, now)
}

// RequeueGreetings is the team_greetings job: a greeting still pending an
// hour after its last team_greet row gets another, at most greetRetries
// times. So a lost row, a bot that acknowledged one without acting, or a
// replaced bot device never loses a welcome silently (§7.1.4). A banned
// account has its greeting cancelled (the ban did that already). One that
// cannot be welcomed now (every device signed out), or whose tries are
// spent, expires instead: once a day it is tried again (rearmGreetings), so
// only a ban, a block or Delete Account end a greeting for good (owner,
// 2026-12-16: every account has the chat).
func (s *Service) RequeueGreetings(ctx context.Context) error {
	team := s.team()
	if team == ids.Nil {
		return nil
	}
	now := s.now()
	// A greeting whose tries are spent and whose last row went unanswered
	// for an hour is expired: it stops holding the watchdog's
	// greeting_late (which mailed about it already) until it is armed again.
	if _, err := s.Pool.Exec(ctx, `UPDATE team_greetings SET state = 'expired' WHERE state = 'pending' AND tries >= $1 AND enqueued_at <= $2`,
		greetRetries, now.Add(-greetRetryAfter)); err != nil {
		return err
	}
	rows, err := s.Pool.Query(ctx, `SELECT account_id FROM team_greetings WHERE state = 'pending' AND tries < $1 AND enqueued_at <= $2
		ORDER BY enqueued_at LIMIT 100`, greetRetries, now.Add(-greetRetryAfter))
	if err != nil {
		return err
	}
	due, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, account := range due {
		if err := s.greetAgain(ctx, team, account, false); err != nil {
			return err
		}
	}
	return s.rearmGreetings(ctx, team)
}

// rearmGreetings arms again, once a day, each expired greeting whose
// account can be welcomed now and holds no message from Plain Team: tries
// from 0, a new team_greet row, and the watchdog's two hours from now. A
// chat the person deleted keeps its messages on the server's side (the
// delete is the phone's), so it is never armed again; nor is one where the
// person wrote first (that greeting is done).
func (s *Service) rearmGreetings(ctx context.Context, team ids.ID) error {
	rows, err := s.Pool.Query(ctx, `SELECT g.account_id FROM team_greetings g WHERE g.state = 'expired' AND g.enqueued_at <= $2
		AND `+greetLiveSQL("g.account_id", "$1")+`
		ORDER BY g.enqueued_at LIMIT 100`, team, s.now().Add(-greetRearmAfter))
	if err != nil {
		return err
	}
	due, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, account := range due {
		if err := s.greetAgain(ctx, team, account, true); err != nil {
			return err
		}
	}
	return nil
}

// greetLiveSQL is the condition that the account (a column or parameter)
// can be welcomed now by Plain Team (team, a parameter): it exists with a
// live identity, is not banned, has a device signed in, no block is
// between them, Plain Team is active, and no message of Plain Team's is in
// a chat with it (team_dms holds every DM Plain Team wrote in).
func greetLiveSQL(account, team string) string {
	return `EXISTS (SELECT 1 FROM accounts a JOIN account_identity i ON i.account_id = a.id
			WHERE a.id = ` + account + ` AND a.state = 'active' AND a.banned_at IS NULL AND i.deleted_at IS NULL)
		AND EXISTS (SELECT 1 FROM devices WHERE account_id = ` + account + ` AND in_list AND signed_out_at IS NULL)
		AND EXISTS (SELECT 1 FROM accounts t WHERE t.id = ` + team + ` AND t.state = 'active' AND t.banned_at IS NULL)
		AND NOT EXISTS (SELECT 1 FROM blocks WHERE (blocker = ` + account + ` AND blocked = ` + team + `) OR (blocker = ` + team + ` AND blocked = ` + account + `))
		AND NOT EXISTS (SELECT 1 FROM team_dms d JOIN conversation_members m ON m.conversation_id = d.conversation_id
			WHERE m.account_id = ` + account + `)`
}

// greetAgain queues one more team_greet row for the account's greeting:
// a pending one whose hour passed (rearm false), or an expired one whose day
// passed (rearm true), each checked again under the row's lock, so two
// replicas running the job at once queue it once.
func (s *Service) greetAgain(ctx context.Context, team, account ids.ID, rearm bool) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		// Lock 5 on Plain Team's queues first, then the greeting row: the
		// order a bundle from Plain Team takes them in.
		devs, err := teamDevices(ctx, tx, team)
		if err != nil || len(devs) == 0 {
			return err // no device yet: no try is spent; the watchdog says no_device
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, devs); err != nil {
			return err
		}
		var state string
		var tries int
		var at time.Time
		err = tx.QueryRow(ctx, `SELECT state, tries, enqueued_at FROM team_greetings WHERE account_id = $1 FOR UPDATE`, account).Scan(&state, &tries, &at)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if rearm {
			if state != "expired" || at.After(now.Add(-greetRearmAfter)) {
				return nil // done, cancelled or armed again meanwhile
			}
		} else if state != "pending" || tries >= greetRetries || at.After(now.Add(-greetRetryAfter)) {
			return nil // done, cancelled or queued again meanwhile
		}
		var banned bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND banned_at IS NOT NULL)`, account).Scan(&banned); err != nil {
			return err
		}
		if banned {
			return auth.CancelTeamGreeting(ctx, tx, team, account, now)
		}
		var live bool
		if err := tx.QueryRow(ctx, `SELECT `+greetLiveSQL("$1", "$2"), account, team).Scan(&live); err != nil {
			return err
		}
		if !live {
			if rearm {
				// Still not welcomable: tomorrow again.
				_, err := tx.Exec(ctx, `UPDATE team_greetings SET enqueued_at = $2 WHERE account_id = $1`, account, now)
				return err
			}
			// Nobody signed in to welcome now: expired, armed again once they are.
			_, err := tx.Exec(ctx, `UPDATE team_greetings SET state = 'expired' WHERE account_id = $1`, account)
			return err
		}
		if err := s.Enqueue(ctx, tx, devs, Row{Kind: "team_greet", At: now, Body: map[string]any{"account_id": account}}); err != nil {
			return err
		}
		if rearm {
			_, err = tx.Exec(ctx, `UPDATE team_greetings SET state = 'pending', tries = 0, enqueued_at = $2, armed_at = $2 WHERE account_id = $1`, account, now)
		} else {
			_, err = tx.Exec(ctx, `UPDATE team_greetings SET tries = tries + 1, enqueued_at = $2 WHERE account_id = $1`, account, now)
		}
		return err
	})
}

// The watchdog's problem codes (§8.4).
const (
	TeamNoDevice     = "no_device"     // Plain Team has no signed-in device
	TeamStreamClosed = "stream_closed" // no device of Plain Team holds an open event stream
	TeamQueueLate    = "queue_late"    // its oldest unacknowledged row is over 15 minutes old
	TeamGreetingLate = "greeting_late" // a greeting is still pending after 2 hours
)

// TeamProblems is what the watchdog checks, from the server's own data:
// Plain Team's device holds an open event stream (this process's hub: the
// service runs one replica, operations 14), its oldest unacknowledged
// queue row is under 15 minutes old, and no greeting is still pending
// after 2 hours. None when there is no Plain Team.
func (s *Service) TeamProblems(ctx context.Context) ([]string, error) {
	team := s.team()
	if team == ids.Nil {
		return nil, nil
	}
	now := s.now()
	var out []string
	devs, err := teamDevices(ctx, s.Pool, team)
	if err != nil {
		return nil, err
	}
	if len(devs) == 0 {
		out = append(out, TeamNoDevice)
	} else if s.Hub != nil {
		open := false
		for _, d := range devs {
			open = open || s.Hub.HasStream(d)
		}
		if !open {
			out = append(out, TeamStreamClosed)
		}
	}
	var queueLate, greetingLate bool
	if err := s.Pool.QueryRow(ctx, `SELECT
			EXISTS (SELECT 1 FROM device_queues q JOIN queue_rows r ON r.device_id = q.device_id AND r.q > q.acked_through
				WHERE q.account_id = $1 AND r.at < $2),
			EXISTS (SELECT 1 FROM team_greetings WHERE state = 'pending' AND coalesce(armed_at, created_at) < $3)`,
		team, now.Add(-teamQueueLate), now.Add(-teamGreetingLate)).Scan(&queueLate, &greetingLate); err != nil {
		return nil, err
	}
	if queueLate {
		out = append(out, TeamQueueLate)
	}
	if greetingLate {
		out = append(out, TeamGreetingLate)
	}
	return out, nil
}

// HasStream reports whether this process holds an open event stream of
// the device.
func (h *Hub) HasStream(device ids.ID) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.byDevice[device]) > 0
}

// backfillWhere is §7.4's eligible account, as a SQL condition over
// accounts a ($1 is Plain Team, $2 the oldest session sighting that
// counts): active, with a live identity, a session seen since $2
// (backfillSeen), not Plain Team, not a review account, not banned, no block
// either way, no DM with Plain Team, no greeting row of any state.
const backfillWhere = `a.state = 'active' AND a.banned_at IS NULL AND a.id <> $1
	AND a.handle IS DISTINCT FROM '` + auth.AgentHandle + `'
	AND EXISTS (SELECT 1 FROM accounts t WHERE t.id = $1 AND t.state = 'active' AND t.banned_at IS NULL)
	AND EXISTS (SELECT 1 FROM account_identity i WHERE i.account_id = a.id AND i.deleted_at IS NULL)
	AND EXISTS (SELECT 1 FROM sessions s WHERE s.account_id = a.id AND s.last_seen_at >= $2)
	AND NOT EXISTS (SELECT 1 FROM email_identities e WHERE e.account_id = a.id AND e.review)
	AND NOT EXISTS (SELECT 1 FROM blocks WHERE (blocker = a.id AND blocked = $1) OR (blocker = $1 AND blocked = a.id))
	AND NOT EXISTS (SELECT 1 FROM team_greetings g WHERE g.account_id = a.id)
	AND NOT EXISTS (SELECT 1 FROM conversation_members m JOIN conversation_members t ON t.conversation_id = m.conversation_id
		JOIN conversations c ON c.id = m.conversation_id WHERE c.kind = 'dm' AND m.account_id = a.id AND t.account_id = $1)`

// BackfillResult is one backfill run.
type BackfillResult struct {
	Greeted   []ids.ID // made friends and greeted (or, in a dry run, would be)
	Eligible  int      // eligible accounts before the run, the day's cap aside
	LeftToday int      // the day's backfill greetings left after the run
}

// BackfillJob is the team_backfill job, each hour (owner, 2026-12-16: every
// account has the chat): the backfill itself, within the same 200 a UTC day
// as the command, so an account seen again after weeks away, or one the
// day's cap left for tomorrow, is greeted without anyone running it. No
// Plain Team: nothing to do.
//
// It waits, with no switch, until Plain Team has proved itself on this
// server: a device of its signed in, and one welcome it wrote that was
// stored (a greeting done by Plain Team's own first message, not one done
// because the person wrote first). The command is free of that rule, so the
// owner's own `team backfill --account` is what opens it (lead, 2026-12-16).
func (s *Service) BackfillJob(ctx context.Context) error {
	team := s.team()
	if team == ids.Nil {
		return nil
	}
	var proved bool
	if err := s.Pool.QueryRow(ctx, `SELECT
			EXISTS (SELECT 1 FROM devices WHERE account_id = $1 AND in_list AND signed_out_at IS NULL)
			AND EXISTS (SELECT 1 FROM team_greetings WHERE state = 'done' AND welcomed_at IS NOT NULL)`, team).Scan(&proved); err != nil || !proved {
		return err
	}
	res, err := s.Backfill(ctx, nil, false)
	if errors.Is(err, ErrNoTeam) {
		return nil
	}
	if err == nil && len(res.Greeted) > 0 && s.Log != nil {
		s.Log.Info("team backfill", "greeted", len(res.Greeted), "eligible", res.Eligible, "left_today", res.LeftToday)
	}
	return err
}

// backfillLock is the advisory lock of the backfill's day cap ("plaintbf").
const backfillLock int64 = 0x706c61696e746266

var errBackfillFull = errors.New("devices: the day's backfill greetings are used")

// ErrNoTeam: PLAIN_TEAM_ACCOUNT is not set, or names no active account.
var ErrNoTeam = errors.New("PLAIN_TEAM_ACCOUNT is not set or names no active account")

// Backfill is `plain-server team backfill` (§7.4, §13.2 step 3): the
// friendship (accepted both ways) and a greeting for each eligible
// existing account, oldest first, at most BackfillPerDay a UTC day across
// runs. only, when set, limits it to that one account (the staff-only
// rollout). Each account is its own short transaction, so the run never
// holds a lock for long. A dry run writes nothing.
func (s *Service) Backfill(ctx context.Context, only *ids.ID, dryRun bool) (BackfillResult, error) {
	var res BackfillResult
	team := s.team()
	if team == ids.Nil {
		return res, ErrNoTeam
	}
	now := s.now()
	var active bool
	if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND state = 'active' AND banned_at IS NULL)`,
		team).Scan(&active); err != nil {
		return res, err
	}
	if !active {
		return res, ErrNoTeam
	}
	day := now.UTC().Truncate(24 * time.Hour)
	var used int
	if err := s.Pool.QueryRow(ctx, `SELECT count(*) FROM team_greetings WHERE source = 'backfill' AND created_at >= $1`, day).Scan(&used); err != nil {
		return res, err
	}
	left := max(BackfillPerDay-used, 0)
	where, args := backfillWhere, []any{team, now.Add(-backfillSeen)}
	if only != nil {
		where += ` AND a.id = $3`
		args = append(args, *only)
	}
	if err := s.Pool.QueryRow(ctx, `SELECT count(*) FROM accounts a WHERE `+where, args...).Scan(&res.Eligible); err != nil {
		return res, err
	}
	rows, err := s.Pool.Query(ctx, `SELECT a.id FROM accounts a WHERE `+where+fmt.Sprintf(` ORDER BY a.member_number LIMIT %d`, left), args...)
	if err != nil {
		return res, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return res, err
	}
	if dryRun {
		res.Greeted, res.LeftToday = list, left-len(list)
		return res, nil
	}
	for _, account := range list {
		greeted := false
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			now := s.now()
			greeted = false
			// The day's cap, under one lock every backfill transaction takes
			// first, so runs at once never pass it together.
			if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, backfillLock); err != nil {
				return err
			}
			var used int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM team_greetings WHERE source = 'backfill' AND created_at >= $1`,
				now.UTC().Truncate(24*time.Hour)).Scan(&used); err != nil {
				return err
			}
			if used >= BackfillPerDay {
				return errBackfillFull
			}
			// The account rows FOR SHARE first (a ban takes them FOR UPDATE
			// first), then a block's order: both guards (lock 1) and both
			// identities (lock 3) in id order, then Plain Team's queues (lock 5).
			pair := []ids.ID{account, team}
			sortIDs(pair)
			if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = ANY($1) ORDER BY id FOR SHARE`, pair); err != nil {
				return err
			}
			for _, a := range pair {
				if err := guard(ctx, tx, a); err != nil {
					return err
				}
			}
			for _, a := range pair {
				if _, err := lockIdentity(ctx, tx, a, false); err != nil {
					return err
				}
			}
			var still bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts a WHERE a.id = $3 AND `+backfillWhere+`)`,
				team, now.Add(-backfillSeen), account).Scan(&still); err != nil {
				return err
			}
			if !still {
				return nil
			}
			if _, err := tx.Exec(ctx, `INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3) ON CONFLICT DO NOTHING`, account, team, now); err != nil {
				return err
			}
			devs, err := teamDevices(ctx, tx, team)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `SELECT 1 FROM device_queues WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, devs); err != nil {
				return err
			}
			greeted, err = s.greet(ctx, tx, account, devs, "backfill", now)
			return err
		})
		if errors.Is(err, errBackfillFull) {
			left = 0
			break
		}
		if err != nil {
			return res, err
		}
		if greeted {
			res.Greeted = append(res.Greeted, account)
			left--
		}
	}
	res.LeftToday = left
	return res, nil
}
