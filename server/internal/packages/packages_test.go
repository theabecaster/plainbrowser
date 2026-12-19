package packages

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

var t0 = time.Date(2026, 12, 18, 15, 30, 0, 0, time.UTC)

func TestValidCode(t *testing.T) {
	for _, c := range []string{"1Z999AA10123456784", "RB123456785US", "940011189922385", "ABCDEF", strings.Repeat("9", 40)} {
		if !ValidCode(c) {
			t.Errorf("%s refused", c)
		}
	}
	for _, c := range []string{"", "ABCDE", strings.Repeat("9", 41), "1z999aa1012", "1Z 999AA101", "1Z-999AA101", "ÁBCDEFG", "ABC\x00DEF"} {
		if ValidCode(c) {
			t.Errorf("%q accepted", c)
		}
	}
}

func TestCodeKey(t *testing.T) {
	k1 := []byte(strings.Repeat("k", 32))
	k2 := []byte(strings.Repeat("j", 32))
	a, b := CodeKey(k1, "RB123456785US"), CodeKey(k1, "RB123456785US")
	if len(a) != 32 || string(a) != string(b) {
		t.Fatal("not a stable 32-byte key")
	}
	if string(a) == string(CodeKey(k1, "RB123456786US")) || string(a) == string(CodeKey(k2, "RB123456785US")) {
		t.Fatal("key collides across codes or rate keys")
	}
	if strings.Contains(string(a), "RB123456785US") {
		t.Fatal("key holds the code")
	}
}

// The fake is deterministic: the same code at the same time is the same
// answer, and its status follows the last-character rule of wire §16b.
func TestFakeDeterminism(t *testing.T) {
	f := &Fake{Now: func() time.Time { return t0 }}
	ctx := context.Background()
	want := map[string]Status{
		"1Z999AA10123456780": Pending, "1Z999AA10123456781": InTransit, "1Z999AA10123456782": InTransit,
		"1Z999AA10123456783": InTransit, "1Z999AA10123456784": OutForDelivery, "1Z999AA10123456785": Delivered,
		"1Z999AA10123456786": Delivered, "1Z999AA10123456787": Exception, "1Z999AA10123456788": NotFound,
		"1Z999AA10123456789": InTransit, "RB12345678ES0A": InTransit, "RB12345678ES0D": OutForDelivery,
		"RB12345678ES0J": Pending, "RB12345678ES0G": Exception, "RB12345678ES0E": Delivered,
	}
	for code, st := range want {
		a, err := f.Register(ctx, code, "")
		if err != nil {
			t.Fatal(err)
		}
		b, _ := f.Register(ctx, code, "")
		if !reflect.DeepEqual(a, b) {
			t.Fatalf("%s: two answers differ", code)
		}
		if a.Status != st {
			t.Errorf("%s: %s, want %s", code, a.Status, st)
		}
		if st == NotFound {
			if a.ID != "" {
				t.Errorf("%s: not found but registered", code)
			}
			continue
		}
		if strings.Contains(a.ID, code) {
			t.Errorf("%s: id holds the code", code)
		}
		g, err := f.Get(ctx, a.ID, code)
		if err != nil || !reflect.DeepEqual(a, g) {
			t.Errorf("%s: Get differs from Register: %v", code, err)
		}
		if strings.HasPrefix(code, "1Z") && a.Carrier != "ups" {
			t.Errorf("%s: carrier %q", code, a.Carrier)
		}
		if (a.Last == nil) != (st == NotFound) {
			t.Errorf("%s: event %v", code, a.Last)
		}
	}
	// A known carrier hint wins; an unknown one is dropped, never stored.
	if r, _ := f.Register(ctx, "RB123456785US", "post(US)"); r.Carrier != "post(US)" {
		t.Errorf("hint lost: %q", r.Carrier)
	}
	if r, _ := f.Register(ctx, "RB123456785US", "RB123456785US"); r.Carrier != "" || strings.Contains(r.ID, "RB123456785US") {
		t.Errorf("an unknown hint was kept: %+v", r)
	}
	if _, err := f.Get(ctx, "nonsense", ""); !errors.Is(err, ErrGone) {
		t.Errorf("bad id: %v", err)
	}
}

