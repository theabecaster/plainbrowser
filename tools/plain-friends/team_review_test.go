package main

// Tests for review round 1 (Codex, part D): each names its finding.

import (
	"errors"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// 1. A consent the assistant could not save is taken again: the envelope's
// replay record, its seq and the cursor wait for the handler.
func TestReviewConsentRetriedAfterAFailure(t *testing.T) {
	fx := newTeamFixture(t)
	// No yes on the account: an off after a yes changes nothing (team-ai-consent).
	fx.ai.noYes = true
	p := fx.fs.person()
	row := fx.envelope(p, `{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"off","epoch":7}`, 1)
	dm := row.ConversationID
	seqBefore := fx.f.conv(dm).LastSeq
	fx.ai.consentErr = errors.New("database is locked")
	err := fx.f.take(fx.ctx, []api.Row{row})
	var later errRowLater
	if !errors.As(err, &later) {
		t.Fatalf("take: %v", err)
	}
	if fx.f.st.LastQ != 0 || fx.f.conv(dm).LastSeq != seqBefore || len(fx.f.st.Replay) != 0 || fx.fs.acked != 0 {
		t.Fatalf("taken before the handler's work was saved: q %d, seq %d, replay %d, acked %d",
			fx.f.st.LastQ, fx.f.conv(dm).LastSeq, len(fx.f.st.Replay), fx.fs.acked)
	}
	fx.ai.consentErr = nil
	if err := fx.f.take(fx.ctx, []api.Row{row}); err != nil {
		t.Fatal(err)
	}
	if len(fx.ai.consents) != 1 || fx.ai.consents[0].State != "off" || fx.f.st.LastQ != 1 || len(fx.f.st.Replay) != 1 || fx.fs.acked != 1 {
		t.Fatalf("consents %v, q %d, replay %d, acked %d", fx.ai.consents, fx.f.st.LastQ, len(fx.f.st.Replay), fx.fs.acked)
	}
	// And once taken, the same envelope again is a duplicate.
	if err := fx.f.process(fx.ctx, row); err == nil || !strings.Contains(err.Error(), "duplicate") {
		t.Fatalf("again: %v", err)
	}
}

// 3. Prekeys: one window at a time; only a window the server took, or
// one it shows with the same key, is marked uploaded; an auth error stops.
func TestReviewPrekeyUploads(t *testing.T) {
	fx := newTeamFixture(t)
	held := fx.f.st.Prekeys[0].NotBefore // the server shows this one (the current window)
	refusedHidden := fx.f.st.Prekeys[2].NotBefore
	for i := range fx.f.st.Prekeys {
		fx.f.st.Prekeys[i].Uploaded = false
	}
	fx.fs.prekeyAnswer = func(p *proto.Prekey) (int, string) {
		switch p.NotBefore {
		case held, refusedHidden:
			return 400, `{"error":"bad_window"}`
		}
		return 200, ""
	}
	if err := fx.f.topUp(fx.ctx); err != nil {
		t.Fatal(err)
	}
	if len(fx.fs.uploads) != len(fx.f.st.Prekeys) {
		t.Fatalf("not one window per request: %d uploads", len(fx.fs.uploads))
	}
	for _, p := range fx.f.st.Prekeys {
		want := p.NotBefore != refusedHidden
		if p.Uploaded != want {
			t.Fatalf("window %d: uploaded %v", p.NotBefore, p.Uploaded)
		}
	}
	// An auth error surfaces and marks nothing.
	fx.f.st.Prekeys[1].Uploaded = false
	fx.fs.prekeyAnswer = func(p *proto.Prekey) (int, string) { return 401, `{"error":"session_invalid"}` }
	if err := fx.f.topUp(fx.ctx); err == nil || api.Code(errors.Unwrap(err)) != "session_invalid" {
		t.Fatalf("auth error: %v", err)
	}
	if fx.f.st.Prekeys[1].Uploaded {
		t.Fatal("marked after an auth error")
	}
	// The server shows another key for a window: an error, not a mark.
	fx.fs.prekeyAnswer = func(p *proto.Prekey) (int, string) { return 400, `{"error":"bad_window"}` }
	other := fx.fs.person()
	fx.fs.mu.Lock()
	fx.fs.devs[fx.cfg.AccountID][0].Prekeys = fx.fs.devs[other.id][0].Prekeys
	fx.fs.mu.Unlock()
	fx.f.st.Prekeys[0].Uploaded = false
	if err := fx.f.topUp(fx.ctx); err == nil || !strings.Contains(err.Error(), "another key") {
		t.Fatalf("a foreign key: %v", err)
	}
}

// 4. A deletion takes the person's words out of a digest not yet sent;
// the digest is made again under a new key.
func TestReviewDeletionWithdrawsQueuedDigest(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.cfg.Mail.Daily = 1 // nothing goes at once: everything waits for the digest
	p, q := fx.fs.person(), fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "deleted person's words", true))
	fx.deliver(q, reportBody(proto.NewV4().String(), "Slow", "other words", true))
	fx.clock.set(time.Date(2026, 12, 9, 14, 0, 0, 0, time.UTC))
	if err := fx.team.makeDigest(); err != nil {
		t.Fatal(err)
	}
	var first, body string
	fx.team.db.QueryRow(`SELECT key, body FROM mail WHERE kind = 'digest'`).Scan(&first, &body)
	if !strings.Contains(body, "deleted person's words") {
		t.Fatal("setup")
	}
	if err := fx.team.purge(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	if n := fx.count(`SELECT count(*) FROM mail WHERE body LIKE '%deleted person%'`); n != 0 {
		t.Fatalf("the words are still in %d mails", n)
	}
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || fx.mail.sent[0].Key == first || strings.Contains(fx.mail.sent[0].Text, "deleted person") ||
		!strings.Contains(fx.mail.sent[0].Text, "other words") {
		t.Fatalf("rebuilt digest: %+v (old key %s)", fx.mail.sent, first)
	}
	// A sent digest's copy here is emptied by a later deletion.
	if err := fx.team.purge(fx.ctx, fx.f, q.id); err != nil {
		t.Fatal(err)
	}
	if n := fx.count(`SELECT count(*) FROM mail WHERE body LIKE '%other words%'`); n != 0 {
		t.Fatal("a sent digest keeps a deleted person's words")
	}
}

