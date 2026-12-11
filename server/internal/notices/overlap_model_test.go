package notices_test

import (
	"context"
	"fmt"
	"math/rand"
	"sort"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/ids"
)

// The deploy overlap as a model (build/mod-notices-proof/convergence.md,
// class A). During a deploy the previous build still serves: it holds,
// removes, restores, deletes and expires comments, gives a free id to a new
// comment, bans and unbans, all without a decision. This build acts beside
// it. Each schedule mixes the two at random, and after every step checks:
//
//   - I1: a refused command changes nothing.
//   - I2: no command of this build acts on a target (a comment's state, an
//     account's ban) whose standing decision the previous build moved past
//     (it changed the target since this build last decided on it): the
//     command is refused, changing neither the target nor any decision of
//     it, an answer that only moves the decision's revision included.
//   - I3: after a backfill every held or removed comment with text and an
//     author, and every banned account, has exactly one active decision of
//     the matching phase (rule and time for a ban); nothing else has one.
//   - I4: no push or email that went says what the target's state then
//     contradicts: no "open again" while banned, no "restored" for a comment
//     that is there and not visible.
//
// The previous build's steps are its SQL, as origin/dev's comments, ops and
// auth packages write it. A failure names the seed and the steps.
func TestOverlapModel(t *testing.T) {
	var seeds []int64
	for i := range 24 {
		seeds = append(seeds, int64(i+1))
	}
	for i := range 4 {
		seeds = append(seeds, time.Now().UnixNano()+int64(i))
	}
	for _, seed := range seeds {
		t.Run(fmt.Sprintf("seed=%d", seed), func(t *testing.T) {
			runOverlap(t, seed, 120)
		})
	}
}

type overlap struct {
	t     *testing.T
	e     *env
	r     *rand.Rand
	seed  int64
	users []*user
	cs    []ids.ID
	name  map[ids.ID]string
	// moved counts the previous build's changes of a target since this
	// build last decided on it; gone says the last of them deleted the
	// comment's row (a decision then stands alone, and still holds).
	moved map[string]int
	gone  map[string]bool
	sent  map[int64]bool
	steps []string
}

func runOverlap(t *testing.T, seed int64, n int) {
	e := newEnv(t)
	m := &overlap{t: t, e: e, r: rand.New(rand.NewSource(seed)), seed: seed, name: map[ids.ID]string{},
		moved: map[string]int{}, gone: map[string]bool{}, sent: map[int64]bool{}}
	m.users = []*user{e.user("ana"), e.user("ben")}
	for i := range 3 {
		c := e.post(m.users[i%2], fmt.Sprintf("comment number %d", i))
		m.cs = append(m.cs, c)
		m.name[c] = fmt.Sprintf("c%d", i)
	}
	for range n {
		e.clock.Advance(time.Second) // every step later than the last, so logged times order
		m.step()
	}
}

func (m *overlap) fail(format string, args ...any) {
	m.t.Helper()
	m.t.Fatalf("seed %d, steps:\n  %s\n%s", m.seed, strings.Join(m.steps, "\n  "), fmt.Sprintf(format, args...))
}

func ckey(c ids.ID) string { return "c:" + c.String() }
func bkey(u *user) string  { return "b:" + u.id.String() }

// current is the model's word: the previous build changed nothing since
// this build last decided, or only deleted the comment's row.
func (m *overlap) current(key string) bool {
	return m.moved[key] == 0 || (m.moved[key] == 1 && m.gone[key])
}

func (m *overlap) comment(c ids.ID) string {
	return m.e.str(`SELECT coalesce((SELECT state || CASE WHEN body IS NULL THEN '/no text' ELSE '' END || '/' || coalesce(account_id::text, '-')
		FROM comments WHERE id = $1), 'gone')`, c)
}

func (m *overlap) ban(u *user) string {
	return m.e.str(`SELECT coalesce(banned_at::text, '-') || '/' || coalesce(ban_rule::text, '-') FROM accounts WHERE id = $1`, u.id)
}

