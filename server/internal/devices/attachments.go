package devices

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Attachment limits (wire §9, §15).
const (
	imageMax           = 25 << 20
	videoMax           = 100 << 20
	dayQuotaBytes      = 1 << 30
	dayQuotaCount      = 200
	uploadURLLife      = 5 * time.Minute
	downloadURLLife    = 5 * time.Minute
	attachmentLife     = 30 * 24 * time.Hour
	finalizeAttemptAge = 2 * time.Minute
	// On an ordinary link the parts are in and together within seconds.
	notReadyRetryS = 10
	stagingPrefix  = "staging/"
	finalPrefix    = "final/"
)

var (
	errGone = httpx.E(http.StatusGone, "gone", "no longer available")
	// errNotReady answers a download while an upload in parts can still finish.
	// Not 410: the apps take that as gone for good, and any 5xx as "ask again".
	errNotReady = &httpx.Error{Status: http.StatusServiceUnavailable, Code: "not_ready", Message: "the upload has not finished",
		RetryAfter: notReadyRetryS, Expected: true}
	errNotUploaded      = httpx.E(http.StatusConflict, "not_uploaded", "the upload has not arrived")
	errChecksumMismatch = httpx.E(http.StatusUnprocessableEntity, "checksum_mismatch", "the uploaded object differs from the reservation")
	errFinalizing       = &httpx.Error{Status: http.StatusConflict, Code: "idempotency_in_progress", Message: "a finalize is running", RetryAfter: 1}
)

func finalKey(id ids.ID) string { return finalPrefix + id.String() }

// errStorageFull is the answer when the bucket holds its budget: the
// quota code the app already shows, retried in an hour, when expiry has
// freed space.
var errStorageFull = &httpx.Error{Status: http.StatusTooManyRequests, Code: "quota", Message: "storage is full", RetryAfter: 3600}

// storedBytes is the attachment bytes the bucket holds: rows whose objects
// are not gone.
func (s *Service) storedBytes(ctx context.Context, q interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}) (int64, error) {
	var n int64
	err := q.QueryRow(ctx, `SELECT coalesce(sum(size), 0)::bigint FROM attachments WHERE objects_gone_at IS NULL`).Scan(&n)
	return n, err
}

// StorageCheck reports "storage" once the bucket holds 90 % of the budget.
func (s *Service) StorageCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		if s.StorageBudget <= 0 {
			return nil
		}
		n, err := s.storedBytes(ctx, s.Pool)
		if err == nil && n*10 >= s.StorageBudget*9 {
			return []string{"storage"}
		}
		return nil
	}
}

// quota is 429 quota until the UTC day ends.
func quota(now time.Time) *httpx.Error {
	end := now.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
	wait := int(end.Sub(now)/time.Second) + 1
	return &httpx.Error{Status: http.StatusTooManyRequests, Code: "quota", Message: "the day's upload quota is used", RetryAfter: wait}
}

