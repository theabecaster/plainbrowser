package main

import (
	"context"
	"encoding/json"
	"math/rand/v2"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// Behaviour (decisions.md, "Messages: test friends"): a friend accepts
// every request, reads and answers people within a few seconds, reacts
// now and then, shares post links as cards, edits one message and unsends
// one per conversation, and the host friend starts one group with the
// person and the other friends. Friends answer each other only once, to a
// group's first message, so they never loop.

type job struct {
	at time.Time
	fn func(ctx context.Context) error
	do string
}

func (f *Friend) later(d time.Duration, what string, fn func(ctx context.Context) error) {
	f.jobs = append(f.jobs, job{at: time.Now().Add(d), fn: fn, do: what})
}

func (f *Friend) runJobs(ctx context.Context) {
	now := time.Now()
	var keep []job
	due := []job{}
	for _, j := range f.jobs {
		if j.at.After(now) {
			keep = append(keep, j)
		} else {
			due = append(due, j)
		}
	}
	f.jobs = keep
	for _, j := range due {
		if err := j.fn(ctx); err != nil {
			f.logf("%s: %v", j.do, err)
		}
	}
	if len(due) > 0 {
		f.st.save()
	}
}

func jitter(min, max time.Duration) time.Duration {
	return min + time.Duration(rand.Int64N(int64(max-min)+1))
}

func (f *Friend) isFriend(a proto.ID) bool { return f.friends[a] }

func (f *Friend) onCommit(ctx context.Context, r rowCommit) {
	c, err := proto.ParseCommit(r.commit)
	if err != nil {
		return
	}
	cs := f.conv(r.conv)
	head := cs.Head()
	if f.observe != nil {
		return
	}
	if head == nil || !head.IsMember(f.st.AccountID) || c.ActorAccount == f.st.AccountID || cs.Accepted || f.cfg.Review != nil {
		return
	}
	f.logf("joined %s %s, accepting", map[uint8]string{1: "dm", 2: "group"}[c.Kind], r.conv)
	f.accept(ctx, r.conv)
}

type rowCommit struct {
	conv   proto.ID
	commit []byte
}

func (f *Friend) onEnvelope(ctx context.Context, in *Incoming) {
	if f.observe != nil {
		f.observe(in)
		return
	}
	h, b := in.Header, in.Body
	from := h.SenderAccount
	if from == f.st.AccountID {
		return
	}
	cs := f.conv(h.ConversationID)
	switch b.T {
	case "profile":
		if b.Name != nil {
			cs.Names[from.String()] = proto.Clean(*b.Name)
		}
		return
	case "text", "card", "media":
	default:
		f.logf("got %s in %s", b.T, h.ConversationID)
		return
	}
	if f.cfg.Review != nil && !f.isReviewer(ctx, from) {
		f.logf("ignored a %s from %s (not @%s)", b.T, from, f.cfg.Review.Handle)
		return
	}
	cs.Seen++
	text := ""
	if b.Text != nil {
		text = proto.Clean(*b.Text)
	}
	link := b.T == "card" || strings.Contains(text, "https://")
	f.logf("got %s in %s", b.T, h.ConversationID)
	if f.isFriend(from) && f.cfg.Review == nil {
		if cs.Kind == proto.KindGroup && cs.Seen == 1 && cs.Replies == 0 {
			cs.Replies++ // counted now: a second friend's line arriving meanwhile is not answered too
			line := pick(persona(f.st.Name).Group)
			f.later(jitter(4*time.Second, 9*time.Second), "answer the group", func(ctx context.Context) error {
				return f.say(ctx, h.ConversationID, line, nil)
			})
		}
		return
	}
	target := struct {
		conv, client, author proto.ID
		seq                  int64
	}{h.ConversationID, h.ClientID, from, in.Row.Seq}
	// In a group, the host always answers and the others half the time,
	// each a little later, so replies arrive one by one.
	delay := time.Duration(0)
	if cs.Kind == proto.KindGroup {
		if f.st.Name != f.cfg.Host && rand.IntN(2) == 0 {
			return
		}
		delay = time.Duration(f.index) * 3 * time.Second
	}
	f.later(delay+jitter(700*time.Millisecond, 1500*time.Millisecond), "read receipt", func(ctx context.Context) error {
		f.c.Read(ctx, target.conv, target.seq)
		body := mustJSON(map[string]any{"t": "receipt", "state": "read", "targets": []proto.ID{target.client}})
		_, _, err := f.send(ctx, Send{Conv: target.conv, Body: body, Class: proto.ClassControl,
			To: func(a proto.ID) bool { return a == target.author }})
		return err
	})
	if rand.IntN(100) < 35 {
		emoji := pick(persona(f.st.Name).Emoji)
		if link {
			emoji = "🔥"
		}
		f.later(delay+jitter(1500*time.Millisecond, 2500*time.Millisecond), "react", func(ctx context.Context) error {
			body := mustJSON(map[string]any{"t": "reaction", "target": target.client, "target_author": target.author, "emoji": emoji, "remove": false})
			_, _, err := f.send(ctx, Send{Conv: target.conv, Body: body, Class: proto.ClassMessage,
				Notify: func(a proto.ID) uint8 {
					if a == target.author {
						return proto.NotifyQuiet
					}
					return proto.NotifyNone
				}})
			return err
		})
	}
	f.later(delay+jitter(1800*time.Millisecond, 2600*time.Millisecond), "typing", func(ctx context.Context) error {
		f.typing(ctx, target.conv)
		return nil
	})
	f.later(delay+jitter(3*time.Second, 5*time.Second), "reply", func(ctx context.Context) error {
		var quote *proto.Reply
		if rand.IntN(100) < 20 {
			quote = &proto.Reply{ClientID: target.client, SenderAccount: target.author}
		}
		return f.reply(ctx, target.conv, target.author, text, link, quote)
	})
}

// reply answers in a conversation, with the one edit, the cards, the one
// unsend and the group as the conversation goes on.
func (f *Friend) reply(ctx context.Context, conv, person proto.ID, text string, link bool, quote *proto.Reply) error {
	cs := f.conv(conv)
	answer := replyTo(f.st.Name, text, link)
	if f.cfg.Review != nil {
		// Review mode: a plain answer, nothing that could read as a glitch.
		cs.Replies++
		return f.say(ctx, conv, answer, quote)
	}
	switch {
	case !cs.Edited && cs.Replies >= 1:
		cs.Edited = true
		client, seq, err := f.sayText(ctx, conv, typo(answer), quote)
		if err != nil {
			return err
		}
		f.later(jitter(5*time.Second, 8*time.Second), "edit", func(ctx context.Context) error {
			body := mustJSON(map[string]any{"t": "edit", "target": client, "mode": "text", "text": answer})
			_, _, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassControl, SelfCopy: true})
			return err
		})
		_ = seq
	case cs.Replies >= 2 && (cs.Replies%3 == 2 || rand.IntN(100) < 25):
		if err := f.sendCard(ctx, conv, posts[rand.IntN(len(posts))]); err != nil {
			return err
		}
	default:
		if err := f.say(ctx, conv, answer, quote); err != nil {
			return err
		}
	}
	cs.Replies++
	if !cs.Unsent && cs.Replies >= 4 {
		cs.Unsent = true
		f.later(jitter(4*time.Second, 6*time.Second), "wrong-chat message", func(ctx context.Context) error {
			client, seq, err := f.sayText(ctx, conv, "can you grab oat milk on the way home", nil)
			if err != nil {
				return err
			}
			f.later(jitter(4*time.Second, 6*time.Second), "unsend", func(ctx context.Context) error {
				body := mustJSON(map[string]any{"t": "unsend", "target": client, "target_seq": seq})
				_, _, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassControl, SelfCopy: true, RetractSeq: &seq,
					Notify: func(proto.ID) uint8 { return proto.NotifyRetract }})
				if err != nil {
					return err
				}
				f.later(2*time.Second, "sorry", func(ctx context.Context) error { return f.say(ctx, conv, "wrong chat 🙈", nil) })
				return nil
			})
			return nil
		})
	}
	// One group per person who talks to the host (each test account gets its own).
	if f.st.Name == f.cfg.Host && !f.st.GroupWith[person.String()] && cs.Kind == proto.KindDM && cs.Replies >= 2 {
		f.st.GroupWith[person.String()] = true
		f.later(jitter(12*time.Second, 20*time.Second), "group", func(ctx context.Context) error { return f.startGroup(ctx, person) })
	}
	return nil
}

