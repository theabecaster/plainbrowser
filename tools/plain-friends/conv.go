package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func (f *Friend) conv(id proto.ID) *ConvState {
	f.st.touchConv(id)
	c := f.st.Convs[id]
	if c == nil {
		c = &ConvState{Names: map[string]string{}}
		f.st.Convs[id] = c
	}
	return c
}

// applyCommit validates one commit against the receive chain (protocol
// §10): bootstrap from version 1 when the chain is empty, gaps filled by
// fetching, the actor's signature checked, the table rules applied.
func (f *Friend) applyCommit(ctx context.Context, convID proto.ID, cb, sig []byte, seq int64) error {
	c, err := proto.ParseCommit(cb)
	if err != nil {
		return err
	}
	if c.ConversationID != convID {
		return errors.New("commit of another conversation")
	}
	cs := f.conv(convID)
	hash := proto.CommitHash(cb, sig)
	if s := cs.At(c.NewVersion); s != nil {
		if bytes.Equal(s.Hash, hash) {
			if seq != 0 && cs.Seqs[c.NewVersion-1] == 0 {
				cs.Seqs[c.NewVersion-1] = seq
			}
			return nil // already in the chain
		}
		if c.Kind == proto.KindDM && c.Op == proto.OpCreate {
			cs.Chain, cs.Seqs = nil, nil // rule 9: a DM's create commit may be replaced
		} else {
			return errors.New("membership_fork")
		}
	}
	if head := cs.Head(); c.PredVersion > 0 && (head == nil || head.Version < c.PredVersion) {
		var after uint64
		if head != nil {
			after = head.Version
		}
		if err := f.fetchCommits(ctx, convID, after, c.PredVersion); err != nil {
			return err
		}
	}
	key, err := f.deviceKey(ctx, c.ActorAccount, c.ActorDevice)
	if err != nil {
		return err
	}
	if !ed25519.Verify(key, cb, sig) {
		return errors.New("commit signature does not verify")
	}
	next, err := proto.Next(cs.Head(), c, cb, sig)
	if err != nil {
		return err
	}
	cs.Chain = append(cs.Chain, *next)
	cs.Seqs = append(cs.Seqs, seq)
	cs.Kind, cs.Members = next.Kind, next.Members
	return nil
}

// fetchCommits applies the commits in (after, through] from the server.
func (f *Friend) fetchCommits(ctx context.Context, conv proto.ID, after, through uint64) error {
	for {
		list, err := f.c.Commits(ctx, conv, after, through)
		if err != nil {
			return err
		}
		for _, e := range list {
			if err := f.applyCommit(ctx, conv, e.Commit, e.Sig, e.Seq); err != nil {
				return err
			}
		}
		head := f.conv(conv).Head()
		if len(list) == 0 || head == nil || head.Version >= through || head.Version <= after {
			return nil
		}
		after = head.Version // pages hold at most 100 commits
	}
}

// Send describes one bundle (protocol §8, messages-api §5).
type Send struct {
	Conv       proto.ID
	Body       []byte
	Class      uint8 // message or control
	SelfCopy   bool  // also seal a self envelope to this account's devices
	Notify     func(account proto.ID) uint8
	To         func(account proto.ID) bool // nil: every member
	Device     *proto.ID                   // set: only this device of the To accounts (team_a)
	Devices    map[proto.ID]*api.Devices   // devices reads made beforehand (team mode); missing ones are read
	Reply      *proto.Reply
	RetractSeq *int64
	// Countdown and CountdownChange ride on the bundle, outside its hash
	// (api.Bundle); nil for every message but the phone smoke's.
	Countdown, CountdownChange map[string]any
	// Result, when set, gets the server's answer to the accepted bundle.
	Result *api.SendResult
}

// send seals and posts one bundle, resealing with the same client id
// after a refusal that proves nothing was accepted (messages-api §14).
func (f *Friend) send(ctx context.Context, s Send) (proto.ID, int64, error) {
	return f.sendAs(ctx, s, proto.NewV7(time.Now()))
}

