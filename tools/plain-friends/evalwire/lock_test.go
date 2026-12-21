package evalwire

import (
	"errors"
	"path/filepath"
	"testing"
)

// A second client on the same eval account is refused at once; after the
// first lets go, it may run (two clients on one account never run at once).
func TestLockAccountRefusesASecondClient(t *testing.T) {
	account := filepath.Join(t.TempDir(), "account.json")
	release, err := LockAccount(account)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := LockAccount(account); !errors.Is(err, ErrAccountBusy) {
		t.Fatalf("second lock: %v, want ErrAccountBusy", err)
	}
	other, err := LockAccount(filepath.Join(t.TempDir(), "retrieval.json"))
	if err != nil {
		t.Fatalf("a second account: %v", err)
	}
	other()
	release()
	again, err := LockAccount(account)
	if err != nil {
		t.Fatalf("after release: %v", err)
	}
	again()
}

// The default file is the eval account; another file is a second account
// with its own sign-in name and handle (handles are 3 to 20 characters).
func TestAccountNames(t *testing.T) {
	for _, tc := range []struct{ file, name, handle string }{
		{"/x/account.json", DevName, Handle},
		{"/x/retrieval.json", "plain_team_eval_retrieval", "team_eval_retrieval"},
		{"/x/b2.json", "plain_team_eval_b2", "team_eval_b2"},
	} {
		n, h, err := AccountNames(tc.file)
		if err != nil || n != tc.name || h != tc.handle || len(h) > 20 {
			t.Fatalf("%s: %q %q %v", tc.file, n, h, err)
		}
	}
	for _, bad := range []string{"/x/Retrieval.json", "/x/re-trieval.json", "/x/abcdefghijk.json", "/x/.json"} {
		if _, _, err := AccountNames(bad); err == nil {
			t.Fatalf("%s: accepted", bad)
		}
	}
}
