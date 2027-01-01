package devices

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/testpg"
)

// Past the slots a read waits until one is free, or until its request ends.
func TestHistoryPagesWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var p historyPages
		for range historyPagesAtOnce {
			if err := p.take(t.Context()); err != nil {
				t.Fatal(err)
			}
		}
		ctx, end := context.WithCancel(t.Context())
		took := make(chan error, 1)
		wait := func(ctx context.Context) {
			t.Helper()
			go func() { took <- p.take(ctx) }()
			synctest.Wait()
			if len(took) != 0 {
				t.Fatal("a read past the slots did not wait")
			}
		}
		wait(ctx)
		end()
		if err := <-took; !errors.Is(err, context.Canceled) {
			t.Fatalf("its request ended: %v", err)
		}
		wait(t.Context())
		p.free()
		if err := <-took; err != nil {
			t.Fatal(err)
		}
	})
}

// Nothing past the cursor: the answer comes while every slot is taken.
func TestEmptyHistoryPageTakesNoSlot(t *testing.T) {
	s := &Service{Pool: testpg.Pool(t)}
	for range historyPagesAtOnce {
		if err := s.historyPages.take(t.Context()); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	records, head, floor, err := s.historyPage(ctx, ids.NewV4(), 0, 200, 0)
	if err != nil || records == nil || len(records) != 0 || head != 0 || floor != 0 {
		t.Fatalf("%v, %d, %d, %v", records, head, floor, err)
	}
}
