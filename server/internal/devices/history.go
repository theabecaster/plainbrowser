package devices

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
)

// historyLife is how long a deleted account's public keys stay at least
// (protocol §2; operations 4): 90 days after the deletion.
const historyLife = 90 * 24 * time.Hour

// historyBatch bounds one run's work; the job runs daily and catches up.
const historyBatch = 500

// ExpireHistory is the daily expire_history job (operations 5.4, M19):
//
//  1. A conversation goes, with its commits, member rows and counting
//     rows, once no account that was ever a member exists: every account
//     in its member list (deleted accounts stay there, protocol §10) and
//     every former member is gone.
//  2. Then a deleted account's identity row, list history and device rows
//     go once it was deleted more than 90 days ago, signed no remaining
//     commit, and no report names it.
func (s *Service) ExpireHistory(ctx context.Context) error {
	if err := s.expireConversations(ctx); err != nil {
		return err
	}
	if err := s.sweepDeletedRows(ctx); err != nil {
		return err
	}
	return s.expireIdentities(ctx)
}

func (s *Service) expireConversations(ctx context.Context) error {
	rows, err := s.Pool.Query(ctx, `SELECT c.id FROM conversations c
		WHERE NOT EXISTS (SELECT 1 FROM conversation_members m JOIN accounts a ON a.id = m.account_id WHERE m.conversation_id = c.id)
		  AND NOT EXISTS (SELECT 1 FROM former_members f JOIN accounts a ON a.id = f.account_id WHERE f.conversation_id = c.id)
		ORDER BY c.id LIMIT $1`, historyBatch)
	if err != nil {
		return err
	}
	gone, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, conv := range gone {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			// Checked again under the conversation's lock: an account id is
			// never reused, so nobody can join a conversation whose every
			// member is gone, but the check costs nothing.
			var alive bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM conversations WHERE id = $1 FOR UPDATE)
				AND (EXISTS (SELECT 1 FROM conversation_members m JOIN accounts a ON a.id = m.account_id WHERE m.conversation_id = $1)
				  OR EXISTS (SELECT 1 FROM former_members f JOIN accounts a ON a.id = f.account_id WHERE f.conversation_id = $1))`,
				conv).Scan(&alive); err != nil || alive {
				return err
			}
			for _, q := range []string{
				`DELETE FROM commits WHERE conversation_id = $1`,
				`DELETE FROM request_messages WHERE conversation_id = $1`,
				`DELETE FROM request_controls WHERE conversation_id = $1`,
				`DELETE FROM team_dms WHERE conversation_id = $1`,
				`DELETE FROM conversation_members WHERE conversation_id = $1`,
				`DELETE FROM former_members WHERE conversation_id = $1`,
				`DELETE FROM sent_bundles WHERE conversation_id = $1`,
				`DELETE FROM unread_items WHERE conversation_id = $1`,
				`DELETE FROM account_reads WHERE conversation_id = $1`,
				`DELETE FROM device_reads WHERE conversation_id = $1`,
				`DELETE FROM visible WHERE conversation_id = $1`,
				`DELETE FROM push_rows WHERE conversation_id = $1`,
				`DELETE FROM push_jobs WHERE conversation_id = $1`,
				`DELETE FROM typing_marks WHERE conversation_id = $1`,
				// Its attachment rows stay: section 8 removes their objects
				// by their own 30-day life.
				`DELETE FROM conversations WHERE id = $1`,
			} {
				if _, err := tx.Exec(ctx, q, conv); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}

// expireIdentities walks every candidate in pages by id, so identities
// that must stay (they signed a remaining commit) never hold later ones
// back.
func (s *Service) expireIdentities(ctx context.Context) error {
	after := ids.Nil
	for {
		rows, err := s.Pool.Query(ctx, `SELECT i.account_id FROM account_identity i
			WHERE i.account_id > $3 AND i.deleted_at IS NOT NULL AND i.deleted_at < $1
			  AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = i.account_id)
			  AND NOT EXISTS (SELECT 1 FROM reports r WHERE r.reported @> ARRAY[i.account_id]::uuid[])
			ORDER BY i.account_id LIMIT $2`, s.now().Add(-historyLife), historyBatch, after)
		if err != nil {
			return err
		}
		page, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
		if err != nil {
			return err
		}
		if len(page) == 0 {
			return nil
		}
		after = page[len(page)-1]
		if err := s.expirePage(ctx, page); err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
	}
}

func (s *Service) expirePage(ctx context.Context, candidates []ids.ID) error {
	for _, account := range candidates {
		signed, err := s.signedACommit(ctx, account)
		if err != nil {
			return err
		}
		if signed {
			continue
		}
		err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			// A report naming the account may be committing now: SHARE on
			// reports waits for it and holds new ones back for this short
			// transaction, so the check below sees every report. Taken
			// before lock 3; a report never locks an identity row.
			if _, err := tx.Exec(ctx, `LOCK TABLE reports IN SHARE MODE`); err != nil {
				return err
			}
			var deleted, reported bool
			err := tx.QueryRow(ctx, `SELECT deleted_at IS NOT NULL,
					EXISTS (SELECT 1 FROM reports r WHERE r.reported @> ARRAY[$1]::uuid[])
				FROM account_identity WHERE account_id = $1 FOR UPDATE`, account).Scan(&deleted, &reported)
			if errors.Is(err, pgx.ErrNoRows) || (err == nil && (!deleted || reported)) {
				return nil
			}
			if err != nil {
				return err
			}
			for _, q := range []string{
				`DELETE FROM device_lists WHERE account_id = $1`,
				`DELETE FROM retired_account_keys WHERE account_id = $1`,
				`DELETE FROM prekeys WHERE account_id = $1`,
				`DELETE FROM devices WHERE account_id = $1`,
				`DELETE FROM account_identity WHERE account_id = $1`,
			} {
				if _, err := tx.Exec(ctx, q, account); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}

// signedACommit reports whether a remaining commit names account as its
// actor. Only the conversations it is or was a member of can hold one.
func (s *Service) signedACommit(ctx context.Context, account ids.ID) (bool, error) {
	rows, err := s.Pool.Query(ctx, `SELECT k.commit FROM commits k
		WHERE k.conversation_id IN (SELECT conversation_id FROM conversation_members WHERE account_id = $1
			UNION SELECT conversation_id FROM former_members WHERE account_id = $1)`, account)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			return false, err
		}
		k, err := protocol.ParseCommit(raw)
		if err != nil {
			return true, nil // unreadable: keep the history, never guess
		}
		if k.ActorAccount == account {
			return true, nil
		}
	}
	return false, rows.Err()
}

// sweepDeletedRows removes what Delete Account removes in its own
// transaction but a build before 2026-12-20 left (audit A12): Plain Team's
// team_dms rows for a DM whose other member is gone, and request_controls
// rows of a sender or conversation that is gone (written by this build,
// left by the previous one's delete during a deploy's overlap). Idempotent.
func (s *Service) sweepDeletedRows(ctx context.Context) error {
	for _, q := range []string{
		`DELETE FROM team_dms d WHERE (SELECT count(*) FROM conversation_members m JOIN accounts a ON a.id = m.account_id
			WHERE m.conversation_id = d.conversation_id) < 2`,
		`DELETE FROM request_controls r WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = r.sender)
			OR NOT EXISTS (SELECT 1 FROM conversations c WHERE c.id = r.conversation_id)`,
	} {
		if _, err := s.Pool.Exec(ctx, q); err != nil {
			return err
		}
	}
	return nil
}
