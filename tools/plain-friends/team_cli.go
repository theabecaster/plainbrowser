package main

// plain-team's command line (team_main.go calls teamMain). With no
// command it runs the bot; the operator commands (docs/moderation-cli.md,
// "Plain Team") read and write the same SQLite file as the running bot,
// which sends what they queue. Each takes --json.
//
//	plain-team [run]
//	plain-team status [--json]
//	plain-team check-config [--json]
//	plain-team public-key [--json]
//	plain-team feedback list [--all] [--json]
//	plain-team feedback show <num> [--json]
//	plain-team feedback reply <num> --text <base64url> [--place <id>] [--json]
//	plain-team feedback close <num> [--fixed-in <build>] [--version <name>] [--json]
//	plain-team feedback group confirm <num> <num>... [--title <base64url>] [--json]
//	plain-team feedback group title <group> --title <base64url> | --clear [--json]
//	plain-team feedback group list [--json]
//	plain-team chats list [--who] [--operator <name>] [--json]
//	plain-team chats show <account> [--json]
//	plain-team chats reply <account> --text <base64url> [--operator <name>] [--json]
//	plain-team announce --id <slug> --text <base64url> --welcomed-before <time> --dry-run | --expect <n> [--operator <name>] [--json]
//	plain-team flags [--operator <name>] [--json]
//	plain-team eval add-from <flag id> [--cases <dir>] [--operator <name>] [--json]
//	plain-team new-device

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"plainbrowser.com/plain-friends/assist"
	"plainbrowser.com/plain-friends/proto"
)

const defaultTeamDB = "/data/plain-team.db"

// cliArgs splits arguments into positional ones and --flags.
type cliArgs struct {
	pos   []string
	flags map[string]string
}

func parseCLI(args []string) (cliArgs, error) {
	c := cliArgs{flags: map[string]string{}}
	valued := map[string]bool{"text": true, "place": true, "fixed-in": true, "version": true, "db": true, "operator": true, "cases": true, "title": true,
		"id": true, "welcomed-before": true, "expect": true}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") || a == "-" {
			c.pos = append(c.pos, a)
			continue
		}
		name := strings.TrimLeft(a, "-")
		val := ""
		if k, v, ok := strings.Cut(name, "="); ok {
			name, val = k, v
		} else if valued[name] {
			if i+1 >= len(args) {
				return c, fmt.Errorf("--%s needs a value", name)
			}
			i++
			val = args[i]
			// A forgotten value must not swallow the next flag: `--operator
			// --dry-run` would send.
			if strings.HasPrefix(val, "--") {
				return c, fmt.Errorf("--%s needs a value", name)
			}
		}
		switch name {
		case "json", "all", "clear", "who", "dry-run":
			val = "1"
		case "text", "place", "fixed-in", "version", "db", "operator", "cases", "title", "id", "welcomed-before", "expect":
		default:
			return c, fmt.Errorf("unknown flag --%s", name)
		}
		c.flags[name] = val
	}
	return c, nil
}

