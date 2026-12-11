package webauthn

import (
	"errors"
	"math/big"
)

var errDER = errors.New("der: not a strict ECDSA signature")

// The order of P-256.
var p256N, _ = new(big.Int).SetString("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)

// ParseDERSignature parses a DER Ecdsa-Sig-Value strictly (auth §5.8): one
// SEQUENCE with a short-form length covering the rest exactly; two
// positive, minimally encoded INTEGERs of 1 to 33 bytes, each in
// [1, n-1]; nothing after. High-S values are valid. It returns r and s as
// big-endian bytes without a leading zero.
func ParseDERSignature(sig []byte) (r, s []byte, err error) {
	if len(sig) < 8 || len(sig) > 72 || sig[0] != 0x30 {
		return nil, nil, errDER
	}
	if sig[1] >= 0x80 || int(sig[1]) != len(sig)-2 {
		return nil, nil, errDER
	}
	rest := sig[2:]
	if r, rest, err = derInt(rest); err != nil {
		return nil, nil, err
	}
	if s, rest, err = derInt(rest); err != nil {
		return nil, nil, err
	}
	if len(rest) != 0 {
		return nil, nil, errDER
	}
	return r, s, nil
}

func derInt(b []byte) (val, rest []byte, err error) {
	if len(b) < 2 || b[0] != 0x02 {
		return nil, nil, errDER
	}
	n := int(b[1])
	if n < 1 || n > 33 || len(b) < 2+n {
		return nil, nil, errDER
	}
	v := b[2 : 2+n]
	if v[0]&0x80 != 0 {
		return nil, nil, errDER // negative
	}
	if v[0] == 0 {
		if n == 1 {
			return nil, nil, errDER // zero
		}
		if v[1]&0x80 == 0 {
			return nil, nil, errDER // not minimal
		}
		v = v[1:]
	}
	if len(v) > 32 || new(big.Int).SetBytes(v).Cmp(p256N) >= 0 {
		return nil, nil, errDER
	}
	return v, b[2+n:], nil
}

// DERToRaw converts a DER ECDSA signature to the 64-byte r‖s a JWS needs
// (auth §5.8, vector V7).
func DERToRaw(sig []byte) ([]byte, error) {
	r, s, err := ParseDERSignature(sig)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 64)
	copy(out[32-len(r):32], r)
	copy(out[64-len(s):], s)
	return out, nil
}
