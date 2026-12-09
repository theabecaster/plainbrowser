package main

// Tests for review round 1 (Codex, part D): each names its finding.

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// 1. A consent the assistant could not save is taken again: the envelope's
// replay record, its seq and the cursor wait for the handler.
func TestReviewConsentRetriedAfterAFailure(t *testing.T) {
	fx := newTeamFixture(t)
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

// 2. The replica gate: nothing counts as safe until Litestream's replica
// position covers a sync that began after it.
type fakeLitestream struct {
	mu             sync.Mutex
	sync, idx, off int64
	down           bool
	dir, db        string
	srv            *httptest.Server
}

func newFakeLitestream(t *testing.T, db string) *fakeLitestream {
	if db == "" {
		db = filepath.Join(t.TempDir(), "plain-team.db")
	}
	l := &fakeLitestream{dir: filepath.Dir(db), db: db}
	l.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.down {
			w.WriteHeader(503)
			return
		}
		fmt.Fprintf(w, "# HELP litestream_sync_count x\nlitestream_sync_count{db=%q} %d\n", l.db, l.sync)
		fmt.Fprintf(w, "litestream_replica_wal_index{db=%q,name=\"s3\"} %d\nlitestream_replica_wal_offset{db=%q,name=\"s3\"} %d\n",
			l.db, l.idx, l.db, l.off)
		fmt.Fprintf(w, "litestream_sync_count{db=\"/other.db\"} 999\n")
	}))
	t.Cleanup(l.srv.Close)
	l.shadow(t, "g1", 0, 100)
	return l
}

func (l *fakeLitestream) shadow(t *testing.T, gen string, index int, size int) {
	meta := filepath.Join(l.dir, "."+filepath.Base(l.db)+"-litestream")
	wal := filepath.Join(meta, "generations", gen, "wal")
	if err := os.MkdirAll(wal, 0o700); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(meta, "generation"), []byte(gen+"\n"), 0o600)
	os.WriteFile(filepath.Join(wal, fmt.Sprintf("%08x.wal", index)), bytes.Repeat([]byte{1}, size), 0o600)
}

func (l *fakeLitestream) set(fn func()) { l.mu.Lock(); fn(); l.mu.Unlock() }

func TestReviewReplicaGate(t *testing.T) {
	l := newFakeLitestream(t, "")
	g := newReplicaGate(l.srv.URL, l.db)
	g.every = 0
	ctx := context.Background()
	t0 := time.Now()
	g.Poll(ctx) // the ticket for everything before now
	if !g.Confirmed().IsZero() {
		t.Fatal("confirmed before any sync")
	}
	l.set(func() { l.sync = 1 })
	g.Poll(ctx)
	if !g.Confirmed().IsZero() {
		t.Fatal("one sync may have begun before the commit")
	}
	l.set(func() { l.sync = 2 })
	g.Poll(ctx) // target: the shadow WAL's end (index 0, 100 bytes)
	if !g.Confirmed().IsZero() {
		t.Fatal("confirmed with the replica behind")
	}
	l.set(func() { l.off = 100 })
	g.Poll(ctx)
	if g.Confirmed().Before(t0) {
		t.Fatal("not confirmed with the replica at the target")
	}
	// The metrics go away: nothing more is confirmed.
	c := g.Confirmed()
	l.set(func() { l.down = true; l.sync = 10; l.off = 500 })
	time.Sleep(5 * time.Millisecond)
	g.Poll(ctx)
	if g.Confirmed() != c || g.Err() == "" {
		t.Fatal("confirmed without metrics")
	}
	// A new generation: the replica's old position does not count.
	l.set(func() { l.down = false })
	l.shadow(t, "g2", 0, 50)
	t1 := time.Now()
	g.Poll(ctx)
	l.set(func() { l.sync = 13 })
	g.Poll(ctx)
	g.Poll(ctx)
	if !g.Confirmed().Before(t1) {
		t.Fatal("the old generation's position confirmed the new one")
	}
	l.set(func() { l.off = 50; l.sync = 15 })
	g.Poll(ctx)
	g.Poll(ctx)
	if g.Confirmed().Before(t1) {
		t.Fatal("not confirmed once the replica wrote in the new generation")
	}
}