// decisions is every decision of a target, with its revision and state.
func (m *overlap) decisions(key string) string {
	where := `kind = 'comment' AND 'c:' || comment_id = $1`
	if strings.HasPrefix(key, "b:") {
		where = `kind = 'ban' AND 'b:' || account_id = $1`
	}
	return m.e.str(`SELECT string_agg(id || ':' || rev || ':' || state, ',' ORDER BY id) FROM mod_events WHERE `+where, key)
}

type active struct {
	id, phase string
	rev       int
}

func (m *overlap) active(key string) *active {
	where := `kind = 'comment' AND 'c:' || comment_id = $1`
	if strings.HasPrefix(key, "b:") {
		where = `kind = 'ban' AND 'b:' || account_id = $1`
	}
	var a active
	var phase *string
	err := m.e.app.Pool.QueryRow(context.Background(), `SELECT id::text, phase, rev FROM mod_events WHERE state = 'active' AND `+where, key).
		Scan(&a.id, &phase, &a.rev)
	if err != nil {
		return nil
	}
	if phase != nil {
		a.phase = *phase
	}
	return &a
}

// previous runs one step of the previous build and counts it when it
// changed the target.
func (m *overlap) previous(key, what string, read func() string, do func()) {
	m.previousWrote(key, what, read, func() bool { do(); return false })
}

// previousWrote is previous for a step that may write a moderation state
// the comment already had (do says it wrote): 0031 counts any write of held
// or removed as a change (review 72), so the model does too.
func (m *overlap) previousWrote(key, what string, read func() string, do func() bool) {
	before := read()
	wrote := do()
	after := read()
	mark := " (no change)"
	if after != before || wrote {
		m.moved[key]++
		m.gone[key] = after == "gone"
		mark = ""
	}
	m.steps = append(m.steps, "previous build: "+what+mark)
}

// command runs one command of this build on a target and checks I1 and I2.
func (m *overlap) command(key string, read func() string, args ...string) {
	m.t.Helper()
	stale := m.active(key) != nil && !m.current(key)
	before, target, dec := m.e.snapshot(), read(), m.decisions(key)
	out, err := m.e.ops(args...)
	line := strings.Join(args, " ")
	for c, n := range m.name {
		line = strings.ReplaceAll(line, c.String(), n)
	}
	if err != nil {
		m.steps = append(m.steps, line+" -> "+err.Error())
		if after := m.e.snapshot(); after != before {
			m.fail("I1: a refused command changed something:\n%s\n%s", before, after)
		}
		return
	}
	m.steps = append(m.steps, line+" -> "+strings.TrimSpace(out))
	// A stale decision is never acted on: not by a change of its target, and
	// not by an answer that changes only the decision (an uphold moves its
	// revision, which would note the new count and make it current again).
	if now, after := read(), m.decisions(key); stale && (now != target || after != dec) {
		m.fail("I2: the command acted on %s's decision, which the previous build moved past (target %s to %s, decisions %s to %s)",
			key, target, now, dec, after)
	}
	if m.decisions(key) != dec {
		m.moved[key], m.gone[key] = 0, false
	}
}

func (m *overlap) handle(c ids.ID) string {
	h := m.e.str(`SELECT (SELECT '@' || a.handle FROM comments c JOIN accounts a ON a.id = c.account_id WHERE c.id = $1)`, c)
	if h == "<null>" {
		return "none"
	}
	return h
}

func (m *overlap) pick() ids.ID    { return m.cs[m.r.Intn(len(m.cs))] }
func (m *overlap) pickUser() *user { return m.users[m.r.Intn(len(m.users))] }
func (m *overlap) exec(sql string, args ...any) error {
	_, err := m.e.app.Pool.Exec(context.Background(), sql, args...)
	return err
}

