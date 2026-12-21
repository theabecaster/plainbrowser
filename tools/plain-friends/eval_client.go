package main

// The eval client (docs/research/team-friend-design.md §12.4): the one eval
// account on the dev server, an ordinary E2EE Messages client built from the
// test friends' code. The runner (cmd/plain-team-eval) starts it:
//
//	plain-friends -eval-enroll -account FILE -server URL   create the account; prints its id only
//	plain-friends -eval-client -account FILE -server URL   relay bodies (evalwire.Line on stdin and stdout)
//
// The account file is the friend's state (keys and session), mode 0600,
// outside the repository; its contents are never printed or logged. The dev
// sign-in secret is read only to sign in (Config.Secret).

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/evalwire"
	"plainbrowser.com/plain-friends/proto"
)

// evalCardV is the consent card version the eval client's yes carries: the
// phone's current card (docs/research/team-consent-card.json "current"; a test
// checks it), never older than the bot's minimum (assist.MinConsentCardV).
const evalCardV = 3

// evalFriend opens the account file as a friend's state, after the server
// and file checks.
func evalFriend(server, account string, mustExist bool) (*Friend, error) {
	if err := evalwire.CheckServer(server); err != nil {
		return nil, err
	}
	if err := evalwire.CheckAccountFile(account, mustExist, evalwire.DefaultPlaces()); err != nil {
		return nil, err
	}
	abs, _ := filepath.Abs(account)
	dir, name := filepath.Dir(abs), strings.TrimSuffix(filepath.Base(abs), ".json")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	cfg := &Config{Server: strings.TrimRight(server, "/"), Names: []string{name}, Host: name}
	f, err := newFriend(cfg, dir, name, 0)
	if err != nil {
		return nil, errors.New("the account file could not be read") // never its contents
	}
	f.heartbeatPath = ""
	f.log = log.New(io.Discard, "", 0) // the friend's lines name the account: kept out
	return f, nil
}

// evalSignIn signs the eval account in with the dev sign-in when it has no
// session, under its own fixed name.
func evalSignIn(ctx context.Context, f *Friend) error {
	if f.st.Session != "" {
		f.c.Token = f.st.Session
		return nil
	}
	name, _, err := evalwire.AccountNames(f.st.path)
	if err != nil {
		return err
	}
	secret, err := f.cfg.Secret()
	if err != nil {
		return err
	}
	out, err := f.c.DevSignIn(ctx, secret, name)
	if err != nil {
		return fmt.Errorf("dev sign-in: %w", err)
	}
	if !f.st.AccountID.IsZero() && f.st.AccountID != out.Account.ID {
		return errors.New("the dev sign-in reached another account than the account file's")
	}
	f.st.Session, f.st.Bound, f.st.AccountID = out.SessionToken, false, out.Account.ID
	f.c.Token = out.SessionToken
	return f.st.save()
}

// evalEnroll creates the eval account and its device, writes the account
// file (0600, its folder 0700) and prints the account id only.
func evalEnroll(ctx context.Context, server, account string, out io.Writer) error {
	f, err := evalFriend(server, account, false)
	if err != nil {
		return err
	}
	if err := evalSignIn(ctx, f); err != nil {
		return err
	}
	me, err := f.c.Me(ctx)
	if err != nil {
		return err
	}
	if me.Handle == nil {
		_, handle, err := evalwire.AccountNames(f.st.path)
		if err != nil {
			return err
		}
		if err := f.c.SetHandle(ctx, handle); err != nil {
			return fmt.Errorf("handle: %w", err)
		}
	}
	if err := f.ready(ctx); err != nil {
		return err
	}
	if err := os.Chmod(f.st.path, 0o600); err != nil {
		return err
	}
	fmt.Fprintln(out, f.st.AccountID)
	return nil
}

