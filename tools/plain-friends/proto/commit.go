package proto

import (
	"bytes"
	"crypto/ed25519"
	"errors"
	"sort"
)

// Commit kinds, ops and roles (protocol §10).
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

	MaxMembers = 32
)

// Member is one entry of a commit's member list.
type Member struct {
	Account ID
	Role    uint8
}

// Commit is `C` (protocol §10).
type Commit struct {
	ConversationID ID
	Kind           uint8
	PredVersion    uint64
	PredHash       []byte
	NewVersion     uint64
	Op             uint8
	ActorAccount   ID
	ActorDevice    ID
	IssuedAt       uint64
	Targets        []ID     // sorted, unique, 0..31
	Members        []Member // complete state after the commit, sorted, 0..32
}

func (c *Commit) Encode() []byte {
	w := Writer{}
	w.Label(LabelCommit)
	w.ID(c.ConversationID)
	w.U8(c.Kind)
	w.U64(c.PredVersion)
	ph := c.PredHash
	if ph == nil {
		ph = make([]byte, 32)
	}
	w.Raw(ph)
	w.U64(c.NewVersion)
	w.U8(c.Op)
	w.ID(c.ActorAccount)
	w.ID(c.ActorDevice)
	w.U64(c.IssuedAt)
	w.U8(uint8(len(c.Targets)))
	for _, t := range c.Targets {
		w.ID(t)
	}
	w.U8(uint8(len(c.Members)))
	for _, m := range c.Members {
		w.ID(m.Account)
		w.U8(m.Role)
	}
	return w.B
}

func ParseCommit(b []byte) (*Commit, error) {
	r := NewReader(b)
	r.Label(LabelCommit)
	c := &Commit{ConversationID: r.ID(), Kind: r.U8(), PredVersion: r.U64(), PredHash: r.Hash(), NewVersion: r.U64(),
		Op: r.U8(), ActorAccount: r.ID(), ActorDevice: r.ID(), IssuedAt: r.U64()}
	if c.Kind != KindDM && c.Kind != KindGroup || c.Op < OpCreate || c.Op > OpDemote || c.NewVersion != c.PredVersion+1 {
		r.Fail()
	}
	t := int(r.U8())
	if t > 31 {
		r.Fail()
	}
	for i := 0; i < t && !r.bad; i++ {
		id := r.ID()
		if i > 0 && !c.Targets[i-1].Less(id) {
			r.Fail()
		}
		c.Targets = append(c.Targets, id)
	}
	m := int(r.U8())
	if m > MaxMembers {
		r.Fail()
	}
	for i := 0; i < m && !r.bad; i++ {
		e := Member{Account: r.ID(), Role: r.U8()}
		if e.Role != RoleMember && e.Role != RoleAdmin || i > 0 && !c.Members[i-1].Account.Less(e.Account) {
			r.Fail()
		}
		c.Members = append(c.Members, e)
	}
	if err := r.Done(); err != nil {
		return nil, err
	}
	return c, nil
}

// CommitHash is SHA-256(C || sig).
func CommitHash(c, sig []byte) []byte { return Sha256(c, sig) }

// SignCommit signs C with the actor's device key.
func SignCommit(c *Commit, deviceKey ed25519.PrivateKey) (cb, sig []byte) {
	cb = c.Encode()
	return cb, ed25519.Sign(deviceKey, cb)
}

// SortMembers sorts a member list by account.
func SortMembers(m []Member) {
	sort.Slice(m, func(i, j int) bool { return m[i].Account.Less(m[j].Account) })
}

// SortIDs sorts ids bytewise.
func SortIDs(v []ID) { sort.Slice(v, func(i, j int) bool { return v[i].Less(v[j]) }) }

// State is a conversation's membership at one version.
type State struct {
	Version uint64
	Hash    []byte
	Kind    uint8
	Members []Member
}

func (s *State) role(a ID) uint8 {
	for _, m := range s.Members {
		if m.Account == a {
			return m.Role
		}
	}
	return 0
}

