package devices

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// The account's history log and settings record (wire §4B, §4C; protocol §9B, §9C; not the expire_history job, history.go;
// docs/messages-account-data.md). Both are sealed on the phone; the server checks sizes and the
// version byte, numbers the log, keeps one copy of each record id, and orders the settings by
// revision.
const (
	historyBlobMin     = 1 + 16 + 12 + 16 // version, key_id, nonce, tag
	historyBlobMax     = 32829            // the largest bucket (32,768) + 45
	historyIDLen       = 16
	historyUploadBatch = 100
	historyForgetBatch = 200
	historyBodyLimit   = 4 << 20
	historyPageMax     = 500
	historyPageDefault = 200
	historyAccountCap  = 64 << 20
	historyTotalCap    = 8 << 30
	historyForgetCap   = 200_000
	// historyForgetKeep is how long a forgotten id is surely remembered: past the queue's 30-day
	// row life and the app's 35-day snapshot re-upload window, with margin. Older ones go first
	// when an account reaches historyForgetCap (migration 0027).
	historyForgetKeep = 90 * 24 * time.Hour
	// historyRowOverhead is what a record costs on disk beside its blob: the heap tuple and its
	// header, the account id, pos and record id, and its entries in the two indexes. The caps
	// count it, so they hold real space (migration 0020 charges stored rows the same).
	historyRowOverhead = 256
	// The daily read budgets' defaults (N17); config.Load sets the real ones, with reasons.
	historyReadAccount = 256 << 20
	historyReadTotal   = 4 << 30
	// historyReadKind counts history bytes read in a UTC day, in KiB (rate_counters.n is 32-bit),
	// per account and, under the nil account id, for the whole service.
	historyReadKind     = "history_read_kib"
	settingsBlobMin     = historyBlobMin
	settingsBlobMax     = 65536
	settingsBodyLimit   = 128 << 10
	settingsBlobVersion = 1
	historyBlobVersion  = 1

	// historySettleTimeout bounds giving back what a read did not use: the answer waits for it.
	historySettleTimeout = 5 * time.Second
)

var (
	limHistoryWrite = ratelimit.Rule{Bucket: "history_write", Limit: 1200, Window: time.Hour}
	limHistoryRead  = ratelimit.Rule{Bucket: "history_read", Limit: 600, Window: time.Hour}
	limSettingsGet  = ratelimit.Rule{Bucket: "settings_get", Limit: 240, Window: time.Hour}
	limSettingsPut  = ratelimit.Rule{Bucket: "settings_put", Limit: 120, Window: time.Hour}

	errHistoryFull = httpx.E(http.StatusInsufficientStorage, "history_full", "the server's history space is full")
)

// HistoryCaps are the size caps of the log and the daily read budgets; zero values take the
// defaults (tests lower them).
type HistoryCaps struct {
	Account int64
	Total   int64
	// ReadAccount and ReadTotal are the history bytes one account, and the whole service, may
	// download in a UTC day (N17): config's PLAIN_HISTORY_READ_ACCOUNT_BYTES and
	// PLAIN_HISTORY_READ_TOTAL_BYTES.
	ReadAccount int64
	ReadTotal   int64
}

func (s *Service) historyReadBudgets() (account, total int64) {
	account, total = s.History.ReadAccount, s.History.ReadTotal
	if account <= 0 {
		account = historyReadAccount
	}
	if total <= 0 {
		total = historyReadTotal
	}
	return account, total
}

// historyDay is the UTC day holding now, the read budgets' window.
func historyDay(now time.Time) time.Time { return now.UTC().Truncate(24 * time.Hour) }

// historyReadUsed returns the KiB of history the account, and the whole service, read today.
func (s *Service) historyReadUsed(ctx context.Context, q db.Querier, account ids.ID, now time.Time) (mine, all int64, err error) {
	err = q.QueryRow(ctx, `SELECT
			coalesce((SELECT n FROM rate_counters WHERE account_id = $1 AND kind = $3 AND scope = '' AND window_start = $4), 0),
			coalesce((SELECT n FROM rate_counters WHERE account_id = $2 AND kind = $3 AND scope = '' AND window_start = $4), 0)`,
		account, ids.ID{}, historyReadKind, historyDay(now)).Scan(&mine, &all)
	return mine, all, err
}

