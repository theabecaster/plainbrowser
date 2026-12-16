package main

// What a new person sees from Plain Team, against the real dev server and
// its deployed bot (owner, 2026-12-16: "all users should have plain team as
// a thread on messages"):
//
//	PLAIN_TEAM_GREET_LIVE=https://<dev server> PLAIN_DEV_AUTH_SECRET=… go test -run TestTeamGreetLive -v
//
// Three new accounts, each a dev sign-in with a handle, as the app makes
// them:
//
//   - open: publishes its keys (opens Messages) and reads its queue at once;
//   - closed: publishes its keys, then reads nothing for 90 s (the app
//     closed), then reads;
//   - later: signs up (Passport) but publishes no keys for 60 s (Messages
//     never opened): nothing may come; then it opens Messages.
//
// Each must end with the Plain Team chat in its list: a DM that is not a
// request (no friend request to accept, no search), holding the welcome, a
// plain text message every build shows. Each account is deleted at the end
// (a dev account deletes without a second step).

import (
	"context"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

func TestTeamGreetLive(t *testing.T) {
	server := os.Getenv("PLAIN_TEAM_GREET_LIVE")
	if server == "" {
		t.Skip("PLAIN_TEAM_GREET_LIVE is not set")
	}
	cfg := &Config{Server: server}
	dir := t.TempDir()
	// PLAIN_TEAM_GREET_LIVE_DELETE=<name>,…: only delete the accounts an
	// earlier run left behind (its dev sign-in names), and stop.
	if names := os.Getenv("PLAIN_TEAM_GREET_LIVE_DELETE"); names != "" {
		for i, n := range strings.Split(names, ",") {
			ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
			me, err := newFriend(cfg, dir, n, 90+i)
			if err == nil {
				// The app's own test accounts sign in under their bare name
				// (PLAIN_TEAM_GREET_LIVE_RAW=1), this test's under friend_<name>.
				if os.Getenv("PLAIN_TEAM_GREET_LIVE_RAW") == "1" {
					// Signed in directly, to say whether the name found an
					// existing account (a new one is deleted at once too).
					secret, serr := cfg.Secret()
					if serr != nil {
						cancel()
						t.Errorf("%s: %v", n, serr)
						continue
					}
					out, derr := me.c.DevSignIn(ctx, secret, n)
					if derr == nil {
						me.c.Token, me.st.AccountID = out.SessionToken, out.Account.ID
						h := ""
						if out.Account.Handle != nil {
							h = *out.Account.Handle
						}
						t.Logf("%s: existing account %v, handle %q", n, !out.Created, h)
					}
					err = derr
				} else {
					err = me.signIn(ctx)
				}
			}
			cancel()
			if err != nil {
				t.Errorf("%s: sign-in: %v", n, err)
				continue
			}
			greetLiveDelete(t, me, n)
		}
		return
	}
	run := rand.IntN(1_000_000)
	cases := []struct {
		name      string
		holdKeys  time.Duration // signed up, Messages not opened yet
		holdReads time.Duration // keys published, the app closed
	}{
		{"open", 0, 0},
		{"closed", 0, 90 * time.Second},
		{"later", 60 * time.Second, 0},
	}
	var wg sync.WaitGroup
	for i, c := range cases {
		wg.Add(1)
		go func() {
			defer wg.Done()
			greetLiveCase(t, cfg, dir, fmt.Sprintf("gl%d%c", run, 'a'+i), c.name, c.holdKeys, c.holdReads)
		}()
	}
	wg.Wait()
}

func greetLiveCase(t *testing.T, cfg *Config, dir, pname, label string, holdKeys, holdReads time.Duration) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	fail := func(format string, a ...any) { t.Errorf("%s: "+format, append([]any{label}, a...)...) }
	me, err := newFriend(cfg, dir, pname, 98)
	if err != nil {
		fail("%v", err)
		return
	}
	var mu sync.Mutex
	var welcome *Incoming
	var welcomeAt time.Time
	me.observe = func(in *Incoming) {
		if in.Header.SenderAccount == me.st.AccountID || in.Header.Class != proto.ClassMessage {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		if welcome == nil && in.Body.T == "text" {
			welcome, welcomeAt = in, time.Now()
		}
	}
	if err := me.signIn(ctx); err != nil {
		fail("sign-in: %v", err)
		return
	}
	defer greetLiveDelete(t, me, label)
	if err := me.c.SetHandle(ctx, "gl."+pname[2:]); err != nil {
		fail("handle: %v", err)
		return
	}
	if holdKeys > 0 {
		// No device yet: nothing can be sealed to it, and the server answers
		// device_required to every Messages read until Messages opens.
		time.Sleep(holdKeys)
	}
	start := time.Now()
	if err := me.ready(ctx); err != nil {
		fail("ready: %v", err)
		return
	}
	if holdReads > 0 {
		time.Sleep(holdReads)
	}
	for ctx.Err() == nil {
		if err := me.poll(ctx); err != nil && !api.Transient(err) {
			fail("poll: %v", err)
			return
		}
		mu.Lock()
		got := welcome != nil
		mu.Unlock()
		if got {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	mu.Lock()
	w, at := welcome, welcomeAt
	mu.Unlock()
	if w == nil {
		fail("no welcome within 5 minutes")
		return
	}
	dm := w.Header.ConversationID
	team := w.Header.SenderAccount
	if kind := me.conv(dm).Kind; kind != proto.KindDM || dm != proto.DMConversationID(me.st.AccountID, team) {
		fail("the welcome came in conversation kind %d, not the DM", kind)
	}
	states, err := me.c.ConversationStates(ctx)
	if err != nil {
		fail("conversations: %v", err)
		return
	}
	text := ""
	if w.Body.Text != nil {
		text = *w.Body.Text
	}
	if strings.TrimSpace(text) == "" {
		fail("the welcome has no text")
	}
	if states[dm] == "request" || states[dm] == "" {
		fail("the chat's state is %q, not a chat in the list", states[dm])
	}
	t.Logf("%s: welcome %.1f s after Messages opened (%.1f s after the first read); chat state %q; %d conversations; text %d chars",
		label, at.Sub(start).Seconds(), at.Sub(start.Add(holdReads)).Seconds(), states[dm], len(states), len(text))
}

// greetLiveDelete deletes the test account (POST /v1/account/delete).
func greetLiveDelete(t *testing.T, me *Friend, label string) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "POST", strings.TrimRight(me.c.Base, "/")+"/v1/account/delete", strings.NewReader("{}"))
	if err != nil {
		t.Errorf("%s: delete: %v", label, err)
		return
	}
	req.Header.Set("Authorization", "Bearer "+me.c.Token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Plain-Client", "ios/1/1")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Errorf("%s: delete: %v (account %s left on the dev server)", label, err, me.st.AccountID)
		return
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Errorf("%s: delete answered %d %s (account %s left on the dev server)", label, resp.StatusCode, raw, me.st.AccountID)
		return
	}
	t.Logf("%s: account deleted", label)
}
