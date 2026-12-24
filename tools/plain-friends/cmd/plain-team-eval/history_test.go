package main

import (
	"reflect"
	"testing"
)

func TestSplitHistory(t *testing.T) {
	turns, abe := splitHistory([][]string{{"user", "q1"}, {"assistant", "a1"}, {"owner", "Abe's word"}, {"user", "q2"}, {"assistant", "a2"}})
	if !reflect.DeepEqual(turns, [][]string{{"user", "q1"}, {"assistant", "a1"}, {"user", "q2"}, {"assistant", "a2"}}) || !reflect.DeepEqual(abe, []string{"Abe's word"}) {
		t.Fatalf("%q %q", turns, abe)
	}
	// Device turns stay turns beside the owner's.
	turns, abe = splitHistory([][]string{{"user", "q1"}, {"ask", "crash"}, {"declined"}, {"owner", "Abe"}})
	if !reflect.DeepEqual(turns, [][]string{{"user", "q1"}, {"ask", "crash"}, {"declined"}}) || !reflect.DeepEqual(abe, []string{"Abe"}) {
		t.Fatalf("%q %q", turns, abe)
	}
	// Rows written as pairs pass as they are; none is an empty, non-nil history.
	if pairs, abe := splitHistory([][]string{{"where are my tabs", "Tap the tab count."}}); len(pairs) != 1 || pairs[0][0] != "where are my tabs" || abe != nil {
		t.Fatalf("%q %q", pairs, abe)
	}
	if pairs, _ := splitHistory(nil); pairs == nil || len(pairs) != 0 {
		t.Fatal("nil history")
	}
}
