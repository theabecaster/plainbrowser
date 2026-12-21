package main

import (
	"testing"

	"plainbrowser.com/plain-friends/proto"
)

// The hello is per account key: a reviewer who starts fresh on another
// phone (a new key under the same account) is greeted again.
func TestWelcomeMarkIsPerAccountKey(t *testing.T) {
	var id proto.ID
	id[0] = 7
	a := welcomeMark(id, []byte{1, 2, 3})
	b := welcomeMark(id, []byte{1, 2, 4})
	if a == b {
		t.Fatal("two keys of one account share a greeting")
	}
	if a != welcomeMark(id, []byte{1, 2, 3}) {
		t.Fatal("the same key greets twice")
	}
	if a == id.String() {
		t.Fatal("the mark must differ from the old per-account one")
	}
}