// chargeHistoryRead takes kib from the account's and the service's day, in that order, in one
// transaction. Each upsert passes only while its counter is under its budget, and the row lock
// orders concurrent readers; a refusal rolls both back and answers 429 quota.
func (s *Service) chargeHistoryRead(ctx context.Context, account ids.ID, now time.Time, kib int) error {
	mine, all := s.historyReadBudgets()
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		for _, c := range []struct {
			id     ids.ID
			budget int64
			msg    string
		}{
			{account, mine, "this account's history downloads for today are used up"},
			{ids.ID{}, all, "the service's history downloads for today are used up"},
		} {
			tag, err := tx.Exec(ctx, `INSERT INTO rate_counters AS c (account_id, kind, scope, window_start, n)
				VALUES ($1, $2, '', $3, $4)
				ON CONFLICT (account_id, kind, scope, window_start) DO UPDATE SET n = c.n + $4 WHERE c.n < $5`,
				c.id, historyReadKind, historyDay(now), kib, c.budget/1024)
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				return historyQuota(now, c.msg)
			}
		}
		return nil
	})
}

// refundHistoryRead gives back kib a charged read did not use. The count follows the page, not
// the client: it is settled also when the request has ended.
func (s *Service) refundHistoryRead(ctx context.Context, account ids.ID, now time.Time, kib int) error {
	if kib <= 0 {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), historySettleTimeout)
	defer cancel()
	_, err := s.Pool.Exec(ctx, `UPDATE rate_counters SET n = greatest(n - $4, 0)
		WHERE account_id IN ($1, $5) AND kind = $2 AND scope = '' AND window_start = $3`,
		account, historyReadKind, historyDay(now), kib, ids.ID{})
	return err
}

// historyQuota is 429 quota until the UTC day ends. The app keeps its history cursor and reads
// on at a later catch-up (api §4C).
func historyQuota(now time.Time, message string) *httpx.Error {
	end := historyDay(now).Add(24 * time.Hour)
	wait := int(end.Sub(now)/time.Second) + 1
	return &httpx.Error{Status: http.StatusTooManyRequests, Code: "quota", Message: message, RetryAfter: wait}
}

// historyWireBytes is about what a page costs on the wire: each blob and id in base64, with
// the JSON around them.
func historyWireBytes(blobs int64, records int) int64 {
	return 64 + (blobs+2)/3*4 + int64(records)*80
}

// HistoryCheck reports "history_reads" once the service's history downloads today reach 80 %
// of their daily budget, and "history_space" once the stored history reaches 90 % of the
// server-wide cap, so the owner hears before either stops working for everyone.
func (s *Service) HistoryCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var codes []string
		_, total := s.historyReadBudgets()
		if _, all, err := s.historyReadUsed(ctx, s.Pool, ids.ID{}, s.now()); err == nil && all*1024*5 >= total*4 {
			codes = append(codes, "history_reads")
		}
		_, space := s.historyCaps()
		var stored int64
		if err := s.Pool.QueryRow(ctx, `SELECT coalesce(sum(bytes), 0)::bigint FROM history_space`).Scan(&stored); err == nil && stored*10 >= space*9 {
			codes = append(codes, "history_space")
		}
		return codes
	}
}

func (s *Service) historyCaps() (account, total int64) {
	account, total = s.History.Account, s.History.Total
	if account <= 0 {
		account = historyAccountCap
	}
	if total <= 0 {
		total = historyTotalCap
	}
	return account, total
}

// leafLock is an advisory lock taken last in its transaction, for state no other lock covers (an
// account's settings row before it exists, its history head).
func leafLock(ctx context.Context, tx pgx.Tx, prefix string, account ids.ID) error {
	return db.XactLockKey(ctx, tx, db.AdvisoryKey(prefix, account[:]))
}

// accountTx runs fn for a bound session's account under its lock 3 (shared) and a live session
// check, so nothing is written for a session or an account that has ended (wire §3).
func (s *Service) accountTx(ctx context.Context, sess *auth.Session, fn func(tx pgx.Tx, now time.Time) error) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		if err := lockIdentities(ctx, tx, []ids.ID{sess.Account}); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		return fn(tx, now)
	})
}

