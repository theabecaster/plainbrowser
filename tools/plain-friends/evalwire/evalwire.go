// Package evalwire is what the eval runner (cmd/plain-team-eval) and the
// eval client (plain-friends -eval-client, -eval-enroll) share: the dev
// server guard, the account file's rules and the line protocol between
// them (docs/research/team-friend-design.md §12.4).
//
// The eval account's credentials (its keys and session) live in one file
// outside the repository, mode 0600. Nothing here ever prints or logs its
// contents.
package evalwire

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

// The servers. The eval runs against the dev server only; production is
// refused by name.
const (
	DevServer        = "https://api.dev.plainbrowser.com"
	ProductionServer = "https://api.plainbrowser.com"
)

// The eval account: its dev sign-in name and its handle.
const (
	DevName    = "plain_team_eval"
	Handle     = "team_eval_runner"
	TeamHandle = "plain.team" // Plain Team's handle (design §7.4)
)

// AccountFileEnv names the account file; DefaultAccountFile is under the
// home folder.
const AccountFileEnv = "PLAIN_TEAM_EVAL_ACCOUNT_FILE"

// DefaultAccountFile is ~/.config/plain-team-eval/account.json.
func DefaultAccountFile(home string) string {
	return filepath.Join(home, ".config", "plain-team-eval", "account.json")
}

// CheckServer refuses every server but the dev server's.
func CheckServer(server string) error {
	s := strings.TrimRight(strings.TrimSpace(server), "/")
	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return fmt.Errorf("not a server URL: %q", server)
	}
	if strings.EqualFold(u.Hostname(), "api.plainbrowser.com") || strings.EqualFold(s, ProductionServer) {
		return errors.New("refused: that is the production server; the eval runs on the dev server only (" + DevServer + ")")
	}
	if s != DevServer {
		return fmt.Errorf("refused: %q is not the dev server (%s)", server, DevServer)
	}
	return nil
}

// Places names the folders the account file must stay out of.
type Places struct {
	Repo  string // the repository's root
	Lanes string // ~/plain-lanes
	Cwd   string // the current directory
}

// CheckAccountFile applies the account file's rules: a .json path whose real
// location is outside the repository, ~/plain-lanes and the current
// directory's tree; when it exists, a regular file of mode 0600. mustExist
// is false only for enroll, which creates it.
func CheckAccountFile(path string, mustExist bool, p Places) error {
	if path == "" || !strings.HasSuffix(path, ".json") {
		return errors.New("the account file must be a .json path")
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return err
	}
	real, err := realPath(abs)
	if err != nil {
		return err
	}
	for _, place := range []struct{ dir, name string }{{p.Repo, "the repository"}, {p.Lanes, "~/plain-lanes"}, {p.Cwd, "the current directory"}} {
		if place.dir == "" {
			continue
		}
		d, err := realPath(place.dir)
		if err != nil {
			continue
		}
		if inside(real, d) {
			return fmt.Errorf("refused: the account file is inside %s; keep it outside (default %s)", place.name, "~/.config/plain-team-eval/account.json")
		}
	}
	st, err := os.Lstat(real)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		if mustExist {
			return errors.New("no account file: run `plain-team-eval enroll -server " + DevServer + "` first")
		}
		return nil
	case err != nil:
		return err
	case !st.Mode().IsRegular():
		return errors.New("refused: the account file is not a regular file")
	case st.Mode().Perm() != 0o600:
		return fmt.Errorf("refused: the account file's mode is %o, not 600 (chmod 600 it)", st.Mode().Perm())
	}
	return nil
}

// realPath resolves symlinks; for a path that does not exist yet, its
// nearest existing parent's real path joined with the rest.
func realPath(p string) (string, error) {
	p = filepath.Clean(p)
	rest := ""
	for {
		r, err := filepath.EvalSymlinks(p)
		if err == nil {
			return filepath.Join(r, rest), nil
		}
		if !errors.Is(err, fs.ErrNotExist) {
			return "", err
		}
		parent := filepath.Dir(p)
		if parent == p {
			return filepath.Join(p, rest), nil
		}
		rest = filepath.Join(filepath.Base(p), rest)
		p = parent
	}
}

func inside(path, dir string) bool {
	rel, err := filepath.Rel(dir, path)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel)
}

// RepoRoot walks up from dir to the folder that holds .git.
func RepoRoot(dir string) string {
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Stat(filepath.Join(d, ".git")); err == nil {
			return d
		}
		if filepath.Dir(d) == d {
			return ""
		}
	}
}

// DefaultPlaces are the places for the current process.
func DefaultPlaces() Places {
	cwd, _ := os.Getwd()
	home, _ := os.UserHomeDir()
	p := Places{Cwd: cwd, Repo: RepoRoot(cwd)}
	if home != "" {
		p.Lanes = filepath.Join(home, "plain-lanes")
	}
	return p
}

// Line is one line of the protocol between the runner and the eval client,
// JSON on stdin and stdout:
//
//	runner → client  {"op":"send","body":{…a team_q or team_eval_grade body…}}
//	client → runner  {"op":"ready","epoch":N}   once, after the consent went
//	client → runner  {"op":"recv","body":{…}}   every body Plain Team sends
//	client → runner  {"op":"error","error":"…"} a send that failed
type Line struct {
	Op    string          `json:"op"`
	Body  json.RawMessage `json:"body,omitempty"`
	Epoch int64           `json:"epoch,omitempty"`
	Error string          `json:"error,omitempty"`
	// RetryAfterMS: on a "refused" line (the server's 429), how long to wait
	// before sending Body again.
	RetryAfterMS int64 `json:"retry_after_ms,omitempty"`
}
