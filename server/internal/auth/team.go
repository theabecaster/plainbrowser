package auth

import (
	"context"
	"crypto/subtle"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Plain Team (docs/research/team-friend-design.md §7, §8.2, §8.6, §18):
// everyone's first friend, run by a bot. Auth's parts:
//
//   - the friendship at sign-up, in the account-creating transaction, when
//     PLAIN_TEAM_ACCOUNT names an active
//     account (never again later: a removed or blocked Plain Team is never
//     re-added);
//   - a ban cancels the account's pending greeting in the ban's own
//     transaction;
//   - the bot's sign-in, POST /v1/auth/team, with a 256-bit secret the
//     server keeps only hashed;
//   - team_assist in GET /v1/account/status, with the provider's id
//     (TeamAssistFor); no switch and no company's name.

// Team is Plain Team's account id; ids.Nil when there is none.
func (s *Service) Team() ids.ID { return s.Cfg.TeamAccount }

// teamActive reports whether Plain Team's account exists, has a handle and
// is not banned.
func teamActive(ctx context.Context, q db.Querier, team ids.ID) (bool, error) {
	var ok bool
	err := q.QueryRow(ctx, `SELECT state = 'active' AND banned_at IS NULL FROM accounts WHERE id = $1`, team).Scan(&ok)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	return ok, err
}

// befriendTeam makes a new account and Plain Team friends, accepted both
// ways (wire §8), as `review setup` does, so the chat the bot opens is a
// conversation and not a request. Idempotent. Every new account, while the
// team account is active (no switch, lead ruling 2026-12-15).
func (s *Service) befriendTeam(ctx context.Context, tx pgx.Tx, account ids.ID, now time.Time) error {
	team := s.Cfg.TeamAccount
	if team == ids.Nil || team == account {
		return nil
	}
	if ok, err := teamActive(ctx, tx, team); err != nil || !ok {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3) ON CONFLICT DO NOTHING`, account, team, now)
	return err
}

// CancelTeamGreeting cancels the account's pending Plain Team greeting, in
// the caller's transaction: a ban, a block either way, Delete Account. A
// greeting already done stays done. Every team_greet row naming the account
// that still waits in Plain Team's queues becomes void in place (as a
// withdrawn envelope does, operations 5.1), so a bot that reads it later,
// after an unblock, finds nothing to send.
func CancelTeamGreeting(ctx context.Context, q db.Querier, team, account ids.ID, now time.Time) error {
	// Expired too: an expired greeting is armed again daily (devices/team.go),
	// so a block or ban must end it as it ends a pending one.
	if _, err := q.Exec(ctx, `UPDATE team_greetings SET state = 'cancelled', cancelled_at = $2 WHERE account_id = $1 AND state IN ('pending', 'expired')`,
		account, now); err != nil {
		return err
	}
	if team == ids.Nil {
		return nil
	}
	_, err := q.Exec(ctx, `UPDATE queue_rows SET kind = 'void', body = '{}'::jsonb
		WHERE device_id IN (SELECT device_id FROM device_queues WHERE account_id = $1)
		AND kind = 'team_greet' AND body->>'account_id' = $2`, team, account.String())
	return err
}

// BanTeamGreeting is a ban's part: the pending or expired greeting is
// cancelled, and an account never greeted gets a cancelled row (source
// ban), so neither an unban, its first identity nor the backfill ever
// greets it (as a block before any greeting, devices/team.go teamBlock).
func BanTeamGreeting(ctx context.Context, q db.Querier, team, account ids.ID, now time.Time) error {
	if account != team {
		if _, err := q.Exec(ctx, `INSERT INTO team_greetings (account_id, state, source, created_at, enqueued_at, cancelled_at)
			VALUES ($1, 'cancelled', 'ban', $2, $2, $2) ON CONFLICT DO NOTHING`, account, now); err != nil {
			return err
		}
	}
	return CancelTeamGreeting(ctx, q, team, account, now)
}

// teamAddress reports whether email is an address of the Plain Team
// account (PLAIN_TEAM_ACCOUNT): no code ever signs in to it, whatever the
// purpose (sign-in, a new device, the re-check before Start Fresh or a
// device change). With no Plain Team, never.
func (s *Service) teamAddress(ctx context.Context, q db.Querier, email string) (bool, error) {
	if s.Cfg.TeamAccount == ids.Nil {
		return false, nil
	}
	var ok bool
	err := q.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM email_identities WHERE email = $1 AND account_id = $2)`, email, s.Cfg.TeamAccount).Scan(&ok)
	return ok, err
}

