package main

import (
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/assist"
)

// The text status shows the assistant's day: calls, spend, the model's
// latency and the eval month (lead, 2026-12-18: it was JSON only).
func TestAIStatusLine(t *testing.T) {
	got := aiStatusLine(assist.Status{State: "on", CallsToday: 12, SpendTodayCents: 3, DailyCapCents: 200,
		ModelMsP50Today: 1800, ModelMsP95Today: 4200, EvalMonthCents: 451, EvalMonthlyCapCents: 500})
	for _, w := range []string{"AI on: today 12 calls, 3 of 200 cents", "model p50 1800 ms, p95 4200 ms", "eval this month: 451 of 500 cents"} {
		if !strings.Contains(got, w) {
			t.Fatalf("%q lacks %q", got, w)
		}
	}
	if got := aiStatusLine(assist.Status{State: "on"}); !strings.Contains(got, "model -") || strings.Contains(got, "eval") {
		t.Fatalf("no calls, no eval: %q", got)
	}
}
