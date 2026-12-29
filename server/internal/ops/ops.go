// Package ops is the plain-server command (operations 9.5, moderation
// 6.2): the owner's review and switches, run inside the service container.
// It is not reachable over HTTP. Every command that changes state appends
// a row to ops_log, which holds no message text.
package ops

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/bucket"
	siteclaims "plainbrowser.com/server/internal/claims"
	"plainbrowser.com/server/internal/clock"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/effects"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// Env is what a command runs against.
type Env struct {
	Pool   *pgxpool.Pool
	Bucket bucket.Store
	Clock  clock.Clock
	Auth   *auth.Service
	Out    io.Writer
	// Warn is where warnings go (stderr; nil: os.Stderr), never into Out,
	// which a script or the moderation tool reads.
	Warn io.Writer
	// AfterRead, when set, is called once a show command read its target
	// ("comment": comments show; "account": account history), before its
	// other reads: a test seam for a change that lands between them.
	AfterRead func(step string)
	// ReadOnly: the database is another one (--database): nothing is
	// written anywhere.
	ReadOnly bool
	// Ready returns /readyz's codes of the running service, or an error
	// when it cannot be asked.
	Ready func(ctx context.Context) ([]string, error)
	// JSON is --json: the read commands print the shapes of
	// docs/moderation-cli.md instead of their human output.
	JSON bool
	// AlertEmailSet: PLAIN_REPORT_ALERT_EMAIL is set where the command
	// runs (reports summary).
	AlertEmailSet bool
	// Claims is site claims. Nil: the claims commands refuse.
	Claims *siteclaims.Service
	// Operator is who decides (PLAIN_OPERATOR, default "owner"): recorded
	// on every decision and answer (design §5 "One person").
	Operator string
	// ServerEnv is PLAIN_ENV ("dev" or "prod"), for capabilities.
	ServerEnv string
	// Version names the build (capabilities).
	Version string
	// kindTag is " --kind <kind>" on the copy of Env a reports command
	// given --kind runs on (never set on the caller's Env): its log rows
	// carry it, so two commands on an id two kinds share stay apart in
	// ops_log, and commands that share an Env never see each other's.
	kindTag string
	// NoBucket: no bucket is configured where the command runs
	// (PLAIN_BUCKET_* unset); Bucket is then a memory stand-in, and a
	// command that changes a ban's banned/ object is refused.
	NoBucket bool
	// op is the write run with --json --op (writejson.go), on the copy of
	// Env that command runs on; nil otherwise.
	op *opRun
	// AfterWrite, when set, is called once a write run with --json returned,
	// before its object is built: a test seam for a change that lands right
	// after the write's commit.
	AfterWrite func()
	// AfterClaim, when set, is called once a bucket write's op is claimed
	// (an error from it is the write's refusal)
	// (or resumed), before the write runs: a test seam.
	AfterClaim func() error
	// BeforeFence, when set, is called right before each fence (a test
	// seam).
	BeforeFence func()
	// AfterFence, when set, is called right after each fence that took (a
	// test seam).
	AfterFence func()
	// SkipAbandon, when set, leaves a refused write's claim as it is, as a
	// process that died would (a test seam).
	SkipAbandon bool
}

// NeedsBucket reports whether a command always changes a banned/ object
// (ban, unban), so plain-server refuses it before anything runs without a
// bucket. appeals reverse needs one only for a ban's decision, which it
// learns after reading the decision (Env.NoBucket).
func NeedsBucket(args []string) bool {
	// The command's words, wherever its flags are.
	pos, _ := scan(args)
	return len(pos) > 0 && (pos[0] == "ban" || pos[0] == "unban")
}

func (e *Env) operator() string {
	if e.Operator == "" {
		return "owner"
	}
	return e.Operator
}

// Usage is the command list.
const Usage = `plain-server [serve]
plain-server check-config   (also prints which word list would run: source, count, hash)
plain-server words encode < list.txt > value   (PLAIN_BLOCKED_WORDS from a word list; no configuration, no database)
plain-server status [--database <url>]
plain-server ban-notes [--database <url>]   (read only: the bans older builds logged with a free-text note)
plain-server capabilities [--json]   (what this build offers to a client of the --json contract)
plain-server reports list|show <id>|summary [--json] [--database <url>]   (Messages, comment and AI summary reports; show, close and hold take --kind message|comment|ai when an id names two kinds)
plain-server reports close <id> --outcome no_action|banned --rev <n> [--note <text>]   (--rev: the report's revision as read; the same outcome again: no change)
plain-server reports hold <id> on|off --reason <text> [--rev <n>]   (--rev: the report's revision as read)
plain-server ban <account_id|@handle> --rule <1-11> (--report <id> | --comment-report <id> | --reason account|comments) [--rev <n>] [--generation <token>]   (--report: rules 1-9; a banned account: no change; --rev: an account banned before, its ban_rev)
plain-server unban <account_id|@handle> [--rev <n>] [--generation <token>] [--mistake]   (not banned: no change)
plain-server invite mint [--count n] | invite hold|release <@handle>
plain-server away <RFC 3339 time>|off
plain-server gate off
plain-server accounts cap [<n>]   (no number: show max_accounts and the active accounts; n is 1 to 1,000,000 and not below the active count)
plain-server account history <account_id|@handle> [--json] [--database <url>]   (holds, removals, bans and appeals of one account)
plain-server moderators add|remove <@handle>
plain-server comments show <id> | comments held | comments sites [--json] [--database <url>]
plain-server comments hold <id> --account <a> [--rev <n>] [--incarnation <token>] | comments remove <id> --account <a> --rule <1-11> [--rev <n>] [--incarnation <token>] [--silent --reason <text>]
plain-server comments restore <id> --account <a> [--rev <n>] [--incarnation <token>] [--mistake] | comments unsilence <id> --account <a> --rev <n>
    (<a>: the comment's author as read, @handle, account id or none; --rev: the decision's revision when it has one, or for a
    hold or removal with none active, the comment's last decision's (comments show --json: target_rev) when it had one)
plain-server comments host <host> open|slow|off [--reason <text>]
plain-server comments optout <host> add|remove [--note <text>]
plain-server comments mode on|read-only|off
plain-server claims list [--host <host>] [--account <@handle>] | claims show <host> | claims probe <host>
plain-server claims revoke <host> --note <text> | claims revoke --account <@handle> --note <text>
plain-server claims deny <host> add|remove [--exact yes] --note <text>
plain-server appeals list|show <event_id> [--json] [--database <url>]
plain-server appeals uphold <event_id> --account <a> --rev <n> [--answer kept|rule|context] [--note <text>] [--rule <1-11>]
plain-server appeals reverse <event_id> --account <a> --rev <n> [--note <text>]
    (--note: shown to the person; at most 280 characters, no links, no other handles)
plain-server notices backfill   (gives standing holds, removals and bans their decision; safe to repeat)
plain-server log [--limit n] [--before <id>] [--json] [--database <url>]   (the moderation log, newest first)
plain-server log --op <token> [--json] [--database <url>]   (whether an op ran: done, cancelled, pending or unknown)
plain-server ops cancel --op <token> [--json]   (takes the token, so a write sent with it never runs; an op that ran or is pending is said, not changed)
plain-server testers [--invites n] [name ...]   (dev only: owner invites and the plain.<name> test friends)
plain-server review status|setup|unlock   (App Review's accounts: @plain.review and its friend @plain.team)
plain-server agent setup plain.dev   (once: the agents' account @plain.dev, no sign-in method, no friends; prints its id for PLAIN_AGENT_ACCOUNT)
plain-server team status [--database <url>]
plain-server team backfill [--dry-run] [--account <id>]   (Plain Team for existing accounts: 200 a day)
Free text may be given as --note-b64 or --reason-b64 <base64url of UTF-8> (with --json, text that starts with "--" must be).
reports close, comments hold|remove|restore, ban, unban and appeals uphold|reverse take
    --json --op <token> [--expect-env <env>] [--expect-tells <app,push,email|none>] [--expect-effects <digest>]: one JSON object on stdout,
    errors included; with it no flag's value starts with "--". The token is YYYYMMDD-<16 to 48 of a-z, 0-9>, dated 30 days before to 1 day after the
    server's date (UTC); it is recorded with the write and used once. ban, unban and appeals reverse sent
    again with a pending op's token and the same arguments resume it.
    --json --dry-run instead of --op runs the write and keeps nothing: it says what the write would do (effects, effects_digest).
`

