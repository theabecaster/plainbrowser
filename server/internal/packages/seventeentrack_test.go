package packages

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

func TestStatusOf17(t *testing.T) {
	for in, want := range map[string]Status{
		"InfoReceived": Pending, "InTransit": InTransit, "OutForDelivery": OutForDelivery,
		"Delivered": Delivered, "AvailableForPickup": Delivered,
		"DeliveryFailure": Exception, "Exception": Exception, "NotFound": NotFound,
		"": Pending, "SomethingNew": Pending,
	} {
		if got := statusOf17(in, false); got != want {
			t.Errorf("%q: %s, want %s", in, got, want)
		}
	}
	if statusOf17("Expired", true) != Exception || statusOf17("Expired", false) != NotFound {
		t.Error("Expired")
	}
}

func TestParseTrackInfo(t *testing.T) {
	raw := `{"number":"1Z999AA10123456784","carrier":100002,"track_info":{
		"latest_status":{"status":"OutForDelivery","sub_status":"OutForDelivery_Other"},
		"latest_event":{"time_iso":"2026-12-18T08:10:00-05:00","time_utc":"2026-12-18T13:10:00Z",
			"description":"Out For Delivery Today","location":"ATLANTA, GA, US",
			"address":{"country":"US","state":"GA","city":"ATLANTA"}},
		"time_metrics":{"estimated_delivery_date":{"source":"Official","from":"2026-12-18T09:00:00-05:00","to":"2026-12-18T13:00:00-05:00"}},
		"tracking":{"providers":[{"provider":{"key":100002,"name":"UPS","homepage":"https://www.ups.com"}}]}}}`
	var a stAccepted
	if err := json.Unmarshal([]byte(raw), &a); err != nil {
		t.Fatal(err)
	}
	r := parseTrackInfo(a)
	if r.ID != "100002" || r.Status != OutForDelivery || r.Carrier != "ups" || r.CarrierName != "UPS" || r.TrackingURL != "" {
		t.Fatalf("%+v", r)
	}
	if r.Last == nil || r.Last.Text != "Out For Delivery Today" || *r.Last.Place != "ATLANTA, GA, US" || r.Last.At != 1797599400000 {
		t.Fatalf("event %+v", r.Last)
	}
	if r.ETA == nil || r.ETA.Date != "2026-12-18" || r.ETA.From == nil || *r.ETA.To-*r.ETA.From != 4*3600*1000 {
		t.Fatalf("eta %+v", r.ETA)
	}
	// An unknown carrier keeps 17TRACK's name; no event leaves Last nil.
	a = stAccepted{Number: "X", Carrier: 190271, TrackInfo: &stTrackInfo{}}
	json.Unmarshal([]byte(`{"latest_status":{"status":"InTransit"},"tracking":{"providers":[{"provider":{"name":"Cainiao"}}]}}`), a.TrackInfo)
	if r := parseTrackInfo(a); r.Carrier != "" || r.CarrierName != "Cainiao" || r.Status != InTransit || r.Last != nil || r.ETA != nil {
		t.Fatalf("%+v", r)
	}
}

// fake17 plays 17TRACK's v2.4 API: one registered record per number.
type fake17 struct {
	mu      sync.Mutex
	key     string
	records map[string]int // number -> carrier
	stopped map[string]bool
	calls   []string
	bodies  []string
	status  int // HTTP status to answer, 0 = 200
	noInfo  bool
}

