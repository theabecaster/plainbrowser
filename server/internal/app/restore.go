package app

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

// How the server knows its database, and the restore step (operations
// 7.3, 7.4).

const (
	restoreMaxAge   = 34 * 24 * time.Hour
	restoreRetry    = 60 * time.Second
	codeDBChanged   = "db_changed"
	codeRestoreOld  = "restore_too_old"
	codeRestoreFail = "restore_failed"
)

// checkDatabase runs at every start, before the API listener opens. It
// returns "" for an ordinary start (after a restore step, if one was
// due), or the readiness code that keeps the listener closed.
func (a *App) checkDatabase(ctx context.Context) (code string, err error) {
	host := a.Pool.Config().ConnConfig.Host
	now := a.deps.Clock.Now()
	var want *ids.ID
	if a.cfg.RestoreID != "" {
		id, err := ids.Parse(a.cfg.RestoreID)
		if err != nil {
			return codeRestoreFail, errors.New("app: PLAIN_RESTORE_ID is not a UUID")
		}
		want = &id
	}
	var dbHost string
	var restoreID *ids.ID
	var tick time.Time
	err = a.Pool.QueryRow(ctx, `SELECT db_host, restore_id, tick FROM server_state`).Scan(&dbHost, &restoreID, &tick)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		// A new database.
		_, err = a.Pool.Exec(ctx, `INSERT INTO server_state (db_host, restore_id, tick) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, host, want, now)
		return "", err
	case err != nil:
		return codeRestoreFail, err
	case want != nil && (restoreID == nil || *restoreID != *want):
		// The restore step, whatever the host.
		return a.restore(ctx, *want, host, tick)
	case dbHost == host:
		return "", nil
	case a.cfg.DBMoved == host:
		// The same data under a new name.
		_, err = a.Pool.Exec(ctx, `UPDATE server_state SET db_host = $1`, host)
		return "", err
	}
	// Another database without the runbook's id: never served as if
	// nothing happened.
	return codeDBChanged, nil
}

// restore is the restore step: one transaction, run before the API
// listener, the stream registry and the push workers start. If any part
// fails it rolls back and the code names it.
func (a *App) restore(ctx context.Context, id ids.ID, host string, tick time.Time) (string, error) {
	now := a.deps.Clock.Now()
	// 1. Age: the tick is the restored database's own last minute of life.
	if now.Sub(tick) > restoreMaxAge {
		return codeRestoreOld, nil
	}
	// The deletion list, read before the transaction.
	list, err := a.Auth.ReadDeletionList(ctx)
	if err != nil {
		return codeRestoreFail, err
	}
	// 7 (the object): restores/<id>.json, idempotent; k is the number of
	// objects under restores/, this one included. It lives outside the
	// database.
	body, _ := json.Marshal(map[string]any{"v": 1, "restore_id": id, "at": now.UnixMilli()})
	if err := a.deps.Bucket.Put(ctx, "restores/"+id.String()+".json", body); err != nil {
		return codeRestoreFail, err
	}
	restores, err := a.deps.Bucket.List(ctx, "restores/")
	if err != nil {
		return codeRestoreFail, err
	}
	k := len(restores)
	if k > devices.MaxRestores {
		return codeRestoreFail, errors.New("app: too many restores")
	}
	err = db.Tx(ctx, a.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// 2 to 5: bans, deletions, removed methods, everyone signed out.
		if err := a.Auth.RestoreIdentities(ctx, tx, list, now); err != nil {
			return err
		}
		// 6: stop every delivery.
		if err := a.Devs.RestoreStopDelivery(ctx, tx, now); err != nil {
			return err
		}
		// 7: raise seq.
		if err := a.Devs.RestoreRaiseSeq(ctx, tx, k); err != nil {
			return err
		}
		// 8: record.
		if _, err := tx.Exec(ctx, `INSERT INTO restores (restore_id, at, tick_before, k) VALUES ($1, $2, $3, $4)`, id, now, tick, k); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE server_state SET restore_id = $1, db_host = $2, tick = $3`, id, host, now)
		return err
	})
	if err != nil {
		return codeRestoreFail, err
	}
	a.deps.Log.Warn("restore", slog.String("kind", "restore_step_done"), slog.Int("k", k))
	return "", nil
}

// tick records the database's last minute of life (the tick job).
func (a *App) tick(ctx context.Context) error {
	_, err := a.Pool.Exec(ctx, `UPDATE server_state SET tick = $1`, a.deps.Clock.Now())
	return err
}