// ReadOnlyCommand reports whether args name a command that only reads.
func ReadOnlyCommand(args []string) bool {
	if len(args) == 0 {
		return false
	}
	sub := ""
	if len(args) > 1 {
		sub = args[1]
	}
	switch args[0] {
	case "status", "ban-notes", "log", "capabilities":
		return true
	case "reports":
		return sub == "list" || sub == "show" || sub == "summary"
	case "comments":
		return sub == "show" || sub == "held" || sub == "sites"
	case "appeals":
		return sub == "list" || sub == "show"
	case "account":
		return sub == "history"
	case "team":
		return sub == "status" && len(args) == 2
	}
	return false
}

// switches are the flags that take no value.
var switches = map[string]bool{"json": true, "silent": true, "mistake": true, "dry-run": true}

// parse splits args into positionals and --flag value pairs. A flag given
// twice is refused: a repeated word must never pick one of two values.
// Free text may come as --note-b64 or --reason-b64 (decodeB64Flags).
func parse(args []string) (pos []string, flags map[string]string, err error) {
	return parseArgs(args, false)
}

// parseStrict is parse for a write with --json: a value never starts with
// "--", so a switch (--json) is never taken for a flag's value. Free text
// that does goes as --note-b64 or --reason-b64.
func parseStrict(args []string) (pos []string, flags map[string]string, err error) {
	return parseArgs(args, true)
}

func parseArgs(args []string, strict bool) (pos []string, flags map[string]string, err error) {
	flags = map[string]string{}
	set := func(name, value string) error {
		if _, dup := flags[name]; dup {
			return fmt.Errorf("--%s was given twice", name)
		}
		flags[name] = value
		return nil
	}
	for i := 0; i < len(args); i++ {
		name, ok := strings.CutPrefix(args[i], "--")
		if !ok {
			pos = append(pos, args[i])
			continue
		}
		if switches[name] {
			if err := set(name, "1"); err != nil {
				return nil, nil, err
			}
			continue
		}
		if i+1 >= len(args) || (strict && strings.HasPrefix(args[i+1], "--")) {
			return nil, nil, fmt.Errorf("--%s needs a value", name)
		}
		if err := set(name, args[i+1]); err != nil {
			return nil, nil, err
		}
		i++
	}
	if err := decodeB64Flags(flags); err != nil {
		return nil, nil, err
	}
	return pos, flags, nil
}

// Run runs one command. The error, if any, is what the owner reads. It
// works on a copy of the Env: a command's flags (--json, the --kind tag)
// never reach another command running on the same Env at once.
func (e *Env) Run(ctx context.Context, args []string) error {
	own := *e
	e = &own
	// A write with --json answers in JSON whatever fails, a flag that does
	// not parse included.
	if JSONWrite(args) {
		return e.runJSON(ctx, args)
	}
	// With --json anywhere, no flag's value starts with "--", for every
	// command: a switch is never taken for a value.
	pos, flags, err := parseArgs(args, slices.Contains(args, "--json"))
	if err != nil {
		return err
	}
	if len(pos) == 0 {
		return errors.New("no command")
	}
	if e.ReadOnly && !ReadOnlyCommand(pos) {
		return errors.New("--database is for the commands that only read (status, ban-notes, capabilities, reports list|show|summary, comments show|held|sites, appeals list|show, account history, team status, log)")
	}
	if _, ok := flags["op"]; ok && pos[0] != "log" && writeCommand(pos) != "ops cancel" {
		return errors.New("--op is for a write with --json (" + jsonWrites + "), log and ops cancel")
	}
	for _, f := range []string{"expect-env", "expect-tells", "expect-effects"} {
		if _, ok := flags[f]; ok {
			return errors.New("--" + f + " is only with --json --op on " + jsonWrites)
		}
	}
	if _, ok := flags["dry-run"]; ok && !(pos[0] == "team" && len(pos) > 1 && pos[1] == "backfill") {
		return errors.New("--dry-run is only with --json on " + jsonWrites + ", and with team backfill")
	}
	e.JSON = flags["json"] == "1"
	if e.JSON && (!ReadOnlyCommand(pos) || pos[0] == "status" || pos[0] == "ban-notes" || pos[0] == "team") {
		return errors.New("--json is for capabilities, reports list|show|summary, comments show|held|sites, appeals list|show, account history, log, ops cancel and the writes " + jsonWrites)
	}
	return e.dispatch(ctx, pos, flags)
}

// jsonWrites names the writes that take --json --op.
const jsonWrites = "reports close, comments hold|remove|restore, ban, unban, appeals uphold|reverse"

// dispatch runs the command pos names.
func (e *Env) dispatch(ctx context.Context, pos []string, flags map[string]string) error {
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	switch pos[0] {
	case "status":
		return e.status(ctx)
	case "ban-notes":
		// It takes no flag: one it ignored (--limit) would print what was
		// not asked for.
		if len(pos) == 1 && len(flags) == 0 {
			return e.banNotes(ctx)
		}
	case "capabilities":
		if len(pos) == 1 {
			return e.capabilities()
		}
	case "appeals":
		return e.appealsRun(ctx, pos, flags)
	case "account":
		if arg(1) == "history" && len(pos) == 3 {
			return e.accountHistory(ctx, arg(2))
		}
	case "notices":
		if arg(1) == "backfill" && len(pos) == 2 {
			return e.noticesBackfill(ctx)
		}
	case "reports":
		switch arg(1) {
		case "list":
			if e.JSON {
				return e.reportsListJSON(ctx)
			}
			return e.reportsList(ctx)
		case "summary":
			return e.reportsSummary(ctx)
		case "show", "close", "hold":
			kind, err := e.reportKind(ctx, arg(2), flags["kind"])
			if err != nil {
				return err
			}
			if flags["kind"] != "" {
				// This command's own Env: the caller's is never changed.
				tagged := *e
				tagged.kindTag = " --kind " + kind
				e = &tagged
			}
			switch arg(1) {
			case "show":
				if e.JSON {
					return e.reportsShowJSON(ctx, arg(2), kind)
				}
				return e.reportsShow(ctx, arg(2), kind)
			case "close":
				return e.reportsClose(ctx, arg(2), kind, flags)
			default:
				return e.reportsHold(ctx, arg(2), arg(3), flags, kind)
			}
		}
	case "comments":
		return e.commentsRun(ctx, pos, flags)
	case "claims":
		return e.claimsRun(ctx, pos, flags)
	case "log":
		if _, ok := flags["op"]; ok {
			return e.logOp(ctx, flags)
		}
		return e.modLog(ctx, flags)
	case "ops":
		if arg(1) == "cancel" && len(pos) == 2 {
			res, err := e.opsCancel(ctx, flags["op"])
			if err != nil {
				return err
			}
			row := res["row"].(*opEntry)
			e.printf("op %s: %s  %s\n", flags["op"], res["status"], strings.TrimLeft(row.line(), " "))
			return nil
		}
	case "ban":
		return e.ban(ctx, arg(1), flags)
	case "unban":
		return e.unban(ctx, arg(1), flags)
	case "invite":
		switch arg(1) {
		case "mint":
			return e.inviteMint(ctx, flags["count"])
		case "hold", "release":
			return e.inviteHold(ctx, arg(2), arg(1) == "hold", flags)
		}
	case "away":
		return e.away(ctx, arg(1))
	case "gate":
		if arg(1) == "off" {
			return e.gateOff(ctx)
		}
	case "accounts":
		if arg(1) == "cap" && len(pos) <= 3 {
			return e.accountsCap(ctx, arg(2))
		}
	case "testers":
		return e.testers(ctx, pos[1:], flags["invites"])
	case "review":
		return e.reviewRun(ctx, arg(1))
	case "agent":
		return e.agentRun(ctx, pos)
	case "team":
		return e.teamRun(ctx, pos, flags)
	case "moderators":
		if arg(1) == "add" || arg(1) == "remove" {
			return e.moderators(ctx, arg(2), arg(1) == "add", flags)
		}
	}
	return errors.New("unknown command\n" + Usage)
}

func (e *Env) printf(format string, args ...any) { fmt.Fprintf(e.Out, format, args...) }

