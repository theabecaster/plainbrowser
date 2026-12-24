package apns

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
)

// channelClient is the harness's client with the channel hosts pointed at it too.
func channelClient(t *testing.T, h *harness) *Client {
	t.Helper()
	c, err := New(Config{
		TeamID: testTeam, KeyID: testKeyID, Key: h.key, Now: h.clk.Now,
		BaseURL:   map[Environment]string{Sandbox: h.srv.URL, Production: h.srv.URL},
		ManageURL: map[Environment]string{Sandbox: h.srv.URL + "/manage", Production: h.srv.URL + "/manage"},
		HTTP:      h.srv.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// [CHAN]: create is POST /1/apps/<bundleId>/channels with the storage policy and
// push type, answered 201 with apns-channel-id; delete is DELETE on the same path
// with apns-channel-id, answered 204.
func TestChannelCreateAndDelete(t *testing.T) {
	h := newHarness(t)
	c := channelClient(t, h)
	h.setRespond(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			w.Header().Set("apns-channel-id", "dHN0LXNyY2gtY2hubA==")
			w.WriteHeader(http.StatusCreated)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	id, res, err := c.CreateChannel(context.Background(), Sandbox, "com.example.app", 1)
	if err != nil || res.Status != 201 || id != "dHN0LXNyY2gtY2hubA==" {
		t.Fatalf("create: %q %+v %v", id, res, err)
	}
	r := h.requests()[0]
	if r.proto != 2 || r.method != "POST" || r.path != "/manage/1/apps/com.example.app/channels" ||
		!strings.HasPrefix(r.header.Get("authorization"), "bearer ") {
		t.Fatalf("create request %+v", r)
	}
	var body map[string]any
	if err := json.Unmarshal(r.body, &body); err != nil || body["message-storage-policy"] != float64(1) || body["push-type"] != "LiveActivity" || len(body) != 2 {
		t.Fatalf("create body %s", r.body)
	}
	res, err = c.DeleteChannel(context.Background(), Sandbox, "com.example.app", id)
	if err != nil || res.Status != 204 {
		t.Fatalf("delete: %+v %v", res, err)
	}
	r = h.requests()[1]
	if r.method != "DELETE" || r.path != "/manage/1/apps/com.example.app/channels" || r.header.Get("apns-channel-id") != id {
		t.Fatalf("delete request %+v", r)
	}
	// A create answered with a channel id that is not base64 text stores nothing.
	h.setRespond(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("apns-channel-id", "bad id\x7f")
		w.WriteHeader(http.StatusCreated)
	})
	if id, _, _ := c.CreateChannel(context.Background(), Sandbox, "com.example.app", 1); id != "" {
		t.Fatalf("took %q", id)
	}
	// The channel limit is a plain refusal, with its reason.
	h.setRespond(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"reason":"CannotCreateChannelConfig"}`))
	})
	if id, res, err := c.CreateChannel(context.Background(), Production, "com.example.app", 1); id != "" || err != nil || res.Reason != "CannotCreateChannelConfig" {
		t.Fatalf("limit: %q %+v %v", id, res, err)
	}
}

// [BCAST]: POST /4/broadcasts/apps/<bundle ID> with apns-channel-id,
// apns-push-type liveactivity, apns-priority and a required apns-expiration;
// no apns-topic; at most 5,120 bytes.
func TestBroadcast(t *testing.T) {
	h := newHarness(t)
	c := channelClient(t, h)
	exp := t0.Add(8 * time.Hour)
	res, err := c.Broadcast(context.Background(), Production, "com.example.app",
		Broadcast{Channel: "dHN0LXNyY2gtY2hubA==", Priority: 10, Expiration: exp, Payload: []byte(`{"aps":{}}`)})
	if err != nil || !res.OK() {
		t.Fatalf("%+v %v", res, err)
	}
	r := h.requests()[0]
	if r.method != "POST" || r.path != "/4/broadcasts/apps/com.example.app" || r.header.Get("apns-channel-id") != "dHN0LXNyY2gtY2hubA==" ||
		r.header.Get("apns-push-type") != "liveactivity" || r.header.Get("apns-priority") != "10" ||
		r.header.Get("apns-expiration") != "1796414400" || r.header.Get("apns-topic") != "" || string(r.body) != `{"aps":{}}` {
		t.Fatalf("broadcast request %+v", r)
	}
	for name, b := range map[string]Broadcast{
		"no expiration": {Channel: "YQ==", Payload: []byte(`{}`)},
		"too large":     {Channel: "YQ==", Expiration: exp, Payload: make([]byte, MaxBroadcastPayload+1)},
		"bad channel":   {Channel: "a b", Expiration: exp, Payload: []byte(`{}`)},
		"bad priority":  {Channel: "YQ==", Expiration: exp, Priority: 7, Payload: []byte(`{}`)},
	} {
		if _, err := c.Broadcast(context.Background(), Production, "com.example.app", b); err == nil {
			t.Errorf("%s: sent", name)
		}
	}
	if n := len(h.requests()); n != 1 {
		t.Fatalf("%d requests; invalid broadcasts reached the network", n)
	}
}
