package proto

import (
	"golang.org/x/crypto/chacha20poly1305"
)

// LabelAttachment names an attachment chunk's aad (protocol §9).
const LabelAttachment = "plain.attachment.v1"

// AttachmentChunk is the plaintext size of a full chunk.
const AttachmentChunk = 65536

// SealAttachment encrypts a file as protocol §9 "Attachment encryption":
// 65,536-byte chunks, each ChaChaPoly-sealed under key with nonce
// 0^4 || u64(i) and aad label || u64(i) || u8(final); an empty file is one
// empty chunk.
func SealAttachment(plain, key []byte) ([]byte, error) {
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return nil, err
	}
	n := (len(plain) + AttachmentChunk - 1) / AttachmentChunk
	if n == 0 {
		n = 1
	}
	out := make([]byte, 0, len(plain)+n*aead.Overhead())
	for i := 0; i < n; i++ {
		lo, hi := i*AttachmentChunk, min((i+1)*AttachmentChunk, len(plain))
		nonce := Writer{}
		nonce.U32(0)
		nonce.U64(uint64(i))
		out = aead.Seal(out, nonce.B, plain[lo:hi], attachmentAAD(uint64(i), i == n-1))
	}
	return out, nil
}

func attachmentAAD(i uint64, final bool) []byte {
	w := Writer{}
	w.Label(LabelAttachment)
	w.U64(i)
	if final {
		w.U8(1)
	} else {
		w.U8(0)
	}
	return w.B
}
