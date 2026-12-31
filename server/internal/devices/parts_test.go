package devices

import (
	"errors"
	"math"
	"testing"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
)

// Every body gives back what it took, and each limit holds at its edge.
func TestPartBodies(t *testing.T) {
	var p partBodies
	code := func(err error) string {
		var e *httpx.Error
		if errors.As(err, &e) {
			return e.Code
		}
		return ""
	}
	one := ids.NewV4()
	for range partsAtOnce {
		if err := p.take(one, partUnitMin); err != nil {
			t.Fatal(err)
		}
	}
	if got := code(p.take(one, partUnitMin)); got != "rate_limited" {
		t.Fatalf("a fifth part of one account: %q", got)
	}
	for range partsAtOnce {
		p.free(one, partUnitMin)
	}
	type body struct {
		account ids.ID
		length  int64
	}
	var held []body
	fill := func(length int64, most int) (n int) {
		for n < most {
			b := body{ids.NewV4(), length}
			if err := p.take(b.account, b.length); err != nil {
				if code(err) != "unavailable" {
					t.Fatal(err)
				}
				return n
			}
			held = append(held, b)
			n++
		}
		return n
	}
	empty := func() {
		t.Helper()
		for _, b := range held {
			p.free(b.account, b.length)
		}
		held = nil
		if p.held != 0 || p.large != 0 || len(p.each) != 0 {
			t.Fatalf("left: %d bytes, %d of large parts, %d accounts", p.held, p.large, len(p.each))
		}
	}
	const all = math.MaxInt
	if n := fill(partMax, all); n != 48 {
		t.Fatalf("%d large parts", n)
	}
	if n := fill(partUnitMin, all); n != 4096 || p.held != partMemory {
		t.Fatalf("%d small parts beside them, %d bytes", n, p.held)
	}
	empty()
	// The other way round: small parts take nothing of the large ones' share.
	if n := fill(partUnitMin, 4096); n != 4096 {
		t.Fatalf("%d small parts first", n)
	}
	if n := fill(partMax, all); n != 48 {
		t.Fatalf("%d large parts after 16 MiB of small ones", n)
	}
	empty()
	if n := fill(partSmall, 768); n != 768 {
		t.Fatalf("%d parts of 64 KiB", n)
	}
	if n := fill(partMax, all); n != 16 || p.held != partMemory {
		t.Fatalf("%d large parts after 48 MiB of small ones, %d bytes", n, p.held)
	}
	empty()
	if n := fill(partUnitMin, all); n != partMemory/partUnitMin {
		t.Fatalf("%d small parts alone", n)
	}
}
