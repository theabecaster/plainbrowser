// Package aireports is POST /v1/ai-reports: a person reports a summary
// that Summarize Page or Browse for Me wrote on their phone (App Store
// 1.2 and Play's rule for generated content; docs/privacy.md, "Reporting a
// summary"). The report is anonymous: no session is read, no account or
// device id is sent, and the caller's address is kept only as the keyed
// hash of the rate limit, for one day.
package aireports

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/ratelimit"
)

// Limits of the request (the contract shared with Android).
const (
	BodyLimit  = 32 << 10
	AnswerMax  = 8192 // bytes of UTF-8
	QueryMax   = 512  // bytes of UTF-8: a longer query is cut on the device to 509 bytes plus "…"
	SourcesMax = 5
	URLMax     = 2048 // bytes, after the URL rule
	ModelMax   = 64
	ReasonMax  = 4 // 1 Wrong, 2 Offensive, 3 Harmful, 4 Other
	Retention  = 90 * 24 * time.Hour
)

// The rate limits: per source address (its keyed hash, never the address)
// and for everyone together. The global cap shows as "ai_reports_cap".
var (
	limAddress = ratelimit.Rule{Bucket: "ai_reports_addr", Limit: 10, Window: 24 * time.Hour}
	limAll     = ratelimit.Rule{Bucket: "ai_reports_all", Limit: 500, Window: 24 * time.Hour}
	allKey     = []byte("all")
)

// Service answers the route and runs the expiry job.
type Service struct {
	Pool    *pgxpool.Pool
	Clock   clock.Clock
	Log     *slog.Logger
	RateKey []byte
	// OwnerPush queues the owner's "New report" push after a report is
	// stored. A failure never fails the report.
	OwnerPush func(ctx context.Context) error
	// ReportStored is called after a report is stored (the alert job's
	// wake). It must not block. Nil: nothing.
	ReportStored func()
}

// Report is the request body.
type Report struct {
	ReportID  ids.ID   `json:"report_id"`
	Feature   string   `json:"feature"`
	Reason    int      `json:"reason"`
	Answer    string   `json:"answer"`
	Model     string   `json:"model"`
	Platform  string   `json:"platform"`
	CreatedAt uint64   `json:"created_at"`
	PageURL   *string  `json:"page_url"`
	Query     *string  `json:"query"`
	Sources   []string `json:"sources"`
}

// The members each feature carries: exactly these, no more and no fewer.
var (
	common    = []string{"report_id", "feature", "reason", "answer", "model", "platform", "created_at"}
	summarize = []string{"page_url"}
	browse    = []string{"query", "sources"}
)

// exactMembers reports whether raw's top-level members are exactly the
// common ones plus the feature's own.
func exactMembers(raw []byte) (feature string, ok bool) {
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil {
		return "", false
	}
	var f string
	if json.Unmarshal(m["feature"], &f) != nil {
		return "", false
	}
	var extra []string
	switch f {
	case "summarize":
		extra = summarize
	case "browse":
		extra = browse
	default:
		return "", false
	}
	if len(m) != len(common)+len(extra) {
		return "", false
	}
	for _, k := range append(append([]string{}, common...), extra...) {
		if _, has := m[k]; !has {
			return "", false
		}
	}
	return f, true
}

// text is valid UTF-8 of 1 to max bytes with no NUL (Postgres text holds none).
func text(s string, max int) bool {
	return len(s) >= 1 && len(s) <= max && utf8.ValidString(s) && !strings.ContainsRune(s, 0)
}

// printable is 1 to max bytes of printable ASCII.
func printable(s string, max int) bool {
	if len(s) < 1 || len(s) > max {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] > 0x7e {
			return false
		}
	}
	return true
}

// SanitizeURL applies the URL rule: http or https only; user info, query
// and fragment removed; scheme and host lowercased; over URLMax bytes it
// is cut to the scheme and host (with its port). ok is false for any
// other scheme, an opaque URL, a host with anything but letters, digits,
// '.', '-' and an address literal's ':' '[' ']', or one that does not parse.
func SanitizeURL(s string) (string, bool) {
	u, err := url.Parse(s)
	if err != nil || u.Opaque != "" || u.Host == "" {
		return "", false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", false
	}
	// Letters, digits, '.', '-', and for an address literal ':' '[' ']': never a percent
	// escape, a zone or a byte outside ASCII, so the device and the server write it alike.
	for i := 0; i < len(u.Host); i++ {
		c := u.Host[i] | 0x20
		if !(c >= 'a' && c <= 'z' || u.Host[i] >= '0' && u.Host[i] <= '9' || strings.IndexByte(".-:[]", u.Host[i]) >= 0) {
			return "", false
		}
	}
	origin := scheme + "://" + strings.ToLower(u.Host)
	out := origin + u.EscapedPath()
	if len(out) > URLMax {
		return origin, true
	}
	return out, true
}

