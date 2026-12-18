package packages

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"
)

// AfterShip is the real provider: AfterShip's Tracking API, version
// 2026-07 (docs/decisions.md, "Package status: AfterShip"). Endpoints, from
// AfterShip's Go SDK for that version (github.com/AfterShip/tracking-sdk-go,
// branch 2026-07): POST /tracking/2026-07/trackings, GET …/trackings/{id},
// GET …/trackings?tracking_numbers=, DELETE …/trackings/{id}; the key in the
// `as-api-key` header; every answer is {"meta": {"code", …}, "data": …}.
type AfterShip struct {
	// Key is PLAIN_PACKAGES_API_KEY.
	Key string
	// Base is the API origin; "" is https://api.aftership.com. Tests point
	// it at a local server.
	Base string
	// Client is the HTTP client; nil is one with a 10 s timeout.
	Client *http.Client
}

// AfterShipName is the provider name AfterShip rows carry.
const AfterShipName = "aftership"

const afterShipVersion = "/tracking/2026-07"

// Name implements Provider.
func (a *AfterShip) Name() string { return AfterShipName }

// carrierSlugs maps Plain's carrier ids (docs/research/tracking-codes.md
// §7.1) to AfterShip's courier slugs. post(XX) is left to AfterShip's own
// detection: S10 codes name their country in the last two letters.
var carrierSlugs = map[string]string{
	"ups":        "ups",
	"usps":       "usps",
	"fedex":      "fedex",
	"dhl":        "dhl",
	"amazon":     "amazon",
	"correos":    "spain-correos-es",
	"correosMX":  "correos-de-mexico",
	"estafeta":   "estafeta",
	"canadaPost": "canada-post",
}

// slugCarriers is carrierSlugs the other way, with display names.
var slugCarriers = func() map[string]string {
	m := make(map[string]string, len(carrierSlugs))
	for id, slug := range carrierSlugs {
		m[slug] = id
	}
	return m
}()

var carrierNames = map[string]string{
	"ups": "UPS", "usps": "USPS", "fedex": "FedEx", "dhl": "DHL", "amazon": "Amazon",
	"spain-correos-es": "Correos", "correos-de-mexico": "Correos de México", "estafeta": "Estafeta",
	"canada-post": "Canada Post",
}

// AfterShip's meta codes this provider acts on (the SDK's errorx package).
const (
	asExists        = 4003 // tracking already exists
	asDoesNotExist  = 4004
	asNumberInvalid = 4005
	asSlugInvalid   = 4010
	asBadCourier    = 4012 // no courier detected for the number
	asFormatInvalid = 4017
)

type asEnvelope struct {
	Meta struct {
		Code int `json:"code"`
	} `json:"meta"`
	Data json.RawMessage `json:"data"`
}

type asCheckpoint struct {
	CheckpointTime string `json:"checkpoint_time"`
	Location       string `json:"location"`
	City           string `json:"city"`
	State          string `json:"state"`
	CountryRegion  string `json:"country_region"`
	Message        string `json:"message"`
}

type asEDD struct {
	Datetime    string `json:"datetime"`
	DatetimeMin string `json:"datetime_min"`
	DatetimeMax string `json:"datetime_max"`
}

type asCourierEDD struct {
	Date string `json:"estimated_delivery_date"`
	Min  string `json:"estimated_delivery_date_min"`
	Max  string `json:"estimated_delivery_date_max"`
}

type asTracking struct {
	ID                           string         `json:"id"`
	Slug                         string         `json:"slug"`
	Tag                          string         `json:"tag"`
	CourierTrackingLink          string         `json:"courier_tracking_link"`
	Checkpoints                  []asCheckpoint `json:"checkpoints"`
	LatestEstimatedDelivery      *asEDD         `json:"latest_estimated_delivery"`
	CourierEstimatedDeliveryDate *asCourierEDD  `json:"courier_estimated_delivery_date"`
}

