package packages

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// SeventeenTrack is the default provider (owner, 2026-12-18, on cost):
// 17TRACK's Tracking API v2.4 (https://plus.17track.net/docs). Every call is
// POST https://api.17track.net/track/v2.4/<op> with the key in the `17token`
// header and a JSON array of {number, carrier} items; every answer is
// {"code": 0, "data": {"accepted": [...], "rejected": [...]}}.
//
// 17TRACK looks trackings up by number, so Get and Stop take the code from
// the request (never stored). The id the server keeps is 17TRACK's numeric
// carrier code, which with the number names 17TRACK's record. The sweep has
// no code: Stop answers ErrNeedsCode, and 17TRACK's own lifecycle ends the
// tracking (30 days without an event, 15 days after delivery; stopped
// records are deleted after 90 days).
//
// Never the Real-time API: it costs quota per call.
type SeventeenTrack struct {
	// Key is PLAIN_PACKAGES_API_KEY.
	Key string
	// Base is the API origin; "" is https://api.17track.net. Tests point it
	// at a local server.
	Base string
	// Client is the HTTP client; nil is one with a 10 s timeout.
	Client *http.Client

	// 17TRACK allows 3 requests a second per endpoint.
	mu   sync.Mutex
	next map[string]time.Time
}

// SeventeenTrackName is the provider name 17TRACK rows carry.
const SeventeenTrackName = "17track"

const seventeenTrackPath = "/track/v2.4/"

// Name implements Provider.
func (s *SeventeenTrack) Name() string { return SeventeenTrackName }

// seventeenCarriers maps Plain's carrier ids to 17TRACK's carrier codes (its
// carrier list, https://res.17track.net/asset/carrier/info/apicarrier.all.json,
// read 2026-12-18). USPS costs 5 quota a code (a "special channel").
var seventeenCarriers = map[string]int{
	"ups":        100002,
	"usps":       21051,
	"fedex":      100003,
	"dhl":        100001,
	"amazon":     100308, // Amazon Shipping + Amazon MCF (US); TBA codes are expected to be not found
	"correos":    19181,
	"correosMX":  13141, // "Mexico Post"
	"estafeta":   100139,
	"canadaPost": 3041,
}

var seventeenNames = map[string]string{
	"ups": "UPS", "usps": "USPS", "fedex": "FedEx", "dhl": "DHL", "amazon": "Amazon",
	"correos": "Correos", "correosMX": "Correos de México", "estafeta": "Estafeta", "canadaPost": "Canada Post",
}

var seventeenIDs = func() map[int]string {
	m := make(map[int]string, len(seventeenCarriers))
	for id, c := range seventeenCarriers {
		m[c] = id
	}
	return m
}()

// 17TRACK's error codes this provider acts on (its "HTTP & Error Codes" guide).
const (
	stAlreadyRegistered = -18019901
	stNotRegistered     = -18019902
	stNoCarrier         = -18019903
	stNoInfoYet         = -18019909
	stCarrierIncorrect  = -18019910
	stCantRegister      = -18019911
	stNotTracking       = -18019906 // stop of a number not being tracked
	stValueInvalid      = -18010011
	stFormatInvalid     = -18010012
	stFieldInvalid      = -18010015
)

type stItem struct {
	Number  string `json:"number"`
	Carrier int    `json:"carrier,omitempty"`
}

type stError struct {
	Code int `json:"code"`
}

type stAddress struct {
	Country string `json:"country"`
	State   string `json:"state"`
	City    string `json:"city"`
}

type stEvent struct {
	TimeISO     string     `json:"time_iso"`
	TimeUTC     string     `json:"time_utc"`
	Description string     `json:"description"`
	Location    string     `json:"location"`
	Address     *stAddress `json:"address"`
}

type stTrackInfo struct {
	LatestStatus *struct {
		Status string `json:"status"`
	} `json:"latest_status"`
	LatestEvent *stEvent `json:"latest_event"`
	TimeMetrics *struct {
		EstimatedDeliveryDate *struct {
			From string `json:"from"`
			To   string `json:"to"`
		} `json:"estimated_delivery_date"`
	} `json:"time_metrics"`
	Tracking *struct {
		Providers []struct {
			Provider struct {
				Name string `json:"name"`
			} `json:"provider"`
		} `json:"providers"`
	} `json:"tracking"`
}

type stAccepted struct {
	Number    string       `json:"number"`
	Carrier   int          `json:"carrier"`
	TrackInfo *stTrackInfo `json:"track_info"`
}

type stRejected struct {
	Number  string  `json:"number"`
	Carrier int     `json:"carrier"`
	Error   stError `json:"error"`
}

