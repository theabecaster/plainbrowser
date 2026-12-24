package main

import (
	"context"
	"fmt"
)

// The AI card's backfill (team-ai-consent, 2026-12-20). The owner: "take
// them already talking to it as the allow". The accounts in allow_backfill
// (store migration 11: every account in wrote when this bot first started)
// count as allowed, a no on the old card included: each gets a yes to the
// assistant's own provider, unless it has a current yes already, and its row
// goes. It runs at every start and is idempotent: a row is deleted only after
// its yes is written, so a crash between the two writes the same yes again
// (an older yes than the record changes nothing). An account deleted since
// the snapshot (no wrote row any more) is skipped, never brought back.
//
// `wrote` also holds accounts whose only word was a control (a deleted chat):
// a row counts only with a message of the person's behind it (wroteAMessage).
func (t *Team) allowEarlyWriters(ctx context.Context) (allowed int, err error) {
	implied, ok := t.ai.(AssistImplied)
	if !ok || t.ai == nil {
		return 0, nil // no assistant: the rows wait for a start that has one
	}
	own, ok := t.ai.(interface{ OwnProvider() string })
	if !ok {
		return 0, nil
	}
	rows, err := t.db.QueryContext(ctx, `SELECT account FROM allow_backfill`)
	if err != nil {
		return 0, err
	}
	var accounts []string
	for rows.Next() {
		var a string
		if err := rows.Scan(&a); err != nil {
			rows.Close()
			return 0, err
		}
		accounts = append(accounts, a)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, err
	}
	for _, a := range accounts {
		state, at, err := implied.ConsentState(ctx, a)
		if err != nil {
			return allowed, err
		}
		wrote, err := t.wroteAMessage(ctx, a, state)
		if err != nil {
			return allowed, err
		}
		if wrote && state != "yes" {
			// Above any record the account has, so the yes is never an
			// "older" one the store ignores (Codex r1).
			epoch := max(t.now().UnixMilli(), at+1)
			if err := t.ai.SetConsent(ctx, a, AssistConsent{Provider: own.OwnProvider(), State: "yes", CardV: backfillCardV, Epoch: epoch}); err != nil {
				return allowed, fmt.Errorf("allow %s: %w", a, err)
			}
			if now, _, err := implied.ConsentState(ctx, a); err != nil || now != "yes" {
				return allowed, fmt.Errorf("allow %s: the yes did not hold (%s, %v)", a, now, err)
			}
			allowed++
		}
		if _, err := t.db.ExecContext(ctx, `DELETE FROM allow_backfill WHERE account = ?`, a); err != nil {
			return allowed, err
		}
	}
	return allowed, nil
}

// backfillCardV is the card version a backfilled yes carries: the one the
// phone shows now (FixedChoices.teamConsentCardVersion), so it reads as a
// yes on the current card.
const backfillCardV = 3

// wroteAMessage says whether the account sent Plain Team a message of its own:
// a record in the assistant's consent table (a question since the card or the
// AI-only days, a no on the old card included), a question, the reading log's
// person rows (30 days: every message since Plain Team opened on 2026-12-09),
// a report, or a message from an older build (mail). The account must still
// be in wrote (deleted since the snapshot: never).
func (t *Team) wroteAMessage(ctx context.Context, account, state string) (bool, error) {
	var n int
	err := t.db.QueryRowContext(ctx, `SELECT
		(SELECT count(*) FROM wrote WHERE account = ?1) * (
		(SELECT count(*) FROM questions WHERE account = ?1) +
		(SELECT count(*) FROM chat_log WHERE account = ?1 AND role = 'person') +
		(SELECT count(*) FROM reports WHERE account = ?1) +
		(SELECT count(*) FROM report_ids WHERE account = ?1) +
		(SELECT count(*) FROM mail WHERE account = ?1) + ?2)`, account, map[bool]int{true: 1, false: 0}[state != "none"]).Scan(&n)
	return n > 0, err
}