// HandleReserve is POST /v1/attachments (idem): a presigned PUT to a
// random, single-use staging key, valid 5 minutes, whose signed headers
// fix the body's length and SHA-256.
func (s *Service) HandleReserve(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	raw, err := httpx.ReadBody(w, r, httpx.DefaultBodyLimit)
	if err != nil {
		return err
	}
	var req struct {
		ConversationID ids.ID `json:"conversation_id"`
		Size           int64  `json:"size"`
		SHA256         string `json:"sha256"` // standard base64, as S3 expects
		Kind           string `json:"kind"`
		// Resumable asks for an upload in parts (parts.go).
		Resumable bool `json:"resumable"`
	}
	if httpx.DecodeJSON(raw, &req) != nil {
		return httpx.ErrMalformed
	}
	sum, err := base64.StdEncoding.Strict().DecodeString(req.SHA256)
	if err != nil || len(sum) != 32 {
		return httpx.ErrMalformed
	}
	limit := int64(imageMax)
	switch req.Kind {
	case "image", "card_image":
	case "video":
		limit = videoMax
	default:
		return httpx.ErrMalformed
	}
	if req.Size < 1 || req.Size > limit {
		return httpx.ErrMalformed
	}
	return s.idempotent(w, r, sess.Account, raw, func(ctx context.Context, tx pgx.Tx) (any, error) {
		now := s.now()
		// Lock 1: the quota is the account's.
		if err := guard(ctx, tx, sess.Account); err != nil {
			return nil, err
		}
		if err := checkSanction(ctx, tx, sess.Account); err != nil {
			return nil, err
		}
		var kind string
		err := tx.QueryRow(ctx, `SELECT kind FROM conversations WHERE id = $1`, req.ConversationID).Scan(&kind)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, httpx.ErrNotFound
		}
		if err != nil {
			return nil, err
		}
		members, err := memberRows(ctx, tx, req.ConversationID)
		if err != nil {
			return nil, err
		}
		own, isMember := members[sess.Account]
		if !isMember {
			return nil, errNotMember
		}
		// Lock 3 on the members, as a bundle takes it: requests and the
		// caller's session are read under it.
		accounts := make([]ids.ID, 0, len(members))
		for a := range members {
			accounts = append(accounts, a)
		}
		if err := lockIdentities(ctx, tx, accounts); err != nil {
			return nil, err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return nil, err
		}
		// Not in a request (wire §8): the caller's own membership is one,
		// or the DM is, or would be, a request for the other side.
		if own.State != "accepted" {
			return nil, errRequestPending
		}
		// The one exception (owner, 2026-12-07): the request's one message may
		// carry its link card's picture, one card_image per request generation.
		var requestGen *int64
		if kind == "dm" {
			for other := range members {
				if other == sess.Account {
					continue
				}
				acc, err := hasAccepted(ctx, tx, other, sess.Account)
				if err != nil {
					return nil, err
				}
				if !acc {
					gen, err := requestCardGeneration(ctx, tx, req.Kind, req.ConversationID, sess.Account, other, members[other])
					if err != nil {
						return nil, err
					}
					requestGen = &gen
				}
			}
		}
		// The day quota, counted at reserve.
		day := now.UTC().Truncate(24 * time.Hour)
		var usedBytes int64
		var usedN int
		err = tx.QueryRow(ctx, `SELECT bytes, n FROM upload_counters WHERE account_id = $1 AND day = $2`, sess.Account, day).Scan(&usedBytes, &usedN)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return nil, err
		}
		if usedBytes+req.Size > dayQuotaBytes || usedN+1 > dayQuotaCount {
			return nil, quota(now)
		}
		// The service's storage budget: a few heavy senders cannot push the
		// bucket past the cost cap. Soft: two reserves at once may both pass.
		if s.StorageBudget > 0 {
			stored, err := s.storedBytes(ctx, tx)
			if err != nil {
				return nil, err
			}
			if stored+req.Size > s.StorageBudget {
				s.Log.Error("storage budget used", slog.String("kind", "storage"))
				return nil, errStorageFull
			}
		}
		if req.Resumable {
			if err := checkOpenUploads(ctx, tx, sess.Account, req.Size); err != nil {
				return nil, err
			}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO upload_counters (account_id, day, bytes, n) VALUES ($1, $2, $3, 1)
			ON CONFLICT (account_id, day) DO UPDATE SET bytes = upload_counters.bytes + $3, n = upload_counters.n + 1`,
			sess.Account, day, req.Size); err != nil {
			return nil, err
		}
		id := ids.NewV4()
		random := make([]byte, 16)
		if _, err := rand.Read(random); err != nil {
			return nil, err
		}
		staging := stagingPrefix + hex.EncodeToString(random)
		if _, err := tx.Exec(ctx, `INSERT INTO attachments (id, account_id, device_id, conversation_id, kind, size, sha256, staging_key, state, reserved_at, request_generation)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'reserved', $9, $10)`, id, sess.Account, *sess.Device, req.ConversationID, req.Kind,
			req.Size, sum, staging, now, requestGen); err != nil {
			return nil, err
		}
		if req.Resumable {
			u := upload{Size: req.Size, Unit: partUnit(req.Size), EndsAt: now.Add(partsLife), Reserved: now}
			if _, err := tx.Exec(ctx, `UPDATE attachments SET parts_unit = $2, ends_at = $3 WHERE id = $1`, id, u.Unit, u.EndsAt); err != nil {
				return nil, err
			}
			// expires_at can stand in the message before the upload ends: the
			// object's life counts from its finalize, so it is never shorter.
			return map[string]any{"attachment_id": id, "expires_at": now.Add(attachmentLife).UnixMilli(),
				"parts": map[string]any{"unit": u.Unit, "max": u.maxPart(), "ends_at": u.end().UnixMilli()}}, nil
		}
		url, headers, err := s.Bucket.PresignPut(staging, req.Size, sum, uploadURLLife)
		if err != nil {
			return nil, err
		}
		return map[string]any{"attachment_id": id, "upload": map[string]any{"url": url, "method": "PUT", "headers": headers,
			"expires_at": now.Add(uploadURLLife).UnixMilli()}}, nil
	})
}

// requestCardGeneration decides a reserve in a DM that is, or would be, a
// request for other (api §8, §9; owner, 2026-12-07): only the picture of the
// request's one message goes. That is one card_image per request generation,
// reserved before the generation's message, in the size class every
// card_image has. Anything else is 403 request_pending, as before: other
// kinds, a second card picture, any reserve after the message, and a pair
// whose bundles reach nobody (a block, or a request deleted dmRequestMax
// times). It returns the generation the reserve belongs to: the current one
// while the DM is a request, else the one the next message starts.
//
// The server can't see which message carries the picture (bodies are
// sealed): the bound is the count, one picture beside the one message.
func requestCardGeneration(ctx context.Context, tx pgx.Tx, kind string, conv, sender, other ids.ID, st memberRow) (int64, error) {
	if kind != "card_image" {
		return 0, errRequestPending
	}
	blocked, err := blockedWith(ctx, tx, sender, []ids.ID{other})
	if err != nil {
		return 0, err
	}
	if blocked[other] {
		return 0, errRequestPending
	}
	var gen int64 = 1
	switch {
	case st.State == "request" && st.Generation != nil:
		gen = *st.Generation
		var sent bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM request_messages WHERE conversation_id = $1 AND sender = $2 AND generation = $3)`,
			conv, sender, gen).Scan(&sent); err != nil {
			return 0, err
		}
		if sent {
			return 0, errRequestPending
		}
	case st.State == "deleted" && st.Generation != nil && *st.Generation >= dmRequestMax:
		return 0, errRequestPending
	case st.Generation != nil:
		gen = *st.Generation + 1
	}
	var taken bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM attachments WHERE conversation_id = $1 AND account_id = $2 AND request_generation = $3)`,
		conv, sender, gen).Scan(&taken); err != nil {
		return 0, err
	}
	if taken {
		return 0, errRequestPending
	}
	return gen, nil
}

// attachment is a row of the table, as finalize and download read it.
type attachment struct {
	ID          ids.ID
	Account     *ids.ID
	Device      ids.ID
	Size        int64
	SHA256      []byte
	Staging     string
	State       string
	Attempt     *ids.ID
	AttemptAt   *time.Time
	FinalizedAt *time.Time
	ExpiresAt   *time.Time
	PartsUnit   *int64 // set: the upload arrives in parts
}

const attachmentColumns = `id, account_id, device_id, size, sha256, staging_key, state, attempt, attempt_at, finalized_at, expires_at, parts_unit`

func scanAttachment(row pgx.Row) (*attachment, error) {
	var a attachment
	err := row.Scan(&a.ID, &a.Account, &a.Device, &a.Size, &a.SHA256, &a.Staging, &a.State, &a.Attempt, &a.AttemptAt, &a.FinalizedAt, &a.ExpiresAt, &a.PartsUnit)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return &a, err
}

func (a *attachment) finalAnswer() map[string]any {
	return map[string]any{"attachment_id": a.ID, "size": a.Size, "expires_at": a.ExpiresAt.UnixMilli()}
}

// matches reports whether a stored object is the reserved one. A store
// that reports no checksum is trusted on the size: the presigned PUT's
// signed checksum header made it refuse any other body (wire §9).
func (a *attachment) matches(info bucket.Info) bool {
	return info.Size == a.Size && (info.SHA256 == nil || bytes.Equal(info.SHA256, a.SHA256))
}

// HandleFinalize is POST /v1/attachments/{id}/finalize: safe to repeat and
// to run twice at once. Each attempt is fenced by an attempt id; no bucket
// call is made inside a transaction.
func (s *Service) HandleFinalize(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	// 1. Claim an attempt.
	var a *attachment
	attempt := ids.NewV4()
	var done map[string]any
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		done = nil
		if a, err = scanAttachment(tx.QueryRow(ctx, `SELECT `+attachmentColumns+` FROM attachments WHERE id = $1 FOR UPDATE`, id)); err != nil {
			return err
		}
		// Only the reserving account and device; to anyone else it does
		// not exist.
		if a == nil || a.Account == nil || *a.Account != sess.Account || a.Device != *sess.Device {
			return httpx.ErrNotFound
		}
		switch a.State {
		case "final":
			if !a.ExpiresAt.After(now) {
				return errGone
			}
			done = a.finalAnswer()
			return nil
		case "failed":
			return errGone
		}
		// Parts are put together by the server, not by this call.
		if a.PartsUnit != nil {
			u, err := ownUpload(ctx, tx, sess, id, "")
			if err != nil {
				return err
			}
			if err := u.open(s.now()); err != nil {
				return err
			}
			if u.whole() {
				if s.PartsWhole != nil {
					s.PartsWhole()
				}
				return errFinalizing
			}
			return errNotUploaded
		}
		if a.State == "finalizing" {
			if a.AttemptAt != nil && now.Sub(*a.AttemptAt) < finalizeAttemptAge {
				return errFinalizing
			}
		}
		_, err := tx.Exec(ctx, `UPDATE attachments SET state = 'finalizing', attempt = $2, attempt_at = $3 WHERE id = $1`, id, attempt, now)
		return err
	})
	if err != nil {
		return err
	}
	if done != nil {
		httpx.WriteJSON(w, http.StatusOK, done)
		return nil
	}
	// 2. The final object may already be there (an earlier attempt copied
	// it and lost its answer).
	final := finalKey(id)
	info, err := s.Bucket.Head(ctx, final)
	if err != nil && !errors.Is(err, bucket.ErrNotFound) {
		return err
	}
	if err != nil || !a.matches(info) {
		// 3. The staging object.
		info, err = s.Bucket.Head(ctx, a.Staging)
		if errors.Is(err, bucket.ErrNotFound) {
			// The row stays finalizing; the attempt is given up, so the
			// client's next finalize (after its upload) starts at once.
			if _, err := s.Pool.Exec(ctx, `UPDATE attachments SET attempt_at = NULL WHERE id = $1 AND state = 'finalizing' AND attempt = $2`, id, attempt); err != nil {
				return err
			}
			return errNotUploaded
		}
		if err != nil {
			return err
		}
		if !a.matches(info) {
			// Conditionally failed: only if this attempt still holds it.
			tag, err := s.Pool.Exec(ctx, `UPDATE attachments SET state = 'failed', failed_at = $3 WHERE id = $1 AND state = 'finalizing' AND attempt = $2`,
				id, attempt, s.now())
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 1 {
				_ = s.Bucket.Delete(ctx, a.Staging)
			}
			return errChecksumMismatch
		}
		// One fixed final key, so a repeat copy is harmless. Then the copy
		// is checked.
		if err := s.Bucket.Copy(ctx, a.Staging, final); err != nil {
			return err
		}
		info, err = s.Bucket.Head(ctx, final)
		if err != nil {
			return err
		}
		if !a.matches(info) {
			return errors.New("attachments: the copy differs from its source")
		}
	}
	// 4. Final, if this attempt still holds the row.
	now := s.now()
	expires := now.Add(attachmentLife)
	tag, err := s.Pool.Exec(ctx, `UPDATE attachments SET state = 'final', finalized_at = $3, expires_at = $4
		WHERE id = $1 AND state = 'finalizing' AND attempt = $2`, id, attempt, now, expires)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 1 {
		a.ExpiresAt = &expires
		if s.Bucket.Delete(ctx, a.Staging) == nil { // best effort; the job retries
			_, _ = s.Pool.Exec(ctx, `UPDATE attachments SET staging_gone_at = $2 WHERE id = $1`, id, s.now())
		}
		httpx.WriteJSON(w, http.StatusOK, a.finalAnswer())
		return nil
	}
	// Another attempt or the cleanup won: answer from the row's state.
	if a, err = scanAttachment(s.Pool.QueryRow(ctx, `SELECT `+attachmentColumns+` FROM attachments WHERE id = $1`, id)); err != nil {
		return err
	}
	switch {
	case a == nil:
		return errGone
	case a.State == "final":
		httpx.WriteJSON(w, http.StatusOK, a.finalAnswer())
		return nil
	case a.State == "failed":
		_ = s.Bucket.Delete(ctx, final)
		return errGone
	}
	return errFinalizing
}

// HandleDownload is GET /v1/attachments/{id}: a presigned GET valid 5
// minutes, for an account that was a member at any time from the
// attachment's finalize until now. To anyone else it does not exist.
func (s *Service) HandleDownload(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	id, err := ids.Parse(r.PathValue("id"))
	if err != nil {
		return httpx.ErrNotFound
	}
	now := s.now()
	var state string
	var finalized, expires *time.Time
	var allowed, inParts bool
	err = s.Pool.QueryRow(ctx, `SELECT a.state, a.finalized_at, a.expires_at, a.parts_unit IS NOT NULL,
			EXISTS (SELECT 1 FROM conversation_members m WHERE m.conversation_id = a.conversation_id AND m.account_id = $2)
			OR EXISTS (SELECT 1 FROM former_members f WHERE f.conversation_id = a.conversation_id AND f.account_id = $2
				AND a.finalized_at IS NOT NULL AND f.removed_at >= a.finalized_at)
		FROM attachments a WHERE a.id = $1`, id, sess.Account).Scan(&state, &finalized, &expires, &inParts, &allowed)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && !allowed) {
		return httpx.ErrNotFound
	}
	if err != nil {
		return err
	}
	// Its message may come first (wire §9), and it can still become final; the
	// job fails it once it no longer can.
	if inParts && (state == "reserved" || state == "finalizing") {
		return errNotReady
	}
	// Past 30 days or never final: gone, whether or not the job has run.
	if state != "final" || expires == nil || !expires.After(now) {
		return errGone
	}
	url, err := s.Bucket.PresignGet(finalKey(id), downloadURLLife)
	if err != nil {
		return err
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"url": url, "url_expires_at": now.Add(downloadURLLife).UnixMilli(),
		"expires_at": expires.UnixMilli()})
	return nil
}
