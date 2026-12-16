package main

// Tests for review round 2 (Codex, part D): each names its finding.

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// fakeLitestream serves the replica's position and writes the shadow WAL
// the way Litestream 0.3 lays it out.
type fakeLitestream struct {
	mu       sync.Mutex
	idx, off int64
	down     bool
	dir, db  string
	gen      string
	srv      *httptest.Server
}

func newFakeLitestream(t *testing.T, db string) *fakeLitestream {
	if db == "" {
		db = filepath.Join(t.TempDir(), "plain-team.db")
	}
	l := &fakeLitestream{dir: filepath.Dir(db), db: db, gen: "g1"}
	l.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.down {
			w.WriteHeader(503)
			return
		}
		// The sync counter says many syncs ran: the gate must not care.
		fmt.Fprintf(w, "# HELP litestream_sync_count x\nlitestream_sync_count{db=%q} 999\n", l.db)
		fmt.Fprintf(w, "litestream_replica_wal_index{db=%q,name=\"s3\"} %d\nlitestream_replica_wal_offset{db=%q,name=\"s3\"} %d\n",
			l.db, l.idx, l.db, l.off)
	}))
	t.Cleanup(l.srv.Close)
	l.copyWAL(t, 0)
	return l
}

const fakePage = 4096

// copyWAL writes shadow WAL file index of the current generation: a WAL
// header and one frame per value (what a successful sync copies). It
// returns the file's size.
func (l *fakeLitestream) copyWAL(t *testing.T, index int, values ...string) int64 {
	l.mu.Lock()
	gen := l.gen
	l.mu.Unlock()
	meta := filepath.Join(l.dir, "."+filepath.Base(l.db)+"-litestream")
	wal := filepath.Join(meta, "generations", gen, "wal")
	if err := os.MkdirAll(wal, 0o700); err != nil {
		t.Error(err)
	}
	os.WriteFile(filepath.Join(meta, "generation"), []byte(gen+"\n"), 0o600)
	data := make([]byte, 32)
	data[10] = fakePage >> 8 // the page size, big-endian at 8..12
	for _, v := range values {
		frame := make([]byte, 24+fakePage)
		copy(frame[24+100:], v)
		data = append(data, frame...)
	}
	os.WriteFile(filepath.Join(wal, fmt.Sprintf("%08x.wal", index)), data, 0o600)
	return int64(len(data))
}

func (l *fakeLitestream) set(fn func()) { l.mu.Lock(); fn(); l.mu.Unlock() }

// marker is the value the gate last committed.
func marker(db *sql.DB) string {
	var v string
	db.QueryRow(`SELECT v FROM team_meta WHERE k = 'replica_marker'`).Scan(&v)
	return v
}