func TestStatusOfTag(t *testing.T) {
	cases := []struct {
		tag   string
		event bool
		want  Status
	}{
		{"Pending", false, Pending}, {"InfoReceived", true, Pending}, {"InTransit", true, InTransit},
		{"OutForDelivery", true, OutForDelivery}, {"AttemptFail", true, Exception}, {"Delivered", true, Delivered},
		{"AvailableForPickup", true, Delivered}, {"Exception", true, Exception}, {"Expired", true, Exception},
		{"Expired", false, NotFound}, {"SomethingNew", true, Pending}, {"", false, Pending},
	}
	for _, c := range cases {
		if got := statusOfTag(c.tag, c.event); got != c.want {
			t.Errorf("%s/%v: %s, want %s", c.tag, c.event, got, c.want)
		}
	}
}

const asTrackingJSON = `{"id":"5b74f4958776db0e00b6f5ed","tracking_number":"1Z999AA10123456784","slug":"ups","tag":"InTransit",
 "courier_tracking_link":"https://www.ups.com/track?tracknum=1Z999AA10123456784",
 "checkpoints":[
  {"checkpoint_time":"2026-12-17T08:00:00-05:00","city":"Hodgkins","state":"IL","country_region":"USA","message":"Arrived at facility"},
  {"checkpoint_time":"2026-12-18T04:10:00-05:00","city":"Louisville","state":"KY","country_region":"USA","message":"Departed from facility"}],
 "latest_estimated_delivery":{"type":"specific","source":"Carrier EDD","datetime":"2026-12-21","datetime_min":"2026-12-21T14:00:00-05:00","datetime_max":"2026-12-21T18:00:00-05:00"}}`

func TestParseTracking(t *testing.T) {
	r, err := parseTracking(json.RawMessage(asTrackingJSON))
	if err != nil {
		t.Fatal(err)
	}
	if r.ID != "5b74f4958776db0e00b6f5ed" || r.Status != InTransit || r.Carrier != "ups" || r.CarrierName != "UPS" ||
		r.TrackingURL != "https://www.ups.com/track?tracknum=1Z999AA10123456784" {
		t.Fatalf("%+v", r)
	}
	at, _ := time.Parse(time.RFC3339, "2026-12-18T04:10:00-05:00")
	if r.Last == nil || r.Last.Text != "Departed from facility" || r.Last.At != at.UnixMilli() || r.Last.Place == nil || *r.Last.Place != "Louisville, KY, USA" {
		t.Fatalf("event %+v", r.Last)
	}
	from, _ := time.Parse(time.RFC3339, "2026-12-21T14:00:00-05:00")
	if r.ETA == nil || r.ETA.Date != "2026-12-21" || r.ETA.From == nil || *r.ETA.From != from.UnixMilli() || r.ETA.To == nil || *r.ETA.To <= *r.ETA.From {
		t.Fatalf("eta %+v", r.ETA)
	}
	// A date only, from the carrier's own estimate; a time with no zone; an
	// unknown slug; a link that is not https.
	r, err = parseTracking(json.RawMessage(`{"id":"abc","slug":"some-post","tag":"OutForDelivery","courier_tracking_link":"http://x.example/1",
		"checkpoints":[{"checkpoint_time":"2026-12-18T09:00:00","location":"MADRID","message":"En reparto"}],
		"courier_estimated_delivery_date":{"estimated_delivery_date":"2026-12-18"}}`))
	if err != nil {
		t.Fatal(err)
	}
	if r.Carrier != "" || r.CarrierName != "" || r.TrackingURL != "" || r.Status != OutForDelivery {
		t.Fatalf("%+v", r)
	}
	if r.Last == nil || r.Last.At != time.Date(2026, 12, 18, 9, 0, 0, 0, time.UTC).UnixMilli() || *r.Last.Place != "MADRID" {
		t.Fatalf("event %+v", r.Last)
	}
	if r.ETA == nil || r.ETA.Date != "2026-12-18" || r.ETA.From != nil {
		t.Fatalf("eta %+v", r.ETA)
	}
	// Long text is cut on a rune boundary.
	long := strings.Repeat("é", 300)
	e := eventOf(asCheckpoint{CheckpointTime: "2026-12-18T09:00:00Z", Message: long})
	if e == nil || len([]rune(e.Text)) != 200 || e.Place != nil {
		t.Fatalf("%+v", e)
	}
	if _, err := parseTracking(json.RawMessage(`{"id":"../x"}`)); !errors.Is(err, ErrUnavailable) {
		t.Fatal("a bad id was accepted")
	}
}