// sendAs is send with a given client id.
func (f *Friend) sendAs(ctx context.Context, s Send, client proto.ID) (proto.ID, int64, error) {
	cs := f.conv(s.Conv)
	var last error
	for attempt := 0; attempt < 4; attempt++ {
		b, err := f.seal(ctx, cs, client, s)
		if err != nil {
			return client, 0, err
		}
		b.Countdown, b.CountdownChange = s.Countdown, s.CountdownChange
		res, err := f.c.SendBundle(ctx, b)
		if err == nil {
			if s.Result != nil {
				*s.Result = *res
			}
			return client, res.Seq, nil
		}
		last = err
		switch api.Code(err) {
		case "membership_stale":
			if err := f.catchUp(ctx, s.Conv, err); err != nil {
				return client, 0, err
			}
		case "devices_changed", "prekey_stale":
			// recipients() fetches the current lists and prekeys again
		default:
			return client, 0, err
		}
	}
	return client, 0, last
}

// catchUp applies the commits a 409 membership_stale carries.
func (f *Friend) catchUp(ctx context.Context, conv proto.ID, err error) error {
	var body struct {
		Commits []api.CommitEntry `json:"commits"`
	}
	if e, ok := err.(*api.Error); ok {
		json.Unmarshal(e.Body, &body)
	}
	for _, c := range body.Commits {
		if err := f.applyCommit(ctx, conv, c.Commit, c.Sig, c.Seq); err != nil {
			return err
		}
	}
	return nil
}

func (f *Friend) seal(ctx context.Context, cs *ConvState, client proto.ID, s Send) (*api.Bundle, error) {
	head := cs.Head()
	if head == nil {
		return nil, errors.New("no membership for the conversation")
	}
	ts := proto.V7Millis(client)
	var envs []proto.BundleEnvelope
	var wire []api.WireEnvelope
	for _, m := range head.Members {
		own := m.Account == f.st.AccountID
		if own && !(s.SelfCopy || s.Class == proto.ClassMessage) {
			continue
		}
		if !own && s.To != nil && !s.To(m.Account) {
			continue
		}
		rs, err := f.recipientsWith(ctx, m.Account, s.Devices[m.Account])
		if err != nil {
			return nil, fmt.Errorf("devices of %s: %w", m.Account, err)
		}
		for _, r := range rs {
			if s.Device != nil && !own && r.Device != *s.Device {
				continue
			}
			class, notify := s.Class, uint8(proto.NotifyNone)
			if own {
				class = proto.ClassSelf
			} else if s.Notify != nil {
				notify = s.Notify(m.Account)
			}
			h := &proto.Header{Class: class, Notify: notify, ConversationID: s.Conv, MembershipVersion: head.Version,
				MembershipHash: head.Hash, SenderAccount: f.st.AccountID, SenderDevice: f.st.DeviceID,
				RecipientAccount: r.Account, RecipientDevice: r.Device, PrekeyID: r.Prekey, ClientID: client, SenderTS: ts, Reply: s.Reply}
			enc, ct, err := proto.Seal(h, s.Body, f.st.deviceKey(), r.Pub)
			if err != nil {
				return nil, err
			}
			envs = append(envs, proto.BundleEnvelope{DeviceID: r.Device, PrekeyID: r.Prekey, Class: class, Notify: notify, Enc: enc, CT: ct})
			wire = append(wire, api.WireEnvelope{DeviceID: r.Device, PrekeyID: proto.B64(r.Prekey[:]), Class: proto.ClassName(class),
				Notify: proto.NotifyName(notify), Enc: enc, CT: ct})
		}
	}
	if len(envs) == 0 {
		return nil, errors.New("nobody to send to")
	}
	var rs uint64
	if s.RetractSeq != nil {
		rs = uint64(*s.RetractSeq)
	}
	return &api.Bundle{ClientID: client, ConversationID: s.Conv, MembershipVersion: head.Version, MembershipHash: head.Hash,
		Excluded: []proto.ID{}, RetractSeq: s.RetractSeq,
		Hash: proto.BundleHash(client, s.Conv, head.Version, head.Hash, rs, nil, envs), Envelopes: wire}, nil
}