// teamMain is plain-team's entry point; it returns the exit code.
func teamMain(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	c, err := parseCLI(args)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 64
	}
	path := c.flags["db"]
	if path == "" {
		path = getenv("PLAIN_TEAM_DB")
	}
	if path == "" {
		path = defaultTeamDB
	}
	cmd := ""
	if len(c.pos) > 0 {
		cmd = c.pos[0]
	}
	if cmd == "" || cmd == "run" {
		return runTeam(path, getenv, stderr)
	}
	if cmd == "check-config" {
		// As plain-server's: no database.
		return cmdCheckConfig(c.flags["json"] == "1", getenv, stdout, stderr)
	}
	if cmd == "public-key" {
		// No database, no network: the app's anchor from the seed.
		return cmdPublicKey(c.flags["json"] == "1", getenv, stdout, stderr)
	}
	open := openDB
	if c.flags["dry-run"] == "1" {
		// Whatever the command, a dry run cannot write.
		open = openDBReadOnly
	}
	db, err := open(path)
	if err != nil {
		fmt.Fprintln(stderr, "open the state:", err)
		return 1
	}
	defer db.Close()
	gate := aiGate(getenv)
	t := newTeam(TeamConfig{DBPath: path, Server: teamServer(getenv), AIOff: gate.gated(),
		ReplicaMetrics: replicaMetrics(getenv), HelpDir: getenv("PLAIN_TEAM_HELP_DIR"),
		Mail: MailConfig{Daily: atoiOr(getenv("PLAIN_TEAM_MAIL_DAILY"), 2)}}, db, nil, nil, nil)
	out := &cliOut{w: stdout, json: c.flags["json"] == "1"}
	switch cmd {
	case "status":
		err = t.cmdStatus(out, gate)
	case "feedback":
		err = t.cmdFeedback(out, c)
	case "chats":
		err = t.cmdChats(out, c)
	case "announce":
		err = t.cmdAnnounce(out, c)
	case "new-device":
		err = t.cmdNewDevice(out)
	case "flags":
		err = t.cmdFlags(out, c)
	case "eval":
		err = t.cmdEval(out, c)
	default:
		err = fmt.Errorf("unknown command %q (run, status, check-config, public-key, feedback, chats, announce, flags, eval, new-device)", cmd)
	}
	if err != nil {
		// As plain-server's commands (docs/moderation-cli.md, "Rules"):
		// nothing on stdout, one line on stderr.
		fmt.Fprintln(stderr, "plain-team: "+err.Error())
		return 1
	}
	return 0
}

func atoiOr(s string, def int) int {
	if n, err := strconv.Atoi(s); err == nil && n > 0 {
		return n
	}
	return def
}

// cliOut prints JSON (one object) or text.
type cliOut struct {
	w    io.Writer
	json bool
}

func (o *cliOut) emit(v map[string]any, text string) {
	if o.json {
		v["v"] = 1
		v["now"] = rfc(time.Now())
		b, _ := json.Marshal(v)
		fmt.Fprintln(o.w, string(b))
		return
	}
	fmt.Fprint(o.w, text)
}

func (t *Team) count(q string, args ...any) int64 {
	var n int64
	t.db.QueryRow(q, args...).Scan(&n)
	return n
}

// replicaMetrics is Litestream's metrics address: the variable start.sh
// sets, or, in an operator's shell on the service (which has the
// service's variables but not start.sh's), the default whenever the
// replica bucket is set.
func replicaMetrics(getenv func(string) string) string {
	if v := getenv("PLAIN_TEAM_REPLICA_METRICS"); v != "" {
		return v
	}
	if getenv("PLAIN_TEAM_BUCKET_NAME") != "" {
		return "http://127.0.0.1:9090/metrics"
	}
	return ""
}

// acceptWait is how long a command waits for the replica (tests shorten it).
var acceptWait = 30 * time.Second

// replicated waits (at most acceptWait) until the replica holds what this
// command committed before t; without replication it is true at once.
func (t *Team) replicated(at time.Time) bool {
	if t.gate == nil {
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), acceptWait)
	defer cancel()
	return t.gate.Wait(ctx, at)
}

