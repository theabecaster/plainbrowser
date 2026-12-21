package main

import (
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// Prekey is one of this device's prekeys, with its private key.
type Prekey struct {
	ID        proto.ID
	Priv      []byte
	NotBefore uint64
	NotAfter  uint64
	Signed    proto.SignedPrekey
	Uploaded  bool
}

// ConvState is what a friend knows of one conversation: its membership
// chain (protocol §10 "Receive chain") and its own messages there.
type ConvState struct {
	Kind     uint8
	Chain    []proto.State // versions 1..head, in order
	Seqs     []int64       // the conversation seq of each commit in Chain (0: not yet known)
	Members  []proto.Member
	Accepted bool
	Profiled bool         // our profile body was sent here
	Edited   bool         // the one edit was done here
	Unsent   bool         // the one unsend was done here
	Replies  int          // messages we sent here
	Tips     int          // plain-text answers given in review mode (picks the next tip)
	Reacted  bool         // review mode reacted back here once
	LastIn   *proto.Reply `json:",omitempty"` // review mode: the reviewer's latest message (what a reaction back goes to)
	Reacting bool         `json:"-"`          // review mode: the reaction back is on its way (this run only)
	ReplyAt  time.Time    `json:"-"`          // review mode: when the last answer here is due, so answers keep their order
	Seen     int          // messages from others seen here
	LastSeq  int64
	Mine     []SentMessage // our recent messages, newest last
	Names    map[string]string
	Smoke    *SmokeConv `json:",omitempty"` // the phone smoke's sender (smoke.go)
}

// SentMessage is one of our messages, for an edit or an unsend.
type SentMessage struct {
	ClientID proto.ID
	Seq      int64
	At       int64
	Text     string
}

// Head is the newest membership state, or nil.
func (c *ConvState) Head() *proto.State {
	if len(c.Chain) == 0 {
		return nil
	}
	return &c.Chain[len(c.Chain)-1]
}

// Covering is the version whose commit seq is the highest below seq
// (protocol §10 "covers"), or 0 when none is known.
func (c *ConvState) Covering(seq int64) uint64 {
	var v uint64
	for i, s := range c.Seqs {
		if s != 0 && s < seq {
			v = uint64(i + 1)
		}
	}
	return v
}

// At is the state at version v, or nil.
func (c *ConvState) At(v uint64) *proto.State {
	if v == 0 || v > uint64(len(c.Chain)) {
		return nil
	}
	return &c.Chain[v-1]
}

// State is one friend's durable state: keys, session, cursor, pins and
// conversations. It is written with mode 0600 and holds private keys.
type State struct {
	Name           string
	AccountID      proto.ID
	AccountKeySeed []byte
	DeviceID       proto.ID
	DeviceKeySeed  []byte
	Bound          bool // the session is bound to DeviceID
	Session        string
	ListVersion    uint64
	Prekeys        []Prekey
	LastQ          int64
	Pins           map[proto.ID]*proto.Pin
	Keys           map[string][]byte // account/device -> device key, every accepted list
	Convs          map[proto.ID]*ConvState
	Replay         map[string]int64 // sender|device|client -> ms seen
	GroupWith      map[string]bool  // the people the host made a group with (account id)
	Welcomed       map[string]bool  // review mode: the review accounts greeted (account id)
	CommentsSeeded bool             // review mode: the comments were posted
	// Halted: why receiving stopped (a database restore, stream.go); the
	// friend makes no requests until new-device clears it.
	Halted string `json:",omitempty"`
	// Before GroupWith: the one person the host made its one group with.
	Owner     proto.ID `json:",omitempty"`
	GroupMade bool     `json:",omitempty"`

	path string
	// db, when set, holds the state in SQLite (store.go, team mode) in
	// place of the JSON file; dirty names what changed since the last save.
	db    *sql.DB
	dirty dirtySet
	// sink, when set, takes the whole state as JSON in place of the file
	// (the plain-dev CLI keeps it in the Keychain, agent_store.go).
	sink func([]byte) error
}

func (s *State) accountKey() ed25519.PrivateKey { return ed25519.NewKeyFromSeed(s.AccountKeySeed) }
func (s *State) deviceKey() ed25519.PrivateKey  { return ed25519.NewKeyFromSeed(s.DeviceKeySeed) }

func seed() []byte {
	b := make([]byte, 32)
	rand.Read(b)
	return b
}

func newX25519() (*ecdh.PrivateKey, error) { return ecdh.X25519().GenerateKey(rand.Reader) }

func loadState(dir, name string) (*State, error) {
	p := filepath.Join(dir, name+".json")
	s := &State{Name: name, path: p}
	b, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) {
		s.init()
		return s, nil
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(b, s); err != nil {
		return nil, err
	}
	s.path = p
	return s, s.loaded()
}

// loaded finishes a state read from JSON: maps made, older forms moved
// on, pins checked.
func (s *State) loaded() error {
	s.init()
	if s.GroupMade && !s.Owner.IsZero() {
		s.GroupWith[s.Owner.String()] = true
	}
	s.Owner, s.GroupMade = proto.ID{}, false
	for _, c := range s.Convs {
		for len(c.Seqs) < len(c.Chain) {
			c.Seqs = append(c.Seqs, 0) // state from before seqs were kept
		}
	}
	for i := range s.Prekeys {
		if s.Prekeys[i].Signed.PK == nil {
			s.Prekeys[i].Uploaded = true // published by enrollment before uploads were tracked
		}
	}
	for _, pin := range s.Pins {
		if err := pin.Load(); err != nil {
			return err
		}
	}
	return nil
}

func (s *State) init() {
	if s.Pins == nil {
		s.Pins = map[proto.ID]*proto.Pin{}
	}
	if s.Convs == nil {
		s.Convs = map[proto.ID]*ConvState{}
	}
	if s.Replay == nil {
		s.Replay = map[string]int64{}
	}
	if s.GroupWith == nil {
		s.GroupWith = map[string]bool{}
	}
	if s.Welcomed == nil {
		s.Welcomed = map[string]bool{}
	}
}

// save writes the state by durable rename (or, in SQLite, what changed).
func (s *State) save() error {
	if s.db != nil {
		return s.saveDB()
	}
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	if s.sink != nil {
		return s.sink(b)
	}
	tmp := s.path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, s.path)
}