// account resolves an account id or an @handle. For a handle the account
// must exist; an id may name a deleted account.
func (e *Env) account(ctx context.Context, s string) (ids.ID, error) {
	if h, ok := strings.CutPrefix(s, "@"); ok {
		var id ids.ID
		err := e.Pool.QueryRow(ctx, `SELECT id FROM accounts WHERE handle = $1`, strings.ToLower(h)).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			return id, fmt.Errorf("no account has the handle @%s", devices.Safe(h))
		}
		return id, err
	}
	id, err := ids.Parse(s)
	if err != nil {
		return id, errors.New("an account id or an @handle is needed")
	}
	return id, nil
}

// afterRead calls AfterRead, when set.
func (e *Env) afterRead(step string) {
	if e.AfterRead != nil {
		e.AfterRead(step)
	}
}

// warnf writes a warning to Warn (stderr), apart from the command's output.
func (e *Env) warnf(format string, args ...any) {
	w := e.Warn
	if w == nil {
		w = os.Stderr
	}
	fmt.Fprintf(w, format, args...)
}

// currentHandle is the account's handle now, nil when it is deleted.
func (e *Env) currentHandle(ctx context.Context, id ids.ID) *string {
	var h *string
	if err := e.Pool.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&h); err != nil {
		return nil
	}
	return h
}

func (e *Env) handleOf(ctx context.Context, id ids.ID) string {
	var h *string
	if err := e.Pool.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&h); err != nil || h == nil {
		return "deleted account"
	}
	return "@" + *h
}

func age(now, t time.Time) string {
	d := now.Sub(t)
	switch {
	case d < time.Hour:
		return strconv.Itoa(int(d/time.Minute)) + "m"
	case d < 48*time.Hour:
		return strconv.Itoa(int(d/time.Hour)) + "h"
	}
	return strconv.Itoa(int(d/(24*time.Hour))) + "d"
}

// reportRow is a stored report.
type reportRow struct {
	Reporter ids.ID
	Device   ids.ID // the reporter's, which signed the report
	ID       ids.ID
	State    string
	Outcome  *string
	Category int
	Hold     bool
	Received time.Time
	Reported []ids.ID
	Items    int
	Request  []byte
	Rev      int
}

const reportColumns = `reporter, reporter_device, report_id, state, outcome, category, hold, received_at, reported, items, request, rev`

func scanReport(row pgx.Row) (*reportRow, error) {
	var r reportRow
	err := row.Scan(&r.Reporter, &r.Device, &r.ID, &r.State, &r.Outcome, &r.Category, &r.Hold, &r.Received, &r.Reported, &r.Items, &r.Request, &r.Rev)
	return &r, err
}

// origin is what a report's items are checked against (devices.VerifyItem).
func (e *Env) origin(r *reportRow, req *devices.Report) devices.ReportOrigin {
	return devices.ReportOrigin{Reporter: r.Reporter, Device: r.Device, Conversation: req.ConversationID, Team: e.teamAccount(), Reported: req.Reported}
}

// reportKind says which kind of report an id names: "ai", "comment" or
// "message". A client picks a report's id, so one id can name reports of
// two kinds; then --kind must say which, and nothing is guessed. An id
// that names none is left to the Messages lookup ("no such report").
func (e *Env) reportKind(ctx context.Context, id, want string) (string, error) {
	if want != "" && want != "ai" && want != "comment" && want != "message" {
		return "", errors.New("--kind is message, comment or ai")
	}
	rid, err := ids.Parse(id)
	if err != nil {
		return "message", nil
	}
	var found []string
	if err := e.Pool.QueryRow(ctx, `SELECT array_remove(ARRAY[
		CASE WHEN EXISTS (SELECT 1 FROM ai_reports WHERE report_id = $1) THEN 'ai' END,
		CASE WHEN EXISTS (SELECT 1 FROM comment_reports WHERE id = $1) THEN 'comment' END,
		CASE WHEN EXISTS (SELECT 1 FROM reports WHERE report_id = $1) THEN 'message' END], NULL)`, rid).Scan(&found); err != nil {
		return "", err
	}
	switch {
	case want != "":
		if !slices.Contains(found, want) {
			return "", fmt.Errorf("no such %s report", want)
		}
		return want, nil
	case len(found) > 1:
		return "", fmt.Errorf("refused: that id names reports of two kinds (%s): pass --kind %s. Nothing changed",
			strings.Join(found, ", "), strings.Join(found, " or --kind "))
	case len(found) == 1:
		return found[0], nil
	}
	return "message", nil
}

// aiReportIf and commentReportIf look a report up only when kind
// (reportKind) is theirs, and then a report gone meanwhile is "no such
// report": a command never falls through to a report of another kind.
func (e *Env) aiReportIf(ctx context.Context, id, kind string) (*aiReport, error) {
	if kind != "ai" {
		return nil, nil
	}
	r, err := e.aiReportByID(ctx, id)
	if err == nil && r == nil {
		err = errors.New("no such report")
	}
	return r, err
}

func (e *Env) commentReportIf(ctx context.Context, id, kind string) (*commentReport, error) {
	if kind != "comment" {
		return nil, nil
	}
	r, err := e.commentReport(ctx, id)
	if err == nil && r == nil {
		err = errors.New("no such report")
	}
	return r, err
}

func (e *Env) report(ctx context.Context, id string) (*reportRow, error) {
	rid, err := ids.Parse(id)
	if err != nil {
		return nil, errors.New("a report id is needed")
	}
	r, err := scanReport(e.Pool.QueryRow(ctx, `SELECT `+reportColumns+` FROM reports WHERE report_id = $1`, rid))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errors.New("no such report")
	}
	return r, err
}

// reportsList prints every report that is open or on hold: category 1,
// then 2, then the rest; oldest first inside each.
func (e *Env) reportsList(ctx context.Context) error {
	rows, err := e.Pool.Query(ctx, `SELECT `+reportColumns+` FROM reports WHERE state = 'open' OR hold
		ORDER BY least(category, 3), received_at`)
	if err != nil {
		return err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (*reportRow, error) { return scanReport(r) })
	if err != nil {
		return err
	}
	now := e.Clock.Now()
	e.printf("%-36s  %-6s  %-4s  %-3s  %-20s  %-5s  %-4s  %s\n", "id", "state", "age", "cat", "reporter", "items", "hold", "reported")
	for _, r := range list {
		var names []string
		for _, a := range r.Reported {
			names = append(names, e.handleOf(ctx, a))
		}
		hold := ""
		if r.Hold {
			hold = "hold"
		}
		e.printf("%-36s  %-6s  %-4s  %-3d  %-20s  %-5d  %-4s  %s\n", r.ID, r.State, age(now, r.Received), r.Category,
			e.handleOf(ctx, r.Reporter), r.Items, hold, strings.Join(names, " "))
	}
	e.printf("%d reports\n", len(list))
	if err := e.commentReportsList(ctx); err != nil {
		return err
	}
	return e.aiReportsList(ctx)
}

