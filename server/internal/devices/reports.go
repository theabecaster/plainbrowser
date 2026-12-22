package devices

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"net/http"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/handles"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
	"plainbrowser.com/server/internal/ratelimit"
)

// Report limits (moderation 5.1, 4.1, 6.1).
const (
	reportBodyLimit   = 2 << 20
	reportItemMax     = 64 << 10
	reportChosenMax   = 10
	reportContextMax  = 40
	reportsPerDay     = 10
	reportNoteScalars = 280
	reportNoteBytes   = 1120
	reportPushEvery   = 10 * time.Minute
	reportRemindAfter = 20 * time.Hour
)

var errReportConflict = httpx.E(http.StatusConflict, "report_conflict", "this report id was used for another report")

// ReportItem is one reported message: the decrypted H, body and signature
// as the reporter's device received them (protocol §12).
type ReportItem struct {
	Role string `json:"role"`
	H    B64    `json:"h"`
	Body B64    `json:"body"`
	Sig  B64    `json:"sig"`
}

// ReportProfile is a person as People Nearby showed them to the reporter
// (moderation 5.1, report-gaps 2026-12-20): the username and the name on
// their row. The server checks the username against the account's own
// handle when the report is shown; the name is the reporter's word.
type ReportProfile struct {
	Handle string `json:"handle"`
	Name   string `json:"name"`
}

// Report is the request of wire §12.
type Report struct {
	ReportID       ids.ID         `json:"report_id"`
	ConversationID ids.ID         `json:"conversation_id"`
	Category       int            `json:"category"`
	Note           *string        `json:"note"`
	Reported       []ids.ID       `json:"reported_account_ids"`
	Items          []ReportItem   `json:"items"`
	Profile        *ReportProfile `json:"profile"`
	CreatedAt      uint64         `json:"created_at"`
	ManifestSig    B64            `json:"manifest_sig"`
}

// reportProfileName is the longest name a profile item carries: a
// profile's name limit (protocol §9 `profile`).
const reportProfileName = 64

// ok: a handle of the handle rules' shape, lowercase, and a name of at most
// 64 scalar values (empty when Nearby showed none).
func (p *ReportProfile) ok() bool {
	if h, shaped := handles.Shape(p.Handle); !shaped || h != p.Handle {
		return false
	}
	return utf8.ValidString(p.Name) && len(p.Name) <= 4*reportProfileName && utf8.RuneCountInString(p.Name) <= reportProfileName
}

// Escaped reports whether 6.3's output rule escapes r: every C0 and C1
// control, every bidi control and U+FEFF.
func Escaped(r rune) bool {
	switch {
	case r < 0x20, r >= 0x7f && r <= 0x9f:
		return true
	case r == 0x061c, r == 0x200e, r == 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069, r == 0xfeff:
		return true
	}
	return false
}

// noteNormalized: no character the output rule escapes, and no Unicode
// white space at either end; at most 280 scalar values and 1,120 bytes.
func noteNormalized(note string) bool {
	if len(note) > reportNoteBytes || !utf8.ValidString(note) || utf8.RuneCountInString(note) > reportNoteScalars {
		return false
	}
	for _, r := range note {
		if Escaped(r) {
			return false
		}
	}
	if note == "" {
		return true
	}
	first, _ := utf8.DecodeRuneInString(note)
	last, _ := utf8.DecodeLastRuneInString(note)
	return !unicode.IsSpace(first) && !unicode.IsSpace(last)
}

// Check is the shape check of moderation 5.1 for a report from reporter.
func (r *Report) Check(reporter ids.ID) bool {
	if _, v7 := r.ReportID.V7Time(); !v7 || r.Category < 1 || r.Category > 5 || len(r.ManifestSig) != 64 || r.CreatedAt > httpx.MaxSafeInt {
		return false
	}
	if r.Note != nil && !noteNormalized(*r.Note) {
		return false
	}
	if len(r.Reported) < 1 || len(r.Reported) > 5 {
		return false
	}
	// A profile report names exactly the person it shows.
	if r.Profile != nil && (len(r.Reported) != 1 || !r.Profile.ok()) {
		return false
	}
	for i, a := range r.Reported {
		if a == reporter || (i > 0 && bytes.Compare(r.Reported[i-1][:], a[:]) >= 0) {
			return false // sorted, unique, none the reporter
		}
	}
	chosen, context := 0, 0
	for _, it := range r.Items {
		switch it.Role {
		case "chosen":
			chosen++
		case "context":
			context++
		default:
			return false
		}
		if len(it.Sig) != 64 || len(it.H) == 0 || len(it.H)+len(it.Body)+len(it.Sig) > reportItemMax {
			return false
		}
	}
	// A profile is evidence of its own: a person nearby with no message to
	// choose is reported by what their row showed.
	least := 1
	if r.Profile != nil {
		least = 0
	}
	return chosen >= least && chosen <= reportChosenMax && context <= reportContextMax
}

