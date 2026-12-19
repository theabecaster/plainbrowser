package main

// plain-dev's sender names (docs/decisions.md, "plain-dev: agents write to
// the owner", names of 2026-12-19). A name is "<project>/<task>": the
// project is the git repository the command runs in (a worktree counts as
// its main repository), never typed freely; the task is the session's short
// label (its Rex session name, or its lane). "lead" is Plain's lead,
// "plainbrowser/lead". Names stored before 2026-12-19 had no project and were
// all Plain's: canonAgent reads them as "plainbrowser/<name>".

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// namePart is one half of a name: lowercase a-z, 0-9 and hyphens, 1 to 32
// characters, starting with a letter or digit (never read as a flag).
var namePart = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)

const (
	legacyProject = "plainbrowser"
	leadAgent     = legacyProject + "/lead"
)

// canonAgent is a stored name in today's form: a name without a project
// (stored before 2026-12-19) was Plain's. "" (a reply to nobody) stays "".
func canonAgent(stored string) string {
	if stored == "" || strings.Contains(stored, "/") {
		return stored
	}
	return legacyProject + "/" + stored
}

// agentName turns --from/--for into "<project>/<task>". The project comes
// from the current folder's repository; a given project must be that one.
func (r *agentRunner) agentName(given string) (string, error) {
	if given == "" {
		return "", fail(exitUsage, "--from/--for: your task's name, e.g. fix-crash (the project comes from the folder)")
	}
	if given == "lead" {
		return leadAgent, nil
	}
	proj, task, hasProj := strings.Cut(given, "/")
	if !hasProj {
		proj, task = "", given
	}
	// The given name is never echoed: it may be text.
	if !namePart.MatchString(task) || (hasProj && !namePart.MatchString(proj)) {
		return "", fail(exitScope, "not a sender name: <task> or <project>/<task>, each 1 to 32 of a-z, 0-9 and -")
	}
	wd, err := r.sys.Getwd()
	if err != nil {
		return "", fail(exitScope, "no current folder, so no project: run it from your project's folder")
	}
	derived, err := gitProject(wd)
	if err != nil {
		return "", fail(exitScope, "%v: run it from your project's folder", err)
	}
	if hasProj && proj != derived {
		return "", fail(exitScope, "the project here is %s (from this folder's git repository); the name may not name another", derived)
	}
	return derived + "/" + task, nil
}

var errNoRepo = errors.New("this folder is in no git repository, so it names no project")

// gitProject is the project of the repository dir is in: the main
// repository's folder name, so every worktree of a repository has one
// project. It reads .git itself and never runs git.
func gitProject(dir string) (string, error) {
	dir, err := filepath.Abs(dir)
	if err != nil {
		return "", errNoRepo
	}
	for {
		dotGit := filepath.Join(dir, ".git")
		if st, err := os.Stat(dotGit); err == nil {
			if st.IsDir() {
				return projectName(filepath.Base(dir))
			}
			if st.Mode().IsRegular() {
				return linkedProject(dir, dotGit)
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", errNoRepo
		}
		dir = parent
	}
}

// linkedProject reads a .git file ("gitdir: <path>"): a worktree's git
// folder holds "commondir", the main repository's git folder; a
// submodule's has none, and is its own project.
func linkedProject(top, dotGit string) (string, error) {
	b, err := readSmall(dotGit)
	if err != nil {
		return "", errNoRepo
	}
	line, _, _ := strings.Cut(string(b), "\n")
	gd, ok := strings.CutPrefix(strings.TrimSpace(line), "gitdir:")
	if !ok || strings.TrimSpace(gd) == "" {
		return "", errNoRepo
	}
	gd = abs(top, strings.TrimSpace(gd))
	c, err := readSmall(filepath.Join(gd, "commondir"))
	if err != nil {
		return projectName(filepath.Base(top))
	}
	common := abs(gd, strings.TrimSpace(string(c)))
	if filepath.Base(common) == ".git" {
		return projectName(filepath.Base(filepath.Dir(common)))
	}
	// A bare main repository, "<name>.git" or "<name>".
	return projectName(strings.TrimSuffix(filepath.Base(common), ".git"))
}

func abs(base, p string) string {
	if !filepath.IsAbs(p) {
		p = filepath.Join(base, p)
	}
	return filepath.Clean(p)
}

func readSmall(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, 4096))
}

// projectName makes a folder name a name part: lowercase, every run of
// other characters one hyphen, at most 32 characters ("plainbrowserAndroid"
// is "plainbrowserandroid", "abuelo_uchy_home" "abuelo-uchy-home").
func projectName(folder string) (string, error) {
	var b strings.Builder
	dash := false
	for _, c := range strings.ToLower(folder) {
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {
			if dash && b.Len() > 0 {
				b.WriteByte('-')
			}
			b.WriteRune(c)
			dash = false
			continue
		}
		dash = true
	}
	s := b.String()
	if len(s) > 32 {
		s = strings.TrimRight(s[:32], "-")
	}
	if !namePart.MatchString(s) {
		return "", errors.New("this repository's folder name makes no project name")
	}
	return s, nil
}