// typing sends a typing envelope to the other members' open streams.
func (f *Friend) typing(ctx context.Context, conv proto.ID) {
	cs := f.conv(conv)
	head := cs.Head()
	if head == nil {
		return
	}
	body := []byte(`{"t":"typing","on":true}`)
	now := time.Now()
	client := proto.NewV7(now)
	var wire []api.WireEnvelope
	for _, m := range head.Members {
		if m.Account == f.st.AccountID {
			continue
		}
		rs, err := f.recipients(ctx, m.Account)
		if err != nil {
			return
		}
		for _, r := range rs {
			h := &proto.Header{Class: proto.ClassEphemeral, Notify: proto.NotifyNone, ConversationID: conv,
				MembershipVersion: head.Version, MembershipHash: head.Hash, SenderAccount: f.st.AccountID, SenderDevice: f.st.DeviceID,
				RecipientAccount: r.Account, RecipientDevice: r.Device, PrekeyID: r.Prekey, ClientID: client, SenderTS: proto.V7Millis(client)}
			enc, ct, err := proto.Seal(h, body, f.st.deviceKey(), r.Pub)
			if err != nil {
				return
			}
			wire = append(wire, api.WireEnvelope{DeviceID: r.Device, PrekeyID: proto.B64(r.Prekey[:]), Class: "ephemeral", Notify: "none", Enc: enc, CT: ct})
		}
	}
	if len(wire) > 0 {
		if err := f.c.Typing(ctx, conv, head.Version, wire); err != nil {
			f.logf("typing: %v", err)
		}
	}
}

// createGroup signs a create commit for a new group and posts it with a
// group_meta naming it (protocol §10 rule 7).
func (f *Friend) createGroup(ctx context.Context, name string, others []proto.ID) (proto.ID, error) {
	id := proto.NewV4()
	members := []proto.Member{{Account: f.st.AccountID, Role: proto.RoleAdmin}}
	for _, o := range others {
		members = append(members, proto.Member{Account: o, Role: proto.RoleMember})
	}
	proto.SortMembers(members)
	c := &proto.Commit{ConversationID: id, Kind: proto.KindGroup, PredVersion: 0, NewVersion: 1, Op: proto.OpCreate,
		ActorAccount: f.st.AccountID, ActorDevice: f.st.DeviceID, IssuedAt: uint64(time.Now().UnixMilli()), Members: members}
	cb, sig := proto.SignCommit(c, f.st.deviceKey())
	cs := f.conv(id)
	next, err := proto.Next(nil, c, cb, sig)
	if err != nil {
		return id, err
	}
	cs.Chain, cs.Seqs, cs.Kind, cs.Members, cs.Accepted = []proto.State{*next}, []int64{0}, next.Kind, next.Members, true
	meta, _ := json.Marshal(map[string]any{"t": "group_meta", "commit": proto.B64(next.Hash), "name": name})
	b, err := f.seal(ctx, cs, proto.NewV7(time.Now()), Send{Conv: id, Body: meta, Class: proto.ClassControl, SelfCopy: true})
	if err != nil {
		f.st.dropConv(id)
		return id, err
	}
	seq, err := f.c.PostCommit(ctx, id, cb, sig, b)
	if err != nil {
		f.st.dropConv(id)
		return id, err
	}
	cs.Seqs[0] = seq
	return id, nil
}

// createDM signs the DM's create commit with another account (protocol
// §4, §10) and posts it. The e2e test's person uses it.
func (f *Friend) createDM(ctx context.Context, other proto.ID) (proto.ID, error) {
	id := proto.DMConversationID(f.st.AccountID, other)
	members := []proto.Member{{Account: f.st.AccountID, Role: proto.RoleAdmin}, {Account: other, Role: proto.RoleAdmin}}
	proto.SortMembers(members)
	c := &proto.Commit{ConversationID: id, Kind: proto.KindDM, NewVersion: 1, Op: proto.OpCreate,
		ActorAccount: f.st.AccountID, ActorDevice: f.st.DeviceID, IssuedAt: uint64(time.Now().UnixMilli()), Members: members}
	cb, sig := proto.SignCommit(c, f.st.deviceKey())
	next, err := proto.Next(nil, c, cb, sig)
	if err != nil {
		return id, err
	}
	cs := f.conv(id)
	cs.Chain, cs.Seqs, cs.Kind, cs.Members = []proto.State{*next}, []int64{0}, next.Kind, next.Members
	seq, err := f.c.PostCommit(ctx, id, cb, sig, nil)
	if err != nil {
		delete(f.st.Convs, id) // never keep a chain the server did not take
		return id, err
	}
	cs.Seqs[0] = seq
	return id, nil
}
