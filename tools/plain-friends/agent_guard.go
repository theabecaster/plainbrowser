package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
)

// remoteParents are the programs whose children are remote sessions.
var remoteParents = map[string]bool{"sshd": true, "sshd-session": true, "sshd-auth": true, "mosh-server": true, "tmate": true}

// agentGuard refuses root, a remote session (by its variables or an
// ancestor process), and a user who is not at this Mac's console.
// Remote Login is off on the owner's Mac and no other box has a key to
// it; this is the second wall.
func agentGuard(getenv func(string) string, euid int, parents func(int) (int, string, error), consoleUID func() (int, error)) error {
	if euid == 0 {
		return errors.New("refused: running as root")
	}
	for _, v := range []string{"SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"} {
		if getenv(v) != "" {
			return fmt.Errorf("refused: a remote session (%s is set)", v)
		}
	}
	pid := os.Getppid()
	for i := 0; i < 64 && pid > 1; i++ {
		ppid, comm, err := parents(pid)
		if err != nil {
			return fmt.Errorf("refused: cannot check the process tree: %v", err)
		}
		if remoteParents[filepath.Base(comm)] {
			return fmt.Errorf("refused: a remote session (%s)", filepath.Base(comm))
		}
		pid = ppid
	}
	if consoleUID != nil {
		uid, err := consoleUID()
		if err != nil {
			return fmt.Errorf("refused: cannot read the console user: %v", err)
		}
		if uid != euid {
			return errors.New("refused: this user is not the one at the Mac's console")
		}
	}
	return nil
}

// psParent is one step up the process tree.
func psParent(pid int) (int, string, error) {
	out, err := exec.Command("/bin/ps", "-o", "ppid=,comm=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0, "", err
	}
	f := strings.Fields(strings.TrimSpace(string(out)))
	if len(f) < 2 {
		return 0, "", fmt.Errorf("ps: %q", out)
	}
	ppid, err := strconv.Atoi(f[0])
	if err != nil {
		return 0, "", err
	}
	return ppid, strings.Join(f[1:], " "), nil
}

// consoleOwner is the owner of /dev/console on macOS: the user logged in
// at the screen.
func consoleOwner() (int, error) {
	var st syscall.Stat_t
	if err := syscall.Stat("/dev/console", &st); err != nil {
		return 0, err
	}
	return int(st.Uid), nil
}

func defaultGuard() error {
	var console func() (int, error)
	if runtime.GOOS == "darwin" {
		console = consoleOwner
	}
	return agentGuard(os.Getenv, os.Geteuid(), psParent, console)
}
