package proto

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hpke"
	"errors"
)

// Classes and notify values (protocol §8).
const (
	ClassMessage   = 1
	ClassControl   = 2
	ClassSelf      = 3
	ClassEphemeral = 4

	NotifyNone    = 0
	NotifyNormal  = 1
	NotifyQuiet   = 2
	NotifyPing    = 3
	NotifyRetract = 4
)

var classNames = map[uint8]string{ClassMessage: "message", ClassControl: "control", ClassSelf: "self", ClassEphemeral: "ephemeral"}
var notifyNames = map[uint8]string{NotifyNone: "none", NotifyNormal: "normal", NotifyQuiet: "quiet", NotifyPing: "ping", NotifyRetract: "retract"}

func ClassName(c uint8) string  { return classNames[c] }
func NotifyName(n uint8) string { return notifyNames[n] }

func ClassFromName(s string) (uint8, bool) {
	for k, v := range classNames {
		if v == s {
			return k, true
		}
	}
	return 0, false
}

func NotifyFromName(s string) (uint8, bool) {
	for k, v := range notifyNames {
		if v == s {
			return k, true
		}
	}
	return 0, false
}

// Body limits (protocol §8 "Sizes and limits").
const (
	MaxBody       = 15_000
	MaxResendBody = 21_000
)

// Buckets are the plaintext padding sizes; 32768 is for a resend only.
var Buckets = []int{256, 512, 1024, 2048, 4096, 8192, 16384}

const resendBucket = 32768

// Header is `H` (protocol §8).
type Header struct {
	Class             uint8
	Notify            uint8
	ConversationID    ID
	MembershipVersion uint64
	MembershipHash    []byte
	SenderAccount     ID
	SenderDevice      ID
	RecipientAccount  ID
	RecipientDevice   ID
	PrekeyID          ID
	ClientID          ID
	SenderTS          uint64
	Reply             *Reply
	BodyLen           uint32
	BodyHash          []byte
}

// Reply is a header's reply target.
type Reply struct {
	ClientID      ID
	SenderAccount ID
}

func (h *Header) Encode() []byte {
	w := Writer{}
	w.U8(1)
	w.U8(h.Class)
	w.U8(h.Notify)
	w.ID(h.ConversationID)
	w.U64(h.MembershipVersion)
	w.Raw(h.MembershipHash)
	w.ID(h.SenderAccount)
	w.ID(h.SenderDevice)
	w.ID(h.RecipientAccount)
	w.ID(h.RecipientDevice)
	w.ID(h.PrekeyID)
	w.ID(h.ClientID)
	w.U64(h.SenderTS)
	if h.Reply != nil {
		w.U8(1)
		w.ID(h.Reply.ClientID)
		w.ID(h.Reply.SenderAccount)
	} else {
		w.U8(0)
	}
	w.U32(h.BodyLen)
	w.Raw(h.BodyHash)
	return w.B
}

// readHeader parses H from r.
func readHeader(r *Reader) *Header {
	if r.U8() != 1 {
		r.Fail()
	}
	h := &Header{Class: r.U8(), Notify: r.U8(), ConversationID: r.ID(), MembershipVersion: r.U64(), MembershipHash: r.Hash(),
		SenderAccount: r.ID(), SenderDevice: r.ID(), RecipientAccount: r.ID(), RecipientDevice: r.ID(),
		PrekeyID: r.ID(), ClientID: r.ID(), SenderTS: r.U64()}
	switch r.U8() {
	case 0:
	case 1:
		h.Reply = &Reply{ClientID: r.ID(), SenderAccount: r.ID()}
	default:
		r.Fail()
	}
	h.BodyLen = r.U32()
	h.BodyHash = r.Hash()
	if h.BodyLen < 1 || h.BodyLen > MaxResendBody {
		r.Fail()
	}
	if h.Class < ClassMessage || h.Class > ClassEphemeral || h.Notify > NotifyRetract {
		r.Fail()
	}
	return h
}

// ParseHeader parses H alone.
func ParseHeader(b []byte) (*Header, error) {
	r := NewReader(b)
	h := readHeader(r)
	return h, r.Done()
}

// SignedBytes is S = label("plain.envelope.v1") || H.
func SignedBytes(h []byte) []byte { return append(labelBytes(LabelEnvelope), h...) }