// reportsShow prints one report (moderation 6.3): only what the reporter's
// device sent, plus facts the server already holds. Items are verified
// each time, from the stored request and the list history. It writes no
// file.
func (e *Env) reportsShow(ctx context.Context, id, kind string) error {
	if ar, err := e.aiReportIf(ctx, id, kind); err != nil {
		return err
	} else if ar != nil {
		return e.aiReportShow(ctx, ar)
	}
	if cr, err := e.commentReportIf(ctx, id, kind); err != nil {
		return err
	} else if cr != nil {
		return e.commentReportShow(ctx, cr)
	}
	r, err := e.report(ctx, id)
	if err != nil {
		return err
	}
	var req devices.Report
	if err := httpx.DecodeJSON(r.Request, &req); err != nil {
		return errors.New("the stored request does not parse")
	}
	now := e.Clock.Now()
	e.printf("Report %s  %s  rev %d  category %d  received %s ago\n", r.ID, r.State, r.Rev, r.Category, age(now, r.Received))
	if r.Outcome != nil {
		e.printf("Outcome: %s\n", *r.Outcome)
	}
	if r.Hold {
		e.printf("ON HOLD\n")
	}
	e.printf("Reporter: %s\n", e.handleOf(ctx, r.Reporter))
	if req.Note != nil && *req.Note != "" {
		e.printf("Note: %s\n", devices.Safe(*req.Note))
	}
	e.printf("Selected by the reporter. Messages may be missing.\n\n")
	if p := req.Profile; p != nil && len(r.Reported) == 1 {
		e.printf("[chosen] %s\n", e.handleOf(ctx, r.Reported[0]))
		for _, line := range p.Lines(e.currentHandle(ctx, r.Reported[0])) {
			e.printf("    %s\n", line)
		}
	}
	type shown struct {
		view devices.ItemView
		ts   uint64
		n    int
	}
	origin := e.origin(r, &req)
	var items []shown
	for i, it := range req.Items {
		v := devices.VerifyItem(ctx, e.Pool, it, origin)
		s := shown{view: v, n: i}
		if v.Header != nil {
			s.ts = v.Header.SenderTS
		}
		items = append(items, s)
	}
	sort.SliceStable(items, func(i, j int) bool { return items[i].ts < items[j].ts })
	for _, s := range items {
		v := s.view
		at := ""
		if v.Header != nil {
			at = time.UnixMilli(int64(v.Header.SenderTS)).UTC().Format(time.RFC3339)
		}
		switch {
		case v.Shown:
			// The reporter's own word: no sender is named for it.
			e.printf("[%s] Not proven  %s\n", v.Role, at)
		case v.Verified:
			e.printf("[%s] %s  %s\n", v.Role, e.handleOf(ctx, v.Header.SenderAccount), at)
		default:
			e.printf("[%s] Could not be verified\n", v.Role)
			continue
		}
		for _, line := range v.Lines() {
			e.printf("    %s\n", line)
		}
	}
	e.printf("\n")
	for _, a := range r.Reported {
		var member int64
		var created time.Time
		var invited *ids.ID
		var banned bool
		err := e.Pool.QueryRow(ctx, `SELECT member_number, created_at, invited_by, banned_at IS NOT NULL FROM accounts WHERE id = $1`, a).
			Scan(&member, &created, &invited, &banned)
		if errors.Is(err, pgx.ErrNoRows) {
			e.printf("Reported: %s (deleted account)\n", a)
		} else if err != nil {
			return err
		} else {
			by := "nobody"
			if invited != nil {
				by = e.handleOf(ctx, *invited)
			}
			e.printf("Reported: %s  %s  member %d  age %s  invited by %s  banned: %v\n", e.handleOf(ctx, a), a, member, age(now, created), by, banned)
		}
		rows, err := e.Pool.Query(ctx, `SELECT coalesce(outcome, state), count(*) FROM reports
			WHERE reported @> ARRAY[$1]::uuid[] AND received_at > $2 GROUP BY 1 ORDER BY 1`, a, now.Add(-90*24*time.Hour))
		if err != nil {
			return err
		}
		var parts []string
		var name string
		var n int
		if _, err := pgx.ForEachRow(rows, []any{&name, &n}, func() error {
			parts = append(parts, fmt.Sprintf("%d %s", n, name))
			return nil
		}); err != nil {
			return err
		}
		e.printf("    reports naming it in the last 90 days: %s\n", strings.Join(parts, ", "))
		if rep, err := e.repeat(ctx, a); err != nil {
			return err
		} else if t := rep.text(); t != "" {
			e.printf("    %s\n", t)
		}
	}
	if e.ReadOnly {
		return nil
	}
	return e.logRow(ctx, "reports show", nil, &r.ID, nil, "")
}

func (e *Env) logRow(ctx context.Context, command string, account, report *ids.ID, rule *int, note string) error {
	return db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error { return e.logRowIn(ctx, tx, command, account, report, rule, note) })
}

// logRowIn is logRow in a transaction (or the pool). The row of the
// command a --json write runs carries its op token (writejson.go).
func (e *Env) logRowIn(ctx context.Context, q db.Querier, command string, account, report *ids.ID, rule *int, note string) error {
	if e.kindTag != "" && strings.HasPrefix(command, "reports ") {
		command += e.kindTag
	}
	var n *string
	if note != "" {
		n = &note
	}
	if account != nil && (strings.HasPrefix(command, "comments ") || strings.HasPrefix(command, "appeals ") || strings.HasPrefix(command, "claims ")) {
		// A comment, appeal or site claim row names the account only while it exists.
		// The log lock (shared) is this transaction's last lock, as the
		// deletion's clearing takes it last (modevents.ClearAccountLog):
		// whichever commits first, the other sees it.
		if err := modevents.LockLogShared(ctx, q, *account); err != nil {
			return err
		}
		return e.insertLog(ctx, q, `(SELECT a.id FROM accounts a WHERE a.id = $3::uuid)`, command, account, report, rule, n)
	}
	return e.insertLog(ctx, q, `$3::uuid`, command, account, report, rule, n)
}

// insertLog writes one of logRowIn's rows, its account_id from accountSQL.
// The op's own row returns its id (opWritten); when the op was claimed
// (claims) it is the claim, made final while still pending.
func (e *Env) insertLog(ctx context.Context, q db.Querier, accountSQL, command string, account, report *ids.ID, rule *int, note *string) error {
	insert := `INSERT INTO ops_log (at, command, account_id, report_id, rule, note, op_id)
		SELECT $1::timestamptz, $2::text, ` + accountSQL + `, $4::uuid, $5::integer, $6::text, $7::text FROM own`
	op := e.opOf(command)
	if e.op != nil && e.op.primary(command) {
		// The write's own transaction: its effects are the write's.
		e.op.rec.Main(q)
	}
	if op == nil {
		_, err := q.Exec(ctx, ownLog+insert, e.Clock.Now(), command, account, report, rule, note, op)
		if err == nil && e.op != nil && e.op.dry && e.op.primary(command) {
			e.opWritten(0, true)
		}
		return err
	}
	var id int64
	var err error
	if e.op.claim {
		// The claim, named whole (claimIs: $1 to $5), made final.
		err = q.QueryRow(ctx, ownLog+`UPDATE ops_log SET at = $6::timestamptz, command = $7::text, account_id = `+strings.ReplaceAll(accountSQL, "$3", "$8")+`,
			report_id = $9::uuid, rule = $10::integer, note = $11::text, changed = true, op_account = NULL FROM own
			WHERE `+claimIs+` RETURNING ops_log.id`,
			e.op.claimArgs(e.Clock.Now(), command, account, report, rule, note)...).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			return errOpUsed
		}
	} else {
		err = q.QueryRow(ctx, ownLog+insert+` RETURNING id`, e.Clock.Now(), command, account, report, rule, note, op).Scan(&id)
	}
	if err != nil {
		return err
	}
	e.opWritten(id, true)
	return nil
}

// ownLog marks the statement's transaction as this build's (plain.own_log):
// 0031's ops_log_moved counts the previous build's comment hold, remove and
// restore rows as changes of the comment, never this build's, whose rows
// are written with their decision (review 76).
const ownLog = `WITH own AS (SELECT set_config('plain.own_log', 'on', true)) `

