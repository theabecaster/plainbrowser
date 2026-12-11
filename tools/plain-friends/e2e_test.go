package main

// End to end against a running dev server (local or the real dev one):
//
//	PLAIN_FRIENDS_E2E=http://127.0.0.1:8080 PLAIN_DEV_AUTH_SECRET=… go test -run TestE2E -v
//
// With PLAIN_FRIENDS_E2E_EXTERNAL=1 only the person runs, against friends
// already running (the deployed bot). The person's account stays on the
// server (name e2e<n>).
//
// The friends run in-process with a temporary state; "plain-server
// testers" must have made them first. A simulated person signs in, takes
// a handle, publishes keys, opens a DM with the host friend and writes a
// few messages. It must receive, verify and open real replies, a
// reaction, a card, the edit, the unsend and the group.

import (
	"context"
	"fmt"
	"math/rand/v2"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func TestE2E(t *testing.T) {
	server := os.Getenv("PLAIN_FRIENDS_E2E")
	if server == "" {
		t.Skip("PLAIN_FRIENDS_E2E is not set")
	}
	names := strings.Split(envOr("PLAIN_FRIENDS_NAMES", "ana,robin,kai"), ",")
	cfg := &Config{Server: server, Names: names, Host: names[0]}
	dir := t.TempDir()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	var wg sync.WaitGroup
	defer wg.Wait()
	defer cancel()
	// PLAIN_FRIENDS_E2E_EXTERNAL=1: the friends already run elsewhere (the
	// deployed bot); only the person runs here.
	for i, n := range names {
		if os.Getenv("PLAIN_FRIENDS_E2E_EXTERNAL") == "1" {
			break
		}
		f, err := newFriend(cfg, dir, n, i)
		if err != nil {
			t.Fatal(err)
		}
		wg.Add(1)
		go func() { defer wg.Done(); f.run(ctx) }()
	}

	// The person.
	pname := fmt.Sprintf("e2e%d", rand.IntN(1_000_000))
	me, err := newFriend(cfg, dir, pname, 99)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	got := map[string]int{}
	var convs = map[proto.ID]uint8{}
	me.observe = func(in *Incoming) {
		if in.Header.SenderAccount == me.st.AccountID {
			return // the person's own self copies
		}
		mu.Lock()
		defer mu.Unlock()
		k := in.Body.T
		if in.Header.Class == proto.ClassControl && k == "unsend" {
			k = "unsend"
		}
		got[k]++
		convs[in.Header.ConversationID] = me.conv(in.Header.ConversationID).Kind
	}
	if err := me.signIn(ctx); err != nil {
		t.Fatal(err)
	}
	if err := me.c.SetHandle(ctx, "e2e."+pname[3:]+"x"); err != nil {
		t.Fatal("handle:", err)
	}
	if err := me.ready(ctx); err != nil {
		t.Fatal("ready:", err)
	}
	var host proto.ID
	for i := 0; i < 60; i++ { // the friends get ready in parallel
		if host, err = me.lookup(ctx, "plain."+names[0]); err == nil {
			if d, err := me.c.Devices(ctx, host); err == nil && d.List != nil {
				break
			}
		}
		time.Sleep(time.Second)
	}
	if err != nil {
		t.Fatal("host friend:", err)
	}
	dm, err := me.createDM(ctx, host)
	if err != nil {
		t.Fatal("dm:", err)
	}
	lines := []string{"hey ana!", "are you free saturday?", "check this out https://www.youtube.com/watch?v=9bZkp7q19f0", "haha", "ok see you then", "what time?"}
	for i, l := range lines {
		if _, _, err := me.sayText(ctx, dm, l, nil); err != nil {
			t.Fatalf("say %d: %v", i, err)
		}
		deadline := time.Now().Add(20 * time.Second)
		for time.Now().Before(deadline) {
			if err := me.poll(ctx); err != nil && !api.Transient(err) {
				t.Fatal(err)
			}
			time.Sleep(500 * time.Millisecond)
		}
	}
	deadline := time.Now().Add(60 * time.Second)
	for time.Now().Before(deadline) {
		me.poll(ctx)
		mu.Lock()
		groups := 0
		for _, k := range convs {
			if k == proto.KindGroup {
				groups++
			}
		}
		done := got["edit"] > 0 && got["unsend"] > 0 && got["card"] > 0 && groups > 0 && got["text"] >= 6
		mu.Unlock()
		if done {
			break
		}
		time.Sleep(time.Second)
	}
	// The person's session ends; it signs in again as a returning device
	// (protocol §5) and still gets answers.
	if err := me.c.SignOut(ctx); err != nil {
		t.Fatal("sign-out:", err)
	}
	me.dropDeadSession(&api.Error{Status: 401, Code: "session_invalid"})
	if err := me.ready(ctx); err != nil {
		t.Fatal("return:", err)
	}
	mu.Lock()
	// Ana answers a text or, sometimes, a link card: either is an answer.
	before := got["text"] + got["card"]
	mu.Unlock()
	if _, _, err := me.sayText(ctx, dm, "back again", nil); err != nil {
		t.Fatal("say after return:", err)
	}
	returned := false
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end) && !returned; time.Sleep(time.Second) {
		me.poll(ctx)
		mu.Lock()
		returned = got["text"]+got["card"] > before
		mu.Unlock()
	}
	if !returned {
		t.Error("no answer after the person returned as a new device")
	}
	mu.Lock()
	defer mu.Unlock()
	t.Logf("received: %v, conversations: %d", got, len(convs))
	for _, k := range []string{"text", "card", "edit", "unsend", "receipt", "profile"} {
		if got[k] == 0 {
			t.Errorf("no %s arrived", k)
		}
	}
	groups := 0
	for _, k := range convs {
		if k == proto.KindGroup {
			groups++
		}
	}
	if groups == 0 {
		t.Error("no group arrived")
	}
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
