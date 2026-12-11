package main

// The person deleted the Plain Team chat (owner, 2026-12-10, "Delete my copy
// too"; docs/research/team-assistant-next.md §3). The deleting phone sends
// team_forget, sealed like every team_* body, and the bot deletes its copy of
// that chat at once:
//
//   - the reading log (chat_log), everything kept for the account up to now;
//   - the AI thread and the device details kept with it (the assistant's
//     ForgetChat: assist_turns, assist_asks), counted as chat:forget;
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

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
)

// AssistForget is optional: the assistant forgets an account's AI thread and
// the device details kept with it, and keeps its consent.
type AssistForget interface {
	ForgetChat(ctx context.Context, account string) error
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
	// The assistant first, as for a purge: a failure there leaves everything
	// for the row's next try.
	if fg, ok := t.ai.(AssistForget); ok {
		if err := fg.ForgetChat(ctx, account); err != nil {
			return later(fmt.Errorf("team_forget: %w", err))
		}
	}
	// The flag log's memory of the last AI answer goes too: no "wrong" or
	// Send to Abe after the delete flags an answer from the deleted chat.
	t.recent.forget(account)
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
	if err := tx.Commit(); err != nil {
		return t.fail(f, "team_forget", err)
	}
	f.logf("team_forget %s: the chat's copy is deleted", short(account))
	return nil
}
