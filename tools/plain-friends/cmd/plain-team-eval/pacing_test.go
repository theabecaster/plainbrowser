package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/evalwire"
)

// A send the server refuses (429) is sent again after its wait with a fresh
// deadline, and its reply still comes back: the row is never lost. Sends are
// at least SendGap apart.
func TestARefusedSendIsSentAgainAfterItsWait(t *testing.T) {
	gap, tries := SendGap, SendTries
	SendGap, SendTries = 50*time.Millisecond, 4
	defer func() { SendGap, SendTries = gap, tries }()
	pr, pw := io.Pipe()
	b := &liveBot{in: pw, waiters: map[string]chan json.RawMessage{}, refused: map[string]chan time.Duration{}, done: make(chan struct{})}
	type sent struct {
		at      time.Time
		expires int64
	}
	var sends []sent
	go func() {
		sc := bufio.NewScanner(pr)
		for sc.Scan() {
			var l evalwire.Line
			json.Unmarshal(sc.Bytes(), &l)
			var body struct {
				ID      string `json:"id"`
				Expires int64  `json:"expires"`
			}
			json.Unmarshal(l.Body, &body)
			sends = append(sends, sent{time.Now(), body.Expires})
			if len(sends) == 1 {
				b.handle(evalwire.Line{Op: "refused", Body: l.Body, RetryAfterMS: 1100}, io.Discard)
				continue
			}
			b.handle(evalwire.Line{Op: "recv", Body: mustJSON(map[string]any{"t": "team_eval", "in_reply_to": body.ID, "ok": true})}, io.Discard)
		}
	}()
	body := map[string]any{"t": "team_q", "id": "q1", "expires": time.Now().Add(QuestionLife).Unix()}
	r, err := b.exchange(context.Background(), "q1", body)
	if err != nil || r == nil {
		t.Fatalf("the row was lost: %v", err)
	}
	if len(sends) != 2 {
		t.Fatalf("sends: %d, want 2", len(sends))
	}
	if wait := sends[1].at.Sub(sends[0].at); wait < time.Second {
		t.Fatalf("sent again after %s, before the server's wait", wait)
	}
	if sends[1].expires <= sends[0].expires {
		t.Fatalf("the second send kept the first deadline: %d then %d", sends[0].expires, sends[1].expires)
	}
}

// A send refused SendTries times is an error, never a pass or a fail.
func TestASendRefusedEveryTimeIsAnError(t *testing.T) {
	gap, tries := SendGap, SendTries
	SendGap, SendTries = time.Millisecond, 3
	defer func() { SendGap, SendTries = gap, tries }()
	pr, pw := io.Pipe()
	b := &liveBot{in: pw, waiters: map[string]chan json.RawMessage{}, refused: map[string]chan time.Duration{}, done: make(chan struct{})}
	n := 0
	go func() {
		sc := bufio.NewScanner(pr)
		for sc.Scan() {
			var l evalwire.Line
			json.Unmarshal(sc.Bytes(), &l)
			n++
			b.handle(evalwire.Line{Op: "refused", Body: l.Body, RetryAfterMS: 1}, io.Discard)
		}
	}()
	if _, err := b.exchange(context.Background(), "g1", map[string]any{"t": "team_eval_grade", "id": "g1"}); err == nil {
		t.Fatal("no error after every send was refused")
	}
	if n != 3 {
		t.Fatalf("sends: %d, want 3", n)
	}
}

// Sends are paced: never two within SendGap.
func TestSendsArePaced(t *testing.T) {
	gap := SendGap
	SendGap = 40 * time.Millisecond
	defer func() { SendGap = gap }()
	pr, pw := io.Pipe()
	go io.Copy(io.Discard, pr)
	b := &liveBot{in: pw}
	start := time.Now()
	for range 4 {
		if err := b.send(context.Background(), map[string]any{"t": "team_q"}); err != nil {
			t.Fatal(err)
		}
	}
	if took := time.Since(start); took < 3*SendGap {
		t.Fatalf("4 sends took %s, want at least %s", took, 3*SendGap)
	}
}