// startGroup makes the group with the person and the other friends.
func (f *Friend) startGroup(ctx context.Context, owner proto.ID) error {
	others := []proto.ID{owner}
	for _, n := range f.cfg.Names {
		if n == f.st.Name {
			continue
		}
		id, err := f.lookup(ctx, "plain."+n)
		if err != nil {
			f.logf("group: @plain.%s: %v", n, err)
			continue
		}
		others = append(others, id)
	}
	id, err := f.createGroup(ctx, "Saturday ☀️", others)
	if err != nil {
		delete(f.st.GroupWith, owner.String())
		return err
	}
	f.logf("made group %s with %d others", id, len(others))
	// The opener is the host's one line to the group: it counts as a reply,
	// so the others' answers to it are not answered with it again.
	f.conv(id).Replies++
	f.later(3*time.Second, "group opener", func(ctx context.Context) error {
		return f.say(ctx, id, pick(persona(f.st.Name).Group), nil)
	})
	return nil
}

func (f *Friend) say(ctx context.Context, conv proto.ID, text string, quote *proto.Reply) error {
	_, _, err := f.sayText(ctx, conv, text, quote)
	return err
}

func (f *Friend) sayText(ctx context.Context, conv proto.ID, text string, quote *proto.Reply) (proto.ID, int64, error) {
	return f.sendMessage(ctx, conv, mustJSON(map[string]any{"t": "text", "text": text}), quote)
}

