package notices_test

import (
	"context"
	"math/rand/v2"
	"testing"

	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The class of reviews 88 to 99 (tokens), tested as a class (the lead,
// 2026-12-11): a comment's token and an account's generation move with
// every write of the target or of one of its decisions, by any writer, and
// never come back to a value read before. Each step below is one such
// write, by this build's commands, by the previous build as raw SQL, or by
// any other writer of a decision row (a decision's state written alone,
// with no new revision; retention deleting an ended decision; a ban count
// forgotten). After each, the target's token must differ from every token
// it had before. Seeded: a failing schedule is replayed by its seed.

type stampStep struct {
	name string
	can  func() bool
	do   func() bool // false: nothing changed (a command refused), nothing to check
}

func TestATokenMovesWithEveryWrite(t *testing.T) {
	for seed := uint64(1); seed <= 8; seed++ {
		t.Run(itoa(int(seed)), func(t *testing.T) {
			r := rand.New(rand.NewPCG(seed, 99))
			e := newEnv(t)
			ana := e.user("ana")
			c := e.post(ana, "the person's words")
			e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, c, e.clock.Now().Add(5000*day))
			ctx := context.Background()

			state := func() string { return e.state(c) }
			isBanned := func() bool {
				return e.is(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, ana.id)
			}
			has := func(sql string, arg ids.ID) bool { return e.is(sql, arg) }
			acts := func(args ...string) bool {
				_, err := e.ops(args...)
				return err == nil
			}
			commentRevArgs := func(verb string, rev int, extra ...string) []string {
				args := append([]string{"comments", verb, c.String(), "--account", "@ana"}, extra...)
				if rev > 0 {
					args = append(args, "--rev", itoa(rev))
				}
				return args
			}
			// An ended decision's state written alone: no new revision.
			flip := func(where string, arg ids.ID) bool {
				e.exec(`UPDATE mod_events SET state = CASE state WHEN 'reversed' THEN 'closed' ELSE 'reversed' END
					WHERE id = (SELECT id FROM mod_events WHERE `+where+` AND state IN ('reversed', 'closed') ORDER BY rev LIMIT 1)`, arg)
				return true
			}
			// Retention deleting one ended decision (the oldest).
			drop := func(where string, arg ids.ID) bool {
				e.exec(`DELETE FROM mod_events WHERE id = (SELECT id FROM mod_events WHERE `+where+` AND state <> 'active' ORDER BY rev LIMIT 1)`, arg)
				return true
			}
			const ofComment = `comment_id = $1 AND kind = 'comment'`
			const ofBan = `account_id = $1 AND kind = 'ban'`
			ended := func(where string, arg ids.ID) bool {
				return has(`SELECT count(*) FROM mod_events WHERE `+where+` AND state <> 'active'`, arg)
			}
			active := func(where string, arg ids.ID) bool {
				return has(`SELECT count(*) FROM mod_events WHERE `+where+` AND state = 'active'`, arg)
			}

			commentSteps := []stampStep{
				{"this build holds it", func() bool { return state() == "visible" }, func() bool {
					_, _, tr := e.commentRead(c)
					return acts(commentRevArgs("hold", tr)...)
				}},
				{"this build removes it", func() bool { return state() == "visible" }, func() bool {
					_, _, tr := e.commentRead(c)
					return acts(commentRevArgs("remove", tr, "--rule", "6")...)
				}},
				{"this build restores it", func() bool { return state() != "visible" && active(ofComment, c) }, func() bool {
					_, rev, _ := e.commentRead(c)
					return acts(commentRevArgs("restore", rev)...)
				}},
				// Only the moves the previous build makes (origin/dev comments: Hold
				// a visible comment, Restore a held one, Remove any): a removed
				// comment stays removed there (review 110-3).
				{"the previous build writes its state", func() bool { return state() != "removed" }, func() bool {
					others := map[string][]string{"visible": {"held", "removed"}, "held": {"visible", "removed"}}[state()]
					e.oldState(c, others[r.IntN(len(others))])
					return true
				}},
				{"the backfill decides a hold", func() bool { return state() == "held" && !active(ofComment, c) }, func() bool {
					e.mustOps("notices", "backfill")
					return active(ofComment, c)
				}},
				{"a decision's state is written alone", func() bool { return ended(ofComment, c) }, func() bool { return flip(ofComment, c) }},
				{"retention deletes an ended decision", func() bool { return ended(ofComment, c) }, func() bool { return drop(ofComment, c) }},
			}
			accountSteps := []stampStep{
				{"this build bans", func() bool { return !isBanned() }, func() bool {
					args := []string{"ban", "@ana", "--rule", "3", "--reason", "account"}
					if rev := e.banRev(ana); rev != "0" {
						args = append(args, "--rev", rev)
					}
					return acts(args...)
				}},
				{"this build unbans", func() bool { return isBanned() && active(ofBan, ana.id) }, func() bool {
					return acts("unban", "@ana", "--rev", e.banRev(ana))
				}},
				{"the previous build bans or unbans", func() bool { return true }, func() bool {
					if isBanned() {
						e.oldUnban(ana)
					} else {
						e.oldBan(ana)
					}
					return true
				}},
				// The previous build's ban of a banned account, on another
				// report with the same rule: a new record, no change to the
				// row (review 112-1).
				{"the previous build bans the banned account again", isBanned, func() bool {
					e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) SELECT id, 'ban', ban_rule, $2 FROM accounts WHERE id = $1`, ana.id, e.clock.Now())
					return true
				}},
				{"a ban decision's state is written alone", func() bool { return ended(ofBan, ana.id) }, func() bool { return flip(ofBan, ana.id) }},
				{"retention deletes an ended ban decision", func() bool { return ended(ofBan, ana.id) }, func() bool { return drop(ofBan, ana.id) }},
				// Only once there is something to forget: a count or a decision.
				{"retention forgets the ban", func() bool {
					return !isBanned() && !active(ofBan, ana.id) &&
						(ended(ofBan, ana.id) || e.is(`SELECT count(*) FROM target_changes WHERE target = 'b:' || $1::text`, ana.id))
				}, func() bool {
					e.exec(`DELETE FROM mod_events WHERE `+ofBan, ana.id)
					if err := modevents.ForgetBanCounts(ctx, e.app.Pool); err != nil {
						t.Fatal(err)
					}
					return true
				}},
			}

			seenComment := map[string]string{}
			seenAccount := map[string]string{}
			look := func(seen map[string]string, token, step string) {
				t.Helper()
				if was, ok := seen[token]; ok {
					t.Fatalf("seed %d: after %q the token is %s, the one read after %q", seed, step, token, was)
				}
				seen[token] = step
			}
			tok, _, _ := e.commentRead(c)
			look(seenComment, tok, "the start")
			look(seenAccount, e.generation(ana), "the start")
			for i := range 30 {
				onComment := r.IntN(2) == 0
				steps := accountSteps
				if onComment {
					steps = commentSteps
				}
				var open []stampStep
				for _, s := range steps {
					if s.can() {
						open = append(open, s)
					}
				}
				if len(open) == 0 {
					continue
				}
				s := open[r.IntN(len(open))]
				e.clock.Advance(day)
				if !s.do() {
					continue
				}
				step := itoa(i) + ": " + s.name
				if onComment {
					tok, _, _ := e.commentRead(c)
					look(seenComment, tok, step)
				} else {
					look(seenAccount, e.generation(ana), step)
				}
			}
		})
	}
}
