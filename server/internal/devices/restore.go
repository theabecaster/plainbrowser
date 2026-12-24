package devices

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
)

// The restore step's parts this layer owns (operations 7.4 steps 6, 7).

// seqEpoch is 2^40: the low 40 bits of a seq count what the conversation
// issued; the high bits are the restore count.
const seqEpoch = int64(1) << 40

// MaxRestores is the most restores a seq can count (k × 2^40 < 2^53).
const MaxRestores = 8000

// RestoreStopDelivery is step 6: every queue row, push job, sound
// reservation, visible signal and push token goes, and every device is
// marked signed out (its prekeys retired, dormant for good). No existing
// device id ever reads a queue or is sealed to again.
func (s *Service) RestoreStopDelivery(ctx context.Context, tx pgx.Tx, now time.Time) error {
	for _, q := range []string{
		`UPDATE prekeys p SET retired_at = $1, watermark = coalesce((SELECT last_q FROM device_queues q WHERE q.device_id = p.device_id), 0)
			WHERE p.retired_at IS NULL`,
		`UPDATE devices SET signed_out_at = coalesce(signed_out_at, $1), push_token = NULL, push_environment = NULL,
			push_secret = NULL, push_filtering = false, activity_token = NULL, activity_token_at = NULL, activity_tag = NULL WHERE $1::timestamptz IS NOT NULL`,
	} {
		if _, err := tx.Exec(ctx, q, now); err != nil {
			return err
		}
	}
	for _, q := range []string{
		`DELETE FROM queue_rows`, `DELETE FROM device_queues`, `DELETE FROM push_jobs`, `DELETE FROM push_rows`,
		`DELETE FROM visible`, `DELETE FROM typing_marks`,
		// Countdowns from the backup never send again; their channels stay for
		// the reconcile to delete.
		`DELETE FROM countdown_jobs WHERE key IS NOT NULL`, `DELETE FROM countdowns`,
		`DELETE FROM countdown_starts`, `DELETE FROM countdown_device_starts`,
		// A sealed key waiting in the relay belongs to a session that is gone.
		`DELETE FROM device_joins`,
	} {
		if _, err := tx.Exec(ctx, q); err != nil {
			return err
		}
	}
	return nil
}

// RestoreRaiseSeq is step 7's database part: with k restores so far, this
// one included, every conversation's last_seq becomes k × 2^40 + (last_seq
// mod 2^40), and every conversation created from now on starts there. A
// seq issued before this restore is below the new floor, whichever point
// was restored and however often.
func (s *Service) RestoreRaiseSeq(ctx context.Context, tx pgx.Tx, k int) error {
	if k < 1 || k > MaxRestores {
		return errors.New("devices: the restore count is out of range")
	}
	floor := int64(k) * seqEpoch
	if _, err := tx.Exec(ctx, `UPDATE conversations SET last_seq = $1 + (last_seq % $2)`, floor, seqEpoch); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `UPDATE server_state SET seq_floor = $1`, floor)
	return err
}
