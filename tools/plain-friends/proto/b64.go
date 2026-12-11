package proto

import "encoding/base64"

// B64url is base64url without padding (messages-api §3).
var B64url = base64.RawURLEncoding.Strict()

// B64 is binary that travels as base64url without padding.
type B64 []byte

func (b B64) MarshalText() ([]byte, error) { return []byte(B64url.EncodeToString(b)), nil }
func (b *B64) UnmarshalText(t []byte) error {
	v, err := B64url.DecodeString(string(t))
	*b = v
	return err
}
