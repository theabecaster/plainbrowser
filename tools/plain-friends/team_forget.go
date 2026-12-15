package main

// The person deleted the Plain Team chat (owner, 2026-12-10, "Delete my copy
// too"; docs/research/team-assistant-next.md §3). The deleting phone sends
// team_forget, sealed like every team_* body, and the bot deletes its copy of
// that chat at once:
//
//   - the reading log (chat_log), everything kept for the account up to now;
//   - the AI thread and the device details kept with it (the assistant's
//     ForgetChatTx: assist_turns, assist_asks), counted as chat:forget;
//   - questions still held, and the outbox rows that hold the chat's words
//     (answers, the owner's replies), sent or not.
//
// It stays: the person's AI choice (assist_consent), their reports and the
// replies to them, the operator's audit (metadata of the owner's reads), the
// notice and welcome rows (so no second welcome comes), and the DM itself.
// Nothing is said in the chat. Reading off, the notice is still honoured.
//
// Only the sender's own chat: the account is the opened envelope's sender,
// in its own DM (onEnvelope), and the body names nothing else.
//
// Work already under way when the delete lands (review r20) never writes or
// sends the old chat after it. One rule: the delete's transaction moves the
// account's chat generation on (assist.ForgetChatTx), and each piece of work
// carries the generation it started under and checks it in the transaction
// that would make it visible. A question is claimed with its generation
// (claimQuestion); the assistant checks it before every write of the thread
// or the device details and before each provider call (assist.ChatCurrent);
// the answer's own transaction checks it with the claim; the flag log's
// memory of the last answer checks it before it flags (recentAnswers.take).
// The outbox's rows are the chat's words themselves: the delete removes them,
// so a send checks its row is still there, and a send already on its way
// (sealing, posting) is cancelled once the delete commits (sendsOnTheWay).
// A post the server already received before that can still land: it left
// before the delete, as a message sent a moment earlier would.

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sync"

	"plainbrowser.com/plain-friends/assist"
)

// AssistForget is optional: the assistant forgets an account's AI thread and
// the device details kept with it, in the bot core's delete transaction, and
// moves the chat generation on; it keeps the consent. ChatForgotten runs
// after the commit (calls under way stop; the count).
type AssistForget interface {
	ForgetChatTx(ctx context.Context, tx *sql.Tx, account string) error
	ChatForgotten(ctx context.Context, account string)
}

// AssistChatGen is optional: the account's chat generation, read in the
// caller's transaction. Without an assistant nothing is in flight with the
// AI, and every generation is 0.
type AssistChatGen interface {
	ChatGen(ctx context.Context, q assist.Querier, account string) (int64, error)
}

// chatGen is the account's chat generation, read through q.
func (t *Team) chatGen(ctx context.Context, q assist.Querier, account string) (int64, error) {
	if g, ok := t.ai.(AssistChatGen); ok {
		return g.ChatGen(ctx, q, account)
	}
	return 0, nil
}

// sendsOnTheWay holds the cancel of every outbox send under way, by account:
// a delete stops its account's (team_send.go, sendRow).
type sendsOnTheWay struct {
	mu   sync.Mutex
	next int
	m    map[string]map[int]context.CancelFunc
}

// add registers a send's cancel for account; the returned func ends it.
func (s *sendsOnTheWay) add(account string, cancel context.CancelFunc) func() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.m == nil {
		s.m = map[string]map[int]context.CancelFunc{}
	}
	s.next++
	id := s.next
	if s.m[account] == nil {
		s.m[account] = map[int]context.CancelFunc{}
	}
	s.m[account][id] = cancel
	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.m[account], id)
		if len(s.m[account]) == 0 {
			delete(s.m, account)
		}
	}
}

// stop cancels account's sends under way.
func (s *sendsOnTheWay) stop(account string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, cancel := range s.m[account] {
		cancel()
	}
}

// parseForget reads a team_forget strictly: exactly {"t":"team_forget","v":1}.
func parseForget(raw []byte) error {
	var b struct {
		T string `json:"t"`
		V *int64 `json:"v"`
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&b); err != nil || dec.More() {
		return errors.New("json")
	}
	if b.T != "team_forget" || b.V == nil || *b.V != 1 {
		return errors.New("v")
	}
	return nil
}

// onForget deletes the bot's copy of the sender's chat. Idempotent: a repeat
// finds nothing more to delete.
func (t *Team) onForget(ctx context.Context, f *Friend, in *Incoming) error {
	if err := parseForget(in.Raw); err != nil {
		return skip("team_forget: malformed " + err.Error())
	}
	account := in.Header.SenderAccount.String()
	// Everything in one transaction: the assistant's copy and generation with
	// the bot's own, so no question can be claimed between them under the
	// old generation.
	tx, err := t.db.Begin()
	if err != nil {
		return t.fail(f, "team_forget", err)
	}
	defer tx.Rollback()
	// Every chat_log row of the account goes, whatever columns it carries
	// (moderation flag rows too). A row with no account is no one's chat.
	for _, s := range []struct {
		q    string
		args []any
	}{
		{`DELETE FROM chat_log WHERE account = ? AND created <= ?`, []any{account, t.ms()}},
		{`DELETE FROM questions WHERE account = ?`, []any{account}},
		{`DELETE FROM outbox WHERE account = ? AND kind IN ('answer', 'chat')`, []any{account}},
	} {
		if _, err := tx.Exec(s.q, s.args...); err != nil {
			return t.fail(f, "team_forget", err)
		}
	}
	fg, forgets := t.ai.(AssistForget)
	if forgets {
		if err := fg.ForgetChatTx(ctx, tx, account); err != nil {
			return t.fail(f, "team_forget", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return t.fail(f, "team_forget", err)
	}
	// After the commit: provider calls and sends under way stop, and the
	// flag log's memory of the last AI answer goes (a note made after this is
	// refused by its generation, recentAnswers.take).
	if forgets {
		fg.ChatForgotten(ctx, account)
	}
	t.sending.stop(account)
	t.recent.forget(account)
	f.logf("team_forget %s: the chat's copy is deleted", short(account))
	return nil
}