func (m *overlap) step() {
	e := m.e
	now := e.clock.Now()
	switch m.r.Intn(24) {
	// The previous build (origin/dev), each with what it logs.
	case 0, 1:
		c := m.pick()
		m.previous(ckey(c), "hold "+m.name[c], func() string { return m.comment(c) }, func() {
			if e.count(`SELECT count(*) FROM comments WHERE id = $1 AND state = 'visible'`, c) == 1 {
				e.exec(`UPDATE comments SET state = 'held' WHERE id = $1`, c)
				e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments hold', $2)`, now, c.String())
			}
		})
	case 2, 3:
		c := m.pick()
		m.previousWrote(ckey(c), "remove "+m.name[c], func() string { return m.comment(c) }, func() bool {
			if e.count(`SELECT count(*) FROM comments WHERE id = $1`, c) == 1 {
				e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
				e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'removed', closed_at = $2 WHERE comment_id = $1 AND state = 'open'`, c, now)
				e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 2, $2)`, now, c.String())
				return true
			}
			return false
		})
	case 4, 5:
		c := m.pick()
		m.previous(ckey(c), "restore "+m.name[c], func() string { return m.comment(c) }, func() {
			if e.count(`SELECT count(*) FROM comments WHERE id = $1 AND state = 'held'`, c) == 1 {
				e.exec(`UPDATE comments SET state = 'visible' WHERE id = $1`, c)
				e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'no_action', closed_at = $2 WHERE comment_id = $1 AND state = 'open'`, c, now)
				e.exec(`INSERT INTO ops_log (at, command, note) VALUES ($1, 'comments restore', $2)`, now, c.String())
			}
		})
	case 6:
		c := m.pick() // its author deletes it (deleteOwn: a top-level comment without replies)
		m.previousWrote(ckey(c), "author deletes "+m.name[c], func() string { return m.comment(c) }, func() bool {
			switch e.str(`SELECT (SELECT state FROM comments WHERE id = $1)`, c) {
			case "held", "removed":
				e.exec(`UPDATE comments SET state = 'removed', body = NULL WHERE id = $1`, c)
				return true
			case "visible":
				e.exec(`DELETE FROM comments WHERE id = $1`, c)
			}
			return false
		})
	case 7:
		c := m.pick() // its thread expires
		m.previous(ckey(c), "thread of "+m.name[c]+" expires", func() string { return m.comment(c) }, func() {
			e.exec(`DELETE FROM comments WHERE id = $1`, c)
		})
	case 8:
		c, u := m.pick(), m.pickUser() // a client posts under a free id
		m.previous(ckey(c), "posts "+m.name[c]+" again as "+u.handle, func() string { return m.comment(c) }, func() {
			if e.count(`SELECT count(*) FROM comments WHERE id = $1`, c) == 0 {
				_ = m.exec(`INSERT INTO comments (id, host, account_id, body, body_hash, state, author_tag, created_at, last_reply_at, expires_at)
					VALUES ($1, $2, $3, 'posted again', '\x00', 'visible', $4, $5, $5, $6)`, c, host, u.id, comments.AuthorTag(host, u.id), now, now.Add(365*day))
			}
		})
	case 9:
		u, rule := m.pickUser(), 2+m.r.Intn(2)
		m.previous(bkey(u), fmt.Sprintf("ban %s rule %d", u.handle, rule), func() string { return m.ban(u) }, func() {
			e.exec(`UPDATE accounts SET banned_at = coalesce(banned_at, $2), ban_rule = $3, auth_version = auth_version + 1, invite_hold = true WHERE id = $1`,
				u.id, now, rule)
			e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', $2, $3)`, u.id, rule, now)
		})
	case 10:
		u := m.pickUser()
		m.previous(bkey(u), "unban "+u.handle, func() string { return m.ban(u) }, func() {
			if e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, u.id) == 1 {
				e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, u.id)
				e.exec(`DELETE FROM tombstones WHERE account_id = $1`, u.id)
				e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, u.id, now)
			}
		})
	// This build: the operator reads the target, then acts with what it read.
	case 11, 12:
		c := m.pick()
		args := []string{"comments", "hold", c.String(), "--account", m.handle(c)}
		m.command(ckey(c), func() string { return m.comment(c) }, append(args, m.newRev(c)...)...)
	case 13, 14:
		c := m.pick()
		args := []string{"comments", "remove", c.String(), "--account", m.handle(c), "--rule", "3"}
		if m.r.Intn(4) == 0 {
			args = []string{"comments", "remove", c.String(), "--account", m.handle(c), "--rule", "6", "--silent", "--reason", "bulk spam"}
		}
		m.command(ckey(c), func() string { return m.comment(c) }, append(args, m.newRev(c)...)...)
	case 15:
		c := m.pick()
		args := []string{"comments", "restore", c.String(), "--account", m.handle(c)}
		if a := m.active(ckey(c)); a != nil {
			args = append(args, "--rev", itoa(a.rev))
		}
		if m.r.Intn(3) == 0 {
			args = append(args, "--mistake")
		}
		m.command(ckey(c), func() string { return m.comment(c) }, args...)
	case 16:
		c := m.pick()
		if a := m.active(ckey(c)); a != nil {
			m.command(ckey(c), func() string { return m.comment(c) }, "comments", "unsilence", c.String(), "--account", m.handle(c), "--rev", itoa(a.rev))
		}
	case 17, 18:
		m.personAppeals()
	case 19, 20:
		m.answer()
	case 21:
		u := m.pickUser()
		args := []string{"ban", "@" + u.handle, "--rule", itoa(2 + m.r.Intn(2)), "--reason", "harassment"}
		if r := m.e.banRev(u); r != "0" {
			args = append(args, "--rev", r)
		}
		m.command(bkey(u), func() string { return m.ban(u) }, args...)
	case 22:
		u := m.pickUser()
		args := []string{"unban", "@" + u.handle}
		if a := m.active(bkey(u)); a != nil {
			args = append(args, "--rev", itoa(a.rev))
		}
		m.command(bkey(u), func() string { return m.ban(u) }, args...)
	case 23:
		if m.r.Intn(2) == 0 {
			m.backfill()
		} else {
			m.send()
		}
	}
}