// IsMember reports whether a is in the member list.
func (s *State) IsMember(a ID) bool { return s.role(a) != 0 }

// Next checks c against the state at its pred_version (protocol §10
// "Validity", without the signature and the server-only clock check) and
// returns the new state. prev is nil for a create.
func Next(prev *State, c *Commit, cb, sig []byte) (*State, error) {
	bad := func(s string) (*State, error) { return nil, errors.New("invalid commit: " + s) }
	next := &State{Version: c.NewVersion, Hash: CommitHash(cb, sig), Kind: c.Kind, Members: c.Members}
	zero := make([]byte, 32)
	if c.Op == OpCreate {
		if prev != nil || c.PredVersion != 0 || (c.PredHash != nil && !bytes.Equal(c.PredHash, zero)) || len(c.Targets) != 0 {
			return bad("create")
		}
		if c.Kind == KindDM {
			if len(c.Members) != 2 || c.Members[0].Role != RoleAdmin || c.Members[1].Role != RoleAdmin ||
				next.role(c.ActorAccount) == 0 || DMConversationID(c.Members[0].Account, c.Members[1].Account) != c.ConversationID {
				return bad("dm create")
			}
			return next, nil
		}
		if len(c.Members) < 1 || next.role(c.ActorAccount) != RoleAdmin {
			return bad("group create")
		}
		return next, nil
	}
	if prev == nil || c.PredVersion != prev.Version || !bytes.Equal(c.PredHash, prev.Hash) {
		return bad("does not extend the chain")
	}
	if c.Kind != KindGroup || prev.Kind != KindGroup {
		return bad("only groups change")
	}
	actor := prev.role(c.ActorAccount)
	isTarget := map[ID]bool{}
	for _, t := range c.Targets {
		isTarget[t] = true
	}
	want := map[ID]uint8{}
	for _, m := range prev.Members {
		want[m.Account] = m.Role
	}
	switch c.Op {
	case OpAdd:
		if actor != RoleAdmin || len(c.Targets) == 0 {
			return bad("add")
		}
		for _, t := range c.Targets {
			if want[t] != 0 {
				return bad("add of a member")
			}
			want[t] = RoleMember
		}
	case OpRemove:
		if actor != RoleAdmin || len(c.Targets) == 0 || isTarget[c.ActorAccount] {
			return bad("remove")
		}
		for _, t := range c.Targets {
			if want[t] == 0 {
				return bad("remove of a non-member")
			}
			delete(want, t)
		}
	case OpLeave:
		if len(c.Targets) != 1 || c.Targets[0] != c.ActorAccount || actor == 0 {
			return bad("leave")
		}
		delete(want, c.ActorAccount)
		admins := 0
		for _, r := range want {
			if r == RoleAdmin {
				admins++
			}
		}
		if actor == RoleAdmin && admins == 0 && len(want) > 0 {
			var lowest ID
			first := true
			for a := range want {
				if first || a.Less(lowest) {
					lowest, first = a, false
				}
			}
			want[lowest] = RoleAdmin
		}
	case OpPromote, OpDemote:
		if actor != RoleAdmin || len(c.Targets) == 0 {
			return bad("role change")
		}
		role := uint8(RoleAdmin)
		if c.Op == OpDemote {
			role = RoleMember
		}
		for _, t := range c.Targets {
			if want[t] == 0 {
				return bad("role change of a non-member")
			}
			want[t] = role
		}
		admins := 0
		for _, r := range want {
			if r == RoleAdmin {
				admins++
			}
		}
		if admins == 0 {
			return bad("no admin left")
		}
	default:
		return bad("op")
	}
	if len(want) != len(c.Members) || len(want) > MaxMembers {
		return bad("member list")
	}
	for _, m := range c.Members {
		if want[m.Account] != m.Role {
			return bad("member list")
		}
	}
	return next, nil
}
