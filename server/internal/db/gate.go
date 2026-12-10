package db

import (
	"crypto/sha256"
	"encoding/binary"
)

// IdentityGate is the advisory lock key of an account's lock 3 (wire §5):
// taken shared to read its identity, exclusive to publish, before the
// account_identity row, so it exists for an account with no row yet. The
// devices layer and auth's Plain Team sign-in take the same key.
func IdentityGate(account [16]byte) int64 {
	h := sha256.Sum256(append([]byte("plain.identity\x00"), account[:]...))
	return int64(binary.BigEndian.Uint64(h[:8]))
}