// newRev is a hold's or a removal's --rev as comments show gives it: the
// active decision's, or with none active the comment's last decision's.
func (m *overlap) newRev(c ids.ID) []string {
	if a := m.active(ckey(c)); a != nil {
		return []string{"--rev", itoa(a.rev)}
	}
	if r := m.e.commentRev(c); r != "0" {
		return []string{"--rev", r}
	}
	return nil
}

// candidate is a decision a step may pick: read from the database, then
// put in the model's own order (its target's name, then its phase), so the
// seed alone chooses among them and a failing seed replays the same steps.
type candidate struct {
	id, kind, key, order string
	phase                *string
	rev                  int
	account              ids.ID
	comment              *ids.ID
}

// candidates reads the decisions sql selects (id, kind, phase, rev,
// account_id, comment_id) in the model's order.
func (m *overlap) candidates(sql string) []candidate {
	m.t.Helper()
	rows, err := m.e.app.Pool.Query(context.Background(), sql)
	if err != nil {
		m.fail("%v", err)
	}
	var list []candidate
	for rows.Next() {
		var c candidate
		if err := rows.Scan(&c.id, &c.kind, &c.phase, &c.rev, &c.account, &c.comment); err != nil {
			m.fail("%v", err)
		}
		list = append(list, c)
	}
	rows.Close()
	for i := range list {
		c := &list[i]
		c.key = "b:" + c.account.String()
		c.order = "b:" + c.account.String()
		for _, u := range m.users {
			if u.id == c.account {
				c.order = "b:" + u.handle
			}
		}
		if c.kind == "comment" && c.comment != nil {
			c.key = ckey(*c.comment)
			c.order = "c:" + m.name[*c.comment]
		}
		if c.phase != nil {
			c.order += "/" + *c.phase
		}
		c.order += fmt.Sprintf("/%09d/%s", c.rev, c.id)
	}
	sort.Slice(list, func(i, j int) bool { return list[i].order < list[j].order })
	return list
}

