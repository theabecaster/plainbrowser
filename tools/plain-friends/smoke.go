package main

// plain-friends smoke: the scripted sender of scripts/phone-smoke.sh
// (docs/testing.md, "Phone smoke"). One account of its own on the dev server
// (dev sign-in name smoke_<name>, a handle it takes itself), which writes to
// one person, the phone's account, in a DM that person accepted once. Each
// command is one short run: sign in or reuse the session, read the queue,
// act, save the state, print one JSON line on stdout. Logs go to stderr.
//
//	plain-friends smoke [flags] setup                 sign in, open the DM, say hello once; exit 3 until the person accepts
//	plain-friends smoke [flags] say -text T           a plain text
//	plain-friends smoke [flags] countdown -min N      a countdown of N minutes ("countdown": accepted or skipped)
//	plain-friends smoke [flags] photo                 a made-up profile photo in the DM (the card's sender picture)
//	plain-friends smoke [flags] cancel                cancel our newest countdown the server took
//	plain-friends smoke [flags] unsend                unsend our newest countdown the server took
//	plain-friends smoke [flags] answer -answer in     answer the person's newest countdown (in, late or out)
//	plain-friends smoke [flags] wait-answer -timeout S  wait for the person's answer to our newest countdown
//	plain-friends smoke [flags] poll                  read the queue; print what the person sent since
//
// Flags: -server (the dev server; the production one is refused), -state
// DIR (keys and session, mode 0600, outside the repo), -name (the sender's
// dev sign-in is smoke_<name>), -handle (the handle it takes once), -to
// (the person's handle). The dev sign-in secret comes from
// PLAIN_DEV_AUTH_SECRET or the login Keychain, as for the friends.

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf16"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// SmokeConv is what the smoke sender keeps of its DM with the person.
type SmokeConv struct {
	Hello bool `json:",omitempty"` // the first message (the request) was sent
	// Ours is our newest countdown; Peer the person's newest.
	Ours *SmokeCountdown `json:",omitempty"`
	Peer *SmokeCountdown `json:",omitempty"`
	// Answer is the person's newest answer to Ours ("in", "late", "out";
	// "" none or a plain reaction).
	Answer string `json:",omitempty"`
	// Events are what the person sent since the last poll printed them.
	Events []SmokeEvent `json:",omitempty"`
}

// SmokeCountdown is one countdown message.
type SmokeCountdown struct {
	Client proto.ID
	Seq    int64
	Key    string
	Author proto.ID
}

// SmokeEvent is one envelope from the person, as poll prints it.
type SmokeEvent struct {
	Kind    string   `json:"kind"`
	State   string   `json:"state,omitempty"`   // receipt
	Answer  string   `json:"answer,omitempty"`  // reaction
	Targets []string `json:"targets,omitempty"` // receipt, reaction target
	Seq     int64    `json:"seq"`
}

// smokeServerAllowed: the dev server, or a local one (tests); never
// production or any other host.
func smokeServerAllowed(s string) bool {
	switch strings.TrimRight(s, "/") {
	case "https://api.dev.plainbrowser.com":
		return true
	}
	return strings.HasPrefix(s, "http://127.0.0.1:") || strings.HasPrefix(s, "http://localhost:")
}

// countdownKey is MessagesCore's CountdownBody.key and the server's
// countdowns.Key: base64url(SHA-256(label ‖ conversation ‖ sender ‖
// client)[0:16]), the label its length byte then its ASCII.
func countdownKey(conv, sender, client proto.ID) string {
	const label = "plain.countdown.v1"
	b := append([]byte{byte(len(label))}, label...)
	b = append(append(append(b, conv[:]...), sender[:]...), client[:]...)
	sum := sha256.Sum256(b)
	return base64.RawURLEncoding.EncodeToString(sum[:16])
}

// countdownText is the countdown's text and its "line" (protocol §9
// "Countdowns"): the words, then "\n⏱ N min" for builds before
// countdowns, whose UTF-16 length is the line.
func countdownText(words string, minutes int) (string, int) {
	line := fmt.Sprintf("\n⏱ %d min", minutes)
	return words + line, len(utf16.Encode([]rune(line)))
}

