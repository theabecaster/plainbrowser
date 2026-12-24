package main

// What Plain Team says to the review account (review.go). Review mode has
// its own words, apart from the test friends' (talk.go): the reply fits the
// KIND of what was sent, so it makes sense whatever the reviewer sends. No
// AI, no randomness in the words: the same kind gets the same line, and the
// plain-text tips come in one fixed order.

import (
	"context"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// Review mode's words. USER-VISIBLE: App Review reads every string here in
// the chat. Plain's voice: plain words, short, English, no emoji.
var reviewWords = struct {
	Hello    string   // the first message, once per reviewer key
	Tips     []string // answers to plain text, in this order, then again
	Link     string   // a link typed in a text
	Card     string   // a link card
	Photo    string   // the item kinds cannot tell a photo from a video
	File     string
	Reply    string
	Edit     string
	Unsend   string
	Other    string // a message of a kind this bot does not know
	Reaction string // the one reaction back (the only non-text "word")
}{
	Hello: "Hi, this is Plain Team, an automatic account for trying Messages. Send anything: text, a photo, a link.",
	Tips: []string{
		"Got your message. Next, send a photo.",
		"Got your message. Next, send a link to see its card.",
		"Got your message. Next, touch and hold a message to react or reply.",
		"Got your message. Next, try an edit or an unsend.",
	},
	Link:     "Got the link.",
	Card:     "Got the link. Its card shows on both sides.",
	Photo:    "Got your photo or video.",
	File:     "Got your file.",
	Reply:    "Got your reply.",
	Edit:     "Saw your edit.",
	Unsend:   "Saw that you unsent a message.",
	Other:    "Got it.",
	Reaction: "\U0001F44D",
}

// reviewHello is the first message: one line.
var reviewHello = []string{reviewWords.Hello}

// reviewKind names what an incoming body is, for the reply.
type reviewKind int

const (
	kindIgnore reviewKind = iota // nothing to say (receipts, typing, profiles, group words...)
	kindText
	kindLink
	kindCard
	kindPhoto
	kindFile
	kindReply // text that quotes a message
	kindReaction
	kindEdit
	kindUnsend
	kindOther // a message of a kind we do not know
)

// reviewKindOf classifies a body; class is the envelope's class.
func reviewKindOf(b *proto.Body, class uint8, quoted bool) reviewKind {
	text := ""
	if b.Text != nil {
		text = *b.Text
	}
	switch b.T {
	case "card":
		return kindCard
	case "media":
		return kindPhoto
	case "file":
		return kindFile
	case "text":
		switch {
		case quoted:
			return kindReply
		case strings.Contains(text, "https://"):
			return kindLink
		}
		return kindText
	case "reaction":
		return kindReaction
	case "edit":
		if b.Mode == "text" { // a card filling in is not a person's edit
			return kindEdit
		}
		return kindIgnore
	case "unsend":
		return kindUnsend
	}
	if class == proto.ClassMessage {
		return kindOther
	}
	return kindIgnore
}

// reviewReplyLine is the line for a kind. tip counts the plain-text
// answers given so far in this chat (it picks the next tip).
func reviewReplyLine(k reviewKind, tip int) string {
	w := &reviewWords
	switch k {
	case kindText:
		return w.Tips[tip%len(w.Tips)]
	case kindLink:
		return w.Link
	case kindCard:
		return w.Card
	case kindPhoto:
		return w.Photo
	case kindFile:
		return w.File
	case kindReply:
		return w.Reply
	case kindEdit:
		return w.Edit
	case kindUnsend:
		return w.Unsend
	case kindOther:
		return w.Other
	}
	return ""
}

// onReviewEnvelope answers the review account: a read receipt and typing
// as for any friend, then one line (or, once, a reaction). Never more than
// one reply to a message, never a card, an edit, an unsend or a group.
func (f *Friend) onReviewEnvelope(ctx context.Context, in *Incoming) {
	h, b := in.Header, in.Body
	from := h.SenderAccount
	conv := h.ConversationID
	if !f.isReviewer(ctx, from) {
		f.logf("ignored a %s from %s (not @%s)", b.T, from, f.cfg.Review.Handle)
		return
	}
	cs := f.conv(conv)
	k := reviewKindOf(b, h.Class, h.Reply != nil)
	if k == kindIgnore {
		f.logf("got %s in %s", b.T, conv)
		return
	}
	cs.Seen++
	f.logf("got %s in %s", b.T, conv)
	target := proto.Reply{ClientID: h.ClientID, SenderAccount: from}
	if k == kindUnsend && cs.LastIn != nil && b.Target != nil && *b.Target == cs.LastIn.ClientID {
		cs.LastIn = nil // nothing left to react to
	}
	if k != kindReaction && k != kindEdit && k != kindUnsend {
		cs.LastIn = &target // what a reaction back would go to
		f.later(jitter(700*time.Millisecond, 1500*time.Millisecond), "read receipt", func(ctx context.Context) error {
			f.c.Read(ctx, conv, in.Row.Seq)
			body := mustJSON(map[string]any{"t": "receipt", "state": "read", "targets": []proto.ID{target.ClientID}})
			_, _, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassControl,
				To: func(a proto.ID) bool { return a == from }})
			return err
		})
	}
	if k == kindReaction {
		// Reacts back once per chat, to the reviewer's last message, when
		// they react to one of ours.
		if b.Remove != nil && *b.Remove || b.TAuthor == nil || *b.TAuthor != f.st.AccountID || cs.Reacted || cs.Reacting || cs.LastIn == nil {
			return
		}
		cs.Reacting = true
		to := *cs.LastIn
		f.later(jitter(1500*time.Millisecond, 2500*time.Millisecond), "react", func(ctx context.Context) error {
			defer func() { cs.Reacting = false }()
			if cs.LastIn == nil || cs.LastIn.ClientID != to.ClientID {
				return nil // that message was unsent meanwhile
			}
			body := mustJSON(map[string]any{"t": "reaction", "target": to.ClientID, "target_author": to.SenderAccount, "emoji": reviewWords.Reaction, "remove": false})
			_, _, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassMessage,
				Notify: func(a proto.ID) uint8 {
					if a == to.SenderAccount {
						return proto.NotifyQuiet
					}
					return proto.NotifyNone
				}})
			if err == nil {
				cs.Reacted = true // only a reaction that went out uses the one
			}
			return err
		})
		return
	}
	tip := cs.Tips
	line := reviewReplyLine(k, tip)
	if k == kindText {
		cs.Tips++
	}
	var quote *proto.Reply
	if h.Reply != nil && (k == kindReply || k == kindCard || k == kindLink || k == kindPhoto || k == kindFile) {
		quote = &target // they replied to a message: answer in the thread
	}
	// Answers keep the order of the messages: one is never due before the
	// one before it (the tips come in a fixed order).
	due := time.Now().Add(jitter(3*time.Second, 5*time.Second))
	if min := cs.ReplyAt.Add(1500 * time.Millisecond); due.Before(min) {
		due = min
	}
	cs.ReplyAt = due
	wait := time.Until(due)
	f.later(wait-jitter(1000*time.Millisecond, 1400*time.Millisecond), "typing", func(ctx context.Context) error {
		f.typing(ctx, conv)
		return nil
	})
	f.later(wait, "reply", func(ctx context.Context) error {
		cs.Replies++
		return f.say(ctx, conv, line, quote)
	})
}