// do sends one request and answers the HTTP status, the meta code and the
// data. Every transport failure is ErrUnavailable: the url.Error that
// net/http returns holds the request URL, which may hold a code.
func (a *AfterShip) do(ctx context.Context, method, path string, body any) (int, int, json.RawMessage, error) {
	base := a.Base
	if base == "" {
		base = "https://api.aftership.com"
	}
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, 0, nil, ErrUnavailable
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, base+afterShipVersion+path, rd)
	if err != nil {
		return 0, 0, nil, ErrUnavailable
	}
	req.Header.Set("as-api-key", a.Key)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	c := a.Client
	if c == nil {
		c = &http.Client{Timeout: 10 * time.Second}
	}
	resp, err := c.Do(req)
	if err != nil {
		return 0, 0, nil, ErrUnavailable
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return 0, 0, nil, ErrUnavailable
	}
	var env asEnvelope
	if err := json.Unmarshal(raw, &env); err != nil {
		return resp.StatusCode, 0, nil, ErrUnavailable
	}
	return resp.StatusCode, env.Meta.Code, env.Data, nil
}

// Register implements Provider.
func (a *AfterShip) Register(ctx context.Context, code, carrier string) (Result, error) {
	body := map[string]string{"tracking_number": code}
	if slug := carrierSlugs[carrier]; slug != "" {
		body["slug"] = slug
	}
	status, meta, data, err := a.do(ctx, http.MethodPost, "/trackings", body)
	if err != nil {
		return Result{}, err
	}
	switch {
	case status/100 == 2:
		return parseTracking(data)
	case meta == asExists:
		// Registered before (a row lost, or two requests at once): find it.
		return a.find(ctx, code, body["slug"])
	case meta == asSlugInvalid && body["slug"] != "":
		// The hint was wrong for this code: let AfterShip detect.
		return a.Register(ctx, code, "")
	case meta == asNumberInvalid || meta == asBadCourier || meta == asFormatInvalid || meta == asSlugInvalid:
		return Result{Status: NotFound}, nil
	}
	return Result{}, ErrUnavailable
}

// find looks a code up among the account's trackings.
func (a *AfterShip) find(ctx context.Context, code, slug string) (Result, error) {
	q := url.Values{"tracking_numbers": {code}}
	if slug != "" {
		q.Set("slug", slug)
	}
	status, _, data, err := a.do(ctx, http.MethodGet, "/trackings?"+q.Encode(), nil)
	if err != nil {
		return Result{}, err
	}
	if status/100 != 2 {
		return Result{}, ErrUnavailable
	}
	var list struct {
		Trackings []json.RawMessage `json:"trackings"`
	}
	if err := json.Unmarshal(data, &list); err != nil || len(list.Trackings) == 0 {
		return Result{}, ErrUnavailable
	}
	return parseTracking(list.Trackings[0])
}