func TestReviewAcksWaitForTheReplica(t *testing.T) {
	l := newFakeLitestream(t, "")
	g := newReplicaGate(l.srv.URL, l.db)
	g.every = 0
	f := &Friend{st: &State{LastQ: 10}, gate: g}
	f.saved = []savedQ{{prev: 0, q: 10, at: time.Now()}} // saved before the start
	if f.ackable(time.Now()) != 0 {
		t.Fatal("acknowledged at start before the replica")
	}
	f.saved = append(f.saved, savedQ{prev: 10, q: 15, at: time.Now()})
	f.st.LastQ = 15
	ctx := context.Background()
	g.Poll(ctx)
	l.set(func() { l.sync = 2; l.off = 100 })
	g.Poll(ctx)
	if f.ackable(time.Now()) != 15 {
		t.Fatalf("not acknowledged once replicated: %d", f.ackable(time.Now()))
	}
}

func TestReviewOutboxAndAcceptWaitForTheReplica(t *testing.T) {
	fx := newTeamFixture(t)
	l := newFakeLitestream(t, fx.path)
	fx.team.gate = newReplicaGate(l.srv.URL, l.db)
	fx.team.gate.every = 0
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 0 {
		t.Fatal("a welcome went before the replica had it")
	}
	fx.team.gate.Poll(fx.ctx)
	l.set(func() { l.sync = 2; l.off = 100 })
	fx.team.gate.Poll(fx.ctx)
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 1 {
		t.Fatal("not sent once replicated")
	}
	// An operator's reply is "accepted" only once replicated.
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "w", true))
	acceptWait = 300 * time.Millisecond
	t.Cleanup(func() { acceptWait = 30 * time.Second })
	env := map[string]string{"PLAIN_TEAM_REPLICA_METRICS": l.srv.URL}
	var out, errb bytes.Buffer
	text := "T2s"
	if code := teamMain([]string{"feedback", "reply", "1", "--text", text, "--json", "--db", fx.path}, &out, &errb,
		func(k string) string { return env[k] }); code != 0 || !strings.Contains(out.String(), `"accepted":false`) ||
		!strings.Contains(out.String(), `"queued":true`) {
		t.Fatalf("%d %s %s", code, out.String(), errb.String())
	}
	stop := make(chan struct{})
	defer close(stop)
	go func() { // Litestream keeps syncing; the replica keeps up
		for {
			select {
			case <-stop:
				return
			case <-time.After(50 * time.Millisecond):
				l.set(func() { l.sync++; l.off = 100 })
			}
		}
	}()
	acceptWait = 3 * time.Second
	out.Reset()
	if code := teamMain([]string{"feedback", "reply", "1", "--text", text, "--json", "--db", fx.path}, &out, &errb,
		func(k string) string { return env[k] }); code != 0 || !strings.Contains(out.String(), `"accepted":true`) {
		t.Fatalf("%d %s %s", code, out.String(), errb.String())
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
	in.Row.At = fx.clock.now().Add(-6 * time.Second).UnixMilli() // the server took it 6 s ago
	if err := fx.team.onEnvelope(fx.ctx, fx.f, in); err != nil {
		t.Fatal(err)
	}
	for fx.team.answerOne(fx.ctx) {
	}
	if len(fx.ai.asked) != 0 {
		t.Fatal("asked past the server-bounded deadline")
	}
}

// 11. The assistant's calls are off the receive loop; the outbox yields to
// a waiting queue row.
func TestReviewNoNetworkWorkHoldsTheQueue(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	start := time.Now()
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	if time.Since(start) > time.Second || len(fx.ai.asked) != 0 {
		t.Fatal("the question was answered on the receive loop")
	}
	other := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, other.id)
	fx.f.rx.sc = &streamConn{events: make(chan api.Event, 1)}
	fx.f.rx.sc.events <- api.Event{Name: "row"}
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 0 {
		t.Fatal("the outbox did not yield to a waiting row")
	}
	<-fx.f.rx.sc.events
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 1 {
		t.Fatal("not sent once the row was taken")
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
