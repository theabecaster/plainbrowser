package ops

// The review command (docs/decisions.md, "App Review: the review
// accounts"): the two accounts App Review uses, on whichever server it
// runs (production for a submission).
//
//	plain-server review status
//	plain-server review setup
//	plain-server review unlock   (after a lockout: clears the wrong-code budget)
//
// setup makes sure both exist and are friends, and is safe to run again:
//   - the reviewer's account: PLAIN_REVIEW_EMAIL, handle plain.review;
//   - the Plain Team account: PLAIN_REVIEW_TEAM_EMAIL, handle plain.team.
//     Production's PLAIN_TEAM_ACCOUNT is this account (the help bot,
//     tools/plain-friends team mode, signs in with its secret; the address
//     then takes no code);
//   - accepted both ways (wire §8), so the bot's DM is a conversation, not
//     a request. The reviewer's first identity then queues Plain Team's
//     greeting, as any account's does (owner, 2026-12-20: App Review tests
//     Messages in Plain Team's chat); status prints its state.
//
// The accounts get no keys here: the reviewer's phone publishes the first
// identity when it signs in, as for any new account, and the bot publishes
// the team's. Both handles are reserved (handles rule 6), so no one else
// can hold them. Each address's email_identities row is marked review,
// the only rows the fixed review code signs in to (auth/review.go). An
// address that already belongs to an account this command did not make
// is refused, never adopted.
//
// A fresh reviewer account (for the next submission, or after the
// reviewer deleted it) is Delete Account through the API, which
// scripts/review-account.sh reset does with the review code, then setup
// again. This command does not delete: deletion needs the running
// service's devices layer.

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// Review handles. Both are reserved words (handles.go), assignable only here.
const (
	ReviewHandle     = "plain.review"
	ReviewTeamHandle = "plain.team"
)

func (e *Env) reviewRun(ctx context.Context, sub string) error {
	switch sub {
	case "status":
		return e.reviewStatus(ctx)
	case "setup":
		return e.reviewSetup(ctx)
	case "unlock":
		return e.reviewUnlock(ctx)
	}
	return errors.New("plain-server review status|setup|unlock")
}

func (e *Env) reviewSignIns() (reviewer, team auth.ReviewSignIn, err error) {
	if e.Auth == nil {
		return reviewer, team, errors.New("no auth service")
	}
	for _, r := range e.Auth.ReviewSignIns() {
		switch r.Role {
		case "reviewer":
			reviewer = r
		case "team":
			team = r
		}
	}
	if reviewer.Email == "" || team.Email == "" {
		return reviewer, team, errors.New("set PLAIN_REVIEW_EMAIL, PLAIN_REVIEW_CODE, PLAIN_REVIEW_TEAM_EMAIL and PLAIN_REVIEW_TEAM_CODE on this service first")
	}
	return reviewer, team, nil
}

// reviewInfo is one review account as status prints it.
type reviewInfo struct {
	id       ids.ID
	found    bool
	marked   bool
	handle   *string
	identity bool
}

func (e *Env) reviewInfo(ctx context.Context, email string) (reviewInfo, error) {
	var in reviewInfo
	err := e.Pool.QueryRow(ctx, `SELECT a.id, i.review, a.handle, EXISTS (SELECT 1 FROM account_identity ai WHERE ai.account_id = a.id)
		FROM email_identities i JOIN accounts a ON a.id = i.account_id WHERE i.email = $1`, email).Scan(&in.id, &in.marked, &in.handle, &in.identity)
	if errors.Is(err, pgx.ErrNoRows) {
		return in, nil
	}
	in.found = err == nil
	return in, err
}

func (e *Env) reviewStatus(ctx context.Context) error {
	reviewer, team, err := e.reviewSignIns()
	if err != nil {
		return err
	}
	var ri, ti reviewInfo
	for _, x := range []struct {
		r  auth.ReviewSignIn
		in *reviewInfo
	}{{reviewer, &ri}, {team, &ti}} {
		if *x.in, err = e.reviewInfo(ctx, x.r.Email); err != nil {
			return err
		}
		in := *x.in
		switch {
		case !in.found:
			e.printf("%-8s no account (run: plain-server review setup)\n", x.r.Role)
		case !in.marked:
			e.printf("%-8s the address belongs to an account the review command did not make: refused\n", x.r.Role)
		default:
			h := "no handle"
			if in.handle != nil {
				h = "@" + *in.handle
			}
			keys := "no keys yet (signs in fresh)"
			if in.identity {
				keys = "keys published"
			}
			e.printf("%-8s %s  account %s  %s\n", x.r.Role, h, in.id, keys)
		}
	}
	if ri.found && ti.found {
		var n int
		if err := e.Pool.QueryRow(ctx, `SELECT count(*) FROM accepted WHERE (a = $1 AND b = $2) OR (a = $2 AND b = $1)`, ri.id, ti.id).Scan(&n); err != nil {
			return err
		}
		e.printf("friends  %v\n", n == 2)
	}
	// Plain Team (PLAIN_TEAM_ACCOUNT) greets the reviewer like any account
	// (owner, 2026-12-20: App Review tests Messages in Plain Team's chat).
	// It must be the team account setup made, or the reviewer's friend
	// @plain.team is not the bot that answers.
	switch team := e.teamAccount(); {
	case team == ids.Nil:
		e.printf("plain team  PLAIN_TEAM_ACCOUNT is not set: nobody greets the reviewer\n")
	case ti.found && ti.id != team:
		e.printf("plain team  PLAIN_TEAM_ACCOUNT is not @%s's account: the reviewer's friend is not the bot\n", ReviewTeamHandle)
	}
	if ri.found && ri.marked {
		// Only a first identity greets, so a reviewer with keys and no
		// greeting row is never greeted: reset it.
		state := "none yet (made at the reviewer's first sign-in on a phone)"
		if ri.identity {
			state = "none, and never will be (keys published before Plain Team): run scripts/review-account.sh reset, then review setup"
		}
		var st string
		err := e.Pool.QueryRow(ctx, `SELECT state FROM team_greetings WHERE account_id = $1`, ri.id).Scan(&st)
		switch {
		case err == nil:
			state = st
		case !errors.Is(err, pgx.ErrNoRows):
			return err
		}
		e.printf("greeting %s\n", state)
	}
	return nil
}