// fakeAfterShip is a local AfterShip with one tracking.
type fakeAfterShip struct {
	mu      sync.Mutex
	exists  map[string]bool // tracking numbers registered
	deleted []string
	down    bool
	keys    []string
	urls    []string
}

func (f *fakeAfterShip) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.keys = append(f.keys, r.Header.Get("as-api-key"))
	f.urls = append(f.urls, r.URL.String())
	write := func(status, meta int, data string) {
		w.WriteHeader(status)
		_, _ = io.WriteString(w, `{"meta":{"code":`+itoa(meta)+`,"message":"tracking 1Z999AA10123456784 failed"},"data":`+data+`}`)
	}
	if f.down {
		write(503, 503, "{}")
		return
	}
	const p = "/tracking/2026-07/trackings"
	switch {
	case r.Method == "POST" && r.URL.Path == p:
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		n := body["tracking_number"]
		switch {
		case n == "BADBAD1":
			write(400, 4005, "{}")
		case body["slug"] == "estafeta" && n == "WRONGSLUG1":
			write(400, 4010, "{}")
		case f.exists[n]:
			write(400, 4003, "{}")
		default:
			f.exists[n] = true
			write(201, 201, asTrackingJSON)
		}
	case r.Method == "GET" && r.URL.Path == p:
		if f.exists[r.URL.Query().Get("tracking_numbers")] {
			write(200, 200, `{"trackings":[`+asTrackingJSON+`]}`)
		} else {
			write(200, 200, `{"trackings":[]}`)
		}
	case r.Method == "GET" && r.URL.Path == p+"/5b74f4958776db0e00b6f5ed":
		write(200, 200, asTrackingJSON)
	case r.Method == "DELETE" && strings.HasPrefix(r.URL.Path, p+"/"):
		f.deleted = append(f.deleted, strings.TrimPrefix(r.URL.Path, p+"/"))
		if strings.HasSuffix(r.URL.Path, "gone") {
			write(404, 4004, "{}")
			return
		}
		write(200, 200, `{}`)
	default:
		write(404, 4004, "{}")
	}
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