type stAnswer struct {
	Code int `json:"code"`
	Data struct {
		Accepted []stAccepted `json:"accepted"`
		Rejected []stRejected `json:"rejected"`
		Errors   []stError    `json:"errors"`
	} `json:"data"`
}

// pace keeps each endpoint under 3 requests a second in this process.
func (s *SeventeenTrack) pace(ctx context.Context, op string) error {
	s.mu.Lock()
	if s.next == nil {
		s.next = map[string]time.Time{}
	}
	now := time.Now()
	at := s.next[op]
	if at.Before(now) {
		at = now
	}
	s.next[op] = at.Add(350 * time.Millisecond)
	s.mu.Unlock()
	if wait := time.Until(at); wait > 0 {
		t := time.NewTimer(wait)
		defer t.Stop()
		select {
		case <-ctx.Done():
			return ErrUnavailable
		case <-t.C:
		}
	}
	return nil
}

// call posts one item to op. Every transport or envelope failure is
// ErrUnavailable with no detail: the body and 17TRACK's messages may hold
// the code.
func (s *SeventeenTrack) call(ctx context.Context, op string, item stItem) (stAnswer, error) {
	var ans stAnswer
	if err := s.pace(ctx, op); err != nil {
		return ans, err
	}
	base := s.Base
	if base == "" {
		base = "https://api.17track.net"
	}
	b, err := json.Marshal([]stItem{item})
	if err != nil {
		return ans, ErrUnavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+seventeenTrackPath+op, bytes.NewReader(b))
	if err != nil {
		return ans, ErrUnavailable
	}
	req.Header.Set("17token", s.Key)
	req.Header.Set("Content-Type", "application/json")
	c := s.Client
	if c == nil {
		c = &http.Client{Timeout: 10 * time.Second}
	}
	resp, err := c.Do(req)
	if err != nil {
		return ans, ErrUnavailable
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil || resp.StatusCode != http.StatusOK {
		return ans, ErrUnavailable
	}
	if err := json.Unmarshal(raw, &ans); err != nil || ans.Code != 0 || len(ans.Data.Errors) > 0 {
		return ans, ErrUnavailable
	}
	return ans, nil
}

// rejected answers the error code of the item's rejection, or 0.
func (a stAnswer) rejected() int {
	if len(a.Data.Rejected) > 0 {
		return a.Data.Rejected[0].Error.Code
	}
	return 0
}

// Register implements Provider: 1 quota (5 for USPS). 17TRACK fetches the
// first result after registering (seconds, at times minutes), so the answer
// is pending until Get sees it.
func (s *SeventeenTrack) Register(ctx context.Context, code, carrier string) (Result, error) {
	item := stItem{Number: code, Carrier: seventeenCarriers[carrier]}
	ans, err := s.call(ctx, "register", item)
	if err != nil {
		return Result{}, err
	}
	switch rc := ans.rejected(); {
	case len(ans.Data.Accepted) > 0:
		return s.pendingOf(ans.Data.Accepted[0].Carrier), nil
	case rc == stAlreadyRegistered:
		// Registered before (a row lost, or a forget whose stop failed):
		// read what 17TRACK has.
		return s.Get(ctx, "", code)
	case rc == stCarrierIncorrect && item.Carrier != 0:
		// The hint was wrong for this code: let 17TRACK detect.
		return s.Register(ctx, code, "")
	case rc == stNoCarrier || rc == stCantRegister || rc == stValueInvalid || rc == stFormatInvalid || rc == stFieldInvalid || rc == stCarrierIncorrect:
		return Result{Status: NotFound, Carrier: carrier}, nil
	}
	// Quota spent (-18019907, -18019908), a key problem, or a code unknown
	// to this build: nothing registered, try later.
	return Result{}, ErrUnavailable
}

func (s *SeventeenTrack) pendingOf(carrier int) Result {
	id := seventeenIDs[carrier]
	return Result{ID: strconv.Itoa(carrier), Status: Pending, Carrier: id, CarrierName: seventeenNames[id]}
}

// Get implements Provider. id is 17TRACK's carrier code ("" to let 17TRACK
// find the record by number alone).
func (s *SeventeenTrack) Get(ctx context.Context, id, code string) (Result, error) {
	if code == "" {
		return Result{}, ErrGone
	}
	item := stItem{Number: code}
	if id != "" {
		n, err := strconv.Atoi(id)
		if err != nil || n <= 0 {
			return Result{}, ErrGone
		}
		item.Carrier = n
	}
	ans, err := s.call(ctx, "gettrackinfo", item)
	if err != nil {
		return Result{}, err
	}
	switch rc := ans.rejected(); {
	case len(ans.Data.Accepted) > 0:
		return parseTrackInfo(ans.Data.Accepted[0]), nil
	case rc == stNotRegistered:
		return Result{}, ErrGone
	case rc == stNoInfoYet:
		// Registered, first result not in yet.
		if n := ans.Data.Rejected[0].Carrier; item.Carrier == 0 && n > 0 {
			return s.pendingOf(n), nil
		}
		if item.Carrier > 0 {
			return s.pendingOf(item.Carrier), nil
		}
	}
	return Result{}, ErrUnavailable
}

// Stop implements Provider: stoptrack, then deletetrack (so the record
// leaves the account at once). Without the code it can't: ErrNeedsCode.
func (s *SeventeenTrack) Stop(ctx context.Context, id, code string) error {
	if code == "" {
		return ErrNeedsCode
	}
	item := stItem{Number: code}
	if n, err := strconv.Atoi(id); err == nil && n > 0 {
		item.Carrier = n
	}
	ans, err := s.call(ctx, "stoptrack", item)
	if err != nil {
		return err
	}
	if rc := ans.rejected(); rc != 0 && rc != stNotTracking && rc != stNotRegistered {
		return ErrUnavailable
	}
	ans, err = s.call(ctx, "deletetrack", item)
	if err != nil {
		return err
	}
	if rc := ans.rejected(); rc != 0 && rc != stNotRegistered {
		return ErrUnavailable
	}
	return nil
}

// statusOf17 normalizes 17TRACK's main status (its "Reference Data &
// Statuses" guide; docs/decisions.md has the table and its reasons).
func statusOf17(status string, hasEvent bool) Status {
	switch status {
	case "InfoReceived":
		return Pending
	case "InTransit":
		return InTransit
	case "OutForDelivery":
		return OutForDelivery
	case "Delivered", "AvailableForPickup":
		return Delivered
	case "DeliveryFailure", "Exception":
		return Exception
	case "NotFound":
		return NotFound
	case "Expired":
		if hasEvent {
			return Exception
		}
		return NotFound
	}
	// No status yet, or one 17TRACK adds later: no word.
	return Pending
}

func parseTrackInfo(a stAccepted) Result {
	id := seventeenIDs[a.Carrier]
	r := Result{ID: strconv.Itoa(a.Carrier), Carrier: id, CarrierName: seventeenNames[id]}
	ti := a.TrackInfo
	if ti == nil {
		r.Status = Pending
		return r
	}
	if r.CarrierName == "" && ti.Tracking != nil && len(ti.Tracking.Providers) > 0 {
		r.CarrierName = clip(strings.TrimSpace(ti.Tracking.Providers[0].Provider.Name), 60)
	}
	if ti.LatestEvent != nil {
		r.Last = event17(*ti.LatestEvent)
	}
	status := ""
	if ti.LatestStatus != nil {
		status = ti.LatestStatus.Status
	}
	r.Status = statusOf17(status, r.Last != nil)
	if ti.TimeMetrics != nil && ti.TimeMetrics.EstimatedDeliveryDate != nil {
		e := ti.TimeMetrics.EstimatedDeliveryDate
		r.ETA = eta17(e.From, e.To)
	}
	return r
}

func event17(e stEvent) *Event {
	at, ok := parseTime(e.TimeUTC)
	if !ok {
		at, ok = parseTime(e.TimeISO)
	}
	text := clip(strings.TrimSpace(e.Description), 200)
	if !ok || text == "" {
		return nil
	}
	ev := &Event{Text: text, At: at.UnixMilli()}
	var parts []string
	if e.Address != nil {
		for _, p := range []string{e.Address.City, e.Address.State, e.Address.Country} {
			if p = strings.TrimSpace(p); p != "" {
				parts = append(parts, p)
			}
		}
	}
	place := strings.Join(parts, ", ")
	if place == "" {
		place = strings.TrimSpace(e.Location)
	}
	if place = clip(place, 100); place != "" {
		ev.Place = &place
	}
	return ev
}

// eta17 reads time_metrics.estimated_delivery_date: from and to are ISO
// times; the day is from's date as written (the carrier's local date when
// it carries an offset).
func eta17(from, to string) *ETA {
	day := from
	if day == "" {
		day = to
	}
	if len(day) < 10 {
		return nil
	}
	if _, err := time.Parse("2006-01-02", day[:10]); err != nil {
		return nil
	}
	e := &ETA{Date: day[:10]}
	if len(from) > 10 && len(to) > 10 && from != to {
		if f, ok := parseTime(from); ok {
			if t, ok := parseTime(to); ok && t.After(f) && t.Sub(f) <= 24*time.Hour {
				fm, tm := f.UnixMilli(), t.UnixMilli()
				e.From, e.To = &fm, &tm
			}
		}
	}
	return e
}
