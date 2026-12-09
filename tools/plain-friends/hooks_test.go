package main

// The hooks a mode built on top of the test friends uses (main.go, Hooks
// and Mode), driven with fakes. A mode lives outside this repository (the
// App Review bot); this test keeps every hook it needs alive, so a public
// refactor cannot break it unseen.

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// recorder is a server that answers 204 to everything and records the paths.
type recorder struct {
	mu    sync.Mutex
	paths []string
}

func (r *recorder) start(t *testing.T) string {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		r.paths = append(r.paths, req.Method+" "+req.URL.Path)
		r.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(srv.Close)
	return srv.URL
}

func (r *recorder) got() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.paths...)
}

func hookFriend(t *testing.T, server string, h Hooks) *Friend {
	t.Helper()
	f, err := newFriend(&Config{Server: server, Names: []string{"hook"}, Host: "hook", Hooks: h}, t.TempDir(), "hook", 0)
	if err != nil {
		t.Fatal(err)
	}
	f.st.AccountID = proto.NewV4()
	return f
}

func text(from proto.ID, s string) *Incoming {
	return &Incoming{Header: &proto.Header{ConversationID: proto.NewV4(), SenderAccount: from, ClientID: proto.NewV4()},
		Body: &proto.Body{T: "text", Text: &s}}
}

// SignIn replaces the dev sign-in: its session and account are kept, its
// error is returned, and the dev secret is never read.
func TestHookSignIn(t *testing.T) {
	t.Setenv("PLAIN_DEV_AUTH_SECRET", "")
	account := proto.NewV4()
	calls := 0
	f := hookFriend(t, "http://127.0.0.1:1", Hooks{SignIn: func(ctx context.Context, f *Friend) (*api.SignedIn, error) {
		calls++
		return &api.SignedIn{SessionToken: "tok", Account: api.Account{ID: account}}, nil
	}})
	f.st.AccountID = proto.ID{}
	if err := f.signIn(context.Background()); err != nil || calls != 1 || f.st.Session != "tok" || f.st.AccountID != account {
		t.Fatalf("sign-in: %v, %d calls, %q", err, calls, f.st.Session)
	}
	fake := errors.New("fake refusal")
	g := hookFriend(t, "http://127.0.0.1:1", Hooks{SignIn: func(context.Context, *Friend) (*api.SignedIn, error) { return nil, fake }})
	if err := g.signIn(context.Background()); !errors.Is(err, fake) {
		t.Fatalf("the hook's error: %v", err)
	}
}

// Answers chooses whom the friend answers: a refused sender schedules
// nothing; an answered one gets the read receipt, typing and the reply.
func TestHookAnswers(t *testing.T) {
	stranger, person := proto.NewV4(), proto.NewV4()
	var asked []proto.ID
	f := hookFriend(t, "http://127.0.0.1:1", Hooks{Answers: func(ctx context.Context, f *Friend, from proto.ID) bool {
		asked = append(asked, from)
		return from == person
	}})
	f.onEnvelope(context.Background(), text(stranger, "hello?"))
	if len(f.jobs) != 0 {
		t.Fatalf("a refused sender got %d jobs", len(f.jobs))
	}
	f.onEnvelope(context.Background(), text(person, "hi"))
	if len(f.jobs) < 3 || len(asked) != 2 || asked[0] != stranger || asked[1] != person {
		t.Fatalf("jobs %d, asked %v", len(f.jobs), asked)
	}
	// No hook: everyone is answered.
	g := hookFriend(t, "http://127.0.0.1:1", Hooks{})
	g.onEnvelope(context.Background(), text(stranger, "hello?"))
	if len(g.jobs) < 3 {
		t.Fatalf("no hook: %d jobs", len(g.jobs))
	}
}

// NoAccept keeps every accept path shut: a request row sends nothing and
// leaves the conversation unaccepted. Without it the friend accepts.
func TestHookNoAccept(t *testing.T) {
	for _, no := range []bool{true, false} {
		rec := &recorder{}
		f := hookFriend(t, rec.start(t), Hooks{NoAccept: no})
		conv := proto.NewV4()
		if f.accepts() == no {
			t.Fatalf("NoAccept %v: accepts() %v", no, f.accepts())
		}
		if err := f.process(context.Background(), api.Row{Kind: "conversation_state", State: "request", ConversationID: conv}); err != nil {
			t.Fatal(err)
		}
		got := rec.got()
		if no && (len(got) != 0 || f.conv(conv).Accepted) {
			t.Fatalf("NoAccept: requests %v, accepted %v", got, f.conv(conv).Accepted)
		}
		if !no && (len(got) != 1 || !strings.HasSuffix(got[0], "/accept") || !f.conv(conv).Accepted) {
			t.Fatalf("accepting friend: requests %v", got)
		}
	}
}

