package app

import (
	"context"
	"reflect"
	"testing"
)

// M32: prod without a push sender says apns_off; dev, or prod with one, does not.
func TestPushOffCheck(t *testing.T) {
	ctx := context.Background()
	if got := pushOffCheck("prod", false)(ctx); !reflect.DeepEqual(got, []string{"apns_off"}) {
		t.Fatalf("prod, no push: %v", got)
	}
	if got := pushOffCheck("prod", true)(ctx); got != nil {
		t.Fatalf("prod, push: %v", got)
	}
	if got := pushOffCheck("dev", false)(ctx); got != nil {
		t.Fatalf("dev, no push: %v", got)
	}
}
