package devices

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/handles"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/protocol"
	"plainbrowser.com/server/internal/ratelimit"
)

const (
	idemLife          = 24 * time.Hour
	handleLookupLimit = 60
	// activityTagMinLen and activityTagMaxLen bound PUT /v1/devices/me/push's
	// opaque activity_tag (docs/research/chat-timer-plan.md §5.3, §13.3).
	activityTagMinLen = 1
	activityTagMaxLen = 64
)

// validActivityTag reports whether s is 1..64 bytes of base64url or hex
// ([A-Za-z0-9_-]), the opaque accountTag shape sent with PUT /v1/devices/me/push.
func validActivityTag(s string) bool {
	if len(s) < activityTagMinLen || len(s) > activityTagMaxLen {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

// idempotent runs op under an Idempotency-Key (wire §3). The key's row is
// written in the same transaction as the effect, with the answer, so a
// key's effect and its answer commit together. A repeat with the same key
// and request hash returns the stored answer; another hash is 409
// idempotency_conflict; a request that finds the key running is 409
// idempotency_in_progress. Only 2xx answers and final refusals (400, 404,
// 410, 422) are stored.
func (s *Service) idempotent(w http.ResponseWriter, r *http.Request, account ids.ID, body []byte,
	op func(ctx context.Context, tx pgx.Tx) (any, error)) error {
	ctx := r.Context()
	key, err := ids.Parse(r.Header.Get("Idempotency-Key"))
	if err != nil {
		return httpx.ErrMalformed
	}
	if _, ok := key.V7Time(); !ok {
		return httpx.ErrMalformed
	}
	h := sha256.New()
	h.Write([]byte(r.Method + "\x00" + r.URL.Path + "\x00"))
	h.Write(body)
	hash := h.Sum(nil)
	lock := db.AdvisoryKey(db.AdvisoryPrefixIdempotency, account[:], key[:])

	var status int
	var stored []byte
	var refusal *httpx.Error
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		status, stored, refusal = 0, nil, nil
		got, err := db.TryXactLockKey(ctx, tx, lock)
		if err != nil {
			return err
		}
		if !got {
			return &httpx.Error{Status: http.StatusConflict, Code: "idempotency_in_progress",
				Message: "a request with this key is running", RetryAfter: 1}
		}
		var prevHash []byte
		err = tx.QueryRow(ctx, `SELECT request_hash, status, response FROM idempotency_keys
			WHERE account_id = $1 AND key = $2 AND created_at > $3`, account, key, s.now().Add(-idemLife)).Scan(&prevHash, &status, &stored)
		if err == nil {
			if string(prevHash) != string(hash) {
				return httpx.E(http.StatusConflict, "idempotency_conflict", "this key was used for another request")
			}
			return nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		// The effect runs under a savepoint: a final refusal rolls the
		// effect back and is stored in this same transaction, still under
		// the key's lock, so no other request with the key can slip between.
		sp, err := tx.Begin(ctx)
		if err != nil {
			return err
		}
		out, err := op(ctx, sp)
		if err != nil {
			var he *httpx.Error
			if !errors.As(err, &he) || !(he.Status == 400 || he.Status == 404 || he.Status == 410 || he.Status == 422) {
				return err
			}
			if rbErr := sp.Rollback(ctx); rbErr != nil {
				return rbErr
			}
			refusal = he
			status = he.Status
			if stored, err = json.Marshal(errorBody(he)); err != nil {
				return err
			}
		} else {
			if err := sp.Commit(ctx); err != nil {
				return err
			}
			status = http.StatusOK
			if stored, err = json.Marshal(out); err != nil {
				return err
			}
		}
		_, err = tx.Exec(ctx, `INSERT INTO idempotency_keys (account_id, key, request_hash, status, response, created_at)
			VALUES ($1, $2, $3, $4, $5, $6)
			ON CONFLICT (account_id, key) DO UPDATE SET request_hash = $3, status = $4, response = $5, created_at = $6`,
			account, key, hash, status, stored, s.now())
		return err
	})
	if err != nil {
		return err
	}
	if refusal != nil {
		return refusal
	}
	if status >= 400 {
		// A stored refusal: the log's error code comes from the body.
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(stored, &e)
		httpx.SetErrorCode(r, e.Error)
	}
	h2 := w.Header()
	h2.Set("Content-Type", "application/json")
	h2.Set("Cache-Control", "no-store")
	h2.Set("Content-Length", strconv.Itoa(len(stored)))
	w.WriteHeader(status)
	_, _ = w.Write(stored)
	return nil
}

func errorBody(e *httpx.Error) map[string]any {
	out := map[string]any{}
	for k, v := range e.Details {
		out[k] = v
	}
	out["error"], out["message"] = e.Code, e.Message
	return out
}

type enrollRequest struct {
	DeviceID   ids.ID         `json:"device_id"`
	AccountKey B64            `json:"account_key"`
	List       SignedList     `json:"list"`
	Prekeys    []SignedPrekey `json:"prekeys"`
	// Joins: this build can scan a join code (key-recovery-design §4.5).
	Joins bool `json:"joins"`
	// Ended: Start Fresh only. Tokens of this phone's sessions that a Start
	// Fresh ended, kept as proof for one more (auth §7.8).
	// Read only when the daily limit is reached; an entry that is not a
	// token is ignored like one that proves nothing.
	Ended []string `json:"ended"`
}

// enroll serves the three enrollment endpoints.
func (s *Service) enroll(w http.ResponseWriter, r *http.Request, kind publishKind) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	raw, err := httpx.ReadBody(w, r, httpx.DefaultBodyLimit)
	if err != nil {
		return err
	}
	var req enrollRequest
	if err := httpx.DecodeJSON(raw, &req); err != nil {
		return err
	}
	if req.DeviceID == ids.Nil || (kind != publishEnroll && len(req.AccountKey) != 32) {
		return httpx.ErrMalformed
	}
	// A session already bound to the request's device id gets 200 with the
	// current version, however old the first answer is.
	if sess.Bound() && *sess.Device == req.DeviceID {
		var version int64
		if err := s.Pool.QueryRow(ctx, `SELECT list_version FROM account_identity WHERE account_id = $1`, sess.Account).Scan(&version); err != nil {
			return err
		}
		httpx.WriteJSON(w, http.StatusOK, map[string]any{"version": version})
		return nil
	}
	if sess.Bound() && kind == publishIdentity {
		return httpx.ErrForbidden
	}
	return s.idempotent(w, r, sess.Account, raw, func(ctx context.Context, tx pgx.Tx) (any, error) {
		now := s.now()
		// Account-level order first: replacement spends a grant under
		// auth's account lock.
		if kind == publishReplace {
			if ok, err := auth.LockAccount(ctx, tx, sess.Account); err != nil {
				return nil, err
			} else if !ok {
				return nil, httpx.ErrSessionInvalid
			}
		}
		// A first identity may make Plain Team's greeting (team.go): the
		// account row FOR SHARE and its guard (lock 1) first, the order a ban
		// takes them in, so a ban either commits before (no greeting) or
		// waits and then cancels the greeting this makes.
		if kind == publishIdentity && s.team() != ids.Nil {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR SHARE`, sess.Account); err != nil {
				return nil, err
			}
			if err := guard(ctx, tx, sess.Account); err != nil {
				return nil, err
			}
		}
		// Lock 2: the account's conversations, sorted; read again after
		// lock 3, and start over if the set changed (wire §4).
		before, err := lockConversationsOf(ctx, tx, sess.Account)
		if err != nil {
			return nil, err
		}
		version, err := s.publish(ctx, tx, publication{kind: kind, sess: sess, deviceID: req.DeviceID,
			accountKey: req.AccountKey, list: req.List, prekeys: req.Prekeys, ended: req.Ended}, now)
		if err != nil {
			return nil, err
		}
		after, err := conversationsOf(ctx, tx, sess.Account)
		if err != nil {
			return nil, err
		}
		if !sameIDs(before, after) {
			return nil, errRestart
		}
		if req.Joins {
			if _, err := tx.Exec(ctx, `UPDATE devices SET supports_joins = true WHERE device_id = $1`, req.DeviceID); err != nil {
				return nil, err
			}
		}
		return map[string]any{"version": version}, nil
	})
}

// errRestart makes db.Tx run the transaction again: it carries the
// serialization-failure class.
var errRestart error = restart{}

type restart struct{}

func (restart) Error() string    { return "devices: the account's conversations changed; start over" }
func (restart) SQLState() string { return "40001" }

func conversationsOf(ctx context.Context, tx pgx.Tx, account ids.ID) ([]ids.ID, error) {
	rows, err := tx.Query(ctx, `SELECT conversation_id FROM conversation_members WHERE account_id = $1 ORDER BY conversation_id`, account)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[ids.ID])
}

func lockConversationsOf(ctx context.Context, tx pgx.Tx, account ids.ID) ([]ids.ID, error) {
	list, err := conversationsOf(ctx, tx, account)
	if err != nil || len(list) == 0 {
		return list, err
	}
	_, err = tx.Exec(ctx, `SELECT 1 FROM conversations WHERE id = ANY($1) ORDER BY id FOR UPDATE`, list)
	return list, err
}

func sameIDs(a, b []ids.ID) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// HandleIdentity is POST /v1/account/identity.
func (s *Service) HandleIdentity(w http.ResponseWriter, r *http.Request) error {
	return s.enroll(w, r, publishIdentity)
}

// HandleEnroll is POST /v1/devices.
func (s *Service) HandleEnroll(w http.ResponseWriter, r *http.Request) error {
	return s.enroll(w, r, publishEnroll)
}

// HandleReplace is POST /v1/account/identity/replace.
func (s *Service) HandleReplace(w http.ResponseWriter, r *http.Request) error {
	if err := s.enroll(w, r, publishReplace); err != nil {
		return err
	}
	if s.OnReplaced != nil {
		s.OnReplaced()
	}
	return nil
}

// HandlePutDevices is PUT /v1/account/devices.
func (s *Service) HandlePutDevices(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		List SignedList `json:"list"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	var version uint64
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var err error
		version, err = s.publish(ctx, tx, publication{kind: publishUpdate, sess: sess, list: req.List}, s.now())
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"version": version})
	return nil
}

// DeviceEntry is one device of the §4 answer and of the devices_changed
// and prekey_stale bodies.
type DeviceEntry struct {
	DeviceID ids.ID `json:"device_id"`
	Dormant  bool   `json:"dormant"`
	// SignedOut: the device's session ended for good (Sign Out, a lost
	// session); the account's next enrollment removes it from the list
	// (protocol §5 "Dormant entries", review M12).
	SignedOut bool           `json:"signed_out"`
	Prekeys   []SignedPrekey `json:"prekeys"`
}

// DevicesOf returns the account's listed devices with dormancy and, for
// each, the active prekey whose window contains now and the next one
// (protocol §7 rule 2; windows are half-open: not_before ≤ t < not_after).
func DevicesOf(ctx context.Context, q db.Querier, account ids.ID, now time.Time) ([]DeviceEntry, error) {
	rows, err := q.Query(ctx, `SELECT device_id, signed_out_at IS NOT NULL FROM devices
		WHERE account_id = $1 AND in_list ORDER BY device_id`, account)
	if err != nil {
		return nil, err
	}
	type dev struct {
		id        ids.ID
		signedOut bool
	}
	devs, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (dev, error) {
		var d dev
		return d, r.Scan(&d.id, &d.signedOut)
	})
	if err != nil {
		return nil, err
	}
	out := make([]DeviceEntry, 0, len(devs))
	ms := now.UnixMilli()
	for _, d := range devs {
		e := DeviceEntry{DeviceID: d.id, Prekeys: []SignedPrekey{}}
		rows, err := q.Query(ctx, `SELECT pk, sig, not_before FROM prekeys
			WHERE device_id = $1 AND retired_at IS NULL AND not_after > $2 ORDER BY not_before LIMIT 2`, d.id, ms)
		if err != nil {
			return nil, err
		}
		current := false
		var pk, sig []byte
		var notBefore int64
		_, err = pgx.ForEachRow(rows, []any{&pk, &sig, &notBefore}, func() error {
			if len(e.Prekeys) == 0 {
				current = notBefore <= ms
			}
			e.Prekeys = append(e.Prekeys, SignedPrekey{PK: append([]byte(nil), pk...), Sig: append([]byte(nil), sig...)})
			return nil
		})
		if err != nil {
			return nil, err
		}
		// Dormant: signed out, or no active prekey whose window contains
		// server time.
		e.Dormant = d.signedOut || !current
		e.SignedOut = d.signedOut
		if e.Dormant && d.signedOut {
			e.Prekeys = []SignedPrekey{}
		}
		out = append(out, e)
	}
	return out, nil
}

