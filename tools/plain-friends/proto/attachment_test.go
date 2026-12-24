package proto

import (
	"crypto/sha256"
	"encoding/hex"
	"testing"
)

// The attachment vector of protocol-vectors.json: two chunks of the
// pattern file, the object's length and hash.
func TestAttachmentVector(t *testing.T) {
	v := obj(load(t, "protocol-vectors.json"), "attachment")
	key, _ := hex.DecodeString(v["key"].(string))
	n := int(v["plaintext_length"].(float64))
	plain := make([]byte, n)
	for i := range plain {
		plain[i] = byte(i % 251)
	}
	sealed, err := SealAttachment(plain, key)
	if err != nil {
		t.Fatal(err)
	}
	if len(sealed) != int(v["object_length"].(float64)) {
		t.Fatalf("length %d", len(sealed))
	}
	sum := sha256.Sum256(sealed)
	if got := hex.EncodeToString(sum[:]); got != v["object_sha256"].(string) {
		t.Fatalf("sha256 %s", got)
	}
	if got := hex.EncodeToString(attachmentAAD(0, false)); got != v["chunk0_aad"].(string) {
		t.Fatalf("aad %s", got)
	}
}
