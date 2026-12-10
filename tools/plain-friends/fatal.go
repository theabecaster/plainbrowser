package main

// The process-wide stop after a state save fails (stream.go, saveFailed).
// What a friend did is then ahead of its saved state, and only a restart
// from the disk can't answer a message twice. Every friend stops taking
// rows, sends the replies already due (5 s for all of them), and the
// process exits 1; the LaunchAgent starts it again. A reply scheduled but
// not yet due is lost, as it always was when the process stopped.

import (
	"context"
	"errors"
	"os"
	"sync"
	"time"
)

// fatalDrain is how long all friends together get to send their due replies.
const fatalDrain = 5 * time.Second

var fatal = newFatalState()

type fatalState struct {
	once     sync.Once
	stopping chan struct{} // closed: stop taking rows, drain, park
	drained  chan struct{} // one send per friend that drained
	deadline time.Time
	friends  int // friends in this process (main sets it)
}

func newFatalState() *fatalState {
	return &fatalState{stopping: make(chan struct{}), drained: make(chan struct{}, 64), friends: 1}
}

// osExit is os.Exit; tests replace it.
var osExit = os.Exit

// stopping reports whether a fatal stop began.
func (s *fatalState) isStopping() bool {
	select {
	case <-s.stopping:
		return true
	default:
		return false
	}
}

// begin starts the stop once; it returns the drain deadline.
func (s *fatalState) begin() time.Time {
	s.once.Do(func() {
		s.deadline = time.Now().Add(fatalDrain)
		close(s.stopping)
	})
	return s.deadline
}

// drainDue runs this friend's jobs that are already due, until the
// deadline, and reports that the friend drained.
func (f *Friend) drainDue(deadline time.Time) {
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	now := time.Now()
	for _, j := range f.jobs {
		if ctx.Err() != nil {
			break
		}
		if j.at.After(now) {
			continue // not due: lost (see the file comment)
		}
		if j.do == helloJob {
			// Review mode's hello is no reply: its record (Welcomed) would
			// not be saved, so the restart would say it all again. It is
			// said from the start after the restart instead.
			continue
		}
		if err := j.fn(ctx); err != nil {
			f.logf("%s: %v", j.do, err)
		}
	}
	f.jobs = nil
	fatal.drained <- struct{}{}
}

// errStopping: another friend's save failed and the process is stopping.
var errStopping = errors.New("stopping: a friend's state can't be saved")

// park is a friend's part of the stop: drain, then wait for the exit.
func (f *Friend) park(ctx context.Context) error {
	f.drainDue(fatal.begin())
	f.rx.state = "stopping: the state can't be saved"
	f.beat(true)
	<-ctx.Done() // the failing friend exits the process
	return errStopping
}

func exitOnSaveFailure(f *Friend, err error) {
	f.logf("FATAL: cannot save the state, so the bot stops (exit 1) and the LaunchAgent starts it "+
		"again in 30 s, until the disk is fixed: %v (docs/app-review-guide.md, \"Keeping Plain Team up\")", err)
	deadline := fatal.begin()
	f.drainDue(deadline)
	// Wait for the other friends' due replies, then exit.
	for n := 1; n < fatal.friends; n++ {
		select {
		case <-fatal.drained:
		case <-time.After(time.Until(deadline)):
			n = fatal.friends
		}
	}
	osExit(1)
}