func label(name string) []byte { return append([]byte{byte(len(name))}, name...) }

// ItemHash is SHA-256(label("plain.reportitem.v1") || u32 len(H) || H ||
// u32 len(body) || body || sig) (protocol §12).
func (it *ReportItem) ItemHash() [32]byte {
	h := sha256.New()
	h.Write(label("plain.reportitem.v1"))
	var n [4]byte
	binary.BigEndian.PutUint32(n[:], uint32(len(it.H)))
	h.Write(n[:])
	h.Write(it.H)
	binary.BigEndian.PutUint32(n[:], uint32(len(it.Body)))
	h.Write(n[:])
	h.Write(it.Body)
	h.Write(it.Sig)
	var out [32]byte
	h.Sum(out[:0])
	return out
}

// ProfileHash is SHA-256(label("plain.reportprofile.v1") || u32
// len(handle) || handle || u32 len(name) || name) (protocol §12).
func (p *ReportProfile) ProfileHash() [32]byte {
	h := sha256.New()
	h.Write(label("plain.reportprofile.v1"))
	var n [4]byte
	binary.BigEndian.PutUint32(n[:], uint32(len(p.Handle)))
	h.Write(n[:])
	h.Write([]byte(p.Handle))
	binary.BigEndian.PutUint32(n[:], uint32(len(p.Name)))
	h.Write(n[:])
	h.Write([]byte(p.Name))
	var out [32]byte
	h.Sum(out[:0])
	return out
}

// Manifest is the bytes the reporter's device signs (protocol §12). A
// report with a profile signs "plain.report.v2": the same fields, then
// the profile's hash before created_at.
func (r *Report) Manifest(reporter, device ids.ID) []byte {
	name := "plain.report.v1"
	if r.Profile != nil {
		name = "plain.report.v2"
	}
	out := label(name)
	out = append(out, r.ReportID[:]...)
	out = append(out, reporter[:]...)
	out = append(out, device[:]...)
	out = append(out, r.ConversationID[:]...)
	out = append(out, byte(r.Category))
	note := ""
	if r.Note != nil {
		note = *r.Note
	}
	sum := sha256.Sum256([]byte(note))
	out = append(out, sum[:]...)
	out = append(out, byte(len(r.Reported)))
	for _, a := range r.Reported {
		out = append(out, a[:]...)
	}
	out = append(out, byte(len(r.Items)))
	for i := range r.Items {
		role := byte(1)
		if r.Items[i].Role == "context" {
			role = 2
		}
		h := r.Items[i].ItemHash()
		out = append(out, role)
		out = append(out, h[:]...)
	}
	if r.Profile != nil {
		h := r.Profile.ProfileHash()
		out = append(out, h[:]...)
	}
	return binary.BigEndian.AppendUint64(out, r.CreatedAt)
}

