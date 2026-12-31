package devices

import (
	"slices"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The failed uploads: the one that failed last goes last, once each, and the
// list has a bound.
func TestFailedAssemblies(t *testing.T) {
	var f failedAssemblies
	a, b := ids.NewV4(), ids.NewV4()
	f.add(a)
	f.add(b)
	f.add(a)
	if got := f.all(); !slices.Equal(got, []ids.ID{b, a}) {
		t.Fatal(got)
	}
	f.forget(b)
	if got := f.all(); !slices.Equal(got, []ids.ID{a}) {
		t.Fatal(got)
	}
	for range assembleFailedMost {
		f.add(ids.NewV4())
	}
	if got := f.all(); len(got) != assembleFailedMost || slices.Contains(got, a) {
		t.Fatalf("%d remembered", len(got))
	}
}

// The times that hold only together.
func TestAssemblyTimes(t *testing.T) {
	if assembleLease+assembleNote >= finalizeAttemptAge {
		t.Error("an attempt may still write when the next may start")
	}
	// The scheduler starts the next run within 2 minutes; the health check
	// misses a job of every minute after 8.
	if assembleRun+assembleNote+2*time.Minute >= 8*time.Minute {
		t.Error("a full run looks like a missing one")
	}
	if assembleTake < assembleLimit || assembleRun <= assembleTake {
		t.Error("the other assembler stops looking before the first is done")
	}
}
