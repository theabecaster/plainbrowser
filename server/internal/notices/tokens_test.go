package notices_test

import (
	"context"
	"math/rand/v2"
	"slices"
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

// tokenTarget is one person's comment, an account and reports about them.
type tokenTarget struct {
	ana, ben *user
	c, cr, m ids.ID
	event    string // the comment's decision, for appeals
}

type tokenVerb struct {
	name  string
	ready func(e *env, x *tokenTarget)
	read  func(e *env, x *tokenTarget) []string
	// can says whether the target is where the verb acts, so a fresh read
	// must act.
	can   func(e *env, x *tokenTarget) bool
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

// is says whether a query about the target holds.
func (e *env) is(sql string, args ...any) bool { return e.count(sql, args...) > 0 }

func visible(e *env, x *tokenTarget) bool {
	return e.is(`SELECT count(*) FROM comments WHERE id = $1 AND state = 'visible'`, x.c)
}

func restricted(e *env, x *tokenTarget) bool {
	return e.is(`SELECT count(*) FROM comments WHERE id = $1 AND state IN ('held', 'removed') AND body IS NOT NULL`, x.c)
}

func appealWaits(e *env, x *tokenTarget) bool {
	return e.is(`SELECT count(*) FROM mod_appeals WHERE event_id::text = $1 AND state = 'waiting'`, x.event)
}

func reportOpen(e *env, x *tokenTarget) bool {
	return e.is(`SELECT count(*) FROM reports WHERE report_id = $1 AND state = 'open' AND NOT hold`, x.m)
}

func banned(e *env, x *tokenTarget) bool {
	return e.is(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, x.ana.id)
}

func bannable(e *env, x *tokenTarget) bool {
	return !e.is(`SELECT count(*) FROM tombstones WHERE account_id = $1`, x.ana.id) &&
		(e.is(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NULL`, x.ana.id) ||
			e.is(`SELECT count(*) FROM pending_cases WHERE account_id = $1`, x.ana.id))
}

var tokenVerbs = []tokenVerb{
	{"comments hold", nil, func(e *env, x *tokenTarget) []string {
		tok, _, tr := e.commentRead(x.c)
		return commentVerbArgs("hold", x, tok, tr)
	}, visible, []string{"this build", "previous build", "repost", "retention", "wrong token"}},
	{"comments remove", nil, func(e *env, x *tokenTarget) []string {
		tok, _, tr := e.commentRead(x.c)
		return commentVerbArgs("remove", x, tok, tr)
	}, visible, []string{"this build", "previous build", "repost", "retention", "wrong token"}},
	{"comments restore", func(e *env, x *tokenTarget) {
		e.mustOps("comments", "hold", x.c.String(), "--account", "@ana")
	}, func(e *env, x *tokenTarget) []string {
		tok, rev, _ := e.commentRead(x.c)
		return commentVerbArgs("restore", x, tok, rev)
	}, restricted, []string{"this build", "previous build", "wrong token"}},
	// A removal the previous build made, read before any decision (review
	// 97-1): the backfill decides it, the person acknowledges it, and
	// retention deletes the decision.
	{"comments restore after the previous build", func(e *env, x *tokenTarget) {
		e.oldState(x.c, "removed")
		e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 6, $2)`, e.clock.Now(), x.c.String())
	}, func(e *env, x *tokenTarget) []string {
		tok, rev, _ := e.commentRead(x.c)
		return commentVerbArgs("restore", x, tok, rev)
	}, restricted, []string{"previous build", "backfill and retention", "wrong token"}},
	{"comments unsilence", func(e *env, x *tokenTarget) {
		e.mustOps("comments", "remove", x.c.String(), "--account", "@ana", "--rule", "6", "--silent", "--reason", "bulk spam")
	}, func(e *env, x *tokenTarget) []string {
		tok, rev, _ := e.commentRead(x.c)
		return commentVerbArgs("unsilence", x, tok, rev)
	}, func(e *env, x *tokenTarget) bool {
		return e.is(`SELECT count(*) FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active' AND silent`, x.c)
	}, []string{"this build", "previous build", "wrong token"}},
	{"appeals uphold", readyAppeal, func(e *env, x *tokenTarget) []string {
		_, rev, _ := e.commentRead(x.c)
		return []string{"appeals", "uphold", x.event, "--account", "@ana", "--rev", itoa(rev)}
	}, appealWaits, []string{"this build", "previous build", "wrong token"}},
	{"appeals reverse", readyAppeal, func(e *env, x *tokenTarget) []string {
		_, rev, _ := e.commentRead(x.c)
		return []string{"appeals", "reverse", x.event, "--account", "@ana", "--rev", itoa(rev)}
	}, appealWaits, []string{"this build", "previous build", "wrong token"}},
	{"reports close", nil, func(e *env, x *tokenTarget) []string {
		return []string{"reports", "close", x.m.String(), "--outcome", "no_action", "--rev", itoa(e.mrev(x.m))}
	}, reportOpen, []string{"this build", "previous build", "repost", "retention", "wrong token"}},
	{"reports hold", nil, func(e *env, x *tokenTarget) []string {
		return []string{"reports", "hold", x.m.String(), "on", "--reason", "lawyer", "--rev", itoa(e.mrev(x.m))}
	}, reportOpen, []string{"this build", "previous build", "repost", "retention", "wrong token"}},
	{"ban", nil, func(e *env, x *tokenTarget) []string {
		args := []string{"ban", x.ana.id.String(), "--rule", "6", "--comment-report", x.cr.String(), "--generation", e.generation(x.ana)}
		if r := e.banRev(x.ana); r != "0" {
			args = append(args, "--rev", r)
		}
		return args
	}, bannable, []string{"this build", "previous build", "retention", "delete account", "wrong token"}},
	{"unban", func(e *env, x *tokenTarget) {
		e.mustOps("ban", "@ana", "--rule", "3", "--reason", "account")
	}, func(e *env, x *tokenTarget) []string {
		return []string{"unban", x.ana.id.String(), "--generation", e.generation(x.ana), "--rev", e.banRev(x.ana)}
	}, banned, []string{"this build", "previous build", "wrong token"}},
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
	x.cr = e.report(x.ben, x.c)
	x.m = ids.NewV7(e.clock.Now())
	e.exec(`INSERT INTO reports (reporter, report_id, reporter_device, conversation_id, category, manifest_hash, request, reported, items, received_at)
		VALUES ($1, $2, $3, $4, 4, '\x00', '{}', ARRAY[$5]::uuid[], 1, $6)`, x.ben.id, x.m, x.ben.device, ids.NewV4(), x.ana.id, e.clock.Now())
	if kind == "retention" {
		// The thread outlives the 400 days retention needs.
		e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, x.c, e.clock.Now().Add(1000*day))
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

// withWrong is args with the value of flag replaced by a token read of
// another target (or another revision): what an operator would pass after
// reading the wrong thing.
func (e *env) withWrong(args []string, flag string, x *tokenTarget) []string {
	out := append([]string(nil), args...)
	for i := range out {
		if out[i] != flag {
			continue
		}
		switch flag {
		case "--rev":
			n := 0
			for _, c := range out[i+1] {
				n = n*10 + int(c-'0')
			}
			out[i+1] = itoa(n + 1)
		case "--incarnation":
			other, _, _ := e.commentRead(e.post(x.ana, "another comment"))
			out[i+1] = other
		case "--generation":
			out[i+1] = e.generation(x.ben)
		}
	}
	return out
}

// change makes one kind of change to the verb's target; afterwards the
// target is where the verb could act again (an A-B-A where one exists).
func (e *env) change(r *rand.Rand, verb, kind string, x *tokenTarget) {
	e.t.Helper()
	switch {
	case kind == "delete account":
		if err := e.app.Auth.DeleteWithoutSession(e.t.Context(), x.ana.id, true, nil, nil); err != nil {
			e.t.Fatal(err)
		}
	case kind == "backfill and retention":
		e.mustOps("notices", "backfill")
		ev := e.commentEvent(x.c)
		e.seen(x.ana, ev.ID, ev.Rev)
		e.clock.Advance(400 * day)
		e.runJob("expire_mod_events")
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
		// no A-B-A undoes; the fresh read then finds nothing to act on.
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

// acts runs a command that must act: it changes something.
func (e *env) acts(args ...string) {
	e.t.Helper()
	before := e.snapshot()
	e.mustOps(args...)
	if e.rows() == before[:strings.LastIndex(before, "|")] {
		e.t.Fatalf("plain-server %v changed nothing", args)
	}
}

func TestEveryTokenGoesStaleOnEveryChange(t *testing.T) {
	for _, seed := range []uint64{1, 2} {
		for _, v := range tokenVerbs {
			// Each case's own generator, from the seed and its name, so a
			// case run alone (-run) is the same case.
			order := rand.New(rand.NewPCG(seed, 2026))
			kinds := append([]string(nil), v.kinds...)
			order.Shuffle(len(kinds), func(i, j int) { kinds[i], kinds[j] = kinds[j], kinds[i] })
			for _, kind := range append([]string{"control"}, kinds...) {
				name := v.name + "/" + kind + "/" + itoa(int(seed))
				t.Run(name, func(t *testing.T) {
					r := rand.New(rand.NewPCG(seed, uint64(len(name))*7919+uint64(name[0])))
					e := newEnv(t)
					x := newTokenTarget(e, v.name, kind)
					if v.ready != nil {
						v.ready(e, x)
					}
					args := v.read(e, x)
					switch kind {
					case "control":
						e.acts(args...)
						return
					case "wrong token":
						for _, flag := range []string{"--incarnation", "--generation", "--rev"} {
							if slices.Contains(args, flag) {
								e.refusedStale(e.withWrong(args, flag, x)...)
							}
						}
						e.acts(args...)
						return
					}
					e.change(r, v.name, kind, x)
					e.refusedStale(args...)
					// What a fresh read gives acts, when there is still
					// something to act on (the backfill first, as the
					// refusal of a moved decision says).
					e.mustOps("notices", "backfill")
					if v.can(e, x) {
						e.acts(v.read(e, x)...)
					}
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

// Review 95-1: every write of a floor (here the stamp floor) takes one lock
// first, so a floor raised while another write is under way lands above it: a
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
	var held int
	if err := tx.QueryRow(ctx, `INSERT INTO stamp_floor (stamp) SELECT nextval('target_stamp') RETURNING stamp`).Scan(&held); err != nil {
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
	if n := e.count(`SELECT max(stamp) FROM stamp_floor`); n <= held {
		t.Fatalf("the forget left the stamp floor at %d, want above %d (the write it waited for)", n, held)
	}
}
