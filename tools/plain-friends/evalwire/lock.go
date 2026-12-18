package evalwire

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

// ErrAccountBusy means another eval client holds the account: two clients
// on one eval account must never run at once (they share its DM and its
// consent epoch). Parallel runs use a second account (-account).
var ErrAccountBusy = errors.New("the eval account is in use by another eval run: wait for it, or run this one on a second eval account (-account)")

// LockAccount holds the account file's lock (FILE.lock) until release; a
// second holder gets ErrAccountBusy at once. The lock ends with the process.
func LockAccount(account string) (release func(), err error) {
	// One lock per file, whatever path names it.
	if abs, err := filepath.Abs(account); err == nil {
		account = abs
	}
	if dir, err := filepath.EvalSymlinks(filepath.Dir(account)); err == nil {
		account = filepath.Join(dir, filepath.Base(account))
	}
	if real, err := filepath.EvalSymlinks(account); err == nil {
		account = real
	}
	f, err := os.OpenFile(account+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("the eval account's lock: %w", err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, ErrAccountBusy
		}
		return nil, fmt.Errorf("the eval account's lock: %w", err)
	}
	return func() { f.Close() }, nil
}