// HandleReport is POST /v1/reports (wire §12, moderation 5.2). The first
// failure answers and stores nothing. Items are not verified at receipt,
// and the reported accounts are told nothing.
func (s *Service) HandleReport(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	// 1. The session is bound and not banned; shape and sizes.
	sess, err := s.Auth.Authenticate(ctx, r, auth.NeedBound)
	if err != nil {
		return err
	}
	raw, err := httpx.ReadBody(w, r, reportBodyLimit)
	if err != nil {
		return err
	}
	var req Report
	if httpx.DecodeJSON(raw, &req) != nil || !req.Check(sess.Account) {
		return httpx.ErrMalformed
	}
	// 2. The manifest, signed by the session's own device.
	var key []byte
	err = s.Pool.QueryRow(ctx, `SELECT device_key FROM devices WHERE device_id = $1 AND account_id = $2 AND in_list AND signed_out_at IS NULL`,
		*sess.Device, sess.Account).Scan(&key)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.ErrSessionInvalid
	}
	if err != nil {
		return err
	}
	manifest := req.Manifest(sess.Account, *sess.Device)
	if len(key) != ed25519.PublicKeySize || !ed25519.Verify(key, manifest, req.ManifestSig) {
		return errBadSignature
	}
	hash := sha256.Sum256(manifest)
	stored := false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		stored = false
		// 3. Locks, in order: the reported accounts that exist (FOR SHARE,
		// ascending; Delete Account and a ban take them FOR UPDATE), their
		// pending cases (FOR SHARE), then the reporter's account_guard.
		if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = ANY($1) ORDER BY id FOR SHARE`, req.Reported); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `SELECT 1 FROM pending_cases WHERE account_id = ANY($1) ORDER BY account_id FOR SHARE`, req.Reported); err != nil {
			return err
		}
		if err := guard(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := checkSanction(ctx, tx, sess.Account); err != nil {
			return err
		}
		if err := auth.SessionStillLive(ctx, tx, sess, now); err != nil {
			return err
		}
		var prev []byte
		err := tx.QueryRow(ctx, `SELECT manifest_hash FROM reports WHERE reporter = $1 AND report_id = $2`, sess.Account, req.ReportID).Scan(&prev)
		if err == nil {
			if !bytes.Equal(prev, hash[:]) {
				return errReportConflict
			}
			return nil // the stored answer; nothing is counted
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		// An id a purged report's entry, hold or keep still names is not a
		// new report's (modevents.ReportIDNamed).
		if named, err := modevents.ReportIDNamed(ctx, tx, modevents.ReportMessage, req.ReportID); err != nil {
			return err
		} else if named {
			return errReportConflict
		}
		// 4. The daily limit.
		if err := ratelimit.Count(ctx, tx, now, sess.Account, "report", reportsPerDay, 1, ratelimit.Day); err != nil {
			return err
		}
		// 5. The report, with the request as received.
		_, err = tx.Exec(ctx, `INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`, sess.Account, req.ReportID, *sess.Device, req.ConversationID, req.Category,
			hash[:], raw, req.Reported, len(req.Items), now)
		if db.IsUnique(err, "reports_id") {
			return errReportConflict // another account used this id
		}
		if err != nil {
			return err
		}
		// The reported never send this account a request push, even once the report is gone.
		if err := suppressRequestPushes(ctx, tx, sess.Account, req.Reported); err != nil {
			return err
		}
		stored = true
		return nil
	})
	if err != nil {
		return err
	}
	// 6. After the commit, the owner push. A failure here never fails the
	// report: the owner's daily routine does not rest on the push.
	if stored {
		if err := s.ownerPush(context.WithoutCancel(ctx), "New report", true); err != nil {
			s.Log.Error("report", "kind", "owner_push")
		}
		if s.ReportStored != nil {
			s.ReportStored()
		}
	}
	httpx.WriteJSON(w, http.StatusAccepted, map[string]any{"report_id": req.ReportID, "status": "received"})
	return nil
}

// OwnerReportPush is the owner's "New report" push for a report another
// layer stored (a Site Comments report), under the same 10-minute cap.
func (s *Service) OwnerReportPush(ctx context.Context) error {
	return s.ownerPush(ctx, "New report", true)
}

// ownerPush queues one alert to every device of the moderators' accounts
// (moderation 6.1): title "Plain", the body, no user data. With limit, at
// most one per 10 minutes.
func (s *Service) ownerPush(ctx context.Context, body string, limit bool) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		return s.ownerPushTx(ctx, tx, body, limit, 1, 0)
	})
}

// Each device gets n jobs; seq counts up from first (0 for a new report,
// 1 for a reminder, which gets a collapse id of its own).
func (s *Service) ownerPushTx(ctx context.Context, tx pgx.Tx, body string, limit bool, n, first int) error {
	now := s.now()
	if limit {
		tag, err := tx.Exec(ctx, `UPDATE settings SET report_push_at = $1 WHERE report_push_at IS NULL OR report_push_at <= $2 OR report_push_at > $1`,
			now, now.Add(-reportPushEvery))
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
	}
	tag, err := tx.Exec(ctx, `INSERT INTO push_jobs (device_id, account_id, kind, seq, body, created_at, due_at)
		SELECT d.device_id, d.account_id, 'o', g.i + $4::int, $1, $2, $2 FROM moderators m JOIN devices d ON d.account_id = m.account_id
		CROSS JOIN generate_series(0, $3::int - 1) AS g(i)
		WHERE d.push_token IS NOT NULL AND d.in_list AND d.signed_out_at IS NULL`, body, now, n, first)
	if err != nil || tag.RowsAffected() == 0 {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT pg_notify($1, '')`, chanPush)
	return err
}