type historyRecord struct {
	ID   B64 `json:"id"`
	Blob B64 `json:"blob"`
}

// HandleHistoryPost is POST /v1/history/records: up to 100 sealed records. A record id already
// stored or forgotten is skipped; new ones take the next positions. The account's other streams
// get a history event when anything was stored.
func (s *Service) HandleHistoryPost(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Records []historyRecord `json:"records"`
	}
	if err := httpx.Body(w, r, historyBodyLimit, &req); err != nil {
		return err
	}
	if len(req.Records) == 0 || len(req.Records) > historyUploadBatch {
		return httpx.ErrMalformed
	}
	for _, rec := range req.Records {
		if len(rec.ID) != historyIDLen || len(rec.Blob) < historyBlobMin || len(rec.Blob) > historyBlobMax || rec.Blob[0] != historyBlobVersion {
			return httpx.ErrMalformed
		}
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limHistoryWrite); err != nil {
		return err
	}
	accountCap, totalCap := s.historyCaps()
	var head, floor int64
	var stored int
	err = s.accountTx(ctx, sess, func(tx pgx.Tx, now time.Time) error {
		head, floor, stored = 0, 0, 0
		if err := leafLock(ctx, tx, db.AdvisoryPrefixHistory, sess.Account); err != nil {
			return err
		}
		var bytes int64
		err := tx.QueryRow(ctx, `INSERT INTO history_logs (account_id) VALUES ($1)
			ON CONFLICT (account_id) DO UPDATE SET account_id = excluded.account_id
			RETURNING head, floor, bytes`, sess.Account).Scan(&head, &floor, &bytes)
		if err != nil {
			return err
		}
		before := bytes
		// Deduplicate within the batch keeping the first occurrence in request
		// order, matching sequential INSERT ... ON CONFLICT DO NOTHING.
		seen := make(map[string]struct{}, len(req.Records))
		recIDs := make([][]byte, 0, len(req.Records))
		blobs := make([][]byte, 0, len(req.Records))
		for _, rec := range req.Records {
			k := string(rec.ID)
			if _, dup := seen[k]; dup {
				continue
			}
			seen[k] = struct{}{}
			recIDs = append(recIDs, []byte(rec.ID))
			blobs = append(blobs, []byte(rec.Blob))
		}
		var addedCount, addedBytes int64
		if err := tx.QueryRow(ctx, `WITH input AS (
				SELECT record_id, blob, ord
				FROM unnest($2::bytea[], $3::bytea[]) WITH ORDINALITY AS t(record_id, blob, ord)),
			fresh AS (
				SELECT record_id, blob, row_number() OVER (ORDER BY ord) AS rn
				FROM input i
				WHERE NOT EXISTS (SELECT 1 FROM history_forgotten f WHERE f.account_id = $1 AND f.record_id = i.record_id)
				  AND NOT EXISTS (SELECT 1 FROM history_records r WHERE r.account_id = $1 AND r.record_id = i.record_id)),
			ins AS (
				INSERT INTO history_records (account_id, pos, record_id, blob)
				SELECT $1, $4 + rn, record_id, blob FROM fresh
				ON CONFLICT (account_id, record_id) DO NOTHING
				RETURNING octet_length(blob) + $5 AS n)
			SELECT count(*), coalesce(sum(n), 0)::bigint FROM ins`,
			sess.Account, recIDs, blobs, head, historyRowOverhead).Scan(&addedCount, &addedBytes); err != nil {
			return err
		}
		head += addedCount
		bytes += addedBytes
		stored = int(addedCount)
		// Over the account's cap: the oldest records go first, just enough of them; floor says
		// where the log now starts.
		if bytes > accountCap {
			var cut, freed int64
			err := tx.QueryRow(ctx, `WITH run AS (
					SELECT pos, sum(octet_length(blob) + $3) OVER (ORDER BY pos) AS total FROM history_records WHERE account_id = $1),
				edge AS (SELECT min(pos) AS pos FROM run WHERE total >= $2),
				gone AS (DELETE FROM history_records WHERE account_id = $1 AND pos <= (SELECT pos FROM edge)
					RETURNING pos, octet_length(blob) + $3 AS n)
				SELECT coalesce(max(pos), 0), coalesce(sum(n), 0) FROM gone`, sess.Account, bytes-accountCap, historyRowOverhead).Scan(&cut, &freed)
			if err != nil {
				return err
			}
			bytes -= freed
			floor = max(floor, cut)
		}
		// The whole server's cap counts what this write adds after duplicates and trimming, so a
		// retry of records already stored costs nothing and never meets it. The total is the
		// running sum the history_logs trigger keeps (migration 0020), read without a lock:
		// uploads of other accounts committing at the same moment can pass it together, by at
		// most their own batches, which an 8 GiB cap absorbs.
		if grow := bytes - before; grow > 0 {
			var total int64
			if err := tx.QueryRow(ctx, `SELECT coalesce(sum(bytes), 0) FROM history_space`).Scan(&total); err != nil {
				return err
			}
			if total+grow > totalCap {
				s.Log.Error("history space full", "total", total)
				return errHistoryFull
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE history_logs SET head = $2, floor = $3, bytes = $4 WHERE account_id = $1`,
			sess.Account, head, floor, bytes); err != nil {
			return err
		}
		if stored == 0 {
			return nil
		}
		return s.tellOthers(ctx, tx, sess, "history", map[string]any{"head": head})
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"head": head, "floor": floor, "stored": stored})
	return nil
}

// tellOthers sends an ephemeral event to the account's other devices' open streams.
// ProfileChanged is auth's ProfileStep: the account's other devices hear
// of a profile write with a `profile` event (wire §4A), so a rename on one
// phone reaches the others at once (review round 2, N9). A write from an
// unbound session (the handle step) tells every device.
func (s *Service) ProfileChanged(ctx context.Context, tx pgx.Tx, sess *auth.Session, revision int64) error {
	return s.tellOthers(ctx, tx, sess, "profile", map[string]any{"revision": revision})
}

func (s *Service) tellOthers(ctx context.Context, tx pgx.Tx, sess *auth.Session, name string, data map[string]any) error {
	others, err := devicesOf(ctx, tx, sess.Account, sess.Device)
	if err != nil {
		return err
	}
	events := make([]ephemeral, 0, len(others))
	for _, d := range others {
		events = append(events, ephemeral{device: d, name: name, data: data})
	}
	return publish(ctx, tx, events)
}

// historyRecordsWithin leaves out records no page of $4 bytes can hold: a blob is larger in the page.
const historyRecordsWithin = `SELECT pos, record_id, blob FROM (
		SELECT *, coalesce(sum(octet_length(blob)) OVER (ORDER BY pos ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS before
		FROM history_records WHERE account_id = $1 AND pos > $2 ORDER BY pos LIMIT $3) r
	WHERE before < $4 ORDER BY pos`

// HandleHistoryGet is GET /v1/history/records?after=pos&limit=n&bytes=b: the account's records
// above pos, ascending, with head and floor from the same snapshot.
func (s *Service) HandleHistoryGet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	after, ok := queryInt(r, "after", 0, 0, httpx.MaxSafeInt)
	limit, ok2 := queryInt(r, "limit", historyPageDefault, 1, historyPageMax)
	maxBytes, ok3 := pageBytes(r)
	if !ok || !ok2 || !ok3 {
		return httpx.ErrMalformed
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limHistoryRead); err != nil {
		return err
	}
	// The daily byte budgets (N17): the page's largest possible size is charged to both, atomically,
	// before the read, and what it did not use is given back after. Concurrent reads cannot pass a
	// budget by more than one page, and a read the count cannot record is never sent.
	now := s.now()
	reserved := int((historyWireBytes(int64(limit)*historyBlobMax, int(limit)) + 1023) / 1024)
	if maxBytes > 0 {
		// One large record may pass maxBytes. Its room also covers what historyWireBytes counts
		// over the real size, about 30 bytes a record.
		reserved = min(reserved, int((maxBytes+historyWireBytes(historyBlobMax, 1)+1023)/1024))
	}
	if err := s.chargeHistoryRead(ctx, sess.Account, now, reserved); err != nil {
		return err
	}
	type out struct {
		Pos  int64 `json:"pos"`
		ID   B64   `json:"id"`
		Blob B64   `json:"blob"`
	}
	records := []out{}
	var head, floor int64
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		records = records[:0]
		err := tx.QueryRow(ctx, `SELECT head, floor FROM history_logs WHERE account_id = $1`, sess.Account).Scan(&head, &floor)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		query, args := `SELECT pos, record_id, blob FROM history_records WHERE account_id = $1 AND pos > $2
			ORDER BY pos LIMIT $3`, []any{sess.Account, after, limit}
		if maxBytes > 0 {
			query, args = historyRecordsWithin, append(args, maxBytes)
		}
		rows, err := tx.Query(ctx, query, args...)
		if err != nil {
			return err
		}
		var o out
		_, err = pgx.ForEachRow(rows, []any{&o.Pos, &o.ID, &o.Blob}, func() error {
			records = append(records, o)
			return nil
		})
		if err != nil || maxBytes == 0 {
			return err
		}
		empty, err := jsonSize(map[string]any{"records": []out{}, "head": head, "floor": floor})
		records = fit(records, empty, maxBytes, func(o out) int64 {
			n, _ := jsonSize(o)
			return n
		})
		return err
	})
	if err != nil {
		if rerr := s.refundHistoryRead(ctx, sess.Account, now, reserved); rerr != nil {
			s.Log.Error("history read refund failed", "error", rerr.Error())
		}
		return err
	}
	var blobs int64
	for _, o := range records {
		blobs += int64(len(o.Blob))
	}
	used := int((historyWireBytes(blobs, len(records)) + 1023) / 1024)
	if err := s.refundHistoryRead(ctx, sess.Account, now, reserved-used); err != nil {
		// Charged in full: the reader loses a little budget, never gains any.
		s.Log.Error("history read refund failed", "error", err.Error())
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"records": records, "head": head, "floor": floor})
	return nil
}

// HandleHistoryForget is POST /v1/history/forget {"ids": [...]}: the records go and their ids are
// not stored again (an unsend, a deleted conversation, a message deleted for me). It always
// deletes: forgotten ids are bounded per account, and at the bound the ones forgotten more than
// historyForgetKeep ago make room; if none are that old, the records still go and only the
// refusal of a late re-upload is lost for the new ids (the app forgets such a copy again when it
// sees it). It never answers 507 (migration 0027).
func (s *Service) HandleHistoryForget(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		IDs []B64 `json:"ids"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	if len(req.IDs) == 0 || len(req.IDs) > historyForgetBatch {
		return httpx.ErrMalformed
	}
	list := make([][]byte, 0, len(req.IDs))
	for _, id := range req.IDs {
		if len(id) != historyIDLen {
			return httpx.ErrMalformed
		}
		list = append(list, id)
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limHistoryWrite); err != nil {
		return err
	}
	err = s.accountTx(ctx, sess, func(tx pgx.Tx, now time.Time) error {
		if err := leafLock(ctx, tx, db.AdvisoryPrefixHistory, sess.Account); err != nil {
			return err
		}
		// Forgotten ids are bounded per account: they cost rows without storing history.
		var forgotten int64
		if err := tx.QueryRow(ctx, `INSERT INTO history_logs (account_id) VALUES ($1)
			ON CONFLICT (account_id) DO UPDATE SET account_id = excluded.account_id RETURNING forgotten`, sess.Account).Scan(&forgotten); err != nil {
			return err
		}
		if forgotten+int64(len(list)) > historyForgetCap {
			// At the bound: the oldest ids, past every re-upload window, make room.
			tag, err := tx.Exec(ctx, `DELETE FROM history_forgotten WHERE account_id = $1 AND forgotten_at < $2`,
				sess.Account, now.Add(-historyForgetKeep))
			if err != nil {
				return err
			}
			forgotten = max(forgotten-tag.RowsAffected(), 0)
		}
		// Only ids not forgotten before count, and only as many as there is room for: the room
		// goes to new ids, never to repeats or ids already remembered.
		known := map[string]bool{}
		rows, err := tx.Query(ctx, `SELECT record_id FROM history_forgotten WHERE account_id = $1 AND record_id = ANY($2)`, sess.Account, list)
		if err != nil {
			return err
		}
		for rows.Next() {
			var id []byte
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			known[string(id)] = true
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		fresh := make([][]byte, 0, len(list))
		for _, id := range list {
			if !known[string(id)] {
				known[string(id)] = true
				fresh = append(fresh, id)
			}
		}
		room := min(max(historyForgetCap-forgotten, 0), int64(len(fresh)))
		tag, err := tx.Exec(ctx, `INSERT INTO history_forgotten (account_id, record_id, forgotten_at) SELECT $1, unnest($2::bytea[]), $3
			ON CONFLICT DO NOTHING`, sess.Account, fresh[:room], now)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE history_logs SET forgotten = $2 WHERE account_id = $1`, sess.Account, forgotten+tag.RowsAffected()); err != nil {
			return err
		}
		var freed int64
		if err := tx.QueryRow(ctx, `WITH gone AS (DELETE FROM history_records WHERE account_id = $1 AND record_id = ANY($2)
			RETURNING octet_length(blob) + $3 AS n) SELECT coalesce(sum(n), 0) FROM gone`, sess.Account, list, historyRowOverhead).Scan(&freed); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE history_logs SET bytes = bytes - $2 WHERE account_id = $1`, sess.Account, freed)
		return err
	})
	if err != nil {
		return err
	}
	noContent(w)
	return nil
}

// HandleSettingsGet is GET /v1/account/settings. None stored answers revision 0 and null.
func (s *Service) HandleSettingsGet(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limSettingsGet); err != nil {
		return err
	}
	var revision int64
	var blob []byte
	err = s.Pool.QueryRow(ctx, `SELECT revision, blob FROM account_settings WHERE account_id = $1`, sess.Account).Scan(&revision, &blob)
	if errors.Is(err, pgx.ErrNoRows) {
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": 0, "blob": nil})
		return nil
	}
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": revision, "blob": B64(blob)})
	return nil
}

// HandleSettingsPut is PUT /v1/account/settings {"base", "blob"}: stored only when base is the
// current revision (a repeat of the write that made it answers it again). The account's other
// streams get a settings event.
func (s *Service) HandleSettingsPut(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Base *int64 `json:"base"`
		Blob *B64   `json:"blob"`
	}
	if err := httpx.Body(w, r, settingsBodyLimit, &req); err != nil {
		return err
	}
	if req.Base == nil || req.Blob == nil {
		return httpx.ErrMalformed
	}
	base, blob := *req.Base, []byte(*req.Blob)
	if base < 0 || base > httpx.MaxSafeInt-1 || len(blob) < settingsBlobMin || len(blob) > settingsBlobMax || blob[0] != settingsBlobVersion {
		return httpx.ErrMalformed
	}
	if err := ratelimit.HitAll(ctx, s.Pool, s.now(), sess.Account[:], limSettingsPut); err != nil {
		return err
	}
	var revision int64
	err = s.accountTx(ctx, sess, func(tx pgx.Tx, now time.Time) error {
		if err := leafLock(ctx, tx, db.AdvisoryPrefixSettings, sess.Account); err != nil {
			return err
		}
		var current int64
		var stored []byte
		err := tx.QueryRow(ctx, `SELECT revision, blob FROM account_settings WHERE account_id = $1`, sess.Account).Scan(&current, &stored)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if base != current {
			if base+1 == current && string(blob) == string(stored) {
				revision = current
				return nil
			}
			return httpx.E(http.StatusConflict, "revision_conflict", "the settings changed").With("revision", current)
		}
		revision = current + 1
		if _, err := tx.Exec(ctx, `INSERT INTO account_settings (account_id, revision, blob, updated_at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (account_id) DO UPDATE SET revision = excluded.revision, blob = excluded.blob, updated_at = excluded.updated_at`,
			sess.Account, revision, blob, now); err != nil {
			return err
		}
		return s.tellOthers(ctx, tx, sess, "settings", map[string]any{"revision": revision})
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"revision": revision})
	return nil
}