// reportsClose records the owner's decision. --outcome banned is refused
// unless at least one of the report's reported accounts is banned. --rev
// is the report's revision as read (reports show, reports list --json):
// a close of a report that changed since is refused, so a delayed close
// never overwrites a newer one; the same outcome again changes nothing.
func (e *Env) reportsClose(ctx context.Context, id, kind string, flags map[string]string) error {
	outcome, note := flags["outcome"], flags["note"]
	if outcome != "no_action" && outcome != "banned" {
		return errors.New("--outcome is no_action or banned")
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	if ar, err := e.aiReportIf(ctx, id, kind); err != nil {
		return err
	} else if ar != nil {
		return e.aiReportClose(ctx, ar, outcome, note, rev)
	}
	if cr, err := e.commentReportIf(ctx, id, kind); err != nil {
		return err
	} else if cr != nil {
		return e.commentReportClose(ctx, cr, outcome, note, rev)
	}
	r, err := e.report(ctx, id)
	if err != nil {
		return err
	}
	if outcome == "banned" && !(r.State == "closed" && r.Outcome != nil && *r.Outcome == outcome) {
		var banned int
		if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM accounts WHERE id = ANY($1) AND banned_at IS NOT NULL)
			+ (SELECT count(*) FROM tombstones WHERE account_id = ANY($1))`, r.Reported).Scan(&banned); err != nil {
			return err
		}
		if banned == 0 {
			return errors.New("refused: none of the report's accounts is banned")
		}
	}
	return e.closeReport(ctx, closing{table: "reports", idColumn: "report_id", id: r.ID, reporter: &r.Reporter, received: r.Received, note: true},
		outcome, note, rev)
}

// closing is one report as reports close changes it.
type closing struct {
	table, idColumn string
	id              ids.ID
	// reporter gets the quiet entry; nil for an AI report (no account).
	reporter *ids.ID
	received time.Time
	host     *string
	// note: the table keeps the operator's note (Messages reports).
	note bool
}

// reportKind is the report's kind as reports show names it.
func (c closing) reportKind() string {
	switch c.table {
	case "comment_reports":
		return "comment"
	case "ai_reports":
		return "ai"
	}
	return "message"
}

// kind is the reporter's entry's report kind: a Messages report or a
// comment report (an AI report has no reporter).
func (c closing) kind() string {
	if c.table == "comment_reports" {
		return modevents.ReportComment
	}
	return modevents.ReportMessage
}

// closeReport is reports close's one transaction, in modevents' lock
// order: the reporter's account row, the report, then the reporter's
// entry; the log row too, so no close commits unlogged. Under the report's
// lock: the same outcome again changes nothing (a repeat after a lost
// answer, whatever --rev it carries); another outcome needs --rev equal to
// the report's revision.
func (e *Env) closeReport(ctx context.Context, c closing, outcome, note string, rev *int) error {
	if rev == nil {
		return errors.New("--rev <n> is needed: the report's revision as you read it (reports show)")
	}
	var n *string
	if note != "" {
		n = &note
	}
	now := e.Clock.Now()
	same, after := false, 0
	if err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if c.reporter != nil {
			if _, err := tx.Exec(ctx, `SELECT 1 FROM accounts WHERE id = $1 FOR KEY SHARE`, *c.reporter); err != nil {
				return err
			}
		}
		var state string
		var was *string
		var reporter *ids.ID
		var received *time.Time
		cols := `state, outcome, rev, NULL::uuid, NULL::timestamptz`
		switch c.table {
		case "reports":
			cols = `state, outcome, rev, reporter, received_at`
		case "comment_reports":
			cols = `state, outcome, rev, reporter, created_at`
		}
		if err := tx.QueryRow(ctx, `SELECT `+cols+` FROM `+c.table+` WHERE `+c.idColumn+` = $1 FOR UPDATE`, c.id).
			Scan(&state, &was, &after, &reporter, &received); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return errors.New("refused: the report is gone (purged since you read it). Nothing changed")
			}
			return err
		}
		// The report read before the lock is the one locked: an id whose
		// report was purged and sent again since is another report.
		if c.reporter != nil && (reporter == nil || *reporter != *c.reporter || received == nil || !received.Equal(c.received)) {
			return errors.New("refused: the report changed since you read it (read it again). Nothing changed")
		}
		if same = state == "closed" && was != nil && *was == outcome; same {
			// A repeat changes nothing. With the report's revision as it is
			// now (read after the close), it also gives the reporter the
			// entry a previous build's close (during the deploy) never
			// wrote: a no-op when it is there. A stale --rev writes nothing
			// at all (review 101-2); the daily backfill writes that entry.
			wrote := false
			if c.reporter != nil && after == *rev {
				var err error
				if wrote, err = modevents.ReportOutcomeWrote(ctx, tx, c.kind(), *c.reporter, c.id, c.received, c.host, outcome == "banned", now); err != nil {
					return err
				}
			}
			// The op's row: changed when the reporter's entry was written.
			return e.recordOp(ctx, tx, "reports close "+outcome, nil, &c.id, wrote)
		}
		if after != *rev {
			return fmt.Errorf("refused: the report is at revision %d, not %d (read it again). Nothing changed", after, *rev)
		}
		set := `state = 'closed', outcome = $2, closed_at = $3`
		args := []any{c.id, outcome, now}
		if c.note {
			set += `, note = $4`
			args = append(args, n)
		}
		if err := tx.QueryRow(ctx, `UPDATE `+c.table+` SET `+set+` WHERE `+c.idColumn+` = $1 RETURNING rev`, args...).Scan(&after); err != nil {
			return err
		}
		effects.Closed(ctx, tx, 1)
		if c.reporter != nil {
			if err := modevents.ReportOutcome(ctx, tx, c.kind(), *c.reporter, c.id, c.received, c.host, outcome == "banned", now); err != nil {
				return err
			}
		}
		return e.logRowIn(ctx, tx, "reports close "+outcome, nil, &c.id, nil, note)
	}); err != nil {
		return err
	}
	// after is the revision the transaction read or set.
	e.set(map[string]any{"report": map[string]any{"id": c.id, "kind": c.reportKind(), "state": "closed", "outcome": outcome, "rev": after}})
	if same {
		e.printf("closed: %s  rev %d (already; nothing changed)\n", outcome, after)
		return nil
	}
	e.printf("closed: %s  rev %d\n", outcome, after)
	return nil
}

// reportsHold sets or lifts the flag the retention job skips. --rev is
// the report's revision as read (the sweep, 2026-12-11): a report purged
// and sent again under its id (a client picks it) has another, so a hold
// typed for the one read never acts on it. Without it the command acts and
// warns on stderr.
func (e *Env) reportsHold(ctx context.Context, id, onOff string, flags map[string]string, kind string) error {
	reason := flags["reason"]
	if (onOff != "on" && onOff != "off") || reason == "" {
		return errors.New("reports hold <id> on|off --reason <text> [--rev <n>]")
	}
	if kind == "ai" {
		return errors.New("refused: an AI summary report has no hold. Nothing changed")
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	if rev == nil {
		e.warnf("warning: no --rev: the report is not checked to be the one you read (reports show prints its rev)\n")
	}
	if cr, err := e.commentReportIf(ctx, id, kind); err != nil {
		return err
	} else if cr != nil {
		return e.holdReport(ctx, "comment_reports", "id", cr.ID, onOff, reason, rev)
	}
	r, err := e.report(ctx, id)
	if err != nil {
		return err
	}
	return e.holdReport(ctx, "reports", "report_id", r.ID, onOff, reason, rev)
}

// holdReport is reports hold's one transaction: the report's row locked,
// its revision checked against rev when given, the flag set or lifted, and
// the log row. Lifting it lets retention delete the report 7 days after
// the release. A report a moderation decision still rests on stays kept
// until that hold's own date: the database keeps its release time at the
// keep's (0031's report_kept trigger, for either build's write) and
// remembers this release as the one to put back when the decision no
// longer needs the report.
func (e *Env) holdReport(ctx context.Context, table, idColumn string, id ids.ID, onOff, reason string, rev *int) error {
	now := e.Clock.Now()
	same := false
	if err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var at int
		var held bool
		var was *string
		if err := tx.QueryRow(ctx, `SELECT rev, hold, hold_reason FROM `+table+` WHERE `+idColumn+` = $1 FOR UPDATE`, id).Scan(&at, &held, &was); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return errors.New("refused: the report is gone (purged since you read it). Nothing changed")
			}
			return err
		}
		// The hold as asked already (a repeat after a lost answer, whatever
		// --rev it carries): nothing changes. Every change of the hold moves
		// the revision (0031), so a release replayed after a new hold is
		// refused below (review 92-2).
		if same = (onOff == "on" && held && was != nil && *was == reason) || (onOff == "off" && !held); same {
			return nil
		}
		if rev != nil && *rev != at {
			return fmt.Errorf("refused: the report is at revision %d, not %d (read it again). Nothing changed", at, *rev)
		}
		var err error
		if onOff == "on" {
			_, err = tx.Exec(ctx, `UPDATE `+table+` SET hold = true, hold_reason = $2 WHERE `+idColumn+` = $1`, id, reason)
		} else {
			_, err = tx.Exec(ctx, `UPDATE `+table+` SET hold = false, hold_released_at = $2 WHERE `+idColumn+` = $1 AND hold`, id, now)
		}
		if err != nil {
			return err
		}
		return e.logRowIn(ctx, tx, "reports hold "+onOff, nil, &id, nil, reason)
	}); err != nil {
		return err
	}
	if same {
		e.printf("hold %s (already; nothing changed)\n", onOff)
		return nil
	}
	e.printf("hold %s\n", onOff)
	return nil
}

// The rules of docs/terms.md: 1 to 9 everywhere, 10 and 11 in Site
// Comments only. A ban's and a removal's rule is one of them.
const (
	maxMessagesRule = 9
	maxRule         = 11
)

// ban is moderation 7.1.
func (e *Env) ban(ctx context.Context, who string, flags map[string]string) error {
	// Whatever the flag order (main checks too): a ban or an unban changes
	// the bucket, and there is none.
	if e.NoBucket {
		return errors.New("ban and unban need the bucket (PLAIN_BUCKET_*). Nothing changed")
	}
	rule, err := strconv.Atoi(flags["rule"])
	if err != nil || rule < 1 || rule > maxRule {
		return errors.New("--rule <1-11> is needed")
	}
	if flags["silent"] == "1" || flags["mistake"] == "1" {
		return errors.New("--silent and --mistake are not for a ban: a ban is never silent, and unban --mistake undoes one")
	}
	report, commentReport, reason := flags["report"], flags["comment-report"], flags["reason"]
	given := 0
	for _, f := range []string{report, commentReport, reason} {
		if f != "" {
			given++
		}
	}
	if given != 1 {
		return errors.New("exactly one of --report <id>, --comment-report <id> and --reason account|comments is needed")
	}
	// Without a report, what Plain saw first-hand, as a code the notice
	// already says ("on this account", "in comments you posted"), never
	// words: ops_log keeps no text (docs/privacy.md, lead 2026-12-11). Any
	// note of the operator's own stays on the operator's machine.
	if reason != "" && reason != "account" && reason != "comments" {
		return errors.New("--reason is account or comments (where Plain saw it first-hand); no free text is stored. Nothing changed")
	}
	id, err := e.account(ctx, who)
	if err != nil {
		return err
	}
	if err := e.bindAccount(ctx, id, who); err != nil {
		return err
	}
	var reportID *auth.Evidence
	if report != "" {
		if rule > maxMessagesRule {
			return errors.New("refused: rules 10 and 11 are Site Comments rules; a Messages report bans under rules 1 to 9. Nothing changed")
		}
		r, err := e.report(ctx, report)
		if err != nil {
			return err
		}
		var req devices.Report
		if err := httpx.DecodeJSON(r.Request, &req); err != nil {
			return errors.New("the stored request does not parse")
		}
		// The report must hold a chosen item that verifies and whose sender
		// is that account.
		if !devices.SupportsBan(ctx, e.Pool, &req, e.origin(r, &req), id) {
			return errors.New("refused: the report holds no chosen item that verifies and was sent by that account. Nothing changed")
		}
		reportID = &auth.Evidence{ID: r.ID, Reporter: r.Reporter, Received: r.Received}
	} else if commentReport != "" {
		// The comment report is the evidence: the reported comment's author
		// must be the account (site-comments §10).
		if reportID, err = e.commentReportForBan(ctx, commentReport, id); err != nil {
			return err
		}
	} else {
		var exists bool
		if err := e.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1)`, id).Scan(&exists); err != nil {
			return err
		}
		if !exists {
			return errors.New("refused: a deleted account needs --report")
		}
	}
	basis := "account"
	switch {
	case report != "":
		basis = "messages"
	case commentReport != "":
		basis = "comments"
	case reason != "":
		basis = reason
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	gen, err := e.optGeneration(flags)
	if err != nil {
		return err
	}
	var logged *ids.ID
	if reportID != nil {
		logged = &reportID.ID
	}
	// The audit row commits with the ban: a ban is never applied unlogged.
	audit := func(ctx context.Context, tx pgx.Tx) error {
		return e.logRowIn(ctx, tx, "ban", &id, logged, &rule, reason)
	}
	var after func(context.Context, pgx.Tx, auth.BanResult) error
	if e.op != nil {
		// Last in the ban's transaction, on every path: the op's row when the
		// ban wrote none, and the object's members as the transaction left them.
		after = func(ctx context.Context, tx pgx.Tx, res auth.BanResult) error {
			result, ev := "banned", res.Event
			if res.Result == "already banned" {
				result = "already_banned"
				var err error
				if ev, err = standingBanIn(ctx, tx, id); err != nil {
					return err
				}
				// Changed when the missing banned/ object was written again.
				if err := e.recordOp(ctx, tx, "ban", &id, nil, res.Rewrote); err != nil {
					return err
				}
			}
			m, err := accountFields(ctx, tx, id, ev)
			if err != nil {
				return err
			}
			var rep any
			switch {
			case result == "already_banned":
				// This attempt attached no report, and the standing ban's
				// decision does not keep one: null, never the one sent.
			case report != "":
				rep = map[string]any{"id": reportID.ID, "kind": "message"}
			case commentReport != "":
				rep = map[string]any{"id": reportID.ID, "kind": "comment"}
			}
			m["result"], m["rule"], m["report"] = result, res.Rule, rep
			e.set(m)
			return nil
		}
	}
	res, err := e.Auth.Ban(ctx, id, rule, reportID, rev, gen, basis, e.operator(), e.claimHold, e.fence, audit, after)
	if err != nil {
		if e.op != nil {
			e.op.bucket = res.BucketChanged
		}
		return err
	}
	line := fmt.Sprintf("%s: %s (rule %d)  %s", id, res.Result, res.Rule, e.handleOf(ctx, id))
	if res.Event != nil {
		line += fmt.Sprintf("  decision %s rev %d  at %s", res.Event.ID, res.Event.Rev, res.Event.At.UTC().Format(time.RFC3339))
	}
	e.printf("%s\n", line)
	return nil
}

