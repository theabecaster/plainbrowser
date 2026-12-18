package packages

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"strings"
	"time"
)

// Fake is the deterministic provider of wire §16b "Without an aggregator
// key": the dev environment with no key, and the Go tests. The same code at
// the same time always gets the same answer, and no network is used. It is
// stateless: its tracking id holds the code's last character, the carrier
// and a hash, never the code.
type Fake struct {
	// Now is the clock the event and estimate times hang from.
	Now func() time.Time
	// Key keys the hash in the fake's ids (the app passes PLAIN_RATE_KEY),
	// so a stored id can't be tested against guessed codes. Nil: a fixed
	// test key.
	Key []byte
}

// fakeHint keeps a carrier hint only when it is one of Plain's ids, so the
// fake never stores what a client sent as a hint.
func fakeHint(c string) string {
	if _, ok := fakeNames[c]; ok {
		return c
	}
	if len(c) == 8 && strings.HasPrefix(c, "post(") && c[7] == ')' && c[5] >= 'A' && c[5] <= 'Z' && c[6] >= 'A' && c[6] <= 'Z' {
		return c
	}
	return ""
}

// FakeName is the provider name rows of the fake carry.
const FakeName = "fake"

// Name implements Provider.
func (f *Fake) Name() string { return FakeName }

// fakeStatus is the status rule of wire §16b: the last character, a letter
// counting as its position in the alphabet mod 10 (A = 1).
func fakeStatus(last byte) Status {
	d := int(last - '0')
	if last >= 'A' && last <= 'Z' {
		d = int(last-'A'+1) % 10
	}
	switch d {
	case 0:
		return Pending
	case 4:
		return OutForDelivery
	case 5, 6:
		return Delivered
	case 7:
		return Exception
	case 8:
		return NotFound
	default:
		return InTransit
	}
}

var fakePlaces = []string{"Louisville, KY, US", "Memphis, TN, US", "Madrid, MD, ES", "Ciudad de México, CMX, MX", "Toronto, ON, CA"}

var fakeTexts = map[Status]string{
	Pending:        "Shipment information received",
	InTransit:      "Departed from facility",
	OutForDelivery: "Out for delivery",
	Delivered:      "Delivered, front door",
	Exception:      "Delivery attempted, no one available",
}

// Register implements Provider.
func (f *Fake) Register(_ context.Context, code, carrier string) (Result, error) {
	if len(code) == 0 {
		return Result{Status: NotFound}, nil
	}
	carrier = fakeHint(carrier)
	if carrier == "" && strings.HasPrefix(code, "1Z") {
		carrier = "ups"
	}
	key := f.Key
	if key == nil {
		key = []byte("plain.packages.fake.test-key.v1")
	}
	m := hmac.New(sha256.New, key)
	m.Write([]byte("plain.packages.fake.v1\x00" + code))
	sum := m.Sum(nil)
	st := fakeStatus(code[len(code)-1])
	if st == NotFound {
		// As an aggregator that refuses a code: nothing registered.
		return Result{Status: NotFound, Carrier: carrier}, nil
	}
	id := string(code[len(code)-1]) + "." + carrier + "." + hex.EncodeToString(sum[:12])
	return f.Get(context.Background(), id)
}

// Get implements Provider.
func (f *Fake) Get(_ context.Context, id string) (Result, error) {
	parts := strings.SplitN(id, ".", 3)
	if len(parts) != 3 || len(parts[0]) != 1 || len(parts[2]) != 24 {
		return Result{}, ErrGone
	}
	h, err := hex.DecodeString(parts[2])
	if err != nil {
		return Result{}, ErrGone
	}
	n := binary.BigEndian.Uint64(h[:8])
	st := fakeStatus(parts[0][0])
	now := f.Now().UTC()
	r := Result{ID: id, Status: st, Carrier: parts[1]}
	if r.Carrier != "" {
		r.CarrierName = fakeNames[r.Carrier]
		r.TrackingURL = "https://carrier.example/track/" + parts[2]
	}
	if text, ok := fakeTexts[st]; ok {
		place := fakePlaces[n%uint64(len(fakePlaces))]
		at := now.Truncate(time.Hour).Add(-time.Duration(n%36+1) * time.Hour)
		r.Last = &Event{Text: text, Place: &place, At: at.UnixMilli()}
	}
	if st == InTransit || st == OutForDelivery || st == Pending {
		day := now.AddDate(0, 0, int(n%4))
		if st == OutForDelivery {
			day = now
		}
		eta := &ETA{Date: day.Format("2006-01-02")}
		if st == OutForDelivery {
			from := time.Date(day.Year(), day.Month(), day.Day(), 14, 0, 0, 0, time.UTC).UnixMilli()
			to := from + int64(4*time.Hour/time.Millisecond)
			eta.From, eta.To = &from, &to
		}
		r.ETA = eta
	}
	return r, nil
}

// Stop implements Provider: nothing to stop.
func (f *Fake) Stop(context.Context, string) error { return nil }

// fakeNames are display names for the fake's carriers.
var fakeNames = map[string]string{"ups": "UPS", "usps": "USPS", "fedex": "FedEx", "dhl": "DHL",
	"amazon": "Amazon", "correos": "Correos", "correosMX": "Correos de México", "estafeta": "Estafeta",
	"canadaPost": "Canada Post"}

// Unconfigured is the provider of prod with no key: every call is
// ErrUnavailable, so every entry answers unavailable (wire §16b).
type Unconfigured struct{}

// Name implements Provider.
func (Unconfigured) Name() string { return "none" }

// Register implements Provider.
func (Unconfigured) Register(context.Context, string, string) (Result, error) {
	return Result{}, ErrUnavailable
}

// Get implements Provider.
func (Unconfigured) Get(context.Context, string) (Result, error) { return Result{}, ErrUnavailable }

// Stop implements Provider.
func (Unconfigured) Stop(context.Context, string) error { return ErrUnavailable }