// 5. The deletion check covers the assistant's tables and the protocol state.
func TestReviewHeldAccountsEverywhere(t *testing.T) {
	fx := newTeamFixture(t)
	consentOnly, pinOnly, replayOnly := proto.NewV4(), fx.fs.person(), proto.NewV4()
	if _, err := fx.team.db.Exec(`CREATE TABLE IF NOT EXISTS assist_consent (account TEXT PRIMARY KEY, state TEXT)`); err != nil {
		t.Fatal(err)
	}
	fx.team.db.Exec(`INSERT INTO assist_consent (account, state) VALUES (?, 'yes')`, consentOnly.String())
	fx.f.recipients(fx.ctx, pinOnly.id)
	fx.f.st.Replay[replayOnly.String()+"|d|c"] = 1
	held, err := fx.team.heldAccounts(fx.f)
	if err != nil {
		t.Fatal(err)
	}
	got := map[proto.ID]bool{}
	for _, a := range held {
		got[a] = true
	}
	if !got[consentOnly] || !got[pinOnly.id] || !got[replayOnly] || got[fx.f.st.AccountID] {
		t.Fatalf("held %v", held)
	}
	// The purge takes the replay records too.
	fx.fs.deleted[replayOnly] = true
	if err := fx.team.purge(fx.ctx, fx.f, replayOnly); err != nil {
		t.Fatal(err)
	}
	if len(fx.f.st.Replay) != 0 {
		t.Fatal("replay records kept")
	}
}

// 10. One deadline: never past the server's time for the row plus 5 s,
// whatever the client claims; the answer's delivery ends with it.
func TestReviewQuestionDeadline(t *testing.T) {
	now := time.Now()
	rowAt := now.Add(-2 * time.Second).UnixMilli()
	if d := questionDeadline(now.Add(time.Hour), rowAt, now); !d.Equal(time.UnixMilli(rowAt).Add(questionBudget)) {
		t.Fatalf("a far client expiry was believed: %v", d.Sub(now))
	}
	if d := questionDeadline(now.Add(time.Second), rowAt, now); !d.Equal(now.Add(time.Second)) {
		t.Fatal("a near expiry was stretched")
	}
	if d := questionDeadline(now.Add(time.Hour), 0, now); !d.Equal(now.Add(questionBudget)) {
		t.Fatal("no row time: not bounded by now")
	}
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.ai.out = AssistOutcome{Send: true, Kind: "answer", Text: "x"}
	in := fx.in(p, question(proto.NewV4().String(), fx.clock.now().Add(time.Hour).Unix()))
	in.Row.At = fx.clock.now().Add(-questionBudget - time.Second).UnixMilli() // the server took it past its budget
	if err := fx.team.onEnvelope(fx.ctx, fx.f, in); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.asked) != 0 {
		t.Fatal("asked past the server-bounded deadline")
	}
}

func TestReviewWorkerFatalStopsTheLoop(t *testing.T) {
	fx := newTeamFixture(t)
	var stopped error
	saveFailed = func(f *Friend, err error) { stopped = err }
	fx.team.fatal(errors.New("disk full"))
	fx.team.tick(fx.ctx, fx.f)
	if stopped == nil || !strings.Contains(stopped.Error(), "disk full") {
		t.Fatal("a worker's failed save did not stop the process")
	}
}