// cmdStatus is plain-team status: the heartbeat (state, stream, last row,
// last error), the queues, today's mail, the AI gate (team_aigate.go) and
// the assistant's spend.
func (t *Team) cmdStatus(o *cliOut, gate aiGateVerdict) error {
	var hb heartbeatFile
	hbOK := false
	if b, err := os.ReadFile(t.cfg.DBPath + ".heartbeat.json"); err == nil && json.Unmarshal(b, &hb) == nil {
		hbOK = true
	}
	now := t.now()
	var lastSent, lastReport int64
	t.db.QueryRow(`SELECT coalesce(max(done_at), 0) FROM outbox WHERE state = 'sent'`).Scan(&lastSent)
	t.db.QueryRow(`SELECT coalesce(max(created), 0) FROM reports`).Scan(&lastReport)
	queues := map[string]int64{
		"outbox_now":          t.count(`SELECT count(*) FROM outbox WHERE state = 'pending' AND lane = 0`),
		"outbox_welcomes":     t.count(`SELECT count(*) FROM outbox WHERE state = 'pending' AND lane = 1`),
		"outbox_failed":       t.count(`SELECT count(*) FROM outbox WHERE state = 'failed'`),
		"mail_ready":          t.count(`SELECT count(*) FROM mail WHERE state = 'ready'`),
		"mail_waiting_digest": t.count(`SELECT count(*) FROM mail WHERE state IN ('queued', 'digested')`),
		"mail_failed":         t.count(`SELECT count(*) FROM mail WHERE state = 'failed' AND listed = 0`),
		"reports_open":        t.count(`SELECT count(*) FROM reports WHERE state = 'open'`),
	}
	healthy := hbOK && now.Sub(hb.Updated) < 3*time.Minute && hb.State == "connected"
	st := map[string]any{
		"healthy":         healthy,
		"state":           hb.State,
		"heartbeat_at":    rfc(hb.Updated),
		"connected_since": rfcp(hb.ConnectedSince),
		"last_row_at":     rfcp(hb.LastRowAt),
		"last_error":      hb.LastError,
		"last_error_at":   rfcp(hb.LastErrorAt),
		"last_sent_at":    msTime(lastSent),
		"last_report_at":  msTime(lastReport),
		"queues":          queues,
		"mail_sent_today": t.sentOn(t.day()),
		"mail_daily":      t.daily(),
		"ai_off":          t.cfg.AIOff,
		"ai_gate":         gate,
		"ai":              nil,
	}
	if s, err := statusOfAssistant(context.Background(), t.db, t.cfg.AIOff); err == nil && s != nil {
		st["ai"] = s
	} else if err != nil {
		st["ai"] = map[string]any{"error": err.Error()}
	}
	if hb.LastError != "" {
		st["last_error"] = safe(hb.LastError)
	}
	if t.gate != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		ok := t.gate.Wait(ctx, now)
		cancel()
		rep := map[string]any{"in_step": ok, "error": nil}
		if e := t.gate.Err(); e != "" && !ok {
			rep["error"] = e
		}
		st["replica"] = rep
		if !ok {
			healthy = false
			st["healthy"] = false
		}
	} else {
		st["replica"] = nil
	}
	if !hbOK {
		st["state"] = "no heartbeat"
	}
	text := fmt.Sprintf("%s (healthy: %v)\nlast sent %s, last report %s\nqueues %v\nmail today %d of %d\n%s\n",
		st["state"], healthy, msShow(lastSent), msShow(lastReport), queues, st["mail_sent_today"], t.daily(), gate.line())
	if a, ok := st["ai"].(assist.Status); ok {
		text += aiStatusLine(a)
	}
	if hb.LastError != "" {
		text += "last error: " + hb.LastError + "\n"
	}
	o.emit(st, text)
	return nil
}

// aiStatusLine is the assistant's day in the text status: calls, spend,
// the model's latency (p50/p95) and the eval ledger's month.
func aiStatusLine(a assist.Status) string {
	lat := "-"
	if a.ModelMsP50Today > 0 {
		lat = fmt.Sprintf("p50 %d ms, p95 %d ms", a.ModelMsP50Today, a.ModelMsP95Today)
	}
	line := fmt.Sprintf("AI %s: today %d calls, %d of %d cents; model %s\n", a.State, a.CallsToday, a.SpendTodayCents, a.DailyCapCents, lat)
	if a.EvalMonthlyCapCents > 0 {
		line += fmt.Sprintf("eval this month: %d of %d cents\n", a.EvalMonthCents, a.EvalMonthlyCapCents)
	}
	return line
}

// rfc is a time as the commands print it: RFC 3339, UTC, seconds; nil
// for none.
func rfc(t time.Time) *string {
	if t.IsZero() {
		return nil
	}
	s := t.UTC().Format("2006-01-02T15:04:05Z")
	return &s
}

func rfcp(t *time.Time) *string {
	if t == nil {
		return nil
	}
	return rfc(*t)
}

func msTime(ms int64) *string {
	if ms == 0 {
		return nil
	}
	return rfc(time.UnixMilli(ms))
}

func msShow(ms int64) string {
	if s := msTime(ms); s != nil {
		return *s
	}
	return "-"
}

