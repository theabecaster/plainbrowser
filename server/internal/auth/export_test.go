package auth

import (
	"crypto/hmac"
	"crypto/sha256"
)

// TagForTest computes a tombstone tag with the spec's exact bytes.
func TagForTest(key []byte, kind string, value []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte("plain-tombstone-v1\x00" + kind + "\x00"))
	m.Write(value)
	return m.Sum(nil)
}
