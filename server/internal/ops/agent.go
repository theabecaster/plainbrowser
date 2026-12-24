package ops

// The agents' account (docs/messages-auth.md §4B): @plain.dev, the account
// the agents on the owner's Mac write to the owner from, through the
// plain-dev CLI.
//
//	plain-server agent setup plain.dev
//
// setup makes the account once: active, with the reserved handle
// plain.dev, and nothing else (no email, no Apple or passkey sign-in, no
// keys, no friends). It prints only the account id, which goes into
// PLAIN_AGENT_ACCOUNT. It takes no other handle, and it refuses while the
// handle is live (active, or held by an account that still exists): run
// twice it changes nothing. A handle held after `plain-dev forget` deleted
// the account is taken back, for a new account. The CLI publishes the keys after its first sign-in
// (POST /v1/auth/agent), and the owner accepts its request in the app.

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
)

// AgentHandle is auth.AgentHandle, assignable only here.
const AgentHandle = auth.AgentHandle

func (e *Env) agentRun(ctx context.Context, pos []string) error {
	if len(pos) != 3 || pos[1] != "setup" {
		return errors.New("plain-server agent setup " + AgentHandle)
	}
	if pos[2] != AgentHandle && pos[2] != "@"+AgentHandle {
		return fmt.Errorf("agent setup makes @%s only", AgentHandle)
	}
	return e.agentSetup(ctx)
}

func (e *Env) agentSetup(ctx context.Context) error {
	now := e.Clock.Now()
	id := ids.NewV4()
	err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// Lock order is auth §6.6's: the account counter, then the rows.
		if _, err := tx.Exec(ctx, `SELECT 1 FROM account_counter FOR UPDATE`); err != nil {
			return err
		}
		// Live (active, or held by an account that still exists) or held
		// for good (a moderation hold: no end): refused. Held for a while
		// after its account was deleted (plain-dev forget): taken back.
		var live bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM handles h WHERE h.handle = $1
			AND (h.active OR h.held_until IS NULL OR EXISTS (SELECT 1 FROM accounts a WHERE a.id = h.account_id)))`, AgentHandle).Scan(&live); err != nil {
			return err
		}
		if live {
			return fmt.Errorf("@%s exists already: agent setup runs once (plain-dev forget deletes it first)", AgentHandle)
		}
		user := make([]byte, 16)
		if _, err := rand.Read(user); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO accounts (id, created_at, state, webauthn_user_id) VALUES ($1, $2, 'pending_handle', $3)`,
			id, now, user); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO handles (handle, account_id, active) VALUES ($1, $2, true)
			ON CONFLICT (handle) DO UPDATE SET account_id = $2, active = true, held_until = NULL
			WHERE NOT handles.active AND handles.held_until IS NOT NULL`, AgentHandle, id)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return fmt.Errorf("@%s is held by another account", AgentHandle)
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET handle = $2, state = 'active' WHERE id = $1`, id, AgentHandle); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE account_counter SET n = n + 1`); err != nil {
			return err
		}
		return e.logRowIn(ctx, tx, "agent setup", &id, nil, nil, AgentHandle)
	})
	if err != nil {
		return err
	}
	e.printf("agent  @%s  account %s  created\n", AgentHandle, id)
	return nil
}