// countdownAnswer reads a reaction body's countdown answer ("" for none).
func countdownAnswer(raw []byte) string {
	var b struct {
		T      string `json:"t"`
		Answer string `json:"answer"`
		Remove bool   `json:"remove"`
	}
	if json.Unmarshal(raw, &b) != nil || b.T != "reaction" || b.Remove {
		return ""
	}
	switch b.Answer {
	case "in", "late", "out":
		return b.Answer
	}
	return ""
}

// countdownOf reads a text or card body's countdown member: its duration
// in seconds, or 0 for none.
func countdownOf(raw []byte) int {
	var b struct {
		T         string `json:"t"`
		Countdown *struct {
			DurationS int `json:"duration_s"`
		} `json:"countdown"`
	}
	if json.Unmarshal(raw, &b) != nil || (b.T != "text" && b.T != "card") || b.Countdown == nil {
		return 0
	}
	return b.Countdown.DurationS
}

var answerEmoji = map[string]string{"in": "👍", "late": "⏳", "out": "👎"}

type smoke struct {
	f      *Friend
	to     string
	person proto.ID
	dm     proto.ID
	out    map[string]any
	err    error
}

func smokeMain(args []string) int {
	fs := flag.NewFlagSet("smoke", flag.ContinueOnError)
	server := fs.String("server", "https://api.dev.plainbrowser.com", "API base URL (dev only)")
	home, _ := os.UserHomeDir()
	stateDir := fs.String("state", filepath.Join(home, "Library", "Application Support", "plain-phone-smoke"), "state directory")
	name := fs.String("name", "phone", "the sender's name (dev sign-in smoke_<name>)")
	handle := fs.String("handle", "", "the handle the sender takes once (default <name>smoke)")
	to := fs.String("to", os.Getenv("PLAIN_SMOKE_TO"), "the person's handle (PLAIN_SMOKE_TO)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() < 1 {
		fmt.Fprintln(os.Stderr, "usage: plain-friends smoke [flags] setup|say|countdown|cancel|unsend|answer|wait-answer|poll")
		return 2
	}
	if !smokeServerAllowed(*server) {
		fmt.Fprintln(os.Stderr, "smoke: the dev server only (https://api.dev.plainbrowser.com, or a local one)")
		return 2
	}
	if *to == "" {
		fmt.Fprintln(os.Stderr, "smoke: no person: -to or PLAIN_SMOKE_TO")
		return 2
	}
	if *handle == "" {
		*handle = *name + "smoke"
	}
	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	cmd, rest := fs.Arg(0), fs.Args()[1:]
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	cfg := &Config{Server: strings.TrimRight(*server, "/"), Names: []string{*name}, Host: *name}
	f, err := newFriend(cfg, *stateDir, *name, 0)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	f.devSignIn, f.display = "smoke_"+*name, "Phone Smoke"
	f.log = log.New(os.Stderr, "[smoke] ", log.LstdFlags)
	// No redirect is followed: the secret and the session go to the dev
	// server only.
	f.c.HTTP = &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	s := &smoke{f: f, to: strings.TrimPrefix(*to, "@"), out: map[string]any{"cmd": cmd}}
	code := s.run(ctx, cmd, rest, *handle)
	if s.err != nil {
		f.dropDeadSession(s.err) // a session the server ended: the next run signs in again
	}
	if err := f.st.save(); err != nil {
		fmt.Fprintln(os.Stderr, "save:", err)
		code = 1
	}
	if code == 1 && s.out["error"] == nil {
		s.out["error"] = "failed"
	}
	s.out["ok"] = code == 0
	line, _ := json.Marshal(s.out)
	fmt.Println(string(line))
	return code
}

func (s *smoke) fail(err error) int {
	s.err = err
	s.out["error"] = err.Error()
	return 1
}