// evalClient relays bodies between the runner and Plain Team: each "send"
// line goes to Plain Team in their DM, and each body Plain Team sends back
// comes out as a "recv" line. It first sends a consent yes for OpenAI and
// says its epoch in the "ready" line.
func evalClient(ctx context.Context, server, account string, in io.Reader, out io.Writer) error {
	release, err := evalwire.LockAccount(account)
	if err != nil {
		return err
	}
	defer release()
	f, err := evalFriend(server, account, true)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(out)
	var team proto.ID
	f.observe = func(m *Incoming) {
		if m.Header.SenderAccount != team || !strings.HasPrefix(m.Body.T, "team_") {
			return
		}
		enc.Encode(evalwire.Line{Op: "recv", Body: json.RawMessage(m.Raw)})
	}
	if err := evalSignIn(ctx, f); err != nil {
		return err
	}
	if err := f.ready(ctx); err != nil {
		return err
	}
	if team, err = f.lookup(ctx, evalwire.TeamHandle); err != nil {
		return fmt.Errorf("Plain Team's handle: %w", err)
	}
	dm := proto.DMConversationID(f.st.AccountID, team)
	if err := f.poll(ctx); err != nil && !api.Transient(err) {
		return err
	}
	if f.conv(dm).Head() == nil {
		if _, err := f.createDM(ctx, team); err != nil {
			return fmt.Errorf("the DM with Plain Team: %w", err)
		}
	}
	epoch := time.Now().UnixMilli()
	consent := mustJSON(map[string]any{"t": "team_consent", "v": 1, "provider": "openai", "card_v": evalCardV, "state": "yes", "epoch": epoch})
	if _, _, err := f.sendMessage(ctx, dm, consent, nil); err != nil {
		return fmt.Errorf("consent: %w", err)
	}
	enc.Encode(evalwire.Line{Op: "ready", Epoch: epoch})

	lines := make(chan evalwire.Line)
	go func() {
		defer close(lines)
		sc := bufio.NewScanner(in)
		sc.Buffer(make([]byte, 64<<10), 1<<20)
		for sc.Scan() {
			var l evalwire.Line
			if json.Unmarshal(sc.Bytes(), &l) == nil {
				lines <- l
			}
		}
	}()
	tick := time.NewTicker(300 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case l, ok := <-lines:
			if !ok {
				return nil // the runner closed stdin: done
			}
			if l.Op != "send" {
				continue
			}
			if err := evalSend(ctx, f, dm, l.Body, enc); err != nil {
				enc.Encode(evalwire.Line{Op: "error", Error: "send: " + err.Error()})
			}
		case <-tick.C:
			if err := f.poll(ctx); err != nil {
				if f.dropDeadSession(err) {
					if err := evalSignIn(ctx, f); err != nil {
						return err
					}
					if err := f.ready(ctx); err != nil {
						return err
					}
				} else if !api.Transient(err) {
					return err
				}
			}
		}
	}
}

// evalQuestionLife is a question's deadline from its send, as the app gives
// one (the runner's QuestionLife).
// The runner's -question-life reaches it as PLAIN_TEAM_EVAL_QUESTION_LIFE.
func evalQuestionLife() time.Duration {
	if d, err := time.ParseDuration(os.Getenv("PLAIN_TEAM_EVAL_QUESTION_LIFE")); err == nil && d > 0 {
		return d
	}
	return 8 * time.Second
}

// evalSend sends one body to Plain Team. A 429 (the eval account keeps a
// person's message limit, 30 a minute) is reported to the runner as a
// refusal with the server's wait: the runner sends that body again after it
// with a fresh deadline, so a refused send never loses a row (cmd/plain-team-eval).
func evalSend(ctx context.Context, f *Friend, dm proto.ID, body []byte, enc *json.Encoder) error {
	// A question's deadline runs from the moment it goes, not from when the
	// runner wrote it (a poll or an earlier send may have taken a while).
	var m map[string]any
	if json.Unmarshal(body, &m) == nil {
		if _, ok := m["expires"]; ok {
			m["expires"] = time.Now().Add(evalQuestionLife()).Unix()
			if fresh, err := json.Marshal(m); err == nil {
				body = fresh
			}
		}
	}
	start := time.Now().UnixMilli()
	_, _, err := f.sendMessage(ctx, dm, body, nil)
	if err == nil {
		// The runner names the late hop: when this send began and when the
		// server's accept came back (eval only; nothing else reads it).
		var head struct {
			ID string `json:"id"`
		}
		if json.Unmarshal(body, &head) == nil && head.ID != "" {
			enc.Encode(evalwire.Line{Op: "sent", Body: mustJSON(map[string]any{"id": head.ID, "start_ms": start, "done_ms": time.Now().UnixMilli()})})
		}
	}
	var ae *api.Error
	if err != nil && errors.As(err, &ae) && ae.Status == 429 {
		wait := ae.RetryAfter
		if wait <= 0 {
			wait = 5 * time.Second
		}
		enc.Encode(evalwire.Line{Op: "refused", Body: body, RetryAfterMS: wait.Milliseconds(), Error: "send: 429 " + ae.Code})
		return nil
	}
	return err
}
