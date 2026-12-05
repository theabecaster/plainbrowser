package ops

// The testers command (dev only): test friends for the owner's review
// on the dev server (docs/decisions.md, "Messages: test friends").
//
//	plain-server testers [--invites n] [name ...]
//
// It mints n owner invite codes (default 1), then, for each name (default
// ana, robin, kai), makes sure an account exists that POST /v1/auth/dev
// with the name "friend_<name>" signs in to (an apple_identities row with
// sub "dev:friend_<name>", as auth/dev.go makes; the prefix keeps other
// dev sign-ins from landing in a friend), and gives it the handle
// "plain.<name>". Those handles are reserved (auth §6.4 rule 6), so no
// real person can take one, and only this owner command can assign them.
// The account keys, device keys and prekeys are not made here: the
// tools/plain-friends bot generates them when it signs in, and publishes
// them through the same enrollment endpoints the app uses, so every
// friend's private keys exist only on the bot's machine.
//
// It refuses to run unless PLAIN_ENV is dev. It prints no secret except
// the invite codes.

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/handles"
	"plainbrowser.com/server/internal/ids"
)

// DefaultTesters are the friends made when no name is given.
var DefaultTesters = []string{"ana", "robin", "kai"}

// testerName is the part of a dev sign-in name the handle can carry:
// auth/dev.go's names without "_", at most 14 characters so that
// "plain." + name fits the 20-character handle limit.
var testerName = regexp.MustCompile(`^[a-z0-9]{1,14}$`)

// DevName is the dev sign-in name of the test friend name.
func DevName(name string) string { return "friend_" + name }

func (e *Env) testers(ctx context.Context, names []string, invites string) error {
	if e.Auth == nil || e.Auth.Cfg.Env != "dev" {
		return errors.New("testers runs only on the dev server (PLAIN_ENV=dev)")
	}
	n := 1
	if invites != "" {
		var err error
		if n, err = strconv.Atoi(invites); err != nil || n < 0 || n > 20 {
			return errors.New("--invites is 0 to 20")
		}
	}
	if len(names) == 0 {
		names = DefaultTesters
	}
	for _, name := range names {
		if !testerName.MatchString(name) {
			return fmt.Errorf("a tester name is 1 to 14 of a-z and 0-9: %q", name)
		}
	}
	now := e.Clock.Now()
	if n > 0 {
		e.printf("Invite codes (one sign-up each, 7 days):\n")
	}
	for i := 0; i < n; i++ {
		_, code, err := auth.MintInvite(ctx, e.Pool, nil, now)
		if err != nil {
			return err
		}
		e.printf("  %s-%s-%s\n", code[0:4], code[4:8], code[8:12])
	}
	if n > 0 {
		if err := e.logRow(ctx, "testers invite", nil, nil, nil, strconv.Itoa(n)); err != nil {
			return err
		}
	}
	e.printf("Test friends (the plain-friends bot signs in as each name):\n")
	for _, name := range names {
		id, created, err := e.tester(ctx, name, now)
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		state := "ready"
		if created {
			state = "created"
		}
		e.printf("  @plain.%s  sign-in name %s  account %s  %s\n", name, DevName(name), id, state)
		if err := e.logRow(ctx, "testers", &id, nil, nil, "plain."+name); err != nil {
			return err
		}
	}
	return nil
}

// tester makes sure the dev account for name exists and holds the handle
// plain.<name>. Lock order is auth §6.6's: the account counter, then the
// account row. The gate is not checked: this is the owner's command.
func (e *Env) tester(ctx context.Context, name string, now time.Time) (ids.ID, bool, error) {
	// Normalize returns no handle for a reserved one; the name is
	// already lowercase ASCII, so the handle is the input itself.
	handle := "plain." + name
	if _, reason := handles.Normalize(handle); reason != "" && reason != handles.Reserved {
		return ids.ID{}, false, fmt.Errorf("handle plain.%s: %s", name, reason)
	}
	sub := "dev:" + DevName(name)
	var id ids.ID
	created := false
	err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		created = false
		if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
			return err
		}
		err := tx.QueryRow(ctx, `SELECT account_id FROM apple_identities WHERE sub = $1`, sub).Scan(&id)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			id = ids.NewV4()
			user := make([]byte, 16)
			rand.Read(user)
			if _, err := tx.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, $2, 'pending_handle', $3)`,
				id, now, user); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO apple_identities (account_id, sub, client_id, refresh_token, authorized_at, created_at)
				VALUES ($1, $2, 'dev', NULL, $3, $3)`, id, sub, now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n + 1`); err != nil {
				return err
			}
			created = true
		case err != nil:
			return err
		}
		var current *string
		if err := tx.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1 FOR UPDATE`, id).Scan(&current); err != nil {
			return err
		}
		if current != nil && *current == handle {
			return nil
		}
		if current != nil {
			return fmt.Errorf("the account already has the handle @%s", *current)
		}
		tag, err := tx.Exec(ctx, `INSERT INTO handles (handle, account_id, active) VALUES ($1, $2, true)
			ON CONFLICT (handle) DO UPDATE SET active = true, held_until = NULL
			WHERE handles.account_id = $2 AND NOT handles.active`, handle, id)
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
