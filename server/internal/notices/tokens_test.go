package notices_test

import (
	"context"
	"math/rand/v2"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The lead's principle (2026-12-11): a verb that changes a person's content
// or standing acts only on a token from the read the operator just made,
// and every such token changes on every change of its target. For every
// such verb: bring a target to where the verb acts, read what the operator
// passes (comments show, account history, reports show, appeals show),
// make one kind of change to the target (this build, the previous build as
// raw SQL, an author's repost under the same id, retention), then run the
// verb with what was read: it is refused and nothing changes. A control
// runs it right after the read and must act. Seeded and deterministic: the
// seed picks each change's variant and the order of the kinds.

// tokenTarget is one person's comment, an account and a report about it.
type tokenTarget struct {
	ana, ben *user
	c, m     ids.ID
	event    string // the comment's decision, for appeals
}

type tokenVerb struct {
	name  string
	ready func(e *env, x *tokenTarget)
	read  func(e *env, x *tokenTarget) []string
	kinds []string
}

// commentRead is comments show --json as the operator reads it: the
// comment's token, its active decision's revision (0: none) and the
// target's last decision's revision.
func (e *env) commentRead(c ids.ID) (token string, eventRev, targetRev int) {
	e.t.Helper()
	m := decode(e.t, e.mustOps("comments", "show", c.String(), "--json"))
	token = m["comment"].(map[string]any)["incarnation"].(string)
	if ev, ok := m["event"].(map[string]any); ok {
		eventRev = int(ev["rev"].(float64))
	}
	return token, eventRev, int(m["target_rev"].(float64))
}

func commentVerbArgs(verb string, x *tokenTarget, token string, rev int) []string {
	args := []string{"comments", verb, x.c.String(), "--account", "@ana"}
	if verb != "unsilence" {
		args = append(args, "--incarnation", token)
	}
	if rev > 0 {
		args = append(args, "--rev", itoa(rev))
	}
	if verb == "remove" {
		args = append(args, "--rule", "6")
	}
	return args
}

// oldState is the previous build's write of a comment's state.
func (e *env) oldState(c ids.ID, state string) {
	e.exec(`UPDATE comments SET state = $2 WHERE id = $1`, c, state)
}

var tokenVerbs = []tokenVerb{
	{"comments hold", nil, func(e *env, x *tokenTarget) []string {
		tok, _, tr := e.commentRead(x.c)
		return commentVerbArgs("hold", x, tok, tr)
	}, []string{"this build", "previous build", "repost", "retention"}},
	{"comments remove", nil, func(e *env, x *tokenTarget) []string {
		tok, _, tr := e.commentRead(x.c)
		return commentVerbArgs("remove", x, tok, tr)
	}, []string{"this build", "previous build", "repost", "retention"}},
	{"comments restore", func(e *env, x *tokenTarget) {
		e.mustOps("comments", "hold", x.c.String(), "--account", "@ana")
	}, func(e *env, x *tokenTarget) []string {
		tok, rev, _ := e.commentRead(x.c)
		return commentVerbArgs("restore", x, tok, rev)
	}, []string{"this build", "previous build"}},
	{"comments unsilence", func(e *env, x *tokenTarget) {
		e.mustOps("comments", "remove", x.c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk spam")
	}, func(e *env, x *tokenTarget) []string {
		tok, rev, _ := e.commentRead(x.c)
		return commentVerbArgs("unsilence", x, tok, rev)
	}, []string{"this build", "previous build"}},
	{"appeals uphold", readyAppeal, func(e *env, x *tokenTarget) []string {
		_, rev, _ := e.commentRead(x.c)
		return []string{"appeals", "uphold", x.event, "--account", "@ana", "--rev", itoa(rev)}
	}, []string{"this build", "previous build"}},
	{"appeals reverse", readyAppeal, func(e *env, x *tokenTarget) []string {
		_, rev, _ := e.commentRead(x.c)
		return []string{"appeals", "reverse", x.event, "--account", "@ana", "--rev", itoa(rev)}
	}, []string{"this build", "previous build"}},
	{"reports close", nil, func(e *env, x *tokenTarget) []string {
		return []string{"reports", "close", x.m.String(), "--outcome", "no_action", "--rev", itoa(e.mrev(x.m))}
	}, []string{"this build", "previous build", "repost", "retention"}},
	{"reports hold", nil, func(e *env, x *tokenTarget) []string {
		return []string{"reports", "hold", x.m.String(), "on", "--reason", "lawyer", "--rev", itoa(e.mrev(x.m))}
	}, []string{"this build", "previous build", "repost", "retention"}},
	{"ban", nil, func(e *env, x *tokenTarget) []string {
		args := []string{"ban", "@ana", "--rule", "3", "--reason", "account", "--generation", e.generation(x.ana)}
		if r := e.banRev(x.ana); r != "0" {
			args = append(args, "--rev", r)
		}
		return args
	}, []string{"this build", "previous build", "retention"}},
	{"unban", func(e *env, x *tokenTarget) {
		e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	}, func(e *env, x *tokenTarget) []string {
		return []string{"unban", "@ana", "--generation", e.generation(x.ana), "--rev", e.banRev(x.ana)}
	}, []string{"this build", "previous build"}},
}

// readyAppeal: the comment removed, the removal shown, its appeal waiting.
func readyAppeal(e *env, x *tokenTarget) {
	e.mustOps("comments", "remove", x.c.String(), "--account", "@ana", "--rule", "6")
	ev := e.commentEvent(x.c)
	e.seen(x.ana, ev.ID, ev.Rev)
	e.want(e.appeal(x.ana, ev.ID, "removed", ev.Rev, "Please look again at it."), 200, "")
	x.event = ev.ID
}

// newTokenTarget makes the target; for retention it first gives it a
// decision that was reversed, so retention has one to delete.
func newTokenTarget(e *env, verb, kind string) *tokenTarget {
	x := &tokenTarget{ana: e.user("ana"), ben: e.user("ben")}
	x.c = e.post(x.ana, "the person's words")
	e.report(x.ben, x.c)
	x.m = ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, x.ben.id, x.m, x.ben.device, ids.NewV4(), x.ana.id, e.clock.Now())
	if kind == "retention" {
		switch verb {
		case "comments hold", "comments remove":
			e.mustOps("comments", "hold", x.c.String(), "--account", "@ana")
			_, rev, _ := e.commentRead(x.c)
			e.mustOps("comments", "restore", x.c.String(), "--account", "@ana", "--rev", itoa(rev))
		case "ban":
			e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
			e.mustOps("unban", "@ana", "--rev", e.banRev(x.ana))
		}
	}
	return x
}

// change makes one kind of change to the verb's target; afterwards the
// target is where the verb could act again (an A-B-A where one exists).
func (e *env) change(r *rand.Rand, verb, kind string, x *tokenTarget) {
	e.t.Helper()
	switch {
	case kind == "retention" && strings.HasPrefix(verb, "reports"):
		e.exec(`DELETE FROM reports WHERE report_id = $1`, x.m) // purged
	case kind == "retention":
		e.clock.Advance(400 * day)
		e.runJob("expire_mod_events")
	case kind == "repost" && strings.HasPrefix(verb, "reports"):
		e.exec(`DELETE FROM reports WHERE report_id = $1`, x.m)
		e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
			VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, x.ben.id, x.m, x.ben.device, ids.NewV4(), x.ana.id, e.clock.Now())
	case kind == "repost":
		now := e.clock.Now()
		e.exec(`DELETE FROM comments WHERE id = $1`, x.c)
		e.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
			VALUES ($1, $2, $3, 'the person''s words', '\x00', 'visible', $4, $5, $5, $6)`, x.c, host, x.ana.id, comments.AuthorTag(host, x.ana.id), now, now.Add(365*day))
	case strings.HasPrefix(verb, "reports"):
		hold := func(on string) {
			if kind == "this build" {
				e.mustOps("reports", "hold", x.m.String(), on, "--reason", "check", "--rev", itoa(e.mrev(x.m)))
			} else {
				e.exec(`UPDATE reports SET hold = $2, hold_reason = 'check', hold_released_at = CASE WHEN $2 THEN hold_released_at ELSE $3 END WHERE report_id = $1`,
					x.m, on == "on", e.clock.Now())
			}
		}
		hold("on")
		hold("off")
	case verb == "ban" && kind == "this build":
		e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
		e.mustOps("unban", "@ana", "--rev", e.banRev(x.ana))
	case verb == "unban" && kind == "this build":
		e.mustOps("unban", "@ana", "--rev", e.banRev(x.ana))
		e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account", "--rev", e.banRev(x.ana))
	case verb == "ban":
		e.oldBan(x.ana)
		e.oldUnban(x.ana)
	case verb == "unban":
		e.oldUnban(x.ana)
		e.oldBan(x.ana)
	case kind == "previous build":
		was := e.state(x.c)
		other := []string{"held", "removed"}[r.IntN(2)]
		if was != "visible" {
			other = "visible"
		}
		e.oldState(x.c, other)
		e.oldState(x.c, was)
	case verb == "comments hold" || verb == "comments remove":
		// This build holds or removes it and restores it.
		if r.IntN(2) == 0 {
			e.mustOps("comments", "hold", x.c.String(), "--account", "@ana")
		} else {
			e.mustOps("comments", "remove", x.c.String(), "--account", "@ana", "--rule", "2")
		}
		_, rev, _ := e.commentRead(x.c)
		e.mustOps("comments", "restore", x.c.String(), "--account", "@ana", "--rev", itoa(rev))
	case verb == "comments restore":
		_, rev, _ := e.commentRead(x.c)
		e.mustOps("comments", "restore", x.c.String(), "--account", "@ana", "--rev", itoa(rev))
		_, _, tr := e.commentRead(x.c)
		e.mustOps("comments", "hold", x.c.String(), "--account", "@ana", "--rev", itoa(tr))
	default:
		// unsilence and appeals: the decision changes (a restore), which
		// no A-B-A undoes.
		_, rev, _ := e.commentRead(x.c)
		e.mustOps("comments", "restore", x.c.String(), "--account", "@ana", "--rev", itoa(rev))
	}
}

// refusedStale runs a command that must be refused, changing nothing.
func (e *env) refusedStale(args ...string) {
	e.t.Helper()
	before := e.snapshot()
	_, err := e.ops(args...)
	if err == nil || !(strings.HasPrefix(err.Error(), "refused") || strings.Contains(err.Error(), "no such")) {
		e.t.Fatalf("plain-server %v with what was read before the change: %v, want refused", args, err)
	}
	if after := e.snapshot(); after != before {
		e.t.Fatalf("plain-server %v changed something", args)
	}
}

func TestEveryTokenGoesStaleOnEveryChange(t *testing.T) {
	for _, seed := range []uint64{1, 2} {
		r := rand.New(rand.NewPCG(seed, 2026))
		for _, v := range tokenVerbs {
			kinds := append([]string(nil), v.kinds...)
			r.Shuffle(len(kinds), func(i, j int) { kinds[i], kinds[j] = kinds[j], kinds[i] })
			for _, kind := range append([]string{"control"}, kinds...) {
				t.Run(v.name+"/"+kind+"/"+itoa(int(seed)), func(t *testing.T) {
					e := newEnv(t)
					x := newTokenTarget(e, v.name, kind)
					if v.ready != nil {
						v.ready(e, x)
					}
					e.warned.Reset()
					args := v.read(e, x)
					if kind == "control" {
						e.mustOps(args...)
						return
					}
					e.change(r, v.name, kind, x)
					e.refusedStale(args...)
				})
			}
		}
	}
}

// Review 96-1: a removal given the comment's token and no --rev, replayed
// after a restore and after retention deleted both decisions, is refused:
// the token names the comment in the state that was read.
func TestARemovalIsNeverReplayedAfterRetention(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "removed, restored, forgotten")
	tok, _, _ := e.commentRead(c)
	remove := []string{"comments", "remove", c.String(), "--account", "@ana", "--rule", "6", "--incarnation", tok}
	e.mustOps(remove...)
	_, rev, _ := e.commentRead(c)
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(rev))
	e.clock.Advance(400 * day)
	e.runJob("expire_mod_events")
	if e.count(`SELECT count(*) FROM mod_events WHERE comment_id = $1`, c) != 0 {
		t.Fatal("retention kept the decision")
	}
	e.refused("read it again", remove...)
}

// The lead's ruling on review 96-3: --generation is for ban and unban only.
// invite hold|release and moderators add|remove are operator set-up verbs
// with no person's content at stake (docs/decisions.md); they refuse the
// flag rather than ignore it.
func TestGenerationIsForBanAndUnbanOnly(t *testing.T) {
	e := newEnv(t)
	e.user("ana")
	read := e.generation(e.user("ben"))
	for _, args := range [][]string{
		{"invite", "hold", "@ana", "--generation", read},
		{"moderators", "add", "@ana", "--generation", read},
	} {
		e.refused("only for ban and unban", args...)
	}
}

// Review 95-1: every write of the revision floor takes one lock first, so
// a floor raised while another write is under way lands above it: a
// generation read while the other was uncommitted never comes back. The
// forget waits for a floor write that holds the lock, then lands above it.
func TestFloorWritesWaitForEachOther(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.oldBan(ana)
	e.oldUnban(ana) // a ban count with no decision: the forget takes it
	ctx := context.Background()
	tx, err := e.app.Pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(31032, 0)`); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(ctx, `INSERT INTO mod_floor (rev) VALUES (10)`); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- modevents.ForgetBanCounts(ctx, e.app.Pool) }()
	// The forget is seen waiting for the lock (a state, not a sleep).
	waited := false
	for i := 0; i < 200 && !waited; i++ {
		waited = e.count(`SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND classid = 31032`) > 0
		if !waited {
			select {
			case err := <-done:
				t.Fatalf("the forget ran without waiting for the floor's lock (%v)", err)
			case <-time.After(50 * time.Millisecond):
			}
		}
	}
	if !waited {
		t.Fatal("the forget never waited for the floor's lock")
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT max(rev) FROM mod_floor`); n != 11 {
		t.Fatalf("the forget raised the floor to %d, want 11 (above the write it waited for)", n)
	}
}