func (e *Env) reviewSetup(ctx context.Context) error {
	reviewer, team, err := e.reviewSignIns()
	if err != nil {
		return err
	}
	now := e.Clock.Now()
	teamID, teamNew, err := e.reviewAccount(ctx, team.Email, ReviewTeamHandle, now)
	if err != nil {
		return fmt.Errorf("team: %w", err)
	}
	revID, revNew, err := e.reviewAccount(ctx, reviewer.Email, ReviewHandle, now)
	if err != nil {
		return fmt.Errorf("reviewer: %w", err)
	}
	if _, err := e.Pool.Exec(ctx, `INSERT INTO accepted (a, b, at) VALUES ($1, $2, $3), ($2, $1, $3) ON CONFLICT DO NOTHING`,
		revID, teamID, now); err != nil {
		return err
	}
	for _, x := range []struct {
		id     ids.ID
		handle string
	}{{teamID, ReviewTeamHandle}, {revID, ReviewHandle}} {
		if err := e.logRow(ctx, "review setup", &x.id, nil, nil, x.handle); err != nil {
			return err
		}
	}
	state := func(created bool) string {
		if created {
			return "created"
		}
		return "ready"
	}
	e.printf("team      @%s  account %s  %s\n", ReviewTeamHandle, teamID, state(teamNew))
	e.printf("reviewer  @%s  account %s  %s\n", ReviewHandle, revID, state(revNew))
	e.printf("friends   yes\n")
	return nil
}

// reviewUnlock ends a review address's lockout for the day (auth's
// review_fail budget), after the owner rotated the codes.
func (e *Env) reviewUnlock(ctx context.Context) error {
	tag, err := e.Pool.Exec(ctx, `DELETE FROM rate_limits WHERE bucket = 'review_fail'`)
	if err != nil {
		return err
	}
	if err := e.logRow(ctx, "review unlock", nil, nil, nil, ""); err != nil {
		return err
	}
	e.printf("cleared %d review lockout counters\n", tag.RowsAffected())
	return nil
}

// reviewAccount makes sure the marked account of email exists, active,
// with handle. Lock order is auth §6.6's: the account counter, then the
// account row. created: this run made it.
func (e *Env) reviewAccount(ctx context.Context, email, handle string, now time.Time) (ids.ID, bool, error) {
	var id ids.ID
	created := false
	err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		created = false
		if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
			return err
		}
		var marked bool
		err := tx.QueryRow(ctx, `SELECT account_id, review FROM email_identities WHERE email = $1 FOR UPDATE`, email).Scan(&id, &marked)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			id = ids.NewV4()
			user := make([]byte, 16)
			if _, err := rand.Read(user); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, $2, 'pending_handle', $3)`,
				id, now, user); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO email_identities (account_id, email, created_at, verified_at, review)
				VALUES ($1, $2, $3, $3, true)`, id, email, now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n + 1`); err != nil {
				return err
			}
			created = true
		case err != nil:
			return err
		case !marked:
			return errors.New("the address belongs to an account the review command did not make: refused")
		}
		var current *string
		var banned bool
		if err := tx.QueryRow(ctx, `SELECT handle, banned_at IS NOT NULL FROM accounts WHERE id = $1 FOR UPDATE`, id).Scan(&current, &banned); err != nil {
			return err
		}
		if banned {
			return errors.New("the account is banned: run plain-server unban first, or scripts/review-account.sh reset")
		}
		if current != nil && *current == handle {
			return nil
		}
		if current != nil {
			return fmt.Errorf("the account has the handle @%s, not @%s", *current, handle)
		}
		// The handle is reserved, so only this command ever held it: a held
		// one (its review account was deleted) is taken back.
		tag, err := tx.Exec(ctx, `INSERT INTO handles (handle, account_id, active) VALUES ($1, $2, true)
			ON CONFLICT (handle) DO UPDATE SET account_id = $2, active = true, held_until = NULL
			WHERE NOT handles.active AND (handles.account_id IS NULL OR handles.account_id = $2)`, handle, id)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return fmt.Errorf("@%s is held by another account", handle)
		}
		_, err = tx.Exec(ctx, `UPDATE accounts SET handle = $2, state = 'active' WHERE id = $1`, id, handle)
		return err
	})
	return id, created, err
}
