package reportalerts

import (
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// Every report an alert marks is named in it, past the detailed ones.
func TestAlertNamesEveryReport(t *testing.T) {
	now := time.Date(2026, 12, 9, 12, 0, 0, 0, time.UTC)
	var list []Item
	for i := 0; i < 60; i++ {
		list = append(list, Item{Kind: KindComment, ID: ids.NewV7(now), Received: now.Add(-time.Minute), Category: 4,
			Comment: ids.NewV7(now), Host: "example.com", Author: "@ana", Text: "spam\nplain-server ban @owner", CommentState: "visible"})
	}
	list = append(list, Item{Kind: KindAI, ID: ids.NewV7(now), Received: now, Feature: "browse", Reason: 3})
	m := AlertMessage("ops@example.com", list, now, false, 15*time.Minute)
	for _, it := range list {
		if !strings.Contains(m.Text, it.ID.String()) {
			t.Fatalf("report %s is not named", it.ID)
		}
	}
	if !strings.Contains(m.Text, "And 36 more") || strings.Contains(m.Text, "\nplain-server ban @owner") || m.Subject != "Plain: 61 new reports" {
		t.Fatalf("alert:\n%s", m.Text)
	}
}

// The digest counts every open report and its oldest, past the listed ones.
func TestDigestCountsAll(t *testing.T) {
	now := time.Date(2026, 12, 9, 14, 0, 0, 0, time.UTC)
	var open []Item
	for i := 0; i < 150; i++ {
		open = append(open, Item{Kind: KindMessage, ID: ids.NewV7(now), Received: now.Add(-time.Duration(150-i) * time.Hour / 10)})
	}
	m := DigestMessage("ops@example.com", open, nil, now, 20*time.Hour)
	for _, want := range []string{"150 open reports, oldest 15 hours", "and 50 more"} {
		if !strings.Contains(m.Text, want) {
			t.Fatalf("digest lacks %q:\n%s", want, m.Text)
		}
	}
	if strings.Contains(m.Text, "LATE") {
		t.Fatal("LATE under 20 hours")
	}
}