func (f *fake17) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	op := strings.TrimPrefix(r.URL.Path, "/track/v2.4/")
	f.calls = append(f.calls, op)
	b, _ := io.ReadAll(r.Body)
	f.bodies = append(f.bodies, string(b))
	if r.Method != http.MethodPost || r.Header.Get("17token") != f.key {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	if f.status != 0 {
		w.WriteHeader(f.status)
		return
	}
	var items []stItem
	if json.Unmarshal(b, &items) != nil || len(items) != 1 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	it := items[0]
	reject := func(code int, carrier int) {
		json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"accepted": []any{},
			"rejected": []any{map[string]any{"number": it.Number, "carrier": carrier, "error": map[string]any{"code": code, "message": "no " + it.Number}}}}})
	}
	accept := func(v any) {
		json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"accepted": []any{v}, "rejected": []any{}}})
	}
	carrier, ok := f.records[it.Number]
	switch op {
	case "register":
		switch {
		case ok:
			reject(stAlreadyRegistered, carrier)
		case strings.HasPrefix(it.Number, "BAD"):
			reject(stNoCarrier, 0)
		case it.Carrier == 21051 && !strings.HasSuffix(it.Number, "US"):
			reject(stCarrierIncorrect, it.Carrier)
		default:
			if it.Carrier == 0 {
				it.Carrier = 100002
			}
			f.records[it.Number] = it.Carrier
			accept(map[string]any{"origin": 1, "number": it.Number, "carrier": it.Carrier})
		}
	case "gettrackinfo":
		switch {
		case !ok:
			reject(stNotRegistered, 0)
		case f.noInfo:
			reject(stNoInfoYet, carrier)
		default:
			accept(map[string]any{"number": it.Number, "carrier": carrier, "track_info": map[string]any{
				"latest_status": map[string]any{"status": "Delivered"},
				"latest_event":  map[string]any{"time_utc": "2026-12-18T13:10:00Z", "description": "Delivered " + it.Number},
			}})
		}
	case "stoptrack":
		switch {
		case !ok:
			reject(stNotRegistered, 0)
		case f.stopped[it.Number]:
			reject(stNotTracking, carrier)
		default:
			f.stopped[it.Number] = true
			accept(map[string]any{"number": it.Number, "carrier": carrier})
		}
	case "deletetrack":
		if !ok {
			reject(stNotRegistered, 0)
			return
		}
		delete(f.records, it.Number)
		accept(map[string]any{"number": it.Number, "carrier": carrier})
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func TestSeventeenTrack(t *testing.T) {
	ctx := context.Background()
	f := &fake17{key: "k17", records: map[string]int{}, stopped: map[string]bool{}}
	srv := httptest.NewServer(f)
	defer srv.Close()
	s := &SeventeenTrack{Key: "k17", Base: srv.URL}

	// Register with a hint: the carrier code goes along, the id is it.
	r, err := s.Register(ctx, "1Z999AA10123456784", "ups")
	if err != nil || r.ID != "100002" || r.Status != Pending || r.Carrier != "ups" {
		t.Fatalf("register: %+v %v", r, err)
	}
	if !strings.Contains(f.bodies[0], `"carrier":100002`) {
		t.Fatalf("hint not sent: %s", f.bodies[0])
	}
	// Again: already registered reads the record.
	if r, err := s.Register(ctx, "1Z999AA10123456784", ""); err != nil || r.Status != Delivered {
		t.Fatalf("re-register: %+v %v", r, err)
	}
	// A wrong hint retries without one.
	if r, err := s.Register(ctx, "9400111899223", "usps"); err != nil || r.ID != "100002" {
		t.Fatalf("wrong hint: %+v %v", r, err)
	}
	// Undetectable: not found, nothing registered.
	if r, err := s.Register(ctx, "BADCODE123", ""); err != nil || r.Status != NotFound || r.ID != "" {
		t.Fatalf("bad: %+v %v", r, err)
	}
	// Get by code and carrier.
	g, err := s.Get(ctx, "100002", "1Z999AA10123456784")
	if err != nil || g.Status != Delivered || g.Last == nil {
		t.Fatalf("get: %+v %v", g, err)
	}
	if _, err := s.Get(ctx, "100002", "NEVERREGISTERED"); !errors.Is(err, ErrGone) {
		t.Fatalf("unregistered: %v", err)
	}
	if _, err := s.Get(ctx, "100002", ""); !errors.Is(err, ErrGone) {
		t.Fatalf("no code: %v", err)
	}
	if _, err := s.Get(ctx, "../x", "1Z999AA10123456784"); !errors.Is(err, ErrGone) {
		t.Fatalf("bad id: %v", err)
	}
	f.noInfo = true
	if g, err := s.Get(ctx, "100002", "1Z999AA10123456784"); err != nil || g.Status != Pending || g.ID != "100002" {
		t.Fatalf("no info yet: %+v %v", g, err)
	}
	f.noInfo = false
	// Stop: stoptrack, then deletetrack; twice is fine; no code can't.
	n := len(f.calls)
	if err := s.Stop(ctx, "100002", "1Z999AA10123456784"); err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(f.calls[n:], ","); got != "stoptrack,deletetrack" {
		t.Fatalf("stop calls %s", got)
	}
	if _, ok := f.records["1Z999AA10123456784"]; ok {
		t.Fatal("record kept")
	}
	if err := s.Stop(ctx, "100002", "1Z999AA10123456784"); err != nil {
		t.Fatalf("stop twice: %v", err)
	}
	if err := s.Stop(ctx, "100002", ""); !errors.Is(err, ErrNeedsCode) {
		t.Fatalf("stop without code: %v", err)
	}
	// Failures are ErrUnavailable and never carry the code or the key.
	for _, st := range []int{http.StatusUnauthorized, http.StatusTooManyRequests, http.StatusInternalServerError} {
		f.status = st
		for _, err := range []error{
			func() error { _, err := s.Register(ctx, "SECRETCODE99", ""); return err }(),
			func() error { _, err := s.Get(ctx, "100002", "SECRETCODE99"); return err }(),
			s.Stop(ctx, "100002", "SECRETCODE99"),
		} {
			if !errors.Is(err, ErrUnavailable) || strings.Contains(err.Error(), "SECRETCODE99") || strings.Contains(err.Error(), "k17") {
				t.Fatalf("%d: %v", st, err)
			}
		}
	}
	f.status = 0
	bad := &SeventeenTrack{Key: "wrong", Base: srv.URL}
	if _, err := bad.Register(ctx, "1Z999AA10123456784", ""); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("bad key: %v", err)
	}
	down := &SeventeenTrack{Key: "k17", Base: "http://127.0.0.1:1"}
	if _, err := down.Get(ctx, "100002", "SECRETCODE99"); !errors.Is(err, ErrUnavailable) || strings.Contains(err.Error(), "SECRETCODE99") {
		t.Fatalf("down: %v", err)
	}
}
