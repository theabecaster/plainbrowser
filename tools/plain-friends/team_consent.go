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
		var still int
		if err := t.db.QueryRowContext(ctx, `SELECT count(*) FROM wrote WHERE account = ?`, a).Scan(&still); err != nil {
			return allowed, err
		}
		if still > 0 {
			state, _, err := implied.ConsentState(ctx, a)
			if err != nil {
				return allowed, err
			}
			if state != "yes" {
				epoch := t.now().UnixMilli()
				if err := t.ai.SetConsent(ctx, a, AssistConsent{Provider: own.OwnProvider(), State: "yes", CardV: backfillCardV, Epoch: epoch}); err != nil {
					return allowed, fmt.Errorf("allow %s: %w", a, err)
				}
				allowed++
			}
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
