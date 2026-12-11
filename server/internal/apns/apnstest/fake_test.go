package apnstest

import (
	"context"
	"errors"
	"slices"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/server/internal/apns"
	"plainbrowser.com/server/internal/clock"
)

func push(token string) apns.Notification {
	return apns.Notification{Token: token, Topic: "com.example.app", Payload: []byte(`{"aps":{}}`)}
}

func TestFakeRecordsAndDefaults200(t *testing.T) {
	clk := clock.NewFake(time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC))
	f := New(clk.Now)
	n := push("aa")
	res, err := f.Send(context.Background(), apns.Sandbox, n)
	if err != nil || !res.OK() || res.ApnsID == "" {
		t.Fatalf("res %+v err %v", res, err)
	}
	n.Payload[0] = 'X' // the record holds its own copy
	clk.Advance(time.Second)
	if _, err := f.Send(context.Background(), apns.Production, push("bb")); err != nil {
		t.Fatal(err)
	}
	got := f.Sent()
	if len(got) != 2 || got[0].N.Token != "aa" || got[0].Env != apns.Sandbox ||
		got[1].N.Token != "bb" || got[1].Env != apns.Production {
		t.Fatalf("sent %+v", got)
	}
	if string(got[0].N.Payload) != `{"aps":{}}` {
		t.Fatalf("payload %q", got[0].N.Payload)
	}
	if !got[1].At.Equal(got[0].At.Add(time.Second)) {
		t.Fatalf("times %v %v", got[0].At, got[1].At)
	}
}

func TestFakeRespondOrdinalsAndReset(t *testing.T) {
	f := New(nil)
	boom := errors.New("no answer")
	var ordinals []int
	f.SetRespond(func(i int, env apns.Environment, n apns.Notification) (apns.Result, error) {
		ordinals = append(ordinals, i)
		switch i {
		case 2:
			return apns.Result{Status: 410, Reason: "Unregistered"}, nil
		case 3:
			return apns.Result{}, boom
		}
		return apns.Result{Status: 200}, nil
	})
	ctx := context.Background()
	if res, _ := f.Send(ctx, apns.Sandbox, push("01")); !res.OK() {
		t.Fatalf("1: %+v", res)
	}
	if res, _ := f.Send(ctx, apns.Sandbox, push("02")); !res.TokenGone() {
		t.Fatalf("2: %+v", res)
	}
	if _, err := f.Send(ctx, apns.Sandbox, push("03")); !errors.Is(err, boom) {
		t.Fatalf("3: %v", err)
	}
	if len(f.Sent()) != 3 {
		t.Fatalf("%d recorded", len(f.Sent()))
	}
	f.Reset()
	if len(f.Sent()) != 0 {
		t.Fatal("Reset kept records")
	}
	f.Send(ctx, apns.Sandbox, push("04"))
	if want := []int{1, 2, 3, 1}; !slices.Equal(ordinals, want) {
		t.Fatalf("ordinals %v, want %v", ordinals, want)
	}
	f.SetRespond(nil)
	if res, err := f.Send(ctx, apns.Sandbox, push("05")); err != nil || !res.OK() {
		t.Fatalf("nil respond: %+v %v", res, err)
	}
}

func TestFakeValidates(t *testing.T) {
	f := New(nil)
	bad := push("NOT-HEX")
	if _, err := f.Send(context.Background(), apns.Sandbox, bad); !errors.Is(err, apns.ErrInvalid) {
		t.Fatalf("err %v", err)
	}
	if _, err := f.Send(context.Background(), "staging", push("aa")); !errors.Is(err, apns.ErrInvalid) {
		t.Fatalf("err %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := f.Send(ctx, apns.Sandbox, push("aa")); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v", err)
	}
	if len(f.Sent()) != 0 {
		t.Fatal("refused pushes were recorded")
	}
}

func TestFakeConcurrent(t *testing.T) {
	f := New(nil)
	var mu sync.Mutex
	seen := map[int]bool{}
	f.SetRespond(func(i int, _ apns.Environment, _ apns.Notification) (apns.Result, error) {
		mu.Lock()
		seen[i] = true
		mu.Unlock()
		_ = f.Sent() // Respond may read the fake
		return apns.Result{Status: 200}, nil
	})
	var wg sync.WaitGroup
	for range 100 {
		wg.Go(func() {
			f.Send(context.Background(), apns.Sandbox, push("ab"))
			f.Sent()
		})
	}
	wg.Wait()
	if len(f.Sent()) != 100 || len(seen) != 100 || !seen[1] || !seen[100] {
		t.Fatalf("%d sent, %d ordinals", len(f.Sent()), len(seen))
	}
}