// personAppeals: the person reads one of their active decisions, then
// appeals it (the routes refuse what they refuse; nothing is asserted).
func (m *overlap) personAppeals() {
	list := m.candidates(`SELECT id::text, kind, phase, rev, account_id, comment_id FROM mod_events
		WHERE state = 'active' AND kind IN ('comment', 'ban')`)
	if len(list) == 0 {
		return
	}
	c := list[m.r.Intn(len(list))]
	var u *user
	for _, x := range m.users {
		if x.id == c.account {
			u = x
		}
	}
	if u == nil {
		return
	}
	p := "ban"
	if c.phase != nil {
		p = *c.phase
	}
	m.e.call("POST", "/v1/account/notices/seen", u.token, map[string]any{"seen": []any{map[string]any{"id": c.id, "rev": c.rev}}})
	r := m.e.call("POST", "/v1/account/notices/"+c.id+"/appeal", u.token, map[string]any{"text": "Please look at this again, it was fine.", "phase": p, "rev": c.rev})
	m.steps = append(m.steps, fmt.Sprintf("%s appeals %s %s rev %d -> %d", u.handle, c.kind, p, c.rev, r.Status))
}

// answer: the operator answers a waiting appeal, with the revision it reads.
func (m *overlap) answer() {
	list := m.candidates(`SELECT e.id::text, e.kind, e.phase, e.rev, e.account_id, e.comment_id
		FROM mod_appeals p JOIN mod_events e ON e.id = p.event_id WHERE p.state = 'waiting'`)
	if len(list) == 0 {
		return
	}
	c := list[m.r.Intn(len(list))]
	handle := "@" + m.e.str(`SELECT handle FROM accounts WHERE id = $1`, c.account)
	read := func() string {
		return m.e.str(`SELECT coalesce(banned_at::text, '-') || '/' || coalesce(ban_rule::text, '-') FROM accounts WHERE id = $1`, c.account)
	}
	if c.kind == "comment" {
		cm := *c.comment
		read = func() string { return m.comment(cm) }
	}
	args := []string{"appeals", "reverse", c.id, "--account", handle, "--rev", itoa(c.rev)}
	if m.r.Intn(2) == 0 {
		args[1] = "uphold"
		if c.phase != nil && *c.phase == "hidden" {
			args = append(args, "--rule", "3")
		}
	}
	m.command(c.key, read, args...)
}

// backfill runs notices backfill and checks I3; every target with an
// active decision has been decided again.
func (m *overlap) backfill() {
	out, err := m.e.ops("notices", "backfill")
	if err != nil {
		m.fail("notices backfill: %v", err)
	}
	m.steps = append(m.steps, "notices backfill -> "+strings.TrimSpace(out))
	for _, c := range m.cs {
		if m.active(ckey(c)) != nil {
			m.moved[ckey(c)], m.gone[ckey(c)] = 0, false
		}
	}
	for _, u := range m.users {
		if m.active(bkey(u)) != nil {
			m.moved[bkey(u)], m.gone[bkey(u)] = 0, false
		}
	}
	rows, err := m.e.app.Pool.Query(context.Background(), `SELECT c.id, c.state, count(e.id), coalesce(string_agg(e.phase, ','), '')
		FROM comments c JOIN accounts a ON a.id = c.account_id
		LEFT JOIN mod_events e ON e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active'
		WHERE c.body IS NOT NULL GROUP BY c.id, c.state`)
	if err != nil {
		m.fail("%v", err)
	}
	type got struct {
		id     ids.ID
		state  string
		n      int
		phases string
	}
	var list []got
	for rows.Next() {
		var g got
		if err := rows.Scan(&g.id, &g.state, &g.n, &g.phases); err != nil {
			m.fail("%v", err)
		}
		list = append(list, g)
	}
	rows.Close()
	for _, g := range list {
		want := map[string]string{"held": "hidden", "removed": "removed", "visible": ""}[g.state]
		if (want == "" && g.n != 0) || (want != "" && (g.n != 1 || g.phases != want)) {
			m.fail("I3: comment %s is %s with %d active decisions (%s)", m.name[g.id], g.state, g.n, g.phases)
		}
	}
	for _, u := range m.users {
		if got := m.e.str(`SELECT (a.banned_at IS NOT NULL)::text || ':' || count(e.id) || ':' ||
				coalesce(bool_and(e.at = a.banned_at AND e.rule = a.ban_rule), true)::text
			FROM accounts a LEFT JOIN mod_events e ON e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active'
			WHERE a.id = $1 GROUP BY a.id`, u.id); got != "true:1:true" && got != "false:0:true" {
			m.fail("I3: %s's ban and its decisions: %s", u.handle, got)
		}
	}
	// With the change counts (target_changes): every active decision is
	// the target's now.
	if m.e.str(`SELECT to_regclass('target_changes')::text`) != "<null>" {
		if n := m.e.count(`SELECT count(*) FROM mod_events e LEFT JOIN target_changes t
				ON t.target = CASE e.kind WHEN 'comment' THEN 'c:' || e.comment_id ELSE 'b:' || e.account_id END
			WHERE e.state = 'active' AND e.kind IN ('comment', 'ban')
				AND NOT (e.changes_seen = coalesce(t.n, 0) OR coalesce(t.last = 'delete' AND e.changes_seen = t.n - 1, false))`); n != 0 {
			m.fail("I3: %d active decisions are not their target's after the backfill", n)
		}
	}
}

