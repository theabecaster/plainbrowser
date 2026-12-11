package protocol

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"errors"

	"plainbrowser.com/server/internal/ids"
)

// Limits of protocol §16.
const (
	MaxMembers = 32
	MaxTargets = 31
)

// Conversation kinds, ops and roles of the commit layout (protocol §10).
const (
	KindDM    = 1
	KindGroup = 2

	OpCreate  = 1
	OpAdd     = 2
	OpRemove  = 3
	OpLeave   = 4
	OpPromote = 5
	OpDemote  = 6

	RoleMember = 1
	RoleAdmin  = 2
)

// Member is one entry of a commit's member list.
type Member struct {
	Account ids.ID
	Role    uint8
}

// Commit is a parsed C.
type Commit struct {
	Conversation ids.ID
	Kind         uint8
	PredVersion  uint64
	PredHash     [32]byte
	NewVersion   uint64
	Op           uint8
	ActorAccount ids.ID
	ActorDevice  ids.ID
	IssuedAt     uint64
	Targets      []ids.ID
	Members      []Member
}

const commitLabel = "plain.commit.v1"

// ParseCommit parses C: canonical bytes only. Targets and members are
// sorted and unique, new_version = pred_version + 1, kind, op and roles
// are known values.
func ParseCommit(c []byte) (*Commit, error) {
	r := reader{b: c}
	r.label(commitLabel)
	k := &Commit{Conversation: r.id(), Kind: r.u8(), PredVersion: r.u64(), PredHash: r.key(),
		NewVersion: r.u64(), Op: r.u8(), ActorAccount: r.id(), ActorDevice: r.id(), IssuedAt: r.u64()}
	t := int(r.u8())
	if r.err != nil || t > MaxTargets {
		return nil, ErrMalformed
	}
	for i := 0; i < t; i++ {
		id := r.id()
		if i > 0 && bytes.Compare(k.Targets[i-1][:], id[:]) >= 0 {
			return nil, ErrMalformed
		}
		k.Targets = append(k.Targets, id)
	}
	m := int(r.u8())
	if r.err != nil || m > MaxMembers {
		return nil, ErrMalformed
	}
	for i := 0; i < m; i++ {
		mem := Member{Account: r.id(), Role: r.u8()}
		if mem.Role != RoleMember && mem.Role != RoleAdmin {
			return nil, ErrMalformed
		}
		if i > 0 && bytes.Compare(k.Members[i-1].Account[:], mem.Account[:]) >= 0 {
			return nil, ErrMalformed
		}
		k.Members = append(k.Members, mem)
	}
	if err := r.done(); err != nil {
		return nil, err
	}
	if (k.Kind != KindDM && k.Kind != KindGroup) || k.Op < OpCreate || k.Op > OpDemote ||
		k.PredVersion >= MaxTime || k.NewVersion != k.PredVersion+1 || k.IssuedAt > MaxTime {
		return nil, ErrMalformed
	}
	return k, nil
}

// Encode returns the canonical bytes.
func (k *Commit) Encode() []byte {
	var w writer
	w.label(commitLabel)
	w.raw(k.Conversation[:])
	w.u8(k.Kind)
	w.u64(k.PredVersion)
	w.raw(k.PredHash[:])
	w.u64(k.NewVersion)
	w.u8(k.Op)
	w.raw(k.ActorAccount[:])
	w.raw(k.ActorDevice[:])
	w.u64(k.IssuedAt)
	w.u8(uint8(len(k.Targets)))
	for _, t := range k.Targets {
		w.raw(t[:])
	}
	w.u8(uint8(len(k.Members)))
	for _, m := range k.Members {
		w.raw(m.Account[:])
		w.u8(m.Role)
	}
	return w.b
}

// CommitHash is SHA-256(C || sig).
func CommitHash(c, sig []byte) [32]byte {
	h := sha256.New()
	h.Write(c)
	h.Write(sig)
	var out [32]byte
	h.Sum(out[:0])
	return out
}

// VerifyCommit checks sig over C with the actor's device key.
func VerifyCommit(deviceKey [32]byte, c, sig []byte) bool {
	return len(sig) == ed25519.SignatureSize && ed25519.Verify(deviceKey[:], c, sig)
}

// ErrInvalidCommit is a commit that parses but breaks the validity table.
var ErrInvalidCommit = errors.New("protocol: invalid commit")