// TeamProviders are the cloud providers PLAIN_TEAM_AI_PROVIDER takes (§18).
var TeamProviders = config.TeamProviders

// TeamAssistFor is what GET /v1/account/status says to the app: "on" with
// the provider's id whenever there is a Plain Team (config requires the
// provider and its processor's name; no switch, lead ruling 2026-12-15), and
// "articles" only on a server with no Plain Team at all. The processor's
// name never goes to the app: the policy page carries it.
func (s *Service) TeamAssistFor(ctx context.Context) (assist, provider string) {
	if s.Cfg.TeamAccount == ids.Nil || s.Cfg.TeamProvider == "" || s.Cfg.TeamProcessors[s.Cfg.TeamProvider] == "" {
		return "articles", ""
	}
	return "on", s.Cfg.TeamProvider
}

// HandleTeamProvider is GET /v1/team/provider, with no session (audit B3):
// {"provider": id} with the provider whose processor this server's privacy
// policy names (TeamAssistFor), or {"provider": null} where the server has
// no Plain Team. The bot's check-config compares it with its own
// PLAIN_TEAM_AI_PROVIDER, so the bot never sends questions to a provider
// the policy does not name. The policy page names the company already, so
// this tells nobody anything new; no company name goes out here.
func (s *Service) HandleTeamProvider(w http.ResponseWriter, r *http.Request) error {
	var provider any
	if assist, p := s.TeamAssistFor(r.Context()); assist == "on" {
		provider = p
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"provider": provider})
	return nil
}

var errTeamSecretWrong = httpx.E(http.StatusUnauthorized, "team_secret_wrong", "the team sign-in was refused")

type teamSignInRequest struct {
	AccountID ids.ID `json:"account_id"`
	DeviceID  ids.ID `json:"device_id"`
	Secret    B64    `json:"secret"`
}