// send lets every held notice leave and checks I4 on what went.
func (m *overlap) send() {
	m.e.clock.Advance(11 * time.Minute)
	m.e.runJob("mod_notices")
	rows, err := m.e.app.Pool.Query(context.Background(), `SELECT o.id, o.channel, e.kind, e.state, coalesce(e.phase, ''), coalesce(e.restored, false),
			e.account_id, e.comment_id
		FROM mod_outbox o JOIN mod_events e ON e.id = o.event_id WHERE o.state = 'sent' ORDER BY o.id`)
	if err != nil {
		m.fail("%v", err)
	}
	type sent struct {
		id                   int64
		channel, kind, state string
		phase                string
		restored             bool
		account              ids.ID
		comment              *ids.ID
	}
	var list []sent
	for rows.Next() {
		var s sent
		if err := rows.Scan(&s.id, &s.channel, &s.kind, &s.state, &s.phase, &s.restored, &s.account, &s.comment); err != nil {
			m.fail("%v", err)
		}
		list = append(list, s)
	}
	rows.Close()
	var went []string
	for _, s := range list {
		if m.sent[s.id] {
			continue
		}
		m.sent[s.id] = true
		banned := m.e.count(`SELECT count(*) FROM accounts WHERE id = $1 AND banned_at IS NOT NULL`, s.account) == 1
		state := "gone"
		if s.comment != nil {
			state = strings.SplitN(m.comment(*s.comment), "/", 2)[0]
		}
		went = append(went, fmt.Sprintf("%s %s %s %s restored=%v (now %s, banned %v)", s.channel, s.kind, s.state, s.phase, s.restored, state, banned))
		switch {
		case s.kind == "ban" && s.state == "reversed" && banned:
			m.fail("I4: an \"open again\" went while the account is banned")
		case s.kind == "ban" && s.state == "active" && !banned:
			m.fail("I4: a ban notice went while the account is open")
		case s.kind == "comment" && s.state == "reversed" && s.restored && state != "visible" && state != "gone":
			m.fail("I4: a \"restored\" went for a comment that is %s", state)
		case s.kind == "comment" && s.state == "active" && s.phase == "removed" && state != "removed" && state != "gone":
			m.fail("I4: a removal notice went for a comment that is %s", state)
		}
	}
	m.steps = append(m.steps, "notices sent: ["+strings.Join(went, "; ")+"]")
}