func (s *smoke) run(ctx context.Context, cmd string, args []string, handle string) int {
	if err := s.ready(ctx, handle); err != nil {
		return s.fail(err)
	}
	switch cmd {
	case "setup":
		return s.setup(ctx)
	case "poll":
		return s.poll(ctx)
	}
	if err := s.need(ctx); err != nil {
		return s.fail(err)
	}
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	text := fs.String("text", "", "the words")
	minutes := fs.Int("min", 2, "countdown length in minutes (1 to 240)")
	answer := fs.String("answer", "in", "in, late or out")
	timeout := fs.Int("timeout", 60, "seconds to wait")
	key := fs.String("key", "", "cancel, unsend: act only when our countdown has this key")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *key != "" && (s.conv().Ours == nil || s.conv().Ours.Key != *key) {
		return s.fail(fmt.Errorf("our countdown is not %s", *key))
	}
	switch cmd {
	case "say":
		if *text == "" {
			*text = "Phone smoke " + time.Now().Format("15:04:05")
		}
		return s.say(ctx, *text)
	case "countdown":
		if *minutes < 1 || *minutes > 240 {
			return s.fail(errors.New("-min is 1 to 240"))
		}
		if *text == "" {
			*text = "Phone smoke countdown"
		}
		return s.countdown(ctx, *text, *minutes)
	case "cancel":
		if *text == "" {
			*text = "Countdown cancelled"
		}
		return s.cancel(ctx, *text)
	case "unsend":
		return s.unsend(ctx)
	case "answer":
		return s.answer(ctx, *answer)
	case "wait-answer":
		return s.waitAnswer(ctx, time.Duration(*timeout)*time.Second)
	case "photo":
		return s.photo(ctx)
	}
	fmt.Fprintln(os.Stderr, "smoke: unknown command", cmd)
	return 2
}

// ready signs in (taking the handle once), finds the person and the DM,
// and reads the queue so the DM's chain is current.
func (s *smoke) ready(ctx context.Context, handle string) error {
	f := s.f
	f.observe = s.observe
	if err := f.signIn(ctx); err != nil {
		return err
	}
	f.c.Token = f.st.Session
	if !f.st.Bound {
		me, err := f.c.Me(ctx)
		if err != nil {
			return err
		}
		if me.Handle == nil {
			if err := f.c.SetHandle(ctx, handle); err != nil {
				return fmt.Errorf("handle %s: %w", handle, err)
			}
		}
	}
	if err := f.ready(ctx); err != nil {
		return err
	}
	if f.handle == "" { // ready reads the handle only on a first sign-in
		me, err := f.c.Me(ctx)
		if err != nil {
			return err
		}
		if me.Handle != nil {
			f.handle = *me.Handle
		}
	}
	s.out["sender"] = "@" + f.handleOr()
	id, err := f.lookup(ctx, s.to)
	if err != nil {
		return fmt.Errorf("@%s: %w", s.to, err)
	}
	s.person, s.dm = id, proto.DMConversationID(f.st.AccountID, id)
	return s.drain(ctx)
}

// drain reads the queue to its head (at most 20 pages).
func (s *smoke) drain(ctx context.Context) error {
	for i := 0; i < 20; i++ {
		page, err := s.f.page(ctx)
		if err != nil {
			return err
		}
		if len(page.Rows) == 0 {
			return nil
		}
	}
	return nil
}

func (s *smoke) conv() *SmokeConv {
	cs := s.f.conv(s.dm)
	if cs.Smoke == nil {
		cs.Smoke = &SmokeConv{}
	}
	return cs.Smoke
}

// observe keeps what the person sends in the DM (the friend's own
// behaviour stays off: no replies, no reactions).
func (s *smoke) observe(in *Incoming) {
	h := in.Header
	if h.ConversationID != s.dm || h.SenderAccount == s.f.st.AccountID {
		return
	}
	sc := s.conv()
	ev := SmokeEvent{Kind: in.Body.T, Seq: in.Row.Seq}
	switch in.Body.T {
	case "receipt":
		ev.State = in.Body.State
		for _, t := range in.Body.Targets {
			ev.Targets = append(ev.Targets, t.String())
		}
	case "reaction":
		ev.Answer = countdownAnswer(in.Raw)
		if in.Body.Target != nil {
			ev.Targets = []string{in.Body.Target.String()}
			if sc.Ours != nil && *in.Body.Target == sc.Ours.Client && in.Body.TAuthor != nil && *in.Body.TAuthor == s.f.st.AccountID {
				sc.Answer = ev.Answer
			}
		}
	case "text", "card":
		if countdownOf(in.Raw) > 0 {
			sc.Peer = &SmokeCountdown{Client: h.ClientID, Seq: in.Row.Seq, Author: h.SenderAccount,
				Key: countdownKey(s.dm, h.SenderAccount, h.ClientID)}
		}
	}
	sc.Events = append(sc.Events, ev)
	if len(sc.Events) > 50 {
		sc.Events = sc.Events[len(sc.Events)-50:]
	}
}

