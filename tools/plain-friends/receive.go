package main

import (
	"bytes"
	"context"
	"errors"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Incoming is an envelope that passed every check.
type Incoming struct {
	Row    api.Row
	Header *proto.Header
	Body   *proto.Body
	Raw    []byte // the body's exact bytes (team mode reads its own kinds)
	// commit records the envelope as taken: its replay record and the
	// conversation's seq. Team mode calls it only after its handler's work
	// is saved, so a handler that must run again sees the envelope again.
	commit func()
}

// errSkip is a row the friend records as processed without acting on it
// (protocol §11: no failure blocks acknowledgement).
type errSkip struct{ why string }

func (e errSkip) Error() string { return e.why }

func skip(why string) error { return errSkip{why} }

// process handles one queue row. A transient error leaves the row for
// the next poll; any other failure is logged and the row counts as
// processed.
func (f *Friend) process(ctx context.Context, r api.Row) error {
	switch r.Kind {
	case "envelope":
		in, err := f.open(ctx, r)
		if err != nil {
			return err
		}
		if f.team != nil {
			err := f.team.onEnvelope(ctx, f, in)
			var later errRowLater
			if errors.As(err, &later) {
				return err // not taken: the row and the envelope come again
			}
			in.commit()
			return err
		}
		in.commit()
		f.onEnvelope(ctx, in)
	case "team_greet":
		if f.team != nil {
			return f.team.onGreet(ctx, f, r.AccountID)
		}
	case "account_deleted":
		if f.team != nil {
			return f.team.onAccountDeleted(ctx, f, r.AccountID)
		}
	case "commit":
		cs := f.conv(r.ConversationID)
		if r.Seq <= cs.LastSeq {
			// Only a commit already in the chain may come again (a
			// returning device gets the head commit at enrollment).
			if c, err := proto.ParseCommit(r.Commit); err != nil || cs.At(c.NewVersion) == nil ||
				!bytes.Equal(cs.At(c.NewVersion).Hash, proto.CommitHash(r.Commit, r.Sig)) {
				return skip("malformed: seq does not increase")
			}
			return nil
		}
		if err := f.applyCommit(ctx, r.ConversationID, r.Commit, r.Sig, r.Seq); err != nil {
			return err
		}
		cs.LastSeq = r.Seq
		if f.team != nil {
			f.team.onCommit(ctx, f, r.ConversationID)
			return nil
		}
		f.onCommit(ctx, rowCommit{conv: r.ConversationID, commit: r.Commit})
	case "device_list":
		if r.List != nil {
			if _, err := f.pinList(ctx, r.AccountID, *r.List); err != nil {
				return err
			}
		}
	case "conversation_state":
		if r.State == "request" && f.onRequest != nil {
			return f.onRequest(ctx, r.ConversationID)
		}
		// Review and team mode never accept a request.
		if r.State == "request" && f.cfg.Review == nil && f.team == nil {
			f.accept(ctx, r.ConversationID)
		}
	}
	return nil
}

// open runs the opening procedure (protocol §8 "Opening", steps 1 to 10).
func (f *Friend) open(ctx context.Context, r api.Row) (*Incoming, error) {
	var pid proto.ID
	copy(pid[:], r.PrekeyID)
	priv := f.prekeyPriv(pid)
	if priv == nil || len(r.PrekeyID) != 16 {
		return nil, skip("undecryptable: no prekey")
	}
	p, err := proto.OpenHPKE(priv, proto.HPKEInfo(f.st.AccountID, f.st.DeviceID, pid), r.Enc, r.CT)
	if err != nil {
		return nil, skip("undecryptable")
	}
	o, err := proto.ParsePlaintext(p)
	if err != nil {
		return nil, skip("malformed: plaintext")
	}
	h := o.Header
	class, _ := proto.ClassFromName(r.Class)
	notify, _ := proto.NotifyFromName(r.Notify)
	notifyOK := h.Notify == notify || (h.Notify == proto.NotifyPing && notify == proto.NotifyNormal)
	if h.RecipientAccount != f.st.AccountID || h.RecipientDevice != f.st.DeviceID || h.PrekeyID != pid ||
		h.ConversationID != r.ConversationID || h.SenderAccount != r.SenderAccount || h.SenderDevice != r.SenderDevice ||
		h.ClientID != r.ClientID || h.Class != class || !notifyOK || h.SenderTS != proto.V7Millis(h.ClientID) {
		return nil, skip("malformed: bindings")
	}
	key, err := f.deviceKey(ctx, h.SenderAccount, h.SenderDevice)
	if err != nil {
		var later errRowLater
		if api.Transient(err) || errors.As(err, &later) {
			return nil, err
		}
		return nil, skip("unverified")
	}
	if err := o.Verify(key); err != nil {
		return nil, skip("forged")
	}
	now := uint64(time.Now().UnixMilli())
	if h.SenderTS > now+10*60*1000 || h.SenderTS+61*24*3600*1000 < now {
		return nil, skip("stale")
	}
	rk := h.SenderAccount.String() + "|" + h.SenderDevice.String() + "|" + h.ClientID.String()
	if _, dup := f.st.Replay[rk]; dup {
		return nil, skip("duplicate")
	}
	body, err := proto.ParseBody(o.Body)
	if err != nil {
		return nil, skip("malformed: body")
	}
	if class == proto.ClassSelf && h.SenderAccount != f.st.AccountID {
		return nil, skip("malformed: self from another account")
	}
	cs := f.conv(h.ConversationID)
	if r.Seq <= cs.LastSeq {
		return nil, skip("malformed: seq does not increase")
	}
	if head := cs.Head(); head == nil || head.Version < h.MembershipVersion {
		var after uint64
		if head != nil {
			after = head.Version
		}
		if err := f.fetchCommits(ctx, h.ConversationID, after, h.MembershipVersion); err != nil {
			var later errRowLater
			if api.Transient(err) || errors.As(err, &later) {
				return nil, err
			}
			return nil, skip("not_member: " + err.Error())
		}
	}
	// The version that covers the row's seq (protocol §10 rule 3).
	if v := cs.Covering(r.Seq); v != 0 && v != h.MembershipVersion {
		return nil, skip("not_member: not the covering version")
	}
	at := cs.At(h.MembershipVersion)
	if at == nil || !bytes.Equal(at.Hash, h.MembershipHash) {
		return nil, skip("membership_fork")
	}
	if !at.IsMember(h.SenderAccount) {
		return nil, skip("not_member")
	}
	if err := checkBody(class, h.Notify, body); err != nil {
		return nil, skip("malformed: " + err.Error())
	}
	if body.T == "group_meta" && !bytes.Equal(body.Commit, h.MembershipHash) {
		return nil, skip("malformed: group_meta names another commit")
	}
	seq := r.Seq
	commit := func() {
		f.st.Replay[rk] = int64(now)
		f.st.touchReplay(rk)
		if c := f.conv(h.ConversationID); seq > c.LastSeq {
			c.LastSeq = seq
		}
	}
	return &Incoming{Row: r, Header: h, Body: body, Raw: o.Body, commit: commit}, nil
}

// pruneReplay drops replay records past 61 days (protocol §11).
func (f *Friend) pruneReplay() {
	cut := time.Now().Add(-61 * 24 * time.Hour).UnixMilli()
	for k, at := range f.st.Replay {
		if at < cut {
			delete(f.st.Replay, k)
			f.st.touchReplay(k)
		}
	}
}

func (f *Friend) accept(ctx context.Context, conv proto.ID) {
	if err := f.c.Accept(ctx, conv); err != nil && !errors.Is(err, context.Canceled) {
		f.logf("accept %s: %v", conv, err)
		return
	}
	f.conv(conv).Accepted = true
}