func TestAfterShip(t *testing.T) {
	fa := &fakeAfterShip{exists: map[string]bool{}}
	srv := httptest.NewServer(fa)
	defer srv.Close()
	a := &AfterShip{Key: "test-key", Base: srv.URL}
	ctx := context.Background()
	r, err := a.Register(ctx, "1Z999AA10123456784", "ups")
	if err != nil || r.ID != "5b74f4958776db0e00b6f5ed" || r.Status != InTransit {
		t.Fatalf("%+v %v", r, err)
	}
	// Already there: found by number.
	r, err = a.Register(ctx, "1Z999AA10123456784", "ups")
	if err != nil || r.ID != "5b74f4958776db0e00b6f5ed" {
		t.Fatalf("exists: %+v %v", r, err)
	}
	// Invalid: not found, nothing registered, no error.
	r, err = a.Register(ctx, "BADBAD1", "")
	if err != nil || r.Status != NotFound || r.ID != "" {
		t.Fatalf("invalid: %+v %v", r, err)
	}
	// A wrong hint: AfterShip detects without it.
	r, err = a.Register(ctx, "WRONGSLUG1", "estafeta")
	if err != nil || r.ID == "" {
		t.Fatalf("wrong slug: %+v %v", r, err)
	}
	if _, err := a.Get(ctx, "5b74f4958776db0e00b6f5ed", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Get(ctx, "unknownid", ""); !errors.Is(err, ErrGone) {
		t.Fatalf("gone: %v", err)
	}
	if _, err := a.Get(ctx, "../../etc", ""); !errors.Is(err, ErrGone) {
		t.Fatalf("path id: %v", err)
	}
	if err := a.Stop(ctx, "5b74f4958776db0e00b6f5ed", ""); err != nil {
		t.Fatal(err)
	}
	if err := a.Stop(ctx, "gone", ""); err != nil {
		t.Fatalf("stop of a gone tracking: %v", err)
	}
	for _, k := range fa.keys {
		if k != "test-key" {
			t.Fatalf("key header %q", k)
		}
	}
	// Down: every error is the bare sentinel, never the code or the URL.
	fa.down = true
	for _, err := range []error{
		func() error { _, err := a.Register(ctx, "1Z999AA10123456784", ""); return err }(),
		func() error { _, err := a.Get(ctx, "5b74f4958776db0e00b6f5ed", ""); return err }(),
		a.Stop(ctx, "5b74f4958776db0e00b6f5ed", ""),
	} {
		if err != ErrUnavailable {
			t.Fatalf("down: %v", err)
		}
	}
	// Unreachable: net/http's error holds the URL; ours must not.
	b := &AfterShip{Key: "k", Base: "http://127.0.0.1:1"}
	_, err = b.find(ctx, "1Z999AA10123456784", "")
	if err != ErrUnavailable || strings.Contains(err.Error(), "1Z999") {
		t.Fatalf("unreachable: %v", err)
	}
}

// A carrier's link or words may hold the code: the stored entry never does,
// and the answer puts it back.
func TestScrub(t *testing.T) {
	code := "1Z999AA10123456784"
	url := "https://www.ups.com/track?tracknum=" + strings.ToLower(code) + "&x=" + code
	place := "Hub " + code
	e := stored{Status: InTransit, TrackingURL: &url, LastEvent: &Event{Text: "Label " + code + " scanned", Place: &place, At: 1}}
	sc := scrubbed(e, code)
	raw, _ := json.Marshal(sc)
	if strings.Contains(strings.ToLower(string(raw)), strings.ToLower(code)) {
		t.Fatalf("scrubbed entry holds the code: %s", raw)
	}
	if *e.TrackingURL != url || e.LastEvent.Text != "Label "+code+" scanned" {
		t.Fatal("scrubbing changed the original")
	}
	back := restored(sc, code)
	if *back.TrackingURL != "https://www.ups.com/track?tracknum="+code+"&x="+code || back.LastEvent.Text != "Label "+code+" scanned" || *back.LastEvent.Place != place {
		t.Fatalf("restored: %v %v", *back.TrackingURL, back.LastEvent)
	}
	if scrub("no code here", code) != "no code here" || scrub("", code) != "" {
		t.Fatal("scrub changed text without the code")
	}
}

// tracking_url is kept only on the carrier's own domains (owner, 2026-12-18).
func TestCarrierURL(t *testing.T) {
	keep := map[string]string{
		"ups":        "https://www.ups.com/track?tracknum=1Z",
		"usps":       "https://tools.usps.com/go/TrackConfirmAction?tLabels=9400",
		"correos":    "https://www.correos.es/es/es/herramientas/localizador/envios/detalle?tracking-number=PQ",
		"correosMX":  "https://www.correosdemexico.gob.mx/x",
		"canadaPost": "https://www.canadapost-postescanada.ca/track-reperage/en",
	}
	for c, u := range keep {
		if carrierURL(c, u) != u {
			t.Errorf("%s: %s dropped", c, u)
		}
	}
	drop := []struct{ c, u string }{
		{"ups", "https://track.aftership.com/ups/1Z"},
		{"ups", "https://aftership.com/track?ups.com"},
		{"ups", "https://ups.com.evil.example/x"},
		{"ups", "https://evilups.com/x"},
		{"ups", "http://www.ups.com/track"},
		{"ups", "https://user@www.ups.com/track"},
		{"ups", "https://www.ups.com:8443/track"},
		{"fedex", "https://www.ups.com/track"},
		{"", "https://www.ups.com/track"},
		{"post(ES)", "https://www.correos.es/x"},
		{"ups", ""},
	}
	for _, d := range drop {
		if carrierURL(d.c, d.u) != "" {
			t.Errorf("%s: %s kept", d.c, d.u)
		}
	}
	// AfterShip's link to its own page is left out of the result.
	r, err := parseTracking(json.RawMessage(`{"id":"abc","slug":"ups","tag":"InTransit","courier_tracking_link":"https://track.aftership.com/ups/1Z9"}`))
	if err != nil || r.TrackingURL != "" {
		t.Fatalf("%+v %v", r, err)
	}
}