// unban is moderation 7.6, with the ban's decision (design §5): --rev
// when the account has one, --mistake to retract it while nobody was told.
func (e *Env) unban(ctx context.Context, who string, flags map[string]string) error {
	// Whatever the flag order (main checks too): a ban or an unban changes
	// the bucket, and there is none.
	if e.NoBucket {
		return errors.New("ban and unban need the bucket (PLAIN_BUCKET_*). Nothing changed")
	}
	// Before anything is read or changed (review 70): unban --mistake
	// retracts a ban nobody was told of; there is no silent unban.
	if flags["silent"] == "1" {
		return errors.New("--silent is only for comments remove (unban --mistake retracts a ban nobody was told of)")
	}
	id, err := e.account(ctx, who)
	if err != nil {
		return err
	}
	if err := e.bindAccount(ctx, id, who); err != nil {
		return err
	}
	rev, err := optRev(flags)
	if err != nil {
		return err
	}
	gen, err := e.optGeneration(flags)
	if err != nil {
		return err
	}
	audit := func(ctx context.Context, tx pgx.Tx, note string) error {
		return e.logRowIn(ctx, tx, "unban", &id, nil, nil, note)
	}
	u := auth.Unbanning{Rev: rev, Generation: gen, Mistake: flags["mistake"] == "1", By: e.operator(), Claim: e.claimHold, Fence: e.fence, Log: audit}
	if e.op != nil {
		// Last in the unban's transaction, on every path: the op's row when
		// the unban wrote none, and the object's members as the transaction
		// left them.
		u.After = func(ctx context.Context, tx pgx.Tx, res auth.UnbanResult) error {
			result := unbanResult(res.Result)
			if result != "unbanned" {
				// Changed when a leftover banned/ object was removed.
				if err := e.recordOp(ctx, tx, "unban", &id, nil, result == "not_banned_leftover_removed"); err != nil {
					return err
				}
			}
			m, err := accountFields(ctx, tx, id, res.Event)
			if err != nil {
				return err
			}
			var note any
			if res.Note != "" {
				note = res.Note
			}
			m["result"], m["note"] = result, note
			e.set(m)
			return nil
		}
	}
	res, err := e.Auth.Unban(ctx, id, u)
	if err != nil {
		if e.op != nil {
			e.op.bucket = res.BucketChanged
		}
		return err
	}
	line := fmt.Sprintf("%s: %s  %s", id, res.Result, e.handleOf(ctx, id))
	if res.Event != nil {
		line += fmt.Sprintf("  decision %s", res.Event.ID)
	}
	if res.Note != "" {
		line += "  (" + res.Note + ")"
	}
	if res.Result == "unbanned" {
		line += ". Its inviter's hold is not cleared (invite release)."
	}
	e.printf("%s\n", line)
	return nil
}

// unbanResult is an unban's result as the --json contract names it.
func unbanResult(r string) string {
	switch {
	case r == "unbanned":
		return "unbanned"
	case strings.Contains(r, "leftover"):
		return "not_banned_leftover_removed"
	}
	return "not_banned"
}

