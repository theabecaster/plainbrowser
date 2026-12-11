package protocol

import (
	"crypto/ed25519"

	"plainbrowser.com/server/internal/ids"
)

// Accept is a parsed AP, the accept statement of protocol §10A: the device
// on which a person accepted a DM request says so under its device key.
type Accept struct {
	Conversation ids.ID
	RequestHash  [32]byte // commit_hash of the DM's create commit
	Requester    ids.ID
	Acceptor     ids.ID
	Device       ids.ID
	IssuedAt     uint64
}

const acceptLabel = "plain.accept.v1"

// ParseAccept parses AP: canonical bytes only, no trailing byte.
func ParseAccept(ap []byte) (*Accept, error) {
	r := reader{b: ap}
	r.label(acceptLabel)
	a := &Accept{Conversation: r.id(), RequestHash: r.key(), Requester: r.id(), Acceptor: r.id(), Device: r.id(), IssuedAt: r.u64()}
	if err := r.done(); err != nil {
		return nil, err
	}
	if a.IssuedAt > MaxTime {
		return nil, ErrMalformed
	}
	return a, nil
}

// Encode returns the canonical bytes.
func (a *Accept) Encode() []byte {
	var w writer
	w.label(acceptLabel)
	w.raw(a.Conversation[:])
	w.raw(a.RequestHash[:])
	w.raw(a.Requester[:])
	w.raw(a.Acceptor[:])
	w.raw(a.Device[:])
	w.u64(a.IssuedAt)
	return w.b
}

// VerifyAccept checks sig over AP with the acceptor's device key.
func VerifyAccept(deviceKey [32]byte, ap, sig []byte) bool {
	return len(sig) == ed25519.SignatureSize && ed25519.Verify(deviceKey[:], ap, sig)
}

// CheckAccept reports whether a answers the DM whose create commit is
// create (hash createHash): the statement names that DM, that commit, its
// actor as the one who asked and the DM's other member as the one who
// accepts, and was not signed before the request (10 minutes of skew).
// The caller checks the device, the signature and the upper time bound.
func CheckAccept(a *Accept, create *Commit, createHash [32]byte) bool {
	if create.Kind != KindDM || create.Op != OpCreate || len(create.Members) != 2 {
		return false
	}
	var other ids.ID
	switch create.ActorAccount {
	case create.Members[0].Account:
		other = create.Members[1].Account
	case create.Members[1].Account:
		other = create.Members[0].Account
	default:
		return false
	}
	const skew = 600_000
	return a.Conversation == create.Conversation && a.RequestHash == createHash &&
		a.Requester == create.ActorAccount && a.Acceptor == other && other != create.ActorAccount &&
		a.IssuedAt+skew >= create.IssuedAt
}