func roleOf(list []Member, account ids.ID) (uint8, bool) {
	for _, m := range list {
		if m.Account == account {
			return m.Role, true
		}
	}
	return 0, false
}

func isTarget(k *Commit, account ids.ID) bool {
	for _, t := range k.Targets {
		if t == account {
			return true
		}
	}
	return false
}

// CheckCommit checks k against the validity table of protocol §10, given
// the state at pred_version: the members old (nil for a create) and the
// conversation's kind (0 for a create). It does not check pred_hash, the
// signature or issued_at: those need the checker's stored state.
func CheckCommit(k *Commit, old []Member, kind uint8) error {
	bad := ErrInvalidCommit
	if k.Op == OpCreate {
		if k.PredVersion != 0 || k.PredHash != ([32]byte{}) || len(k.Targets) != 0 || old != nil {
			return bad
		}
		role, in := roleOf(k.Members, k.ActorAccount)
		if !in || role != RoleAdmin {
			return bad
		}
		if k.Kind == KindDM {
			if len(k.Members) != 2 || k.Members[0].Role != RoleAdmin || k.Members[1].Role != RoleAdmin ||
				k.Conversation != DMConversationID(k.Members[0].Account, k.Members[1].Account) {
				return bad
			}
			return nil
		}
		if len(k.Members) < 1 {
			return bad
		}
		return nil
	}
	// Every other op: a group that exists; DMs have no commit after create.
	if k.PredVersion == 0 || k.Kind != KindGroup || kind != KindGroup {
		return bad
	}
	actorRole, in := roleOf(old, k.ActorAccount)
	if !in {
		return bad
	}
	// want is the one member list the op allows.
	var want []Member
	switch k.Op {
	case OpAdd:
		if actorRole != RoleAdmin || len(k.Targets) == 0 {
			return bad
		}
		want = append(want, old...)
		for _, t := range k.Targets {
			if _, in := roleOf(old, t); in {
				return bad
			}
			want = append(want, Member{Account: t, Role: RoleMember})
		}
		if len(want) > MaxMembers {
			return bad
		}
	case OpRemove:
		if actorRole != RoleAdmin || len(k.Targets) == 0 || isTarget(k, k.ActorAccount) {
			return bad
		}
		for _, t := range k.Targets {
			if _, in := roleOf(old, t); !in {
				return bad
			}
		}
		for _, m := range old {
			if !isTarget(k, m.Account) {
				want = append(want, m)
			}
		}
	case OpLeave:
		if len(k.Targets) != 1 || k.Targets[0] != k.ActorAccount {
			return bad
		}
		admins := 0
		for _, m := range old {
			if m.Account != k.ActorAccount {
				want = append(want, m)
				if m.Role == RoleAdmin {
					admins++
				}
			}
		}
		// The only admin left and someone remains: the remaining member
		// with the lowest account id becomes admin.
		if actorRole == RoleAdmin && admins == 0 && len(want) > 0 {
			low := 0
			for i := range want {
				if bytes.Compare(want[i].Account[:], want[low].Account[:]) < 0 {
					low = i
				}
			}
			want[low].Role = RoleAdmin
		}
	case OpPromote, OpDemote:
		if actorRole != RoleAdmin || len(k.Targets) == 0 {
			return bad
		}
		to := uint8(RoleAdmin)
		if k.Op == OpDemote {
			to = RoleMember
		}
		admins := 0
		for _, m := range old {
			if isTarget(k, m.Account) {
				m.Role = to
			}
			if m.Role == RoleAdmin {
				admins++
			}
			want = append(want, m)
		}
		for _, t := range k.Targets {
			if _, in := roleOf(old, t); !in {
				return bad
			}
		}
		if admins == 0 {
			return bad
		}
	default:
		return bad
	}
	sortMembers(want)
	if len(want) != len(k.Members) {
		return bad
	}
	for i := range want {
		if want[i] != k.Members[i] {
			return bad
		}
	}
	return nil
}

func sortMembers(list []Member) {
	for i := 1; i < len(list); i++ {
		for j := i; j > 0 && bytes.Compare(list[j-1].Account[:], list[j].Account[:]) > 0; j-- {
			list[j-1], list[j] = list[j], list[j-1]
		}
	}
}