// PlainAnswers: a reply never becomes the test friends' edit (or later
// tricks); without it, the second reply is the edit.
func TestHookPlainAnswers(t *testing.T) {
	for _, plain := range []bool{true, false} {
		f := hookFriend(t, "http://127.0.0.1:1", Hooks{PlainAnswers: plain})
		conv := proto.NewV4()
		f.conv(conv).Replies = 1
		_ = f.reply(context.Background(), conv, proto.NewV4(), "hi", false, nil) // no server: the send fails
		if plain && (f.conv(conv).Edited || f.conv(conv).Replies != 2) {
			t.Fatalf("plain answers: edited %v, replies %d", f.conv(conv).Edited, f.conv(conv).Replies)
		}
		if !plain && !f.conv(conv).Edited {
			t.Fatal("the test friend did not take the edit path")
		}
	}
	// A friend's line in a group: answered by the test friends only.
	for _, plain := range []bool{true, false} {
		f := hookFriend(t, "http://127.0.0.1:1", Hooks{PlainAnswers: plain})
		friend := proto.NewV4()
		f.friends[friend] = true
		in := text(friend, "made a group")
		f.conv(in.Header.ConversationID).Kind = proto.KindGroup
		f.onEnvelope(context.Background(), in)
		answered := len(f.jobs) == 1 && f.jobs[0].do == "answer the group"
		if answered == plain {
			t.Fatalf("PlainAnswers %v: group answer %v (%d jobs)", plain, answered, len(f.jobs))
		}
	}
}

// Tick runs on each pass for the friend, never for an observer.
func TestHookTick(t *testing.T) {
	var ticked []*Friend
	f := hookFriend(t, "http://127.0.0.1:1", Hooks{Tick: func(ctx context.Context, f *Friend) { ticked = append(ticked, f) }})
	f.tick(context.Background())
	if len(ticked) != 1 || ticked[0] != f {
		t.Fatalf("ticked %d", len(ticked))
	}
	f.observe = func(*Incoming) {}
	f.tick(context.Background())
	if len(ticked) != 1 {
		t.Fatal("an observer ticked")
	}
	hookFriend(t, "http://127.0.0.1:1", Hooks{}).tick(context.Background()) // no hook: nothing to run
}

// Mode: its flags, its Setup after the parse (server, state, names, hooks,
// production), the production guard, and at most one mode on.
func TestModes(t *testing.T) {
	saved := modes
	t.Cleanup(func() { modes = saved })
	modes = nil
	var on *bool
	RegisterMode(Mode{
		Flags: func(fs *flag.FlagSet) { on = fs.Bool("fake", false, "a fake mode") },
		Setup: func(s *Setup) (bool, error) {
			if !*on {
				return false, nil
			}
			if !s.Explicit["server"] {
				s.Config.Server = "https://api.plainbrowser.com"
			}
			s.StateDir = "/fake"
			s.Config.Names, s.Config.Host = []string{"fake"}, "fake"
			s.Config.Hooks = Hooks{NoAccept: true}
			s.Production = true
			return true, nil
		},
	})
	parse := func(args ...string) (*Setup, error) {
		fs := flag.NewFlagSet("t", flag.ContinueOnError)
		server := fs.String("server", "https://api.dev.plainbrowser.com", "")
		for _, m := range modes {
			m.Flags(fs)
		}
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		set := map[string]bool{}
		fs.Visit(func(f *flag.Flag) { set[f.Name] = true })
		return setup(&Config{Server: *server, Names: []string{"ana"}, Host: "ana"}, "/state", set)
	}
	s, err := parse()
	if err != nil || s.Config.Server != "https://api.dev.plainbrowser.com" || s.StateDir != "/state" || s.Config.Hooks.NoAccept {
		t.Fatalf("mode off: %v %+v", err, s)
	}
	if _, err := parse("-server", "https://api.plainbrowser.com"); err == nil {
		t.Fatal("the test friends ran against production")
	}
	s, err = parse("-fake")
	if err != nil || s.Config.Server != "https://api.plainbrowser.com" || s.StateDir != "/fake" || s.Config.Names[0] != "fake" || !s.Config.Hooks.NoAccept {
		t.Fatalf("mode on: %v %+v", err, s)
	}
	s, err = parse("-fake", "-server", "http://127.0.0.1:9")
	if err != nil || s.Config.Server != "http://127.0.0.1:9" {
		t.Fatalf("an explicit -server: %v %+v", err, s)
	}
	RegisterMode(Mode{Flags: func(*flag.FlagSet) {}, Setup: func(*Setup) (bool, error) { return true, nil }})
	if _, err := parse("-fake"); err == nil {
		t.Fatal("two modes on")
	}
}

// The state keeps a mode's fields under their JSON names, so a rebuilt bot
// neither greets nor seeds again.
func TestStateKeepsModeFields(t *testing.T) {
	dir := t.TempDir()
	st, err := loadState(dir, "team")
	if err != nil {
		t.Fatal(err)
	}
	st.Welcomed["acct"] = true
	st.CommentsSeeded = true
	if err := st.save(); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(st.path)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil || string(m["Welcomed"]) != `{"acct":true}` || string(m["CommentsSeeded"]) != "true" {
		t.Fatalf("JSON names: %v %s %s", err, m["Welcomed"], m["CommentsSeeded"])
	}
	back, err := loadState(dir, "team")
	if err != nil || !back.Welcomed["acct"] || !back.CommentsSeeded {
		t.Fatalf("round trip: %v", err)
	}
}
