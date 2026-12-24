package devices_test

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"plainbrowser.com/server/internal/apns"
)

// A site claim's alert names the site and nothing else: the app's own words
// with the site as their argument, and the site a tap opens. Plain's own
// alerts keep their payload.
func TestSiteClaimPush(t *testing.T) {
	e := newCDEnv(t)
	u := e.user("alice")
	if r := e.putPush(u, "production", map[string]any{"activity_token": strings.Repeat("44", 32), "activity_tag": "aliceTag"}); r.Status != http.StatusNoContent {
		t.Fatalf("put: %d", r.Status)
	}
	var got []apns.Notification
	e.push.SetRespond(func(_ int, _ apns.Environment, n apns.Notification) (apns.Result, error) {
		got = append(got, n)
		return apns.Result{Status: http.StatusOK}, nil
	})
	send := func(seq int, body string, site any) string {
		t.Helper()
		got = nil
		e.exec(`INSERT INTO push_jobs (device_id, account_id, kind, seq, body, site, created_at, due_at)
			VALUES ($1, $2, 'o', $3, $4, $5, $6, $6)`, u.device, u.id, seq, body, site, e.clock.Now())
		if n, err := e.app.Devs.PushOnce(context.Background()); err != nil || n != 1 || len(got) != 1 {
			t.Fatalf("PushOnce: n=%d sent=%d err=%v", n, len(got), err)
		}
		if !json.Valid(got[0].Payload) {
			t.Fatalf("payload: %s", got[0].Payload)
		}
		return string(got[0].Payload)
	}
	const claim = `{"aps":{"alert":{"loc-args":["example.com"],"loc-key":"%@ is yours to manage.","title":"Plain"},"badge":0,"sound":"default"},"site":"example.com"}`
	if p := send(1, "%@ is yours to manage.", "example.com"); p != claim {
		t.Fatalf("a claim's alert: %s", p)
	}
	if !strings.HasPrefix(got[0].CollapseID, "report.") {
		t.Fatalf("its collapse id: %s", got[0].CollapseID)
	}
	const plain = `{"aps":{"alert":{"body":"New report","title":"Plain"},"badge":0,"sound":"default"}}`
	if p := send(0, "New report", nil); p != plain {
		t.Fatalf("Plain's own alert: %s", p)
	}
}