// personState is the person's state in the DM ("request" until they
// accept), or "" when the DM does not exist yet.
func (s *smoke) personState(ctx context.Context) (string, error) {
	members, err := s.f.c.Conversation(ctx, s.dm)
	if err != nil {
		if e := (*api.Error)(nil); errors.As(err, &e) && e.Status == http.StatusNotFound {
			return "", nil
		}
		return "", err
	}
	for _, m := range members {
		if m.AccountID == s.person {
			return m.State, nil
		}
	}
	return "", nil
}

// setup opens the DM and says hello once. Exit 0 when the person has
// accepted, 3 while the request waits for them.
func (s *smoke) setup(ctx context.Context) int {
	f := s.f
	if f.conv(s.dm).Head() == nil {
		if _, err := f.createDM(ctx, s.person); err != nil && api.Code(err) != "duplicate" {
			return s.fail(fmt.Errorf("open the DM: %w", err))
		}
	}
	sc := s.conv()
	if !sc.Hello {
		if _, _, err := f.sayText(ctx, s.dm, "Hi! I am Plain's phone smoke sender: I send a few test messages to this phone.", nil); err != nil {
			return s.fail(fmt.Errorf("hello: %w", err))
		}
		sc.Hello = true
	}
	st, err := s.personState(ctx)
	if err != nil {
		return s.fail(err)
	}
	s.out["person_state"] = st
	if st != "accepted" {
		return 3
	}
	return 0
}

// need refuses to act before the person accepted the DM.
func (s *smoke) need(ctx context.Context) error {
	if s.f.conv(s.dm).Head() == nil {
		return errors.New("no DM yet: run setup")
	}
	st, err := s.personState(ctx)
	if err != nil {
		return err
	}
	if st != "accepted" {
		return fmt.Errorf("@%s has not accepted the DM (state %q): run setup", s.to, st)
	}
	return nil
}

func (s *smoke) sent(client proto.ID, seq int64, res *api.SendResult) {
	s.out["client"], s.out["seq"], s.out["at_ms"] = client.String(), seq, proto.V7Millis(client)
	if res != nil {
		if res.Countdown != "" {
			s.out["countdown"] = res.Countdown
		}
		if res.AcceptedAt != 0 {
			s.out["accepted_at_ms"] = res.AcceptedAt
		}
	}
}

func (s *smoke) say(ctx context.Context, text string) int {
	client, seq, err := s.f.sayText(ctx, s.dm, text, nil)
	if err != nil {
		return s.fail(err)
	}
	s.sent(client, seq, nil)
	return 0
}

func (s *smoke) countdown(ctx context.Context, words string, minutes int) int {
	f := s.f
	text, line := countdownText(words, minutes)
	f.profile(ctx, s.dm)
	var res api.SendResult
	var client proto.ID
	// The key names the bundle's client id, which send makes: so the bundle
	// is built here with a client id chosen first.
	client = proto.NewV7(time.Now())
	key := countdownKey(s.dm, f.st.AccountID, client)
	body := mustJSON(map[string]any{"t": "text", "text": text, "countdown": map[string]any{"duration_s": minutes * 60, "line": line}})
	_, seq, err := f.sendAs(ctx, Send{Conv: s.dm, Body: body, Class: proto.ClassMessage,
		Notify:    func(proto.ID) uint8 { return proto.NotifyNormal },
		Countdown: map[string]any{"key": key, "duration_s": minutes * 60}, Result: &res}, client)
	if err != nil {
		return s.fail(err)
	}
	// Only a countdown the server took becomes ours: one it skipped is void
	// on the phones when another runs in the chat (one running countdown
	// per conversation, owner 2026-12-14), so cancel and unsend keep
	// naming the one that runs.
	if res.Countdown == "accepted" {
		s.conv().Ours, s.conv().Answer = &SmokeCountdown{Client: client, Seq: seq, Key: key, Author: f.st.AccountID}, ""
	}
	s.sent(client, seq, &res)
	s.out["key"], s.out["duration_s"] = key, minutes*60
	return 0
}