// HPKEInfo is label("plain.hpke.v1") || recipient_account || recipient_device || prekey_id.
func HPKEInfo(account, device, prekey ID) []byte {
	w := Writer{}
	w.Label(LabelHPKE)
	w.ID(account)
	w.ID(device)
	w.ID(prekey)
	return w.B
}

// Plaintext builds P = H || body || sig, zero-padded to the smallest bucket.
func Plaintext(h, body, sig []byte, resend bool) ([]byte, error) {
	p := append(append(append([]byte(nil), h...), body...), sig...)
	buckets := Buckets
	if resend {
		buckets = append(append([]int(nil), Buckets...), resendBucket)
	}
	for _, size := range buckets {
		if len(p) <= size {
			return append(p, make([]byte, size-len(p))...), nil
		}
	}
	return nil, errors.New("envelope too large")
}

func suite() (hpke.KDF, hpke.AEAD) { return hpke.HKDFSHA256(), hpke.ChaCha20Poly1305() }

// Seal signs H||body with the device key and seals P to the recipient's
// prekey (protocol §8 "Signing and sealing"). h must name the recipient
// and prekey; body_len and body_hash are filled here.
func Seal(h *Header, body []byte, deviceKey ed25519.PrivateKey, prekeyPub []byte) (enc, ct []byte, err error) {
	limit := MaxBody
	if len(body) < 1 || len(body) > limit {
		return nil, nil, errors.New("body length out of range")
	}
	h.BodyLen = uint32(len(body))
	h.BodyHash = Sha256(body)
	hb := h.Encode()
	sig := ed25519.Sign(deviceKey, SignedBytes(hb))
	p, err := Plaintext(hb, body, sig, false)
	if err != nil {
		return nil, nil, err
	}
	pub, err := ecdh.X25519().NewPublicKey(prekeyPub)
	if err != nil {
		return nil, nil, err
	}
	pk, err := hpke.NewDHKEMPublicKey(pub)
	if err != nil {
		return nil, nil, err
	}
	kdf, aead := suite()
	out, err := hpke.Seal(pk, kdf, aead, HPKEInfo(h.RecipientAccount, h.RecipientDevice, h.PrekeyID), p)
	if err != nil {
		return nil, nil, err
	}
	return out[:32], out[32:], nil
}

// OpenHPKE opens ct with a prekey's private key (steps 1 and 2 of
// "Opening"). Any failure is undecryptable.
func OpenHPKE(prekeyPriv []byte, info, enc, ct []byte) ([]byte, error) {
	priv, err := ecdh.X25519().NewPrivateKey(prekeyPriv)
	if err != nil {
		return nil, err
	}
	k, err := hpke.NewDHKEMPrivateKey(priv)
	if err != nil {
		return nil, err
	}
	kdf, aead := suite()
	return hpke.Open(k, kdf, aead, info, append(append([]byte(nil), enc...), ct...))
}

// Opened is a parsed plaintext.
type Opened struct {
	Header    *Header
	HeaderRaw []byte
	Body      []byte
	Sig       []byte
}

// ParsePlaintext is step 3 of "Opening": H, body_len bytes of body, 64
// of sig, zero padding, and a bucket length.
func ParsePlaintext(p []byte) (*Opened, error) {
	okLen := len(p) == resendBucket
	for _, b := range Buckets {
		okLen = okLen || len(p) == b
	}
	if !okLen {
		return nil, ErrMalformed
	}
	r := NewReader(p)
	h := readHeader(r)
	if r.bad {
		return nil, ErrMalformed
	}
	hraw := p[:len(p)-len(r.Rest())]
	body := r.Bytes(int(h.BodyLen))
	sig := r.Bytes(ed25519.SignatureSize)
	if r.bad || !bytes.Equal(r.Rest(), make([]byte, len(r.Rest()))) {
		return nil, ErrMalformed
	}
	return &Opened{Header: h, HeaderRaw: append([]byte(nil), hraw...), Body: body, Sig: sig}, nil
}

// Verify checks body_hash and the sender device's signature (steps 4, 6).
func (o *Opened) Verify(senderDeviceKey []byte) error {
	if !bytes.Equal(Sha256(o.Body), o.Header.BodyHash) {
		return ErrMalformed
	}
	if !ed25519.Verify(ed25519.PublicKey(senderDeviceKey), SignedBytes(o.HeaderRaw), o.Sig) {
		return errors.New("forged")
	}
	return nil
}
