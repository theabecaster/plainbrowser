package main

import (
	"context"
	"errors"
	"io"
	"log"
	"strings"
	"sync"
	"testing"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// A stop by SIGTERM or SIGINT (a redeploy) ends 0 once the bot's work has
// stopped, so Litestream, its parent, ends 0 too and Railway sees no crash.
// An answer or a mail under way when it comes is left as it was, for the next
// start. A stop whose work does not end in time stays 1; other failures stay
// 1 and the halted state 2.

// blocking is a step that waits for its context and says when it started.
type blocking struct {
	once    sync.Once
	started chan struct{}
}

func newBlocking() *blocking { return &blocking{started: make(chan struct{})} }

func (b *blocking) enter(ctx context.Context) error {
	b.once.Do(func() { close(b.started) })
	<-ctx.Done()
	return ctx.Err()
}

func (b *blocking) wait(t *testing.T, what string) {
	t.Helper()
	select {
	case <-b.started:
	case <-time.After(10 * time.Second):
		t.Fatalf("%s never started", what)
	}
}

type blockingAI struct {
	fakeAI
	b *blocking
}

func (a *blockingAI) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	return AssistOutcome{}, a.b.enter(ctx)
}

type blockingMailer struct{ b *blocking }

func (m *blockingMailer) Send(ctx context.Context, x Mail) error { return m.b.enter(ctx) }

var quiet = log.New(io.Discard, "", 0)

func TestAStopWhileIdleEndsZero(t *testing.T) {
	fx := newTeamFixture(t)
	ctx, cancel := context.WithCancel(fx.ctx)
	if err := fx.team.startWorkers(ctx, fx.f); err != nil {
		t.Fatal(err)
	}
	cancel()
	if code := teamExit(nil, true, fx.team, quiet); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
}

func TestAStopDuringAnAnswerEndsZeroAndWritesNoHalfAnswer(t *testing.T) {
	fx := newTeamFixture(t)
	b := newBlocking()
	fx.team.ai = &blockingAI{b: b}
	p := fx.fs.person()
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	ctx, cancel := context.WithCancel(fx.ctx)
	if err := fx.team.startWorkers(ctx, fx.f); err != nil {
		t.Fatal(err)
	}
	b.wait(t, "the answer")
	cancel()
	if code := teamExit(nil, true, fx.team, quiet); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'answer'`); n != 0 {
		t.Fatalf("%d answers written by a stopped call", n)
	}
	if n := fx.count(`SELECT count(*) FROM questions WHERE state = 'asking'`); n != 1 {
		t.Fatalf("the stopped question was changed (%d still asking)", n)
	}
}

// A call that answers just as the stop comes writes nothing either.
type lateAI struct {
	fakeAI
	b *blocking
}

func (a *lateAI) Handle(ctx context.Context, q AssistQuestion) (AssistOutcome, error) {
	a.b.enter(ctx)
	return AssistOutcome{Send: true, Kind: "answer", Text: "late"}, nil
}

func TestAnAnswerThatComesAsTheStopDoesIsNotWritten(t *testing.T) {
	fx := newTeamFixture(t)
	b := newBlocking()
	fx.team.ai = &lateAI{b: b}
	p := fx.fs.person()
	fx.deliver(p, question(proto.NewV4().String(), fx.clock.now().Add(5*time.Second).Unix()))
	ctx, cancel := context.WithCancel(fx.ctx)
	if err := fx.team.startWorkers(ctx, fx.f); err != nil {
		t.Fatal(err)
	}
	b.wait(t, "the answer")
	cancel()
	if code := teamExit(nil, true, fx.team, quiet); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	if n := fx.count(`SELECT count(*) FROM outbox WHERE kind = 'answer'`); n != 0 {
		t.Fatal("a late answer was written after the stop")
	}
}

func TestAStopDuringAMailEndsZeroAndTheMailGoesAfterTheRestart(t *testing.T) {
	fx := newTeamFixture(t)
	b := newBlocking()
	fx.team.mail = &blockingMailer{b: b}
	p := fx.fs.person()
	fx.deliver(p, reportBody(proto.NewV4().String(), "Crash", "the page goes blank", true))
	ctx, cancel := context.WithCancel(fx.ctx)
	if err := fx.team.startWorkers(ctx, fx.f); err != nil {
		t.Fatal(err)
	}
	b.wait(t, "the mail")
	cancel()
	if code := teamExit(nil, true, fx.team, quiet); code != 0 {
		t.Fatalf("exit %d, want 0", code)
	}
	if n := fx.count(`SELECT count(*) FROM mail WHERE state = 'sent'`); n != 0 {
		t.Fatal("a mail cut short was marked sent")
	}
	// The next start (recoverMail, as startWorkers runs it): the report is still there and is
	// mailed, once; a try cut short may have reached Resend, so it goes in the next digest as
	// "May have been sent already", never dropped.
	if n := fx.count(`SELECT count(*) FROM mail`); n == 0 {
		t.Fatal("the mail was lost")
	}
	fx.team.mail = fx.mail
	if err := fx.team.recoverMail(); err != nil {
		t.Fatal(err)
	}
	d := fx.clock.now().Add(24 * time.Hour)
	fx.clock.set(time.Date(d.Year(), d.Month(), d.Day(), 14, 0, 0, 0, time.UTC)) // the next digest
	fx.team.runMail(fx.ctx)
	if len(fx.mail.sent) != 1 || !strings.Contains(fx.mail.sent[0].Text, "May have been sent already") ||
		!strings.Contains(fx.mail.sent[0].Text, "the page goes blank") {
		t.Fatalf("after the restart: %+v", fx.mail.sent)
	}
}

func TestOtherEndsKeepTheirCodes(t *testing.T) {
	fx := newTeamFixture(t)
	if code := teamExit(errReplaced, false, fx.team, quiet); code != 0 {
		t.Fatalf("replaced: %d", code)
	}
	if code := teamExit(errHalted, true, fx.team, quiet); code != 2 {
		t.Fatalf("halted: %d", code)
	}
	if code := teamExit(errors.New("stream"), false, fx.team, quiet); code != 1 {
		t.Fatalf("a failure: %d", code)
	}
	// A failure that came with the signal is still a failure.
	if code := teamExit(errors.New("stream"), true, fx.team, quiet); code != 1 {
		t.Fatalf("a failure at the stop: %d", code)
	}
	if code := teamExit(context.Canceled, true, fx.team, quiet); code != 0 {
		t.Fatalf("the run's own cancel at the stop: %d", code)
	}
	// A worker's failed save the receive loop did not see: not a clean stop.
	fx.team.fatal(errors.New("disk full"))
	if code := teamExit(nil, true, fx.team, quiet); code != 1 {
		t.Fatalf("a failed save at the stop: %d", code)
	}
	// Work that does not end in time: not a clean stop.
	wait := teamStopWait
	teamStopWait = 50 * time.Millisecond
	defer func() { teamStopWait = wait }()
	fx.team.workers.Add(1)
	defer fx.team.workers.Done()
	if code := teamExit(nil, true, fx.team, quiet); code != 1 {
		t.Fatalf("stuck work: %d", code)
	}
}