// HandleGetDevices is GET /v1/accounts/{account_id}/devices.
func (s *Service) HandleGetDevices(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	account, err := ids.Parse(r.PathValue("account_id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	// An unbound session may read only its own account's list.
	if !sess.Bound() && account != sess.Account {
		return httpx.E(http.StatusForbidden, "device_required", "device_required")
	}
	now := s.now()
	out := map[string]any{"account_id": account}
	// One snapshot for the list and its devices.
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		var handle *string
		var exists bool
		err := tx.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, account).Scan(&handle)
		if err == nil {
			exists = true
		} else if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		var version *int64
		var deleted bool
		err = tx.QueryRow(ctx, `SELECT list_version, deleted_at IS NOT NULL FROM account_identity WHERE account_id = $1`, account).Scan(&version, &deleted)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if !exists && version == nil {
			return httpx.ErrNotFound
		}
		out["deleted"] = !exists
		if exists {
			out["handle"] = handle
		}
		if version == nil {
			// Sign-up finished, enrollment did not.
			out["list"] = nil
			return nil
		}
		dl, sig, err := currentList(ctx, tx, account, uint64(*version))
		if err != nil {
			return err
		}
		out["list"] = SignedList{DL: dl, Sig: sig}
		if exists {
			devs, err := DevicesOf(ctx, tx, account, now)
			if err != nil {
				return err
			}
			out["devices"] = devs
		}
		return nil
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, out)
	return nil
}