func (s *smoke) cancel(ctx context.Context, words string) int {
	c := s.conv().Ours
	if c == nil {
		return s.fail(errors.New("no countdown of ours"))
	}
	var res api.SendResult
	body := mustJSON(map[string]any{"t": "text", "text": words, "countdown_change": map[string]any{"target": c.Client, "cancel": true}})
	client, seq, err := s.f.send(ctx, Send{Conv: s.dm, Body: body, Class: proto.ClassMessage,
		Reply:           &proto.Reply{ClientID: c.Client, SenderAccount: c.Author},
		Notify:          func(proto.ID) uint8 { return proto.NotifyNormal },
		CountdownChange: map[string]any{"key": c.Key, "cancel": true}, Result: &res})
	if err != nil {
		return s.fail(err)
	}
	s.sent(client, seq, &res)
	s.out["key"] = c.Key
	return 0
}

func (s *smoke) unsend(ctx context.Context) int {
	c := s.conv().Ours
	if c == nil {
		return s.fail(errors.New("no countdown of ours"))
	}
	var res api.SendResult
	seq := c.Seq
	body := mustJSON(map[string]any{"t": "unsend", "target": c.Client, "target_seq": seq})
	client, at, err := s.f.send(ctx, Send{Conv: s.dm, Body: body, Class: proto.ClassControl, SelfCopy: true, RetractSeq: &seq,
		Notify:          func(proto.ID) uint8 { return proto.NotifyRetract },
		CountdownChange: map[string]any{"key": c.Key, "unsend": true}, Result: &res})
	if err != nil {
		return s.fail(err)
	}
	s.sent(client, at, &res)
	s.out["key"] = c.Key
	return 0
}

func (s *smoke) answer(ctx context.Context, answer string) int {
	emoji, ok := answerEmoji[answer]
	if !ok {
		return s.fail(errors.New("-answer is in, late or out"))
	}
	c := s.conv().Peer
	if c == nil {
		return s.fail(errors.New("no countdown from the person"))
	}
	body := mustJSON(map[string]any{"t": "reaction", "target": c.Client, "target_author": c.Author, "emoji": emoji, "remove": false, "answer": answer})
	client, seq, err := s.f.send(ctx, Send{Conv: s.dm, Body: body, Class: proto.ClassMessage, SelfCopy: true,
		Notify: func(a proto.ID) uint8 {
			if a == c.Author {
				return proto.NotifyQuiet
			}
			return proto.NotifyNone
		}})
	if err != nil {
		return s.fail(err)
	}
	s.sent(client, seq, nil)
	s.out["key"] = c.Key
	return 0
}

func (s *smoke) waitAnswer(ctx context.Context, d time.Duration) int {
	sc := s.conv()
	if sc.Ours == nil {
		return s.fail(errors.New("no countdown of ours"))
	}
	deadline := time.Now().Add(d)
	for sc.Answer == "" && time.Now().Before(deadline) && ctx.Err() == nil {
		sleep(ctx, 2*time.Second)
		if err := s.drain(ctx); err != nil && !api.Transient(err) {
			return s.fail(err)
		}
	}
	s.out["answer"], s.out["key"] = sc.Answer, sc.Ours.Key
	if sc.Answer == "" {
		return 4
	}
	return 0
}

func (s *smoke) poll(ctx context.Context) int {
	sc := s.conv()
	events := sc.Events
	if events == nil {
		events = []SmokeEvent{}
	}
	s.out["events"] = events
	sc.Events = nil
	return 0
}
