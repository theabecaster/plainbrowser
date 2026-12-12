package notices_test

import (
	"context"
	"math/rand/v2"
	"testing"
	"time"
)

// The class of reviews 88 to 99 (evidence keeps), tested as a class (the
// lead, 2026-12-11): a report is kept from either build's retention while,
// and only while, some restriction resting on it is within its own bound,
// and no restriction's bound or end ever moves another's. The model below
// tracks each restriction on its own, from the test's side:
//   - the previous build's hold or removal of the comment: from its write,
//     until the comment is visible again or gets a decision of its own, and
//     never past 180 days from the write (review 99-3);
//   - the previous build's ban on the report: from its sanction, while the
//     account is still banned by it and has no ban decision since, and
//     never past 180 days from the sanction (review 88-1);
//   - a decision's hold on the report (this build's, or the backfill's):
//     while the decision is active, never past 180 days from the hold.
//
// After every step and a retention run, the report's keep exists exactly
// when one of them is live (a keep with no live restriction is the
// over-retention of 97-3 and 99-3; a live one with no keep loses evidence).
func TestAReportIsKeptOnlyForItsOwnRestrictions(t *testing.T) {
	const bound = 180 * day
	for seed := uint64(1); seed <= 6; seed++ {
		t.Run(itoa(int(seed)), func(t *testing.T) {
			r := rand.New(rand.NewPCG(seed, 88))
			e := newEnv(t)
			ana, ben := e.user("ana"), e.user("ben")
			c := e.post(ana, "the person's words")
			e.exec(`UPDATE comments SET expires_at = $2 WHERE id = $1`, c, e.clock.Now().Add(5000*day))
			cr := e.report(ben, c)

			// The previous build's comment restriction: when it was written
			// (zero: none live). The previous build's ban on the report: its
			// sanction's time (zero: none live).
			var wrote, banned time.Time
			// decisions is each decision of a kind on the target, by id, with
			// its revision: a new id or a higher revision since is a
			// decision made or revised (retention's deletions are neither).
			decisions := func(where string, arg any) map[string]int {
				rows, err := e.app.Pool.Query(context.Background(), `SELECT id::text, rev FROM mod_events WHERE `+where, arg)
				if err != nil {
					t.Fatal(err)
				}
				defer rows.Close()
				out := map[string]int{}
				for rows.Next() {
					var id string
					var rev int
					if err := rows.Scan(&id, &rev); err != nil {
						t.Fatal(err)
					}
					out[id] = rev
				}
				return out
			}
			decidedSince := func(before, after map[string]int) bool {
				for id, rev := range after {
					if was, ok := before[id]; !ok || rev > was {
						return true
					}
				}
				return false
			}
			const ofComment = `comment_id = $1 AND kind = 'comment'`
			const ofBan = `account_id = $1 AND kind = 'ban'`
			isBanned := func() bool {
				return e.is(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, ana.id)
			}
			restricted := func() bool {
				return e.is(`SELECT count(*) FROM comments WHERE id = $1 AND state IN ('held', 'removed') AND body IS NOT NULL`, c)
			}
			activeComment := func() bool {
				return e.is(`SELECT count(*) FROM mod_events WHERE comment_id = $1 AND kind = 'comment' AND state = 'active'`, c)
			}
			oldWrite := func(state string) {
				e.oldState(c, state)
				if state == "visible" {
					// The previous build's restore closes the open reports
					// with no_action and logs it (review 112-3).
					e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE comment_id = $1 AND state = 'open'`, c, e.clock.Now())
					e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, e.clock.Now(), c.String())
					wrote = time.Time{}
					return
				}
				// What the previous build logs with it (overlap_model_test): the
				// backfill dates the decision by it.
				if state == "held" {
					e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, e.clock.Now(), c.String())
				} else {
					e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'removed', closed_at = $2 WHERE comment_id = $1 AND state = 'open'`, c, e.clock.Now())
					e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, e.clock.Now(), c.String())
				}
				// comments_kept dates the wait by the database's clock; the
				// tests' clock is a fake one: the wait as at the write's time.
				e.exec(`UPDATE report_keeps SET waits_since = $2 WHERE kind = 'comment' AND report_id = $1 AND waits_since IS NOT NULL`, cr, e.clock.Now())
				wrote = e.clock.Now()
			}
			acts := func(args ...string) {
				_, _ = e.ops(args...) // a refusal (a target the previous build moved) changes nothing
			}
			type step struct {
				name string
				can  func() bool
				do   func()
			}
			steps := []step{
				// Only the moves the previous build makes (origin/dev comments: Hold
				// a visible comment, Restore a held one, Remove any) (review 110-3).
				{"the previous build holds the comment", func() bool { return e.state(c) == "visible" }, func() { oldWrite("held") }},
				{"the previous build removes the comment", func() bool { return e.state(c) != "removed" }, func() { oldWrite("removed") }},
				{"the previous build restores the comment", func() bool { return e.state(c) == "held" }, func() { oldWrite("visible") }},
				{"the previous build bans on the report", func() bool { return !isBanned() }, func() {
					now := e.clock.Now()
					e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 6 WHERE id = $1`, ana.id, now)
					e.exec(`INSERT INTO sanctions (account_id, kind, rule, at, report_id) VALUES ($1, 'ban', 6, $2, $3)`, ana.id, now, cr)
					banned = now
				}},
				{"the previous build unbans", isBanned, func() {
					e.oldUnban(ana)
					banned = time.Time{}
				}},
				{"this build bans on the report", func() bool { return !isBanned() }, func() {
					args := []string{"ban", "@ana", "--rule", "6", "--comment-report", cr.String()}
					if rev := e.banRev(ana); rev != "0" {
						args = append(args, "--rev", rev)
					}
					acts(args...)
				}},
				{"this build unbans", isBanned, func() {
					acts("unban", "@ana", "--rev", e.banRev(ana))
					if !isBanned() {
						banned = time.Time{}
					}
				}},
				{"this build holds the comment", func() bool { return e.state(c) == "visible" }, func() {
					_, _, tr := e.commentRead(c)
					args := []string{"comments", "hold", c.String(), "--account", "@ana"}
					if tr > 0 {
						args = append(args, "--rev", itoa(tr))
					}
					acts(args...)
				}},
				{"this build restores the comment", func() bool { return restricted() && activeComment() }, func() {
					_, rev, _ := e.commentRead(c)
					acts("comments", "restore", c.String(), "--account", "@ana", "--rev", itoa(rev))
				}},
				{"the backfill", func() bool { return true }, func() { e.mustOps("notices", "backfill") }},
			}

			var trail []string
			dayOf := func(at time.Time) int { return int(at.Sub(t0) / day) }
			for i := range 40 {
				var open []step
				for _, s := range steps {
					if s.can() {
						open = append(open, s)
					}
				}
				s := open[r.IntN(len(open))]
				trail = append(trail, itoa(dayOf(e.clock.Now()))+" "+s.name)
				comments, bans := decisions(ofComment, c), decisions(ofBan, ana.id)
				s.do()
				// A day or more on, the daily job: retention, then the backfill
				// (which may decide what the step left). Run twice, so what the
				// backfill ended is released too: the check is the steady state,
				// at most a day after the step.
				e.clock.Advance(time.Duration(1+r.IntN(60)) * day)
				e.runJob("expire_mod_events")
				e.runJob("expire_mod_events")
				// A decision of the comment made or revised since its write (by
				// the step or the job's backfill) ends that restriction's wait:
				// the decision holds from now on. The same for a ban decision.
				if !wrote.IsZero() && decidedSince(comments, decisions(ofComment, c)) {
					wrote = time.Time{}
				}
				if !banned.IsZero() && decidedSince(bans, decisions(ofBan, ana.id)) {
					banned = time.Time{}
				}
				now := e.clock.Now()
				commentLive := !wrote.IsZero() && restricted() && now.Before(wrote.Add(bound))
				banLive := !banned.IsZero() && isBanned() && now.Before(banned.Add(bound))
				holdLive := e.is(`SELECT count(*) FROM report_holds h JOIN mod_events e ON e.id = h.event_id
					WHERE h.kind = 'comment' AND h.report_id = $1 AND e.state = 'active' AND h.at > $2::timestamptz - interval '180 days'`, cr, now)
				kept := e.is(`SELECT count(*) FROM report_keeps WHERE kind = 'comment' AND report_id = $1`, cr)
				if live := commentLive || banLive || holdLive; kept != live {
					t.Fatalf("seed %d, step %d (%s), day %d: the report's keep exists: %v; live restrictions: comment %v (written day %d), ban %v (day %d), hold %v\nsteps: %v\nstate: %s",
						seed, i, s.name, dayOf(now), kept, commentLive, dayOf(wrote), banLive, dayOf(banned), holdLive, trail, e.str(`SELECT concat_ws(' | ',
						(SELECT state || CASE WHEN body IS NULL THEN ' no-text' ELSE '' END FROM comments WHERE id = $1),
						(SELECT string_agg(k::text, ',') FROM report_keeps k WHERE k.report_id = $2),
						(SELECT string_agg(h::text, ',') FROM report_holds h WHERE h.report_id = $2),
						(SELECT string_agg(concat_ws(' ', e.kind, e.state, e.phase, e.rev, e.at, e.changed_at, e.changes_seen, e.backfilled, e.inferred), ',' ORDER BY e.at) FROM mod_events e WHERE e.comment_id = $1 OR (e.account_id = $3 AND e.kind = 'ban')),
						(SELECT string_agg(concat_ws(' ', s.kind, s.at, s.report_id), ',' ORDER BY s.at) FROM sanctions s WHERE s.account_id = $3),
						(SELECT string_agg(t::text, ',') FROM target_changes t WHERE t.target IN ('c:' || $1::text, 'b:' || $3::text)),
						(SELECT coalesce(banned_at::text, 'not banned') FROM accounts WHERE id = $3))`, c, cr, ana.id))
				}
				if !e.is(`SELECT count(*) FROM comment_reports WHERE id = $1`, cr) {
					return // purged with nothing resting on it: the model ends here
				}
			}
		})
	}
}