// RemindReports is the hourly report_reminder job: one "Report waiting"
// push for each report still open 20 hours after receipt (each its own job,
// so several in one hour are several pushes), with reminded_at set in the
// transaction that claims it, so it is sent at most once.
func (s *Service) RemindReports(ctx context.Context) error {
	return db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		now := s.now()
		tag, err := tx.Exec(ctx, `UPDATE reports SET reminded_at = $1 WHERE state = 'open' AND reminded_at IS NULL AND received_at <= $2`,
			now, now.Add(-reportRemindAfter))
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		return s.ownerPushTx(ctx, tx, "Report waiting", false, int(tag.RowsAffected()), 1)
	})
}

// ExpireReports is the daily expire_reports job (moderation 9): reports
// 90 days after receipt (a held one never; one released from hold 7 days
// after the release at the earliest), sanctions 12 months after an unban,
// pending cases that no open report names, ops_log after 12 months.
func (s *Service) ExpireReports(ctx context.Context) error {
	now := s.now()
	// A report a moderation decision rests on (report_holds) stays while
	// that decision can be appealed (docs/research/mod-notices-design.md §9).
	if err := modevents.PurgeReports(ctx, s.Pool, modevents.ReportTables[0], "received_at", now); err != nil {
		return err
	}
	if err := comments.ExpireReports(ctx, s.Pool, now); err != nil {
		return err
	}
	year := now.AddDate(-1, 0, 0)
	if _, err := s.Pool.Exec(ctx, `DELETE FROM sanctions s WHERE s.at < $1 AND NOT EXISTS (
		SELECT 1 FROM accounts a WHERE a.id = s.account_id AND a.banned_at IS NOT NULL)
		AND NOT EXISTS (SELECT 1 FROM tombstones t WHERE t.account_id = s.account_id)
		AND NOT EXISTS (SELECT 1 FROM sanctions u WHERE u.account_id = s.account_id AND u.kind = 'unban' AND u.at >= $1)`, year); err != nil {
		return err
	}
	if _, err := s.Pool.Exec(ctx, `DELETE FROM ops_log WHERE at < $1`, year); err != nil {
		return err
	}
	// Declined group requests whose account went in a build that did not
	// know the table (the deploy overlap).
	if _, err := s.Pool.Exec(ctx, `DELETE FROM group_declines g WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = g.account_id)
		OR NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = g.requester)`); err != nil {
		return err
	}
	// The same for request pushes' pairs (request_push.go). A pair whose sender went (its
	// id replaced by a random one at Delete Account) still counts in its recipient's day, so it
	// goes only once that day is over: deleting the asking account never frees the cap.
	if _, err := s.Pool.Exec(ctx, `DELETE FROM request_pushes r WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = r.recipient)
		OR (r.at < $1 AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = r.sender))`, s.now().Add(-24*time.Hour)); err != nil {
		return err
	}
	// A case's handle is kept only as its keyed hash: a row an older build
	// wrote with the text is hashed here.
	rows, err := s.Pool.Query(ctx, `SELECT account_id, handle FROM pending_cases WHERE handle IS NOT NULL`)
	if err != nil {
		return err
	}
	type plain struct {
		id     ids.ID
		handle string
	}
	plains, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (plain, error) {
		var p plain
		return p, r.Scan(&p.id, &p.handle)
	})
	if err != nil {
		return err
	}
	for _, p := range plains {
		if _, err := s.Pool.Exec(ctx, `UPDATE pending_cases SET handle_tag = coalesce(handle_tag, $3), handle = NULL
			WHERE account_id = $1 AND handle = $2`, p.id, p.handle, s.Auth.HandleTag(p.handle)); err != nil {
			return err
		}
	}
	// A pending case goes only when no open report names its account,
	// counted under its lock: a new report locks the row FOR SHARE first.
	rows, err = s.Pool.Query(ctx, `SELECT account_id FROM pending_cases`)
	if err != nil {
		return err
	}
	cases, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range cases {
		err := db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
			var found bool
			if err := tx.QueryRow(ctx, `SELECT true FROM pending_cases WHERE account_id = $1 FOR UPDATE`, id).Scan(&found); err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return nil
				}
				return err
			}
			var open int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM reports WHERE state = 'open' AND reported @> ARRAY[$1]::uuid[]`, id).Scan(&open); err != nil {
				return err
			}
			if open > 0 {
				return nil
			}
			if named, err := comments.OpenReportNames(ctx, tx, id); err != nil || named {
				return err
			}
			_, err := tx.Exec(ctx, `DELETE FROM pending_cases WHERE account_id = $1`, id)
			return err
		})
		if err != nil {
			return err
		}
	}
	return nil
}
