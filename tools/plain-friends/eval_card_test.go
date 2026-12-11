package main

import (
	"encoding/json"
	"os"
	"testing"
)

// The eval client's yes carries the card the phone shows
// (docs/research/team-consent-card.json "current").
func TestEvalClientCardIsThePhones(t *testing.T) {
	data, err := os.ReadFile("../../docs/research/team-consent-card.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		Current int64 `json:"current"`
	}
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	if evalCardV != f.Current {
		t.Fatalf("evalCardV %d, the phone's card %d", evalCardV, f.Current)
	}
}