// HandleTeamSignIn is POST /v1/auth/team {"account_id", "device_id",
// "secret"} (§8.2): the Plain Team bot's sign-in, in place of the guessable
// six-digit review code. Only PLAIN_TEAM_ACCOUNT, only with the 32-byte
// secret (compared in constant time against its hash). It answers SignedIn
// exactly as the review-code sign-in does, 200 and never a new account:
//
//   - device_id names a live device of the team account: the session is
//     bound to it at once (any earlier session of that device ends), so the
//     bot keeps its device, queue and keys;
//   - device_id names no device ever: an unbound session, for enrolling
//     that new device (a lost volume and bucket, §8.2);
//   - anything else: 401 session_invalid.
//
// Wrong account or secret is 401 team_secret_wrong. Guessing is hopeless,
// so failures lock nothing out: they count against the source address
// (the shared finish limits, auth §11) and are logged with the kind
// "team_sign_in", never the secret or the address. With no secret set the
// route answers 404.
func (s *Service) HandleTeamSignIn(w http.ResponseWriter, r *http.Request) error {
	if s.Cfg.TeamSecretHash == nil || s.Cfg.TeamAccount == ids.Nil {
		return httpx.ErrNotFound
	}
	ctx := r.Context()
	var req teamSignInRequest
	if err := s.finishBody(w, r, &req); err != nil {
		s.teamLog(slog.LevelWarn, "team sign-in refused", "malformed")
		return err
	}
	if err := s.finishGuard(ctx, r); err != nil {
		s.teamLog(slog.LevelWarn, "team sign-in refused", "rate_limited")
		return err
	}
	out, reason, err := s.teamSignIn(ctx, &req)
	if err != nil {
		s.finishOutcome(ctx, r, err)
		s.teamLog(slog.LevelWarn, "team sign-in refused", reason)
		return err
	}
	s.teamLog(slog.LevelInfo, "team sign-in", reason)
	w.Header().Set("Cache-Control", "no-store")
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (s *Service) teamLog(level slog.Level, msg, outcome string) {
	s.Log.Log(context.Background(), level, msg, slog.String("kind", "team_sign_in"), slog.String("outcome", outcome))
}

func (s *Service) teamSignIn(ctx context.Context, req *teamSignInRequest) (*signedIn, string, error) {
	// Every check runs whatever the first one found, so the time does not
	// tell which part was wrong.
	given := TeamSecretHash(req.Secret)
	if given == nil {
		given = make([]byte, len(s.Cfg.TeamSecretHash))
	}
	secretOK := subtle.ConstantTimeCompare(given, s.Cfg.TeamSecretHash) == 1 && len(req.Secret) == 32
	accountOK := subtle.ConstantTimeCompare(req.AccountID[:], s.Cfg.TeamAccount[:]) == 1
	if !secretOK || !accountOK {
		return nil, "wrong_secret", errTeamSecretWrong
	}
	if req.DeviceID == ids.Nil {
		return nil, "malformed", errBadRequest
	}
	return s.botSession(ctx, s.Cfg.TeamAccount, "", req.DeviceID, "team", errTeamSecretWrong)
}

// botSession is a bot's sign-in once its secret checked out (Plain Team's
// and the agents', agent.go): a live device of the account gets its
// session bound at once (the device's earlier session ends); a device id
// never seen gets an unbound session, to enroll it; any other device is
// errSessionInvalid. A missing or banned account, or (handle not "") one
// without that handle, is gone.
func (s *Service) botSession(ctx context.Context, account ids.ID, handle string, device ids.ID, method string, gone error) (*signedIn, string, error) {
	var out *signedIn
	outcome := "bound"
	err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		outcome = "bound"
		// The account row, then its identity row (lock 3) FOR SHARE, the
		// order an identity replace takes: a list change that removes the
		// device cannot commit between the check and the binding.
		a, err := lockAccount(ctx, tx, account)
		if err != nil {
			return err
		}
		if a == nil || a.Banned || (handle != "" && (a.State != "active" || a.Handle == nil || *a.Handle != handle)) {
			outcome = "account_gone"
			return gone
		}
		// The new session first: it may end the account's expired sessions,
		// whose devices are then signed out under lock 3 taken exclusively.
		// Only then lock 3 shared, gate first, as every reader takes it, so
		// this transaction never upgrades a lock it holds.
		token, expires, err := s.newSession(ctx, tx, a.ID, method, now)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock_shared($1)`, db.AdvisoryKey(db.AdvisoryPrefixIdentity, a.ID[:])); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM account_identity WHERE account_id = $1 FOR SHARE`, a.ID); err != nil {
			return err
		}
		var owner ids.ID
		var live bool
		err = tx.QueryRow(ctx, `SELECT d.account_id, d.in_list AND d.signed_out_at IS NULL
				AND EXISTS (SELECT 1 FROM device_queues q WHERE q.device_id = d.device_id)
			FROM devices d WHERE d.device_id = $1`, device).Scan(&owner, &live)
		fresh := errors.Is(err, pgx.ErrNoRows)
		if err != nil && !fresh {
			return err
		}
		if !fresh && (owner != a.ID || !live) {
			outcome = "device_gone"
			return errSessionInvalid
		}
		if !fresh {
			// One session per device: the device's earlier session ends
			// (its open stream closes), the device itself stays.
			rows, err := tx.Query(ctx, `DELETE FROM sessions WHERE device_id = $1 RETURNING id`, device)
			if err != nil {
				return err
			}
			ended, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
			if err != nil {
				return err
			}
			for _, id := range ended {
				if _, err := tx.Exec(ctx, `SELECT pg_notify('session_revoked', $1)`, id.String()); err != nil {
					return err
				}
			}
		}
		if fresh {
			outcome = "unbound"
		} else {
			raw, err := b64.DecodeString(token)
			if err != nil {
				return err
			}
			var session ids.ID
			if err := tx.QueryRow(ctx, `SELECT id FROM sessions WHERE token_hash = $1`, sha(raw)).Scan(&session); err != nil {
				return err
			}
			if err := BindSession(ctx, tx, session, device, now); err != nil {
				return err
			}
			expires = now.Add(boundLife)
		}
		out = &signedIn{SessionToken: token, SessionExpiresAt: expires.UnixMilli(), Account: a.json()}
		return nil
	})
	if err != nil {
		if outcome == "bound" || outcome == "unbound" {
			outcome = "refused"
			if !errors.Is(err, gone) && !errors.Is(err, errSessionInvalid) {
				outcome = "error"
			}
		}
		return nil, outcome, err
	}
	return out, outcome, nil
}