func gateDB(t *testing.T, path string) *sql.DB {
	db, err := openDB(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

// 1. Only the replica past the frame that holds a marker committed after
// the ticket confirms; failed syncs (nothing copied) confirm nothing; a new
// generation needs a new marker and the replica's move in it.
func TestRound2ReplicaGateMarker(t *testing.T) {
	l := newFakeLitestream(t, "")
	db := gateDB(t, l.db)
	g := newReplicaGate(l.srv.URL, l.db, db)
	g.every = 0
	ctx := context.Background()
	t0 := time.Now()
	g.Poll(ctx, true)
	m := marker(db)
	if m == "" {
		t.Fatal("no marker committed")
	}
	// The replica already stands at the shadow WAL's old end; syncs fail.
	l.set(func() { l.off = 32 })
	for range 5 {
		g.Poll(ctx, false)
	}
	if !g.Confirmed().IsZero() {
		t.Fatal("confirmed before the marker was copied")
	}
	end := l.copyWAL(t, 0, "older frames", m)
	l.set(func() { l.off = end - (24 + fakePage) }) // short of the marker's frame
	g.Poll(ctx, false)
	if !g.Confirmed().IsZero() {
		t.Fatal("confirmed with the replica short of the marker's frame")
	}
	l.set(func() { l.off = end })
	g.Poll(ctx, false)
	if g.Confirmed().Before(t0) {
		t.Fatalf("not confirmed with the replica past the marker: %s", g.Err())
	}
	c := g.Confirmed()
	l.set(func() { l.down = true })
	g.Poll(ctx, true)
	if g.Confirmed() != c || g.Err() == "" {
		t.Fatal("confirmed without metrics")
	}
	// A new generation.
	l.set(func() { l.down = false; l.gen = "g2" })
	l.copyWAL(t, 0)
	t1 := time.Now()
	g.Poll(ctx, true)
	m2 := marker(db)
	if m2 == m {
		t.Fatal("no new marker in the new generation")
	}
	end2 := l.copyWAL(t, 0, m2) // smaller than the old generation's offset
	g.Poll(ctx, false)
	if !g.Confirmed().Before(t1) {
		t.Fatal("the old generation's position confirmed the new one")
	}
	l.set(func() { l.off = end2 })
	g.Poll(ctx, false)
	g.Poll(ctx, false)
	if g.Confirmed().Before(t1) {
		t.Fatalf("not confirmed in the new generation: %s", g.Err())
	}
}

func TestRound2AcksWaitForTheReplica(t *testing.T) {
	l := newFakeLitestream(t, "")
	db := gateDB(t, l.db)
	g := newReplicaGate(l.srv.URL, l.db, db)
	g.every = 0
	f := &Friend{st: &State{LastQ: 10}, gate: g}
	f.saved = []savedQ{{prev: 0, q: 10, at: time.Now()}} // saved before the start
	if f.ackable(time.Now()) != 0 {
		t.Fatal("acknowledged at start before the replica")
	}
	f.saved = append(f.saved, savedQ{prev: 10, q: 15, at: time.Now()})
	f.st.LastQ = 15
	time.Sleep(time.Millisecond)
	g.Poll(context.Background(), true)
	end := l.copyWAL(t, 0, marker(db))
	l.set(func() { l.off = end })
	g.Poll(context.Background(), false)
	if f.ackable(time.Now()) != 15 {
		t.Fatalf("not acknowledged once replicated: %d", f.ackable(time.Now()))
	}
}

// runLitestream copies the latest marker and moves the replica past it,
// as a working Litestream does, until stop.
func runLitestream(t *testing.T, l *fakeLitestream, db *sql.DB) chan struct{} {
	stop := make(chan struct{})
	go func() {
		var frames []string // the WAL keeps every frame until a checkpoint
		for {
			select {
			case <-stop:
				return
			case <-time.After(30 * time.Millisecond):
				if m := marker(db); m != "" && (len(frames) == 0 || frames[len(frames)-1] != m) {
					frames = append(frames, m)
				}
				end := l.copyWAL(t, 0, frames...)
				l.set(func() { l.off = end })
			}
		}
	}()
	return stop
}

func TestRound2OutboxAndAcceptWaitForTheReplica(t *testing.T) {
	fx := newTeamFixture(t)
	l := newFakeLitestream(t, fx.path)
	fx.team.gate = newReplicaGate(l.srv.URL, l.db, fx.team.db)
	fx.team.gate.every = 0
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 0 {
		t.Fatal("a welcome went before the replica had it")
	}
	time.Sleep(time.Millisecond)
	fx.team.gate.Poll(fx.ctx, fx.team.gatedWaiting())
	end := l.copyWAL(t, 0, marker(fx.team.db))
	l.set(func() { l.off = end })
	fx.team.gate.Poll(fx.ctx, false)
	fx.team.runOutbox(fx.ctx, fx.f)
	if fx.count(`SELECT count(*) FROM outbox WHERE state = 'sent'`) != 1 {
		t.Fatalf("not sent once replicated: %s", fx.team.gate.Err())
	}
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
	stop := runLitestream(t, l, fx.team.db)
	defer close(stop)
	acceptWait = 5 * time.Second
	out.Reset()
	if code := teamMain([]string{"feedback", "reply", "1", "--text", text, "--json", "--db", fx.path}, &out, &errb,
		func(k string) string { return env[k] }); code != 0 || !strings.Contains(out.String(), `"accepted":true`) {
		t.Fatalf("%d %s %s", code, out.String(), errb.String())
	}
}

// 2. Nothing goes to Resend before the replica holds the attempt (its
// payload, key, first try and place in the share); a reservation the
// replica did not take in time is undone.
func TestRound2MailWaitsForTheReplica(t *testing.T) {
	fx := newTeamFixture(t)
	l := newFakeLitestream(t, fx.path)
	fx.team.gate = newReplicaGate(l.srv.URL, l.db, fx.team.db)
	fx.team.gate.every = 50 * time.Millisecond        // a marker at most every 100 ms: the fake copies every 30 ms
	fx.team.gate.remarkAfter = 300 * time.Millisecond // markers written before the fake ran are never copied
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "w", true))
	ctx, cancel := context.WithTimeout(fx.ctx, 500*time.Millisecond)
	fx.team.runMail(ctx)
	cancel()
	if len(fx.mail.keys) != 0 || fx.team.sentOn(fx.team.day()) != 0 ||
		fx.count(`SELECT count(*) FROM mail WHERE state = 'ready' AND tries = 0 AND first_try = 0`) != 1 {
		t.Fatal("sent, or kept its reservation, before the replica had it")
	}
	stop := runLitestream(t, l, fx.team.db)
	defer close(stop)
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 {
		t.Fatal("not sent once replicated")
	}
}