// inviteMint mints codes with no inviter, for the first account and for
// seeding. The codes are printed once; only their hashes are stored.
func (e *Env) inviteMint(ctx context.Context, count string) error {
	n := 1
	if count != "" {
		var err error
		if n, err = strconv.Atoi(count); err != nil || n < 1 || n > 100 {
			return errors.New("--count is 1 to 100")
		}
	}
	for i := 0; i < n; i++ {
		_, code, err := auth.MintInvite(ctx, e.Pool, nil, e.Clock.Now())
		if err != nil {
			return err
		}
		e.printf("%s-%s-%s\n", code[0:4], code[4:8], code[8:12])
	}
	return e.logRow(ctx, "invite mint", nil, nil, nil, strconv.Itoa(n))
}

// inviteHold is invite hold|release: the flag set and its log row, in one
// transaction. An operator set-up verb with no person's content at stake:
// it takes no --generation (the lead, 2026-12-11; docs/decisions.md).
func (e *Env) inviteHold(ctx context.Context, who string, hold bool, flags map[string]string) error {
	if err := noGeneration(flags); err != nil {
		return err
	}
	if !strings.HasPrefix(who, "@") {
		return errors.New("an @handle is needed")
	}
	id, err := e.account(ctx, who)
	if err != nil {
		return err
	}
	name := "invite release"
	if hold {
		name = "invite hold"
	}
	if err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE accounts SET invite_hold = $2 WHERE id = $1`, id, hold); err != nil {
			return err
		}
		return e.logRowIn(ctx, tx, name, &id, nil, nil, "")
	}); err != nil {
		return err
	}
	e.printf("%s: invite_hold = %v\n", who, hold)
	return nil
}

// noGeneration refuses --generation on a verb that does not take it.
func noGeneration(flags map[string]string) error {
	if _, ok := flags["generation"]; ok {
		return errors.New("--generation is only for ban and unban")
	}
	return nil
}

// optGeneration reads --generation: the account as the operator read it
// (account history's generation, an opaque token, review 88-2). ban and
// unban take it; without it they act and warn on stderr (it becomes
// required once the moderation tool passes it).
func (e *Env) optGeneration(flags map[string]string) (*string, error) {
	v, ok := flags["generation"]
	if !ok {
		e.warnf("warning: no --generation: the account is not checked to be as you read it (account history prints it)\n")
		return nil, nil
	}
	if v == "" {
		return nil, errors.New("--generation <token> (account history) is needed with the flag")
	}
	return &v, nil
}

// away sets or clears settings.away_until (moderation 7.4): while it is in
// the future, invite redemption answers invite_required.
func (e *Env) away(ctx context.Context, when string) error {
	var until *time.Time
	if when != "off" {
		t, err := time.Parse(time.RFC3339, when)
		if err != nil {
			return errors.New("away <RFC 3339 time>|off")
		}
		until = &t
	}
	// The settings row is auth's lock 2: the UPDATE takes it.
	if _, err := e.Pool.Exec(ctx, `UPDATE settings SET away_until = $1`, until); err != nil {
		return err
	}
	e.printf("away: %s\n", when)
	return e.logRow(ctx, "away", nil, nil, nil, when)
}

// accountsCap shows settings.max_accounts and the active accounts, or sets
// the cap. A cap below the active count is refused: it would close sign-up
// at once without the owner meaning to.
func (e *Env) accountsCap(ctx context.Context, value string) error {
	if value == "" {
		var limit, active int
		if err := e.Pool.QueryRow(ctx, `SELECT (SELECT max_accounts FROM settings), (SELECT count(*) FROM accounts WHERE state = 'active')`).Scan(&limit, &active); err != nil {
			return err
		}
		e.printf("max_accounts: %d\nactive accounts: %d\n", limit, active)
		return nil
	}
	n, err := strconv.Atoi(value)
	if err != nil || n < 1 || n > 1_000_000 {
		return errors.New("accounts cap <n>: n is a whole number from 1 to 1,000,000")
	}
	tx, err := e.Pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	// The settings row is auth's lock 2: lock it so no creation passes the
	// old cap while the count is read.
	var old, active int
	if err := tx.QueryRow(ctx, `SELECT max_accounts FROM settings FOR UPDATE`).Scan(&old); err != nil {
		return err
	}
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM accounts WHERE state = 'active'`).Scan(&active); err != nil {
		return err
	}
	if n < active {
		return fmt.Errorf("accounts cap %d is below the %d active accounts", n, active)
	}
	if _, err := tx.Exec(ctx, `UPDATE settings SET max_accounts = $1`, n); err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	e.printf("max_accounts: %d -> %d\n", old, n)
	return e.logRow(ctx, "accounts cap", nil, nil, nil, fmt.Sprintf("%d -> %d", old, n))
}

// gateOff lifts the invite gate. The server never lifts it by itself.
func (e *Env) gateOff(ctx context.Context) error {
	if _, err := e.Pool.Exec(ctx, `UPDATE settings SET invite_gate = false`); err != nil {
		return err
	}
	e.printf("invite gate: off\n")
	return e.logRow(ctx, "gate off", nil, nil, nil, "")
}

// moderators is moderators add|remove: the change and its log row in one
// transaction. An operator set-up verb with no person's content at stake:
// it takes no --generation (the lead, 2026-12-11; docs/decisions.md).
func (e *Env) moderators(ctx context.Context, who string, add bool, flags map[string]string) error {
	if err := noGeneration(flags); err != nil {
		return err
	}
	if !strings.HasPrefix(who, "@") {
		return errors.New("an @handle is needed")
	}
	id, err := e.account(ctx, who)
	if err != nil {
		return err
	}
	name := "moderators remove"
	if add {
		name = "moderators add"
	}
	if err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		var err error
		if add {
			_, err = tx.Exec(ctx, `INSERT INTO moderators (account_id, since) VALUES ($1, $2) ON CONFLICT DO NOTHING`, id, e.Clock.Now())
		} else {
			_, err = tx.Exec(ctx, `DELETE FROM moderators WHERE account_id = $1`, id)
		}
		if err != nil {
			return err
		}
		return e.logRowIn(ctx, tx, name, &id, nil, nil, "")
	}); err != nil {
		return err
	}
	e.printf("%s %s\n", name, who)
	return nil
}