// sentURL is a URL the device already put through the rule: the rule
// leaves it as it is.
func sentURL(s string) bool {
	out, ok := SanitizeURL(s)
	return ok && out == s
}

// Check is the shape check. feature is the one exactMembers read.
func (r *Report) Check(feature string) bool {
	if _, v7 := r.ReportID.V7Time(); !v7 || r.Feature != feature || r.Reason < 1 || r.Reason > ReasonMax {
		return false
	}
	if !text(r.Answer, AnswerMax) || !printable(r.Model, ModelMax) || (r.Platform != "ios" && r.Platform != "android") {
		return false
	}
	if r.CreatedAt == 0 || r.CreatedAt > httpx.MaxSafeInt {
		return false
	}
	switch feature {
	case "summarize":
		// "" when the page's address could not be sent (not http or https).
		return r.PageURL != nil && (*r.PageURL == "" || sentURL(*r.PageURL))
	case "browse":
		if r.Query == nil || !text(*r.Query, QueryMax) || r.Sources == nil || len(r.Sources) > SourcesMax {
			return false
		}
		for _, s := range r.Sources {
			if !sentURL(s) {
				return false
			}
		}
		return true
	}
	return false
}

// Handle is POST /v1/ai-reports. It reads no session: signed in or not,
// the request is the same. A report id sent again is answered 200 and
// changes nothing.
func (s *Service) Handle(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	raw, err := httpx.ReadBody(w, r, BodyLimit)
	if err != nil {
		return err
	}
	var req Report
	feature, ok := exactMembers(raw)
	if !ok || httpx.DecodeJSON(raw, &req) != nil || !req.Check(feature) {
		return httpx.ErrMalformed
	}
	// One transaction: the row first, so a report id already stored (or being stored by a
	// concurrent copy, which the unique key makes this one wait for) answers 200 and counts
	// nothing; then the limits, whose refusal rolls the row back.
	now := s.Clock.Now()
	stored := false
	err = db.Tx(ctx, s.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var sources []string
		if feature == "browse" {
			sources = req.Sources
		}
		tag, err := tx.Exec(ctx, `INSERT INTO ai_reports (report_id, feature, reason, answer, page_url, query, sources, model, platform, created_at, received_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) ON CONFLICT (report_id) DO NOTHING`,
			req.ReportID, req.Feature, req.Reason, req.Answer, req.PageURL, req.Query, sources, req.Model, req.Platform, int64(req.CreatedAt), now)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		if err := ratelimit.Hit(ctx, tx, now, limAddress, ratelimit.AddressKey(s.RateKey, httpx.ClientAddr(r))); err != nil {
			return err
		}
		if err := ratelimit.Reserve(ctx, tx, now, limAll, allKey); err != nil {
			s.Log.Warn("ai report", "kind", "ai_reports_cap")
			return err
		}
		stored = true
		return nil
	})
	if err != nil {
		return err
	}
	if stored && s.OwnerPush != nil {
		if err := s.OwnerPush(context.WithoutCancel(ctx)); err != nil {
			s.Log.Error("ai report", "kind", "owner_push")
		}
	}
	if stored && s.ReportStored != nil {
		s.ReportStored()
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"report_id": req.ReportID, "status": "received"})
	return nil
}

// CapCheck reports "ai_reports_cap" while today's reports from everyone
// have reached the daily cap, so the owner sees reports being refused.
func (s *Service) CapCheck() func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		n, err := ratelimit.Current(ctx, s.Pool, s.Clock.Now(), limAll, allKey)
		if err == nil && n >= limAll.Limit {
			return []string{"ai_reports_cap"}
		}
		return nil
	}
}

// Expire is the daily expire_ai_reports job: a report goes 90 days after
// it was received, open or closed.
func (s *Service) Expire(ctx context.Context) error {
	_, err := s.Pool.Exec(ctx, `DELETE FROM ai_reports WHERE received_at < $1`, s.Clock.Now().Add(-Retention))
	return err
}
