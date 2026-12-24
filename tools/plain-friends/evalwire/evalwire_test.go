package evalwire

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCheckServer(t *testing.T) {
	if err := CheckServer(DevServer); err != nil {
		t.Fatal(err)
	}
	if err := CheckServer(DevServer + "/"); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{ProductionServer, "https://API.plainbrowser.com/", "https://api.plainbrowser.com:443"} {
		if err := CheckServer(s); err == nil || !strings.Contains(err.Error(), "production") {
			t.Errorf("%s: %v", s, err)
		}
	}
	for _, s := range []string{"", "http://api.dev.plainbrowser.com", "https://api.dev.plainbrowser.com.evil.example", "http://127.0.0.1:8080"} {
		if CheckServer(s) == nil {
			t.Errorf("%s accepted", s)
		}
	}
}

func TestCheckAccountFile(t *testing.T) {
	root := t.TempDir()
	repo := filepath.Join(root, "repo")
	lanes := filepath.Join(root, "plain-lanes")
	cwd := filepath.Join(root, "work")
	safe := filepath.Join(root, "config")
	for _, d := range []string{filepath.Join(repo, ".git"), lanes, cwd, safe} {
		os.MkdirAll(d, 0o700)
	}
	p := Places{Repo: repo, Lanes: lanes, Cwd: cwd}
	good := filepath.Join(safe, "account.json")
	// Enroll: may not exist yet; a run: must.
	if err := CheckAccountFile(good, false, p); err != nil {
		t.Fatal(err)
	}
	if err := CheckAccountFile(good, true, p); err == nil {
		t.Fatal("a missing file passed a run")
	}
	os.WriteFile(good, []byte("{}"), 0o600)
	if err := CheckAccountFile(good, true, p); err != nil {
		t.Fatal(err)
	}
	os.Chmod(good, 0o644)
	if err := CheckAccountFile(good, true, p); err == nil || !strings.Contains(err.Error(), "644") {
		t.Fatalf("mode 644: %v", err)
	}
	os.Chmod(good, 0o600)
	for _, bad := range []string{filepath.Join(repo, "sub", "account.json"), filepath.Join(lanes, "x", "account.json"),
		filepath.Join(cwd, "account.json"), filepath.Join(safe, "account.txt")} {
		if err := CheckAccountFile(bad, false, p); err == nil {
			t.Errorf("%s accepted", bad)
		}
	}
	// A symlink outside that points into the repository is refused by its real path.
	inRepo := filepath.Join(repo, "account.json")
	os.WriteFile(inRepo, []byte("{}"), 0o600)
	link := filepath.Join(safe, "link.json")
	if err := os.Symlink(inRepo, link); err != nil {
		t.Fatal(err)
	}
	if err := CheckAccountFile(link, true, p); err == nil || !strings.Contains(err.Error(), "repository") {
		t.Fatalf("symlink into the repo: %v", err)
	}
	// The default path.
	if got := DefaultAccountFile("/home/x"); got != "/home/x/.config/plain-team-eval/account.json" {
		t.Fatal(got)
	}
}
