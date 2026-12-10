package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"plainbrowser.com/plain-friends/evalwire"
)

// enroll and the client refuse the production server, and any server but
// dev's, before any request; and a bad account file before reading it.
func TestEvalClientRefusals(t *testing.T) {
	ctx := context.Background()
	acct := filepath.Join(t.TempDir(), "account.json")
	var out bytes.Buffer
	for _, server := range []string{evalwire.ProductionServer, "https://api.plainbrowser.com/", "http://127.0.0.1:1"} {
		if err := evalEnroll(ctx, server, acct, &out); err == nil {
			t.Errorf("enroll accepted %s", server)
		}
		if err := evalClient(ctx, server, acct, strings.NewReader(""), &out); err == nil {
			t.Errorf("client accepted %s", server)
		}
	}
	if err := evalEnroll(ctx, evalwire.ProductionServer, acct, &out); err == nil || !strings.Contains(err.Error(), "production") {
		t.Fatalf("production not refused by name: %v", err)
	}
	if _, err := os.Stat(acct); err == nil || out.Len() != 0 {
		t.Fatal("a refused enroll wrote something")
	}
	// The client needs the file, at 0600.
	if err := evalClient(ctx, evalwire.DevServer, acct, strings.NewReader(""), &out); err == nil || !strings.Contains(err.Error(), "enroll") {
		t.Fatalf("missing file: %v", err)
	}
	os.WriteFile(acct, []byte("{}"), 0o644)
	if err := evalClient(ctx, evalwire.DevServer, acct, strings.NewReader(""), &out); err == nil || !strings.Contains(err.Error(), "644") {
		t.Fatalf("mode 644: %v", err)
	}
	// Inside the repository (this test runs in it): refused.
	in := filepath.Join(".", "eval-account-test.json")
	if err := evalEnroll(ctx, evalwire.DevServer, in, &out); err == nil {
		os.Remove(in)
		t.Fatal("an account file in the repository was accepted")
	}
}
