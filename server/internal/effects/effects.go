// Package effects collects what a moderation write does that a person can
// see: the person's decision entry and its app alert, the push and email
// queued for them, the reporters' quiet "Report reviewed" entries, the
// reports closed, and the bucket step (a banned/ object written or
// removed). Each place that makes such an effect reports it here, at the
// source (modevents, comments, auth, ops), to the Recorder the command's
// context carries; with none, reporting does nothing. A write and its dry
// run build their effects from the same reports, so the two cannot drift
// (docs/moderation-cli.md, "Dry runs").
//
// Every report names the transaction it was made in. Only the reports of
// one transaction count (Of): a transaction that ran again after a
// deadlock, or rolled back, leaves nothing behind.
package effects

import (
	"context"
	"sync"

	"plainbrowser.com/server/internal/ids"
)

// What a person's decision entry does.
const (
	// EntryNone: nothing is listed (a silent removal, a retraction).
	EntryNone = "none"
	// EntryQuiet: an entry is listed or changes, with no app alert (a hold,
	// a hold reversed, a reporter's "Report reviewed").
	EntryQuiet = "quiet"
	// EntryShown: an entry is listed or changes with an app alert (its
	// toast revision moves to the new revision).
	EntryShown = "entry"
)

// The bucket steps.
const (
	BucketNone   = "none"
	BucketPut    = "put"
	BucketDelete = "delete"
)

// Recorder collects one command's effects.
type Recorder struct {
	mu    sync.Mutex
	items []item
	main  any
	// OnBucket, when set, runs at each bucket step, in the step's
	// transaction, before the step's fence and change: skip leaves the
	// bucket alone (a dry run); an error refuses the write before the
	// bucket changes.
	OnBucket func(ctx context.Context, tx any) (skip bool, err error)
	// Repeat: the command resumes a claim an attempt marked, so a bucket
	// step of it may be done already. A repair (a missing banned/ object
	// written, a leftover one removed) is then made again even when the
	// bucket no longer needs it: it is harmless, and the resume makes, and
	// reports, the step its claim was confirmed with (RepeatBucket).
	Repeat bool
}

type kind int

const (
	kPerson kind = iota
	kQueued
	kReporter
	kClosed
	kBucket
)

type item struct {
	tx      any
	kind    kind
	account ids.ID
	entry   string
	alert   bool
	channel string
	n       int
	step    string
}

type key struct{}

// With returns ctx carrying r.
func With(ctx context.Context, r *Recorder) context.Context {
	return context.WithValue(ctx, key{}, r)
}

func from(ctx context.Context) *Recorder {
	r, _ := ctx.Value(key{}).(*Recorder)
	return r
}

func (r *Recorder) add(it item) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.items = append(r.items, it)
}

// Person reports a change of the account's decision entry, in tx: entry is
// EntryNone, EntryQuiet or EntryShown; alert says its toast revision moved
// to the new revision.
func Person(ctx context.Context, tx any, account ids.ID, entry string, alert bool) {
	if r := from(ctx); r != nil {
		r.add(item{tx: tx, kind: kPerson, account: account, entry: entry, alert: alert})
	}
}

// Queued reports a push or an email ("push", "email") queued for the
// account, in tx: an outbox row for it exists.
func Queued(ctx context.Context, tx any, account ids.ID, channel string) {
	if r := from(ctx); r != nil {
		r.add(item{tx: tx, kind: kQueued, account: account, channel: channel})
	}
}

// Reporter reports a reporter's quiet "Report reviewed" entry written or
// changed, in tx.
func Reporter(ctx context.Context, tx any, account ids.ID) {
	if r := from(ctx); r != nil {
		r.add(item{tx: tx, kind: kReporter, account: account, entry: EntryQuiet})
	}
}

// Closed reports n reports closed, in tx.
func Closed(ctx context.Context, tx any, n int) {
	if r := from(ctx); r != nil && n > 0 {
		r.add(item{tx: tx, kind: kClosed, n: n})
	}
}

// Bucket reports a bucket step (BucketPut, BucketDelete) about to be made in
// tx, before its fence, and marks tx as the write's own (Main). skip: leave
// the bucket alone (the command is a dry run).
func Bucket(ctx context.Context, tx any, step string) (skip bool, err error) {
	r := from(ctx)
	if r == nil {
		return false, nil
	}
	r.add(item{tx: tx, kind: kBucket, step: step})
	r.Main(tx)
	if r.OnBucket == nil {
		return false, nil
	}
	return r.OnBucket(ctx, tx)
}

// RepeatBucket reports whether the command resumes a marked claim: its
// repair steps are made again whatever the bucket holds now.
func RepeatBucket(ctx context.Context) bool {
	r := from(ctx)
	return r != nil && r.Repeat
}

// Main marks tx as the write's own transaction: the one whose effects are
// the write's.
func (r *Recorder) Main(tx any) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.main = tx
}

// IsMain reports whether tx is the write's own transaction.
func (r *Recorder) IsMain(tx any) bool {
	if r == nil {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.main != nil && r.main == tx
}

// Recipient is one account's effects, folded: the strongest entry, and
// whether anything alerted, queued a push or an email.
type Recipient struct {
	Account ids.ID
	// Reporter: the reporter's role (a quiet "Report reviewed" entry);
	// otherwise the person the decision is about.
	Reporter bool
	Entry    string
	Alert    bool
	Push     bool
	Email    bool
}

// Set is one transaction's effects.
type Set struct {
	// People are the persons decided on, in the order first reported;
	// Reporters the reporters told, in the same order.
	People, Reporters []Recipient
	ReportsClosed     int
	// Bucket is the last bucket step, or BucketNone.
	Bucket string
}

func rank(entry string) int {
	switch entry {
	case EntryShown:
		return 2
	case EntryQuiet:
		return 1
	}
	return 0
}

// Of folds the effects reported in tx.
func (r *Recorder) Of(tx any) Set {
	r.mu.Lock()
	defer r.mu.Unlock()
	s := Set{Bucket: BucketNone}
	people := map[ids.ID]int{}
	person := func(a ids.ID) *Recipient {
		i, ok := people[a]
		if !ok {
			i = len(s.People)
			people[a] = i
			s.People = append(s.People, Recipient{Account: a, Entry: EntryNone})
		}
		return &s.People[i]
	}
	reporters := map[ids.ID]bool{}
	for _, it := range r.items {
		if it.tx != tx {
			continue
		}
		switch it.kind {
		case kPerson:
			p := person(it.account)
			if rank(it.entry) > rank(p.Entry) {
				p.Entry = it.entry
			}
			p.Alert = p.Alert || it.alert
		case kQueued:
			p := person(it.account)
			p.Push = p.Push || it.channel == "push"
			p.Email = p.Email || it.channel == "email"
		case kReporter:
			if !reporters[it.account] {
				reporters[it.account] = true
				s.Reporters = append(s.Reporters, Recipient{Account: it.account, Reporter: true, Entry: EntryQuiet})
			}
		case kClosed:
			s.ReportsClosed += it.n
		case kBucket:
			s.Bucket = it.step
		}
	}
	return s
}