// Round 60: this build holds a comment, the previous build removes it (a
// held comment's removal), and a delayed `appeals reverse` of the hold,
// with the revision the operator read, must not bring the removed comment
// back. The backfill then makes the hold that removal.
func TestAPreviousBuildsRemovalOfAHoldIsNotReversed(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	c := e.post(ana, "words")
	e.mustOps("comments", "hold", c.String(), "--account", "@ana")
	ev := e.commentEvent(c)
	e.seen(ana, ev.ID, 1)
	e.want(e.appeal(ana, ev.ID, "hidden", 1, "This was a fair comment."), 200, "")
	// The previous build's comments remove: the state, the reports, its log row.
	e.exec(`UPDATE comments SET state = 'removed' WHERE id = $1`, c)
	e.exec(`UPDATE comment_reports SET state = 'closed', outcome = 'removed', closed_at = $2 WHERE comment_id = $1 AND state = 'open'`, c, e.clock.Now())
	e.exec(`INSERT INTO ops_log (at, command, rule, note) VALUES ($1, 'comments remove', 3, $2)`, e.clock.Now(), c.String())
	e.refused("changed since this decision", "appeals", "reverse", ev.ID, "--account", "@ana", "--rev", "1")
	e.refused("changed since this decision", "appeals", "uphold", ev.ID, "--account", "@ana", "--rev", "1", "--rule", "3")
	e.refused("changed since this decision", "comments", "restore", c.String(), "--account", "@ana", "--rev", "1")
	if e.state(c) != "removed" {
		t.Fatalf("a refused command changed the comment: %s", e.state(c))
	}
	e.mustOps("notices", "backfill")
	if got := e.commentEvent(c); got.ID != ev.ID || got.Phase != "removed" || got.State != "active" || got.Rev != 2 {
		t.Fatalf("the hold did not become the removal: %+v", got)
	}
	if e.str(`SELECT state FROM mod_appeals WHERE event_id::text = $1 AND phase = 'hidden'`, ev.ID) != "upheld" {
		t.Fatal("the hold's appeal is not answered by the removal")
	}
	// Now the decision is the comment's: a restore of the removal applies.
	e.mustOps("comments", "restore", c.String(), "--account", "@ana", "--rev", "2")
	if e.state(c) != "visible" {
		t.Fatalf("restore: %s", e.state(c))
	}
}

// Review 61: a previous build lifts a ban and bans again; the backfill ends
// the old decision as reversed while the account is still banned. Nothing
// tells the person it ended: no toast in the list the app reads (the
// reversal's toast says the account is open again), no push, no email.
func TestAReplacedBanEndsWithoutTellingThePerson(t *testing.T) {
	e := newEnv(t)
	ana := e.user("ana")
	e.withEmail(ana)
	e.mustOps("ban", "@ana", "--rule", "2", "--reason", "spam")
	old := e.banEvent(ana)
	e.clock.Advance(10 * time.Minute)
	e.runJob("mod_notices")
	e.seen(ana, old.ID, old.Rev)
	e.clock.Advance(time.Hour)
	e.exec(`UPDATE accounts SET banned_at = NULL, ban_rule = NULL WHERE id = $1`, ana.id)
	e.exec(`INSERT INTO sanctions (account_id, kind, at) VALUES ($1, 'unban', $2)`, ana.id, e.clock.Now())
	e.exec(`UPDATE accounts SET banned_at = $2, ban_rule = 3 WHERE id = $1`, ana.id, e.clock.Now())
	e.exec(`INSERT INTO sanctions (account_id, kind, rule, at) VALUES ($1, 'ban', 3, $2)`, ana.id, e.clock.Now())
	if out := e.mustOps("notices", "backfill"); !strings.Contains(out, "events reversed 1") {
		t.Fatalf("backfill: %s", out)
	}
	if e.str(`SELECT state FROM mod_events WHERE id::text = $1`, old.ID) != "reversed" {
		t.Fatal("the old decision still stands")
	}
	found := false
	for _, n := range e.notices(ana).list("notices") {
		if n["toast"] == true {
			t.Fatalf("the list asks for a toast while the account is banned: %v", n)
		}
		found = found || n["id"] == old.ID
	}
	if !found {
		t.Fatal("the old decision is not in the list")
	}
	e.clock.Advance(11 * time.Minute)
	e.runJob("mod_notices")
	for _, m := range e.mail.Sent() {
		if m.Subject == "Your Plain account is open again" {
			t.Fatal("an \"open again\" went while the account is banned")
		}
	}
	if n := e.count(`SELECT count(*) FROM mod_outbox WHERE event_id::text = $1 AND rev > $2`, old.ID, old.Rev); n != 0 {
		t.Fatalf("%d notices of the reversal were queued", n)
	}
}
