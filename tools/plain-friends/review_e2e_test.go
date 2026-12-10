package main

// Review mode end to end against a running server (a local one; see
// docs/app-review-guide.md, "Testing the review accounts"):
//
//	PLAIN_FRIENDS_REVIEW_E2E=http://127.0.0.1:8080 PLAIN_REVIEW_EMAIL=… PLAIN_REVIEW_CODE=… \
//	PLAIN_REVIEW_TEAM_EMAIL=… PLAIN_REVIEW_TEAM_CODE=… [PLAIN_DEV_AUTH_SECRET=…] go test -run TestReviewE2E -v
//
// "plain-server review setup" must have made the accounts. Plain Team runs
// in-process; the reviewer signs in with its review code, publishes keys,
// and must get the hello in a DM, then an answer to its own message. With
// the dev secret, a stranger writes to Plain Team too and must get nothing.
// The comments must be seeded on plainbrowser.com.

import (
	"context"
	"os"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func TestReviewE2E(t *testing.T) {
	server := os.Getenv("PLAIN_FRIENDS_REVIEW_E2E")
	if server == "" {
		t.Skip("PLAIN_FRIENDS_REVIEW_E2E is not set")
	}
	dir := t.TempDir()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	var wg sync.WaitGroup
	defer wg.Wait()
	defer cancel()
	team, err := newFriend(&Config{Server: server, Names: []string{reviewTeamName}, Host: reviewTeamName,
		Review: &Review{Handle: reviewHandle, CommentsHost: "plainbrowser.com"}}, dir, reviewTeamName, 0)
	if err != nil {
		t.Fatal(err)
	}
	wg.Add(1)
	go func() { defer wg.Done(); team.run(ctx) }()

	type line struct {
		conv, id proto.ID
		reply    *proto.Reply
		text     string
	}
	// observer makes a person that records what it opens.
	type seen struct {
		mu    sync.Mutex
		got   map[string]int
		texts []string
		lines []line // every text, with its conversation, id and reply target
		convs map[proto.ID]bool
	}
	observer := func(name string) (*Friend, *seen) {
		p, err := newFriend(&Config{Server: server, Names: []string{}}, dir, name, 99)
		if err != nil {
			t.Fatal(err)
		}
		s := &seen{got: map[string]int{}, convs: map[proto.ID]bool{}}
		p.observe = func(in *Incoming) {
			if in.Header.SenderAccount == p.st.AccountID {
				return
			}
			s.mu.Lock()
			defer s.mu.Unlock()
			s.got[in.Body.T]++
			if in.Body.T == "text" && in.Body.Text != nil {
				s.texts = append(s.texts, *in.Body.Text)
				s.lines = append(s.lines, line{in.Header.ConversationID, in.Header.ClientID, in.Header.Reply, *in.Body.Text})
			}
			s.convs[in.Header.ConversationID] = true
		}
		return p, s
	}
	wait := func(p *Friend, s *seen, d time.Duration, done func() bool) bool {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(500 * time.Millisecond) {
			if err := p.poll(ctx); err != nil && !api.Transient(err) {
				t.Fatal(err)
			}
			s.mu.Lock()
			ok := done()
			s.mu.Unlock()
			if ok {
				return true
			}
		}
		return false
	}

	// The reviewer signs in with the review code, as the app does.
	me, ms := observer("reviewer")
	if err := me.c.EmailStart(ctx, os.Getenv("PLAIN_REVIEW_EMAIL")); err != nil {
		t.Fatal("start:", err)
	}
	in, err := me.c.EmailFinish(ctx, os.Getenv("PLAIN_REVIEW_EMAIL"), os.Getenv("PLAIN_REVIEW_CODE"))
	if err != nil {
		t.Fatal("finish:", err)
	}
	if in.Account.Handle == nil || *in.Account.Handle != reviewHandle {
		t.Fatalf("the review account is %+v", in.Account)
	}
	me.st.Session, me.st.AccountID, me.c.Token = in.SessionToken, in.Account.ID, in.SessionToken
	if err := me.ready(ctx); err != nil {
		t.Fatal("ready:", err)
	}
	// The hello arrives by itself, in one DM.
	if !wait(me, ms, 90*time.Second, func() bool { return ms.got["text"] >= len(reviewHello) && ms.got["profile"] > 0 }) {
		t.Fatalf("no hello: %v", ms.got)
	}
	var dm proto.ID
	for c := range ms.convs {
		dm = c
	}
	if len(ms.convs) != 1 || me.conv(dm).Kind != proto.KindDM {
		t.Fatalf("the hello came in %d conversations", len(ms.convs))
	}
	if !me.conv(dm).Head().IsMember(team.st.AccountID) {
		t.Fatal("the DM is not with Plain Team")
	}
	if me.conv(dm).Names[team.st.AccountID.String()] != "" {
		t.Log("profile name:", me.conv(dm).Names[team.st.AccountID.String()])
	}
	// review setup made them friends: the DM is a conversation, not a request.
	if states, err := me.c.ConversationStates(ctx); err != nil || states[dm] != "accepted" {
		t.Fatalf("the DM's state is %q (%v), want accepted", states[dm], err)
	}
	before := ms.got["text"]
	if _, _, err := me.sayText(ctx, dm, "hi, is this end-to-end encrypted?", nil); err != nil {
		t.Fatal("say:", err)
	}
	if !wait(me, ms, 30*time.Second, func() bool { return ms.got["text"] > before && ms.got["receipt"] > 0 }) {
		t.Fatalf("no answer: %v", ms.got)
	}
	// The hello is one line, and a text gets the first tip.
	ms.mu.Lock()
	texts := append([]string(nil), ms.texts...)
	ms.mu.Unlock()
	if len(texts) < 2 || texts[0] != reviewWords.Hello || texts[len(texts)-1] != reviewWords.Tips[0] {
		t.Fatalf("the words were %q", texts)
	}

	// A file sent as a reply to Plain Team's last line: a malformed one gets
	// nothing; a valid one gets exactly one "Got your file.", in this DM, as
	// a reply to that file.
	ms.mu.Lock()
	last := ms.lines[len(ms.lines)-1]
	before = len(ms.lines)
	ms.mu.Unlock()
	quote := &proto.Reply{ClientID: last.id, SenderAccount: team.st.AccountID}
	if _, _, err := me.sendMessage(ctx, dm, []byte(`{"t":"file","text":"no file here"}`), quote); err != nil {
		t.Fatal("malformed file:", err)
	}
	fileRef := map[string]any{"id": proto.NewV7(time.Now()).String(), "key": proto.B64(make([]byte, 32)), "sha256": proto.B64(make([]byte, 32)),
		"size": 4096, "expires_at": time.Now().Add(24 * time.Hour).UnixMilli(), "type": "application/pdf", "name": "Plan.pdf"}
	fileID, _, err := me.sendMessage(ctx, dm, mustJSON(map[string]any{"t": "file", "file": fileRef}), quote)
	if err != nil {
		t.Fatal("file:", err)
	}
	if !wait(me, ms, 30*time.Second, func() bool { return len(ms.lines) > before }) {
		t.Fatal("no answer to the file")
	}
	// Wait out one more reply delay: nothing else may come.
	wait(me, ms, 8*time.Second, func() bool { return false })
	ms.mu.Lock()
	got := append([]line(nil), ms.lines[before:]...)
	ms.mu.Unlock()
	if len(got) != 1 || got[0].text != reviewWords.File || got[0].conv != dm || got[0].reply == nil || got[0].reply.ClientID != fileID ||
		got[0].reply.SenderAccount != me.st.AccountID {
		t.Fatalf("the answers to the files were %+v, want one %q replying to %s", got, reviewWords.File, fileID)
	}

	// A stranger writes to Plain Team and gets nothing back.
	if secret := os.Getenv("PLAIN_DEV_AUTH_SECRET"); secret != "" {
		st, ss := observer("stranger")
		out, err := st.c.DevSignIn(ctx, secret, "review_e2e_stranger")
		if err != nil {
			t.Fatal("stranger sign-in:", err)
		}
		st.st.Session, st.st.AccountID, st.c.Token = out.SessionToken, out.Account.ID, out.SessionToken
		if out.Account.Handle == nil {
			if err := st.c.SetHandle(ctx, "stranger"+out.Account.ID.String()[:6]); err != nil {
				t.Fatal("stranger handle:", err)
			}
		}
		if err := st.ready(ctx); err != nil {
			t.Fatal("stranger ready:", err)
		}
		sdm, err := st.createDM(ctx, team.st.AccountID)
		if err != nil && api.Code(err) != "exists" {
			t.Fatal("stranger dm:", err)
		}
		if _, _, err := st.sayText(ctx, sdm, "hello?", nil); err != nil {
			t.Fatal("stranger say:", err)
		}
		if wait(st, ss, 15*time.Second, func() bool { return ss.got["text"] > 0 || ss.got["receipt"] > 0 }) {
			t.Fatalf("Plain Team answered a stranger: %v", ss.got)
		}
	}

	// The comments are seeded once.
	var mine int
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(time.Second) {
		_, comments, err := me.c.ReadComments(ctx, "plainbrowser.com")
		if err != nil {
			t.Fatal("comments:", err)
		}
		mine = 0
		for _, c := range comments {
			if c.Author != nil && c.Author.Handle == "plain.team" {
				mine++
			}
		}
		if mine >= len(reviewComments) {
			break
		}
	}
	if mine != len(reviewComments) {
		t.Fatalf("%d top-level comments by Plain Team, want %d", mine, len(reviewComments))
	}
}