// HandleListHistory is GET /v1/accounts/{account_id}/devices/history.
func (s *Service) HandleListHistory(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedEnroll)
	if err != nil {
		return err
	}
	account, err := ids.Parse(r.PathValue("account_id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	if !sess.Bound() && account != sess.Account {
		return httpx.E(http.StatusForbidden, "device_required", "device_required")
	}
	after, ok1 := queryInt(r, "after", 0, 0, httpx.MaxSafeInt)
	limit, ok2 := queryInt(r, "limit", 100, 1, 100)
	if !ok1 || !ok2 {
		return httpx.ErrMalformed
	}
	rows, err := s.Pool.Query(ctx, `SELECT dl, sig FROM device_lists WHERE account_id = $1 AND version > $2 ORDER BY version LIMIT $3`, account, after, limit)
	if err != nil {
		return err
	}
	lists, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (SignedList, error) {
		var l SignedList
		var dl, sig []byte
		err := r.Scan(&dl, &sig)
		l.DL, l.Sig = dl, sig
		return l, err
	})
	if err != nil {
		return err
	}
	if len(lists) == 0 {
		var known bool
		if err := s.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM account_identity WHERE account_id = $1)
			OR EXISTS (SELECT 1 FROM accounts WHERE id = $1)`, account).Scan(&known); err != nil {
			return err
		}
		if !known {
			return httpx.ErrNotFound
		}
		lists = []SignedList{}
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"lists": lists})
	return nil
}

// queryInt reads an optional integer query parameter.
func queryInt(r *http.Request, name string, def, min, max int64) (int64, bool) {
	v := r.URL.Query().Get(name)
	if v == "" {
		return def, true
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil || n < min || n > max || strconv.FormatInt(n, 10) != v {
		return 0, false
	}
	return n, true
}

// HandlePrekeys is POST /v1/devices/me/prekeys.
func (s *Service) HandlePrekeys(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Prekeys []SignedPrekey `json:"prekeys"`
	}
	if err := httpx.Body(w, r, httpx.DefaultBodyLimit, &req); err != nil {
		return err
	}
	var ahead int
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		// Lock 3 FOR UPDATE, then the caller again under it.
		id, err := lockIdentity(ctx, tx, sess.Account, true)
		if err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		if id == nil || id.Deleted {
			return httpx.ErrSessionInvalid
		}
		var dev protocol.Device
		var key []byte
		var live bool
		err = tx.QueryRow(ctx, `SELECT device_key, in_list AND signed_out_at IS NULL FROM devices WHERE device_id = $1 AND account_id = $2`,
			*sess.Device, sess.Account).Scan(&key, &live)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && !live) {
			return httpx.ErrSessionInvalid // no prekey is accepted for a device that ended
		}
		if err != nil {
			return err
		}
		dev.ID = *sess.Device
		copy(dev.Key[:], key)
		ahead, err = s.storePrekeys(ctx, tx, sess.Account, dev, id.Version, req.Prekeys, now)
		return err
	})
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"windows_ahead": ahead})
	return nil
}

// HandlePutPush is PUT /v1/devices/me/push.
//
// activity_token (countdowns tier B, plan §5.3, S16, S17) is the Live
// Activities push-to-start token, hex: absent keeps the stored one, JSON
// null clears it, a string sets it. It follows the device's environment.
// activity_tag (plan §5.3, §13.3; lead ruling 2026-12-13) is the install's
// opaque per-device tag (1..64 bytes of [A-Za-z0-9_-]) with the same three
// states; clearing activity_token (explicitly or via an environment change)
// clears it too.
// activity_in_place (owner, 2026-12-15) says this install's Live Activity
// reads the content state's "k", so a sender's replace may move its card in
// place; absent (every build before b77) is false.
func (s *Service) HandlePutPush(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	var req struct {
		Token       string `json:"token"`
		Environment string `json:"environment"`
		PushSecret  B64    `json:"push_secret"`
		Filtering   bool   `json:"filtering"`
		InPlace     bool   `json:"activity_in_place"`
	}
	body, err := httpx.ReadBody(w, r, httpx.DefaultBodyLimit)
	if err != nil {
		return err
	}
	if err := httpx.DecodeJSON(body, &req); err != nil {
		return err
	}
	raw, err := hex.DecodeString(req.Token)
	if err != nil || len(raw) < 16 || len(raw) > 128 || (req.Environment != "sandbox" && req.Environment != "production") || len(req.PushSecret) != 32 {
		return httpx.ErrMalformed
	}
	token := hex.EncodeToString(raw)
	// The activity token and tag: three states each. A value of the wrong
	// shape is malformed, as the push token's is.
	activity, setActivity, clearActivity := "", false, false
	activityTag, setTag, clearTag := "", false, false
	var top map[string]json.RawMessage
	if err := json.Unmarshal(body, &top); err != nil {
		return httpx.ErrMalformed
	}
	if v, ok := top["activity_token"]; ok {
		if string(bytes.TrimSpace(v)) == "null" {
			clearActivity = true
		} else {
			var h string
			if json.Unmarshal(v, &h) != nil {
				return httpx.ErrMalformed
			}
			a, err := hex.DecodeString(h)
			if err != nil || len(a) < 16 || len(a) > 100 { // 200 hex: what apns.Validate sends
				return httpx.ErrMalformed
			}
			activity, setActivity = hex.EncodeToString(a), true
		}
	}
	if v, ok := top["activity_tag"]; ok {
		if string(bytes.TrimSpace(v)) == "null" {
			clearTag = true
		} else {
			var t string
			if json.Unmarshal(v, &t) != nil || !validActivityTag(t) {
				return httpx.ErrMalformed
			}
			activityTag, setTag = t, true
		}
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// Two devices registering one token at once take turns, so the
		// second one's cleanup sees the first one's row.
		if err := db.XactLockText(ctx, tx, db.AdvisoryPrefixPushToken+token); err != nil {
			return err
		}
		// The same for an activity token, after the push token's lock (one
		// order, so two registrations never wait on each other).
		if setActivity {
			if err := db.XactLockText(ctx, tx, db.AdvisoryPrefixActivityToken+activity); err != nil {
				return err
			}
		}
		// Plan §13.5 "The start's fence": lock affected countdowns rows in
		// ascending key order before modifying any device row, so token
		// registration and takeover serialize with the start fence.
		rows, err := tx.Query(ctx, `SELECT device_id FROM devices
			WHERE device_id = $1
			   OR (push_token = $2 AND device_id <> $1)
			   OR ($3 AND activity_token = $4 AND device_id <> $1)
			ORDER BY device_id`, *sess.Device, token, setActivity, activity)
		if err != nil {
			return fmt.Errorf("put push affected devices: %w", err)
		}
		affected, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
		if err != nil {
			return fmt.Errorf("put push collect affected devices: %w", err)
		}
		lockedKeys, err := lockTargetCountdownsForDevices(ctx, tx, affected)
		if err != nil {
			return err
		}
		if s.countdownPutPushAfterRowLock != nil {
			s.countdownPutPushAfterRowLock(ctx, lockedKeys)
		}
		if len(affected) > 0 {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM devices WHERE device_id = ANY($1) ORDER BY device_id FOR UPDATE`, affected); err != nil {
				return fmt.Errorf("put push lock devices: %w", err)
			}
		}
		now := s.now()
		tag, err := tx.Exec(ctx, `UPDATE devices SET push_token = $2, push_environment = $3, push_secret = $4, push_filtering = $5,
				activity_token = CASE WHEN $8 THEN $9 WHEN $10 OR push_environment IS DISTINCT FROM $3 THEN NULL ELSE activity_token END,
				activity_token_at = CASE WHEN $8 THEN $7 WHEN $10 OR push_environment IS DISTINCT FROM $3 THEN NULL ELSE activity_token_at END,
				activity_tag = CASE WHEN $10 OR (NOT $8 AND push_environment IS DISTINCT FROM $3) THEN NULL WHEN $11 THEN $12 WHEN $13 THEN NULL ELSE activity_tag END,
				activity_in_place = $14
			WHERE device_id = $1 AND in_list AND signed_out_at IS NULL
			  AND EXISTS (SELECT 1 FROM sessions WHERE id = $6 AND device_id = $1 AND expires_at > $7)`,
			*sess.Device, token, req.Environment, []byte(req.PushSecret), req.Filtering, sess.ID, now,
			setActivity, activity, clearActivity, setTag, activityTag, clearTag, req.InPlace)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return httpx.ErrSessionInvalid
		}
		// One token, one device: an APNs token names one install of the app, so
		// a device row that still holds it (another account signed in on this
		// phone before, and its sign-out never reached the server) loses it,
		// and that account's messages stop alerting this phone. Its activity
		// token and tag are the same install's, so they go too.
		if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = NULL, push_environment = NULL, push_secret = NULL, push_filtering = false,
				activity_token = NULL, activity_token_at = NULL, activity_tag = NULL
			WHERE push_token = $2 AND device_id <> $1`, *sess.Device, token); err != nil {
			return err
		}
		if setActivity {
			if _, err := tx.Exec(ctx, `UPDATE devices SET activity_token = NULL, activity_token_at = NULL, activity_tag = NULL WHERE activity_token = $2 AND device_id <> $1`,
				*sess.Device, activity); err != nil {
				return err
			}
		}
		if !s.countdownPutPushSkipUnlockedCheck {
			extra, err := hasUnlockedTargetCountdowns(ctx, tx, affected, lockedKeys)
			if err != nil {
				return err
			}
			if extra {
				return errRestart
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// HandleDeletePush is DELETE /v1/devices/me/push. The activity token and tag
// go with the push token.
func (s *Service) HandleDeletePush(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		devs := []ids.ID{*sess.Device}
		lockedKeys, err := lockTargetCountdownsForDevices(ctx, tx, devs)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = NULL, push_environment = NULL, push_secret = NULL, push_filtering = false,
			activity_token = NULL, activity_token_at = NULL, activity_tag = NULL WHERE device_id = $1`, *sess.Device); err != nil {
			return fmt.Errorf("delete push update device: %w", err)
		}
		extra, err := hasUnlockedTargetCountdowns(ctx, tx, devs, lockedKeys)
		if err != nil {
			return err
		}
		if extra {
			return errRestart
		}
		return nil
	})
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// guard takes lock 1: the account's account_guard row FOR UPDATE.
func guard(ctx context.Context, tx pgx.Tx, account ids.ID) error {
	if _, err := tx.Exec(ctx, `INSERT INTO account_guard (account_id) VALUES ($1) ON CONFLICT DO NOTHING`, account); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT 1 FROM account_guard WHERE account_id = $1 FOR UPDATE`, account)
	return err
}

// HandleHandleLookup is GET /v1/handles/{handle}: exact match only, 60
// lookups an hour per account.
func (s *Service) HandleHandleLookup(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	handle, ok := handles.Shape(r.PathValue("handle"))
	var account ids.ID
	found := false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		found = false
		if err := guard(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := ratelimit.Count(ctx, tx, s.now(), sess.Account, "handle_lookup", handleLookupLimit, 1, ratelimit.Hour); err != nil {
			return err
		}
		if !ok {
			return nil
		}
		err := tx.QueryRow(ctx, `SELECT account_id FROM handles WHERE handle = $1 AND active`, handle).Scan(&account)
		if err == nil {
			found = true
			return nil
		}
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return err
	}
	if !found {
		return httpx.ErrNotFound
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"account_id": account, "handle": handle})
	return nil
}
