package db

// SetLockRetries sets how many times Migrate tries a migration that timed out
// on a lock or deadlocked, and returns the restore.
func SetLockRetries(n int) (restore func()) {
	was := lockRetries
	lockRetries = n
	return func() { lockRetries = was }
}