// safe prints text a person wrote as plain-server does: control, format
// and bidi characters become \u{XXXX} (docs/moderation-cli.md, "Rules").
func safe(s string) string {
	var b strings.Builder
	for _, r := range strings.ToValidUTF8(s, "\uFFFD") {
		if r < 0x20 || r >= 0x7f && r <= 0x9f || r == 0x061c || r == 0x200e || r == 0x200f ||
			r >= 0x202a && r <= 0x202e || r >= 0x2066 && r <= 0x2069 || r == 0xfeff {
			fmt.Fprintf(&b, `\u{%04X}`, r)
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

// reportJSON is a report as the commands show it.
func reportJSON(r Report) map[string]any {
	m := map[string]any{"num": r.Num, "id": r.ID, "account": r.Account.String(), "legacy": r.Legacy, "subject": safe(r.Subject),
		"words": safe(r.Words), "version": safe(r.Version), "build": r.Build, "ios": safe(r.IOS), "device": r.DeviceClass, "lang": safe(r.Lang),
		"contact": r.Contact, "created_at": msTime(r.Created), "state": r.State, "closed_at": msTime(r.ClosedAt),
		"fixed_in": r.FixedIn, "group": r.Group}
	return m
}

func (t *Team) cmdFeedback(o *cliOut, c cliArgs) error {
	if len(c.pos) < 2 {
		return errors.New("feedback list | show <num> | reply <num> --text <base64url> [--place <id>] | close <num> [--fixed-in <build>] | group confirm <num>... [--title <base64url>] | group title <group> --title <base64url> | --clear | group list")
	}
	num := func(i int) (int64, error) {
		if len(c.pos) <= i {
			return 0, errors.New("which report? (its number)")
		}
		n, err := strconv.ParseInt(c.pos[i], 10, 64)
		if err != nil || n <= 0 {
			return 0, fmt.Errorf("%q is not a report number", c.pos[i])
		}
		return n, nil
	}
	switch c.pos[1] {
	case "list":
		where := `WHERE state = 'open' ORDER BY num`
		if c.flags["all"] == "1" {
			where = `ORDER BY num`
		}
		rs, err := t.reports(where)
		if err != nil {
			return err
		}
		recent, err := t.reports(`WHERE created >= ? ORDER BY num`, t.now().Add(-28*24*time.Hour).UnixMilli())
		if err != nil {
			return err
		}
		list := []map[string]any{}
		var b strings.Builder
		for _, r := range rs {
			m := reportJSON(r)
			delete(m, "words")
			list = append(list, m)
			fmt.Fprintf(&b, "%d\t%s\t%s\t%s\n", r.Num, r.State, msShow(r.Created), safe(r.Subject))
		}
		sugg := suggestGroups(recent)
		if sugg == nil {
			sugg = [][]int64{}
		}
		for _, s := range sugg {
			fmt.Fprintf(&b, "suggested group: %s\n", joinNums(s))
		}
		o.emit(map[string]any{"ok": true, "reports": list, "suggested_groups": sugg}, b.String())
		return nil
	case "show":
		n, err := num(2)
		if err != nil {
			return err
		}
		r, err := t.report(n)
		if err != nil {
			return err
		}
		m := reportJSON(r)
		replies := []map[string]any{}
		rows, err := t.db.Query(`SELECT r.id, r.kind, r.text, r.place, r.created, coalesce(o.state, 'gone'), coalesce(o.done_at, 0)
			FROM replies r LEFT JOIN outbox o ON o.key = r.outbox_key WHERE r.report_num = ? ORDER BY r.id`, n)
		if err != nil {
			return err
		}
		for rows.Next() {
			var id, created, done int64
			var kind, text, place, state string
			if err := rows.Scan(&id, &kind, &text, &place, &created, &state, &done); err != nil {
				rows.Close()
				return err
			}
			replies = append(replies, map[string]any{"id": id, "kind": kind, "text": safe(text), "place": place,
				"created_at": msTime(created), "state": state, "sent_at": msTime(done)})
		}
		rows.Close()
		m["replies"] = replies
		var members []int64
		if r.Group != 0 {
			g, _ := t.reports(`WHERE group_id = ? ORDER BY num`, r.Group)
			for _, x := range g {
				members = append(members, x.Num)
			}
		}
		if members == nil {
			members = []int64{}
		}
		m["group_members"] = members
		var mailState string
		t.db.QueryRow(`SELECT state FROM mail WHERE report_num = ?`, n).Scan(&mailState)
		m["mail"] = mailState
		o.emit(map[string]any{"ok": true, "report": m}, fmt.Sprintf("Report %d (%s)\n%s\n\n%s\n\nreplies: %d, mail: %s\n",
			r.Num, r.State, safe(r.Subject), safe(r.Words), len(replies), mailState))
		return nil
	case "reply":
		n, err := num(2)
		if err != nil {
			return err
		}
		raw := c.flags["text"]
		if raw == "" {
			return errors.New("--text <base64url> is required")
		}
		b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(raw, "="))
		if err != nil {
			return errors.New("--text must be base64url")
		}
		if !utf8.Valid(b) {
			return errors.New("--text is not valid UTF-8")
		}
		key, err := t.reply(n, string(b), c.flags["place"])
		if err != nil {
			return err
		}
		accepted := t.replicated(time.Now())
		text := fmt.Sprintf("accepted: the reply to report %d is saved and goes out with the bot's next pass (%s)\n", n, key)
		if !accepted {
			text = fmt.Sprintf("queued, not yet in the replica: the reply to report %d is saved here and goes once the replica has it (%s); do not send it again\n", n, key)
		}
		o.emit(map[string]any{"ok": true, "accepted": accepted, "queued": true, "report": n, "outbox": key}, text)
		return nil
	case "close":
		n, err := num(2)
		if err != nil {
			return err
		}
		var fixedIn int64
		if v := c.flags["fixed-in"]; v != "" {
			if fixedIn, err = strconv.ParseInt(v, 10, 64); err != nil || fixedIn <= 0 {
				return errors.New("--fixed-in takes a build number")
			}
		}
		closed, fixed, err := t.closeReport(n, fixedIn, c.flags["version"])
		if err != nil {
			return err
		}
		if fixed == nil {
			fixed = []string{}
		}
		o.emit(map[string]any{"ok": true, "accepted": t.replicated(time.Now()), "closed": closed, "fixed_messages": fixed},
			fmt.Sprintf("closed %s; %d fixed lines queued\n", joinNums(closed), len(fixed)))
		return nil
	case "group":
		// A group's title is the owner's public-safe words for the problem: told
		// to people as one the team knows about while the group is open
		// (team_known.go), once a known record checked it (team_aigate.go).
		title := func() (string, error) {
			raw, ok := c.flags["title"]
			if !ok {
				return "", nil
			}
			b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(raw, "="))
			if err != nil || raw == "" {
				return "", errors.New("--title must be base64url")
			}
			return string(b), nil
		}
		switch {
		case len(c.pos) >= 3 && c.pos[2] == "confirm":
			var nums []int64
			for i := 3; i < len(c.pos); i++ {
				n, err := num(i)
				if err != nil {
					return err
				}
				nums = append(nums, n)
			}
			tt, err := title()
			if err != nil {
				return err
			}
			id, err := t.confirmGroup(nums, tt)
			if err != nil {
				return err
			}
			o.emit(map[string]any{"ok": true, "group": id, "reports": nums}, fmt.Sprintf("group %d: %s\n", id, joinNums(nums)))
			return nil
		case len(c.pos) == 4 && c.pos[2] == "title":
			id, err := num(3)
			if err != nil {
				return err
			}
			_, clear := c.flags["clear"]
			_, has := c.flags["title"]
			if clear == has {
				return errors.New("feedback group title <group> --title <base64url> | --clear")
			}
			tt, err := title()
			if err != nil {
				return err
			}
			if err := t.setGroupTitle(id, tt); err != nil {
				return err
			}
			o.emit(map[string]any{"ok": true, "group": id, "titled": tt != ""}, fmt.Sprintf("group %d: title %s\n", id, map[bool]string{true: "set", false: "cleared"}[tt != ""]))
			return nil
		case len(c.pos) == 3 && c.pos[2] == "list":
			gs, err := t.groups()
			if err != nil {
				return err
			}
			var b strings.Builder
			for _, g := range gs {
				fmt.Fprintf(&b, "group %d: %d open, fixed in %d, known %v: %s\n", g.ID, g.Open, g.FixedIn, g.Known, safe(g.Title))
			}
			o.emit(map[string]any{"ok": true, "groups": gs}, b.String())
			return nil
		}
		return errors.New("feedback group confirm <num> <num>... [--title <base64url>] | group title <group> --title <base64url> | --clear | group list")
	}
	return fmt.Errorf("unknown feedback command %q", c.pos[1])
}

// cmdNewDevice is new-device for team mode: after a server database
// restore (the bot halted), forget the session, the halt and the cursor.
// The keys and the device stay (they come from the seeds); the next start
// signs in and reads the queue from the server's position.
func (t *Team) cmdNewDevice(o *cliOut) error {
	st, err := loadStateDB(t.db, teamName)
	if err != nil {
		return err
	}
	st.Session, st.Bound, st.Halted, st.LastQ = "", false, "", 0
	if err := st.save(); err != nil {
		return err
	}
	o.emit(map[string]any{"ok": true}, "the next start signs in again and reads the queue from the server's position\n")
	return nil
}

// chatReadPolicy is the "Updated" date of the privacy policy version that
// holds the owner's reading-log sentences, as YYYY-MM-DD. Reading is always on
// (lead ruling 2026-12-15: no switch); this is data the tests hold to the
// published policy. When the owner's
// sentences land in docs/privacy.md and server/internal/web/privacy.md, set
// it to that policy's date in the same commit; the sentences must carry
// chatReadMarker (TestChatReadPolicyFollowsThePublishedPolicy holds the
// three together). A var only so tests can set it.
var chatReadPolicy = "2026-12-22"

// chatReadMarker is a phrase the owner's reading-log sentences carry (approved
// 2026-12-11: "... go encrypted to Plain Team, kept 30 days for him."). If the
// wording changes, change the marker with chatReadPolicy.
const chatReadMarker = "kept 30 days for him"

// teamServer is the server the bot and its commands talk to. The variable is
// left unset in production (docs/messages-prod-deploy.md, "Plain Team").
func teamServer(getenv func(string) string) string {
	if s := strings.TrimRight(getenv("PLAIN_TEAM_SERVER"), "/"); s != "" {
		return s
	}
	return "https://api.plainbrowser.com"
}

// teamConfigFromEnv reads the host variables (docs/messages-prod-deploy.md,
// "Plain Team"). Values are never printed.
func teamConfigFromEnv(path string, getenv func(string) string) (TeamConfig, error) {
	cfg := TeamConfig{DBPath: path, Server: teamServer(getenv)}
	var missing []string
	need := func(k string) string {
		v := strings.TrimSpace(getenv(k))
		if v == "" {
			missing = append(missing, k)
		}
		return v
	}
	acct := need("PLAIN_TEAM_ACCOUNT_ID")
	cfg.Secret = need("PLAIN_TEAM_SECRET")
	as, ds, ps := need("PLAIN_TEAM_ACCOUNT_KEY_SEED"), need("PLAIN_TEAM_DEVICE_KEY_SEED"), need("PLAIN_TEAM_PREKEY_SEED")
	if len(missing) > 0 {
		return cfg, fmt.Errorf("missing: %s", strings.Join(missing, ", "))
	}
	id, err := proto.ParseID(acct)
	if err != nil {
		return cfg, errors.New("PLAIN_TEAM_ACCOUNT_ID is not an account id")
	}
	cfg.AccountID = id
	if _, err := parseSeed("PLAIN_TEAM_SECRET", cfg.Secret); err != nil {
		return cfg, err
	}
	var seeds [3][]byte
	for i, kv := range [][2]string{{"PLAIN_TEAM_ACCOUNT_KEY_SEED", as}, {"PLAIN_TEAM_DEVICE_KEY_SEED", ds}, {"PLAIN_TEAM_PREKEY_SEED", ps}} {
		if seeds[i], err = parseSeed(kv[0], kv[1]); err != nil {
			return cfg, err
		}
	}
	if cfg.Keys, err = newTeamKeys(seeds[0], seeds[1], seeds[2]); err != nil {
		return cfg, err
	}
	cfg.Mail = MailConfig{Key: getenv("PLAIN_TEAM_MAIL_KEY"), To: getenv("PLAIN_TEAM_MAIL_TO"), Daily: atoiOr(getenv("PLAIN_TEAM_MAIL_DAILY"), 2)}
	// No off switch (lead ruling 2026-12-15): production needs its provider
	// and key (the model defaults by provider), and refuses to start without
	// them; the dev bot may run without (its questions get the phone's answers).
	if !assist.IsDevEnv(getenv("PLAIN_TEAM_ENV")) {
		for _, k := range []string{"PLAIN_TEAM_AI_PROVIDER", "PLAIN_TEAM_AI_KEY"} {
			need(k)
		}
		if len(missing) > 0 {
			return cfg, fmt.Errorf("missing: %s", strings.Join(missing, ", "))
		}
	}
	if v := replicaMetrics(getenv); v != "" {
		if !strings.HasPrefix(v, "http://127.0.0.1:") && !strings.HasPrefix(v, "http://localhost:") {
			return cfg, errors.New("PLAIN_TEAM_REPLICA_METRICS is Litestream's local metrics address (http://127.0.0.1:<port>/metrics)")
		}
		cfg.ReplicaMetrics = v
	}
	return cfg, nil
}

// runTeam runs the bot until a signal. Exit codes: 0 replaced by another
// instance, or stopped by SIGTERM or SIGINT once its work has stopped and the
// state is closed (a redeploy: Litestream, its parent, then makes its final
// sync and ends 0 too, so Railway sees no crash); 2 halted after a database
// restore; 1 a failure, or a stop whose work did not end in time (Railway's
// ON_FAILURE policy restarts on those).
func runTeam(path string, getenv func(string) string, stderr io.Writer) int {
	logger := log.New(stderr, "", log.LstdFlags)
	cfg, err := teamConfigFromEnv(path, getenv)
	if err != nil {
		logger.Print("plain-team: ", err)
		return 1
	}
	// The production AI gate, logged once: a failing eval record keeps the
	// AI off and the bot running, never a failed start.
	gate := aiGate(getenv)
	if gate.gated() {
		cfg.AIOff = true
	}
	cfg.NoteAllowed = gate.NoteAllowed()
	cfg.KnownAllowed = gate.KnownAllowed()
	logger.Print("plain-team: ", gate.line())
	db, err := openDB(path)
	if err != nil {
		logger.Print("plain-team: open the state: ", err)
		return 1
	}
	defer db.Close()
	ai, err := newAssistant(db, cfg, getenv)
	if err != nil {
		logger.Print("plain-team: the assistant: ", err)
		return 1
	}
	if ai == nil {
		logger.Print("plain-team: no assistant in this build: questions get the app's own help")
	}
	var mailer Mailer
	if cfg.Mail.Key != "" && cfg.Mail.To != "" {
		mailer = newResend(cfg.Mail)
	} else {
		logger.Print("plain-team: PLAIN_TEAM_MAIL_KEY or PLAIN_TEAM_MAIL_TO is unset: reports wait in the queue, unmailed")
	}
	t := newTeam(cfg, db, ai, mailer, nil)
	if t.gate == nil {
		logger.Print("plain-team: PLAIN_TEAM_REPLICA_METRICS is unset: rows are acknowledged once saved on the volume, without a replica")
	}
	f, err := newTeamFriend(t)
	if err != nil {
		logger.Print("plain-team: ", err)
		return 1
	}
	fatal.friends = 1
	osExit = func(code int) { db.Close(); os.Exit(code) }
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := t.startWorkers(ctx, f); err != nil {
		logger.Print("plain-team: ", err)
		return 1
	}
	// Accounts that had written to Plain Team before the AI card came back
	// count as allowed (team_consent.go); a failure is logged and tried at
	// the next start, never a reason to stop this one.
	if n, err := t.allowEarlyWriters(ctx); err != nil {
		logger.Printf("plain-team: allow early writers: %v (allowed %d; the rest at the next start)", err, n)
	} else if n > 0 {
		logger.Printf("plain-team: allowed %d accounts that wrote before the AI card", n)
	}
	warmUp(ctx, t.ai, logger)
	err = f.run(ctx)
	signaled := ctx.Err() != nil // read before stop() ends the context itself
	stop()                       // every loop's context ends here, whatever ended the run
	return teamExit(err, signaled, t, logger)
}

// warmUp runs the assistant's warm-up before the bot reads its event stream, so
// the first question after a start does not pay for cold connections (lead,
// batch 9): at most assist.WarmUpLimit, and never a reason to stop the start.
func warmUp(ctx context.Context, ai Assistant, logger *log.Logger) {
	w, ok := ai.(AssistWarmer)
	if !ok || ai == nil {
		return
	}
	start := time.Now()
	wctx, cancel := context.WithTimeout(ctx, assist.WarmUpLimit)
	defer cancel()
	logger.Printf("plain-team: %s (%d ms)", w.WarmUp(wctx), time.Since(start).Milliseconds())
}

// teamStopWait is how long a stop waits for an answer or a mail under way
// (Railway gives a stopping container 30 s before it kills it).
var teamStopWait = 20 * time.Second

// teamExit is runTeam's exit code once the run ended with err; signaled when
// SIGTERM or SIGINT ended it.
func teamExit(err error, signaled bool, t *Team, logger *log.Logger) int {
	switch {
	case errors.Is(err, errReplaced):
		logger.Print("stopped: another instance holds this device's event stream; one replica only")
		return 0
	case errors.Is(err, errHalted):
		logger.Print("stopped: halted after a server database restore; run plain-team new-device (docs/messages-prod-deploy.md)")
		return 2
	case !signaled || (err != nil && !errors.Is(err, context.Canceled)):
		logger.Print("stopped: ", err)
		return 1
	}
	// A stop asked for (a redeploy, a restart): nothing is half done. Each row is
	// written in one transaction and acknowledged only behind the replica, so an
	// answer or a mail under way stays pending for the next start; the state
	// closes when runTeam returns, and Litestream ships the last of it.
	if !t.stopWorkers(teamStopWait) {
		logger.Print("stopped by a signal, but work did not end within ", teamStopWait)
		return 1
	}
	if st, ok := t.ai.(AssistStopper); ok && !st.Stop(teamStopWait) {
		logger.Print("stopped by a signal, but the assistant's own work did not end within ", teamStopWait)
		return 1
	}
	// A worker's failed save that came after the receive loop's last look: a
	// real failure, never a clean stop.
	select {
	case ferr := <-t.fatalCh:
		logger.Print("stopped by a signal after a failure: ", ferr)
		return 1
	default:
	}
	if fatal.isStopping() {
		logger.Print("stopped by a signal during a fatal stop")
		return 1
	}
	logger.Print("stopped by a signal: work ended, the state closes")
	return 0
}

// cmdPublicKey is plain-team public-key [--json]: Plain Team's PUBLIC
// account key, the one the app pins as its anchor
// (FixedChoices.plainTeam(for:)), derived from PLAIN_TEAM_ACCOUNT_KEY_SEED
// exactly as the bot signs with it (State.accountKey), base64url without
// padding (protocol §4), with PLAIN_TEAM_ACCOUNT_ID when it is set. It needs
// no database and no network, and never prints the seed or anything
// derived from it but the public key. Exit 2 when the seed is missing or
// not 32 bytes.
func cmdPublicKey(asJSON bool, getenv func(string) string, stdout, stderr io.Writer) int {
	seed, err := parseSeed("PLAIN_TEAM_ACCOUNT_KEY_SEED", strings.TrimSpace(getenv("PLAIN_TEAM_ACCOUNT_KEY_SEED")))
	if err != nil {
		fmt.Fprintln(stderr, "plain-team:", err)
		return 2
	}
	pub := base64.RawURLEncoding.EncodeToString(ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey))
	account := strings.ToLower(strings.TrimSpace(getenv("PLAIN_TEAM_ACCOUNT_ID")))
	out := &cliOut{w: stdout, json: asJSON}
	text := "account_key " + pub + "\n"
	if account != "" {
		text = "account_id  " + account + "\n" + text
	}
	out.emit(map[string]any{"account_id": account, "account_key": pub}, text)
	return 0
}