// status is operations 9.5's status.
func (e *Env) status(ctx context.Context) error {
	if e.Ready != nil {
		if codes, err := e.Ready(ctx); err != nil {
			e.printf("readyz: not reachable from here\n")
		} else if len(codes) == 0 {
			e.printf("readyz: ok\n")
		} else {
			e.printf("readyz: fail %s\n", strings.Join(codes, " "))
		}
	}
	rows, err := e.Pool.Query(ctx, `SELECT name, last_ok_at, coalesce(last_error, '') FROM job_runs ORDER BY name`)
	if err != nil {
		return err
	}
	var name, lastErr string
	var ok *time.Time
	e.printf("\njobs:\n")
	if _, err := pgx.ForEachRow(rows, []any{&name, &ok, &lastErr}, func() error {
		at := "never"
		if ok != nil {
			at = ok.UTC().Format(time.RFC3339)
		}
		e.printf("  %-22s last ok %s  %s\n", name, at, lastErr)
		return nil
	}); err != nil {
		return err
	}
	var host string
	var restoreID *ids.ID
	var tick time.Time
	var floor int64
	err = e.Pool.QueryRow(ctx, `SELECT db_host, restore_id, tick, seq_floor FROM server_state`).Scan(&host, &restoreID, &tick, &floor)
	if err == nil {
		rid := "none"
		if restoreID != nil {
			rid = restoreID.String()
		}
		e.printf("\nserver_state: db_host %s  restore_id %s  tick %s  seq_floor %d\n", host, rid, tick.UTC().Format(time.RFC3339), floor)
	} else if !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	rows, err = e.Pool.Query(ctx, `SELECT restore_id, at, tick_before, k FROM restores ORDER BY at`)
	if err != nil {
		return err
	}
	var rid ids.ID
	var at, before time.Time
	var k int
	if _, err := pgx.ForEachRow(rows, []any{&rid, &at, &before, &k}, func() error {
		e.printf("  restore %s at %s (database's last minute %s, k %d)\n", rid, at.UTC().Format(time.RFC3339), before.UTC().Format(time.RFC3339), k)
		return nil
	}); err != nil {
		return err
	}
	var accounts, open, held, failed int
	if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM accounts), (SELECT count(*) FROM reports WHERE state = 'open'),
		(SELECT count(*) FROM reports WHERE hold), (SELECT count(*) FROM attachments WHERE state = 'failed')`).Scan(&accounts, &open, &held, &failed); err != nil {
		return err
	}
	e.printf("\naccounts %d  open reports %d  held reports %d  failed attachment rows %d\n", accounts, open, held, failed)

	// Countdowns tier B, the cost guard (docs/research/chat-timer-plan.md §5.5): what is live
	// now, and the APNs requests of today and the last 7 days. Counts only, never a key.
	var running, live, channels, pending int
	if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM countdowns WHERE state = 'running'), (SELECT count(*) FROM countdowns),
		(SELECT count(*) FROM countdown_channels), (SELECT count(*) FROM countdown_jobs WHERE done_at IS NULL)`).
		Scan(&running, &live, &channels, &pending); err != nil {
		return err
	}
	var starts, startPushes, channelPushes, calls, skipped, weekPushes int
	if err := e.Pool.QueryRow(ctx, `SELECT coalesce(sum(starts) FILTER (WHERE day = $1::date), 0), coalesce(sum(start_pushes) FILTER (WHERE day = $1::date), 0),
		coalesce(sum(channel_pushes) FILTER (WHERE day = $1::date), 0), coalesce(sum(channel_calls) FILTER (WHERE day = $1::date), 0),
		coalesce(sum(skipped) FILTER (WHERE day = $1::date), 0), coalesce(sum(start_pushes + channel_pushes + channel_calls), 0)
		FROM countdown_usage WHERE day > $1::date - 7`, e.Clock.Now().UTC().Format("2006-01-02")).
		Scan(&starts, &startPushes, &channelPushes, &calls, &skipped, &weekPushes); err != nil {
		return err
	}
	e.printf("countdowns: %d running, %d rows, %d channels (breaker 8000), %d jobs pending\n", running, live, channels, pending)
	e.printf("  today: %d started, %d skipped, %d start pushes, %d channel pushes, %d channel calls; 7 days: %d APNs requests\n",
		starts, skipped, startPushes, channelPushes, calls, weekPushes)

	// Site claims (site-claim-design §5.4): counts only, never a host or an account. A host is
	// overdue when its look is over a day late: the job is behind and leases are running out.
	var holders, unfinished, overdue int
	if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM site_claims WHERE state IN ('active', 'paused')),
		(SELECT count(*) FROM site_claims WHERE state IN ('pending', 'waiting')),
		(SELECT count(*) FROM site_claim_hosts WHERE next_check < $1)`, e.Clock.Now().Add(-24*time.Hour)).Scan(&holders, &unfinished, &overdue); err != nil {
		return err
	}
	e.printf("site claims: %d held, %d unfinished, %d hosts over a day late\n", holders, unfinished, overdue)

	// The ban list against the database.
	objects, err := e.Bucket.List(ctx, "banned/")
	if err != nil {
		e.printf("\nbans: the bucket did not answer\n")
		return nil
	}
	hasObject := map[ids.ID]bool{}
	problems := 0
	for _, o := range objects {
		id, err := ids.Parse(strings.TrimSuffix(strings.TrimPrefix(o.Key, "banned/"), ".json"))
		if err != nil {
			continue
		}
		hasObject[id] = true
		var banned, exists bool
		if err := e.Pool.QueryRow(ctx, `SELECT banned_at IS NOT NULL FROM accounts WHERE id = $1`, id).Scan(&banned); err == nil {
			exists = true
		} else if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		var stones int
		if err := e.Pool.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE account_id = $1`, id).Scan(&stones); err != nil {
			return err
		}
		if (exists && !banned) || (!exists && stones == 0) {
			problems++
			e.printf("  banned/ object without a ban: %s (run ban again)\n", id)
		}
		if !exists && stones > 0 {
			// A deleted ban's object holding a tag its tombstones lack: rows
			// the tag-only key lost before migration 0044, or a stale object
			// of an earlier ban. Shown only; the owner settles it.
			if missing, err := e.objectTagsMissing(ctx, o.Key, id); err != nil {
				return err
			} else if missing > 0 {
				problems++
				e.printf("  deleted ban's object holds %d tags its tombstones lack: %s (the owner decides)\n", missing, id)
			}
		}
	}
	rows, err = e.Pool.Query(ctx, `SELECT id FROM accounts WHERE banned_at IS NOT NULL UNION SELECT account_id FROM tombstones`)
	if err != nil {
		return err
	}
	bannedIDs, err := pgx.CollectRows(rows, pgx.RowTo[ids.ID])
	if err != nil {
		return err
	}
	for _, id := range bannedIDs {
		if !hasObject[id] {
			problems++
			e.printf("  ban or tombstone without a banned/ object: %s (run unban again)\n", id)
		}
	}
	e.printf("\nbans: %d objects, %d problems\n", len(objects), problems)
	// The decisions against the bans (design §6): a previous build or a
	// crash can leave one without the other; notices backfill repairs both.
	// A decision of an earlier ban (the previous build unbanned and banned
	// again) counts as stale too (review 74), by the backfill's own rule.
	noEvent, stale, err := modevents.BanDecisionGaps(ctx, e.Pool)
	if err != nil {
		return err
	}
	if noEvent+stale > 0 {
		e.printf("decisions: %d banned accounts without a ban decision, %d ban decisions not the account's ban as it stands (run notices backfill)\n", noEvent, stale)
	} else {
		e.printf("decisions: every ban has its decision\n")
	}
	return nil
}

// objectTagsMissing counts the tags of a banned/ object that the account's
// tombstones lack; an object that does not answer or parse counts none.
func (e *Env) objectTagsMissing(ctx context.Context, key string, id ids.ID) (int, error) {
	body, err := e.Bucket.Get(ctx, key)
	var obj auth.BannedObject
	if err != nil || json.Unmarshal(body, &obj) != nil {
		return 0, nil
	}
	missing := 0
	for _, t := range obj.Tags {
		var has bool
		if err := e.Pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM tombstones WHERE tag = $1 AND account_id = $2)`, []byte(t), id).Scan(&has); err != nil {
			return 0, err
		}
		if !has {
			missing++
		}
	}
	return missing, nil
}

// banNotes is `ban-notes`: counts and lists the free-text notes older builds
// logged with bans in ops_log. Read only: one read-only transaction,
// rolled back, no log row, no bucket.
func (e *Env) banNotes(ctx context.Context) error {
	tx, err := e.Pool.BeginTx(ctx, pgx.TxOptions{AccessMode: pgx.ReadOnly})
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	// The read-only promise is checked, not assumed.
	var readOnly string
	if err := tx.QueryRow(ctx, `SHOW transaction_read_only`).Scan(&readOnly); err != nil {
		return err
	}
	if readOnly != "on" {
		return errors.New("ban-notes: the transaction is not read only; nothing was read")
	}
	rows, err := tx.Query(ctx, `SELECT id, at, account_id, rule, note FROM ops_log WHERE command = 'ban' AND note IS NOT NULL ORDER BY id`)
	if err != nil {
		return err
	}
	type banNote struct {
		id      int64
		at      time.Time
		account *ids.ID
		rule    *int
		note    string
	}
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (banNote, error) {
		var r banNote
		err := row.Scan(&r.id, &r.at, &r.account, &r.rule, &r.note)
		return r, err
	})
	if err != nil {
		return err
	}
	var free []banNote
	for _, r := range list {
		if r.note != "account" && r.note != "comments" {
			free = append(free, r)
		}
	}
	e.printf("ban notes: %d ban rows with a note, %d of them free text (not account or comments)\n", len(list), len(free))
	for _, r := range free {
		acct := "-"
		if r.account != nil {
			acct = r.account.String()
		}
		rule := "-"
		if r.rule != nil {
			rule = strconv.Itoa(*r.rule)
		}
		e.printf("  %d  %s  %s  rule %s  %q\n", r.id, r.at.UTC().Format(time.RFC3339), acct, rule, r.note)
	}
	return nil
}

// ReadyFrom reads /readyz's codes from a body.
func ReadyFrom(body []byte) []string {
	var v struct {
		Codes []string `json:"codes"`
	}
	_ = json.Unmarshal(body, &v)
	return v.Codes
}