// sendCard reads p's card now, as the app's CardBuilder would, uploads its
// picture, and sends it with p's line.
func (f *Friend) sendCard(ctx context.Context, conv proto.ID, p Post) error {
	c := buildCard(ctx, p, f.logf)
	body := map[string]any{"t": "card", "text": p.Say}
	for k, v := range c.Members {
		body[k] = v
	}
	if c.JPEG != nil {
		if ref, err := f.uploadCardImage(ctx, conv, c); err != nil {
			f.logf("card picture: %v (sent without)", err)
		} else {
			body["image"] = ref
		}
	}
	_, _, err := f.sendMessage(ctx, conv, mustJSON(body), nil)
	return err
}

// profile sends this friend's name to a conversation once, before its
// first message there, so every member shows the name and not the handle.
func (f *Friend) profile(ctx context.Context, conv proto.ID) {
	cs := f.conv(conv)
	if cs.Profiled {
		return
	}
	name := persona(f.st.Name).Display
	if name == "" {
		name = title(f.st.Name)
	}
	body := mustJSON(map[string]any{"t": "profile", "name": name})
	if _, _, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassControl, SelfCopy: true}); err != nil {
		f.logf("profile: %v", err)
		return
	}
	cs.Profiled = true
}

// sendMessage sends a text or card: notify normal, ping to the quoted
// message's author (protocol §8). The friend's profile goes first, once.
func (f *Friend) sendMessage(ctx context.Context, conv proto.ID, body []byte, quote *proto.Reply) (proto.ID, int64, error) {
	f.profile(ctx, conv)
	client, seq, err := f.send(ctx, Send{Conv: conv, Body: body, Class: proto.ClassMessage, Reply: quote,
		Notify: func(a proto.ID) uint8 {
			if quote != nil && a == quote.SenderAccount {
				return proto.NotifyPing
			}
			return proto.NotifyNormal
		}})
	if err == nil {
		f.logf("sent in %s (seq %d)", conv, seq)
	}
	return client, seq, err
}

func mustJSON(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}