// 3. A deletion during a digest's uncertain attempt: the digest's other
// reports are not sent again as new; they are listed as "may have been sent".
func TestRound2DeletionKeepsAnAttemptedDigestUncertain(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.cfg.Mail.Daily = 1
	p, q := fx.fs.person(), fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "deleted words", true))
	fx.deliver(q, reportBody(proto.NewV4().String(), "Slow", "other words", true))
	fx.clock.set(time.Date(2026, 12, 9, 14, 0, 0, 0, time.UTC))
	fx.mail.fail = &mailError{ambiguous: true}
	fx.team.runMail(fx.ctx) // the digest is tried; no clear answer
	if fx.count(`SELECT count(*) FROM mail WHERE kind = 'digest' AND ambiguous = 1`) != 1 {
		t.Fatal("setup")
	}
	if err := fx.team.purge(fx.ctx, fx.f, p.id); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE kind = 'report' AND state = 'queued'`) != 0 ||
		fx.count(`SELECT count(*) FROM mail WHERE kind = 'report' AND state = 'unknown' AND body LIKE '%other words%'`) != 1 {
		t.Fatal("the other report would go again as new")
	}
	fx.mail.fail = nil
	fx.clock.set(time.Date(2026, 12, 10, 14, 0, 0, 0, time.UTC))
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || !strings.Contains(fx.mail.sent[0].Text, "May have been sent already") ||
		strings.Contains(fx.mail.sent[0].Text, "deleted words") {
		t.Fatalf("%+v", fx.mail.sent)
	}
}

// 6. The assistant's shortened deadline is the outbox row's; the question's
// clock starts when the server took it.
type deadlineAI struct {
	fakeAI
	shorten time.Duration
	seen    AssistQuestion
}

func (a *deadlineAI) Handle(_ context.Context, q AssistQuestion) (AssistOutcome, error) {
	a.seen = q
	return AssistOutcome{Send: true, Kind: "answer", Text: "x", Deadline: q.Received.Add(a.shorten)}, nil
}

func TestRound2DeadlineCarriedToDelivery(t *testing.T) {
	fx := newTeamFixture(t)
	ai := &deadlineAI{shorten: 4500 * time.Millisecond}
	fx.team.ai = ai
	p := fx.fs.person()
	in := fx.in(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	in.Row.At = fx.clock.now().Add(-time.Second).UnixMilli()
	if err := fx.team.onEnvelope(fx.ctx, fx.f, in); err != nil {
		t.Fatal(err)
	}
	fx.team.answerOne(fx.ctx)
	if ai.seen.Received.UnixMilli() != in.Row.At {
		t.Fatalf("received %v, want the server's row time", ai.seen.Received)
	}
	var exp int64
	fx.team.db.QueryRow(`SELECT expires FROM outbox WHERE kind = 'answer'`).Scan(&exp)
	if exp != in.Row.At+4500 {
		t.Fatalf("outbox deadline %d, want %d", exp, in.Row.At+4500)
	}
}

// 5 (core half) and 7. A purge or a withdrawn consent during a call
// leaves no answer; questions are erased whether or not the assistant is on.
type purgeDuringAI struct {
	fakeAI
	during func()
}

func (a *purgeDuringAI) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	a.during()
	return AssistOutcome{Send: true, Kind: "answer", Text: "x"}, nil
}

func TestRound2NoAnswerAfterPurgeOrOff(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	ai := &purgeDuringAI{}
	ai.during = func() { fx.team.purge(fx.ctx, fx.f, p.id) }
	fx.team.ai = ai
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	fx.team.answerOne(fx.ctx)
	if fx.count(`SELECT count(*) FROM outbox`) != 0 {
		t.Fatal("an answer was written after the purge")
	}
	q := fx.fs.person()
	ai.during = func() {
		fx.deliver(q, `{"t":"team_consent","v":1,"provider":"openai","card_v":1,"state":"off","epoch":9}`)
	}
	fx.deliver(q, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	fx.team.answerOne(fx.ctx)
	if fx.count(`SELECT count(*) FROM outbox WHERE kind = 'answer'`) != 0 {
		t.Fatal("an answer was written after consent was turned off")
	}
}

func TestRound2QuestionsErasedWithAIOff(t *testing.T) {
	fx := newTeamFixture(t)
	fx.team.db.Exec(`INSERT INTO questions (id, account, device, text, lang, provider, build, epoch, deadline, state)
		VALUES ('a', 'x', 'd', 'secret words', 'en', 'p', 1, 1, ?, 'pending')`, fx.clock.now().Add(time.Hour).UnixMilli())
	fx.team.cfg.AIOff = true
	if err := fx.team.startWorkers(canceled(), fx.f); err != nil {
		t.Fatal(err)
	}
	// The loops it started end at once (their context is done); wait for them before the
	// config changes under them.
	if !fx.team.stopWorkers(5 * time.Second) {
		t.Fatal("the workers did not end")
	}
	if fx.count(`SELECT count(*) FROM questions`) != 0 {
		t.Fatal("a question's words stay with the assistant off")
	}
	fx.team.cfg.AIOff = false
	fx.team.db.Exec(`INSERT INTO questions (id, account, device, text, lang, provider, build, epoch, deadline, state)
		VALUES ('b', 'x', 'd', 'secret words', 'en', 'p', 1, 1, ?, 'pending')`, fx.clock.now().Add(-time.Second).UnixMilli())
	fx.team.maintain(fx.ctx)
	if fx.count(`SELECT count(*) FROM questions`) != 0 {
		t.Fatal("an expired question survives upkeep")
	}
}

func canceled() context.Context {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	return ctx
}

// 8. A report's retention reaches every copy of its words, failed and
// may-have-been-sent mail included.
func TestRound2RetentionReachesEveryMailCopy(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "kept words", true))
	fx.team.db.Exec(`UPDATE mail SET state = 'unknown', listed = 1`)
	fx.team.closeReport(1, 0, "")
	fx.clock.add(91 * 24 * time.Hour)
	if err := fx.team.retention(); err != nil {
		t.Fatal(err)
	}
	if fx.count(`SELECT count(*) FROM mail WHERE body LIKE '%kept words%'`) != 0 {
		t.Fatal("an uncertain mail kept the words past the report's retention")
	}
}

// 11. A refund goes back to the day the place was taken from.
func TestRound2RefundToTheReservationsDay(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "w", true))
	fx.clock.set(time.Date(2026, 12, 9, 23, 59, 0, 0, time.UTC))
	var key string
	fx.team.db.QueryRow(`SELECT key FROM mail`).Scan(&key)
	if res, _, err := fx.team.reserveMail(key, "report"); res != reserved || err != nil {
		t.Fatal(res, err)
	}
	fx.clock.set(time.Date(2026, 12, 10, 0, 1, 0, 0, time.UTC))
	fx.team.db.Exec(`INSERT INTO mail_days (day, sent) VALUES ('2026-12-10', 1)`)
	if err := fx.team.mailAnswered(key, "report", &mailError{status: 422}); err != nil {
		t.Fatal(err)
	}
	if fx.team.sentOn("2026-12-09") != 0 || fx.team.sentOn("2026-12-10") != 1 {
		t.Fatalf("refunded to the wrong day: %d, %d", fx.team.sentOn("2026-12-09"), fx.team.sentOn("2026-12-10"))
	}
}

// 12. Operator text must be valid UTF-8; a place must be in the catalog.
func TestRound2OperatorInput(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "w", true))
	if _, code := runCLI(t, fx, "feedback", "reply", "1", "--text", base64.RawURLEncoding.EncodeToString([]byte{0xff, 0xfe, 'a'})); code == 0 {
		t.Fatal("invalid UTF-8 taken")
	}
	ok := base64.RawURLEncoding.EncodeToString([]byte("Fixed."))
	if _, code := runCLI(t, fx, "feedback", "reply", "1", "--text", ok, "--place", "settings.nonexistent"); code == 0 {
		t.Fatal("a place outside the catalog taken")
	}
	if _, code := runCLI(t, fx, "feedback", "reply", "1", "--text", ok, "--place", "settings.autofill"); code != 0 {
		t.Fatal("a catalog place refused")
	}
	// A newer build's place, from its help bundle.
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "help-2701010000.json"), []byte(`{"build":2701010000,"articles":[],"places":["settings.newThing"]}`), 0o600)
	fx.team.cfg.HelpDir = dir
	if !fx.team.knownPlace("settings.newThing") || fx.team.knownPlace("settings.other") {
		t.Fatal("help bundle places")
	}
}

// The Go catalog is the app's (HelpPlace.swift).
func TestRound2CatalogMatchesTheApp(t *testing.T) {
	b, err := os.ReadFile("../../Packages/PlainKit/Sources/BrowserCore/HelpPlace.swift")
	if err != nil {
		t.Skip("the app's sources are not here")
	}
	var app []string
	for _, m := range regexp.MustCompile(`case [a-zA-Z]+ = "([^"]+)"`).FindAllSubmatch(b, -1) {
		app = append(app, string(m[1]))
	}
	got := append([]string{}, catalogPlaces...)
	sort.Strings(app)
	sort.Strings(got)
	if strings.Join(app, ",") != strings.Join(got, ",") {
		t.Fatalf("catalog differs from HelpPlace.swift:\napp %v\ngo  %v", app, got)
	}
}