// validID is AfterShip's id shape: letters, digits, '-' and '_'. Anything
// else never reaches a path.
func validID(id string) bool {
	if id == "" || len(id) > 64 {
		return false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

// Get implements Provider.
func (a *AfterShip) Get(ctx context.Context, id string) (Result, error) {
	if !validID(id) {
		return Result{}, ErrGone
	}
	status, meta, data, err := a.do(ctx, http.MethodGet, "/trackings/"+id, nil)
	if err != nil {
		return Result{}, err
	}
	switch {
	case status/100 == 2:
		return parseTracking(data)
	case meta == asDoesNotExist || status == http.StatusNotFound:
		return Result{}, ErrGone
	}
	return Result{}, ErrUnavailable
}

// Stop implements Provider: DELETE ends the tracking and removes it from
// the AfterShip account.
func (a *AfterShip) Stop(ctx context.Context, id string) error {
	if !validID(id) {
		return nil
	}
	status, meta, _, err := a.do(ctx, http.MethodDelete, "/trackings/"+id, nil)
	if err != nil {
		return err
	}
	if status/100 == 2 || meta == asDoesNotExist || status == http.StatusNotFound {
		return nil
	}
	return ErrUnavailable
}

// statusOfTag normalizes AfterShip's tag (the SDK's model.Tag; docs/decisions.md
// has the table and its reasons).
func statusOfTag(tag string, hasEvent bool) Status {
	switch tag {
	case "Pending", "InfoReceived":
		return Pending
	case "InTransit":
		return InTransit
	case "OutForDelivery":
		return OutForDelivery
	case "Delivered", "AvailableForPickup":
		return Delivered
	case "AttemptFail", "Exception":
		return Exception
	case "Expired":
		// No update for a long time: with events, something went wrong on
		// the way; with none, the carrier never knew the code.
		if hasEvent {
			return Exception
		}
		return NotFound
	}
	// A tag AfterShip adds later: the safest word is none.
	return Pending
}

func parseTracking(data json.RawMessage) (Result, error) {
	var t asTracking
	if err := json.Unmarshal(data, &t); err != nil || !validID(t.ID) {
		return Result{}, ErrUnavailable
	}
	r := Result{ID: t.ID, Carrier: slugCarriers[t.Slug], CarrierName: carrierNames[t.Slug]}
	if u, err := url.Parse(t.CourierTrackingLink); err == nil && u.Scheme == "https" && u.Host != "" && len(t.CourierTrackingLink) <= 2048 {
		r.TrackingURL = t.CourierTrackingLink
	}
	if n := len(t.Checkpoints); n > 0 {
		r.Last = eventOf(t.Checkpoints[n-1])
	}
	r.Status = statusOfTag(t.Tag, r.Last != nil)
	r.ETA = etaOf(t.LatestEstimatedDelivery, t.CourierEstimatedDeliveryDate)
	return r, nil
}

func eventOf(c asCheckpoint) *Event {
	at, ok := parseTime(c.CheckpointTime)
	text := clip(strings.TrimSpace(c.Message), 200)
	if !ok || text == "" {
		return nil
	}
	e := &Event{Text: text, At: at.UnixMilli()}
	var parts []string
	for _, p := range []string{c.City, c.State, c.CountryRegion} {
		if p = strings.TrimSpace(p); p != "" {
			parts = append(parts, p)
		}
	}
	place := strings.Join(parts, ", ")
	if place == "" {
		place = strings.TrimSpace(c.Location)
	}
	if place = clip(place, 100); place != "" {
		e.Place = &place
	}
	return e
}

func etaOf(latest *asEDD, courier *asCourierEDD) *ETA {
	var day, lo, hi string
	switch {
	case latest != nil && (latest.Datetime != "" || latest.DatetimeMin != ""):
		day, lo, hi = latest.Datetime, latest.DatetimeMin, latest.DatetimeMax
	case courier != nil && (courier.Date != "" || courier.Min != ""):
		day, lo, hi = courier.Date, courier.Min, courier.Max
	default:
		return nil
	}
	if day == "" {
		day = lo
	}
	if len(day) < 10 {
		return nil
	}
	if _, err := time.Parse("2006-01-02", day[:10]); err != nil {
		return nil
	}
	e := &ETA{Date: day[:10]}
	// A window only when both ends carry a time.
	if len(lo) > 10 && len(hi) > 10 {
		if f, ok := parseTime(lo); ok {
			if t, ok := parseTime(hi); ok && !t.Before(f) {
				fm, tm := f.UnixMilli(), t.UnixMilli()
				e.From, e.To = &fm, &tm
			}
		}
	}
	return e
}

// parseTime reads AfterShip's times: RFC 3339, or a local time with no
// zone (the carrier's), read as UTC.
func parseTime(s string) (time.Time, bool) {
	for _, layout := range []string{time.RFC3339, "2006-01-02T15:04:05"} {
		if t, err := time.Parse(layout, s); err == nil {
			return t, true
		}
	}
	return time.Time{}, false
}

// clip cuts s to at most n runes, on a rune boundary, and drops invalid UTF-8.
func clip(s string, n int) string {
	s = strings.ToValidUTF8(s, "")
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	r := []rune(s)
	return string(r[:n])
}
