package mail

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestResendPostsTheMessage(t *testing.T) {
	var got map[string]any
	var auth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth = r.Header.Get("Authorization")
		_ = json.NewDecoder(r.Body).Decode(&got)
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	r := Resend{APIKey: "re_test", From: "Plain <signin@plainbrowser.com>", Endpoint: srv.URL}
	if err := r.Send(context.Background(), Message{To: "ana@example.com", Subject: "s", Text: "t", HTML: "<p>h</p>"}); err != nil {
		t.Fatal(err)
	}
	if auth != "Bearer re_test" || got["from"] != "Plain <signin@plainbrowser.com>" || got["html"] != "<p>h</p>" {
		t.Fatalf("%s %v", auth, got)
	}
	if to, _ := got["to"].([]any); len(to) != 1 || to[0] != "ana@example.com" {
		t.Fatalf("to %v", got["to"])
	}
	bad := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(422) }))
	defer bad.Close()
	if err := (Resend{APIKey: "k", From: "f", Endpoint: bad.URL}).Send(context.Background(), Message{To: "a@b.co"}); err == nil {
		t.Fatal("a 422 was not an error")
	}
}