// New server rule: a welcome refused with 403 not_allowed (the greeting
// was cancelled) is done, never retried.
func TestRound2CancelledGreetingIsDone(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.dm(p)
	fx.fs.mu.Lock()
	fx.fs.refuseBundles = `{"error":"not_allowed"}`
	fx.fs.mu.Unlock()
	fx.team.runOutbox(fx.ctx, fx.f)
	var state, note string
	fx.team.db.QueryRow(`SELECT state, note FROM outbox WHERE kind = 'welcome'`).Scan(&state, &note)
	if state != "skipped" || !strings.Contains(note, "cancelled") {
		t.Fatalf("%s %s", state, note)
	}
}

// 4. The sender never holds the state lock across a request: while a
// bundle post hangs, the receive loop takes the lock at once; and the
// assistant is never called on the receive loop.
func TestRound2SenderLeavesTheLoopFree(t *testing.T) {
	fx := newTeamFixture(t)
	p := fx.fs.person()
	fx.team.onGreet(fx.ctx, fx.f, p.id)
	fx.dm(p)
	release := make(chan struct{})
	entered := make(chan struct{}, 8)
	fx.fs.mu.Lock()
	fx.fs.holdBundles = func() { entered <- struct{}{}; <-release }
	fx.fs.mu.Unlock()
	done := make(chan struct{})
	go func() { fx.team.runOutbox(fx.ctx, fx.f); close(done) }()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("no post")
	}
	locked := make(chan struct{})
	go func() { fx.f.mu.Lock(); fx.f.mu.Unlock(); close(locked) }()
	select {
	case <-locked:
	case <-time.After(time.Second):
		t.Fatal("the state lock is held across a request")
	}
	fx.fs.mu.Lock()
	fx.fs.holdBundles = nil
	fx.fs.mu.Unlock()
	close(release)
	<-done
	start := time.Now()
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	if time.Since(start) > time.Second || len(fx.ai.asked) != 0 {
		t.Fatal("the question was answered on the receive loop")
	}
}

var _ = errors.New
