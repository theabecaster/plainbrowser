package ops

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The moderation writes' machine-readable mode (docs/moderation-cli.md,
// "Writes with --json"). A caller names each write with an op token
// (--op): the write records it on its own log row (the primary row: the
// one whose command is the command run) in its own transaction, or, when
// it changes nothing, on a row of its own with changed = false. The unique
// index on ops_log.op_id alone decides whether a token was used (0033):
// a second write with it rolls back whole. `log --op` says later whether
// an op happened; `ops cancel` takes a token so that a write lost on its
// way can never run after the caller gave up on it.

// ErrReported is Run's error once it printed the command's error as a
// JSON object (--json): the caller exits non-zero and prints nothing more.
var ErrReported = errors.New("the error was printed as JSON on stdout")

// codedError is an error with its contract code.
type codedError struct{ code, msg string }

func (e *codedError) Error() string { return e.msg }

func coded(code, msg string) error { return &codedError{code: code, msg: msg} }

// errOpUsed: the token is on a log row already (an earlier run of the op,
// or an ops cancel).
var errOpUsed = coded("op_used", "refused: that op was used already (log --op says how). Nothing changed")

// opIndex is 0033's unique index on ops_log.op_id.
const opIndex = "ops_log_op_id"

// opLock is the advisory lock class of an op's token: a write that touches
// the bucket before its log row (ban, unban, appeals reverse of a ban)
// claims the token under it before any change, and ops cancel takes it
// too, so a cancel never lands between that claim and the write's commit.
const opLock = 31034

var opTokenRE = regexp.MustCompile(`^[a-z0-9-]{16,64}$`)

func validToken(s string) bool { return opTokenRE.MatchString(s) }

// writeCommand names the write that pos (the command's words) runs, when it
// is one that takes --json --op, or "".
func writeCommand(pos []string) string {
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	switch arg(0) {
	case "ban", "unban":
		return arg(0)
	case "reports":
		if arg(1) == "close" {
			return "reports close"
		}
	case "comments":
		if arg(1) == "hold" || arg(1) == "remove" || arg(1) == "restore" {
			return "comments " + arg(1)
		}
	case "appeals":
		if arg(1) == "uphold" || arg(1) == "reverse" {
			return "appeals " + arg(1)
		}
	case "ops":
		if arg(1) == "cancel" {
			return "ops cancel"
		}
	}
	return ""
}

// JSONWrite reports whether args run a write with --json: every outcome,
// an error included, is then one JSON object on stdout.
func JSONWrite(args []string) bool {
	pos, flags, err := parse(args)
	if err != nil {
		// The words come first; an args list that does not parse still
		// asked for JSON when it says so.
		return writeCommand(args) != "" && slices.Contains(args, "--json")
	}
	return writeCommand(pos) != "" && flags["json"] == "1"
}

// PrintJSONError writes err as the contract's error object, for a failure
// before Run (configuration, database, bucket).
func PrintJSONError(w io.Writer, args []string, err error) {
	token := ""
	for i := 0; i+1 < len(args); i++ {
		if args[i] == "--op" && validToken(args[i+1]) {
			token = args[i+1]
		}
	}
	b, _ := json.Marshal(errorObject(token, err))
	fmt.Fprintf(w, "%s\n", b)
}

// tellsOf is the notice channels in use where the command runs
// (PLAIN_MOD_NOTICES): capabilities' "tells", and every write's.
func tellsOf(notices string) []string {
	switch notices {
	case "routes":
		return []string{"app"}
	case "all":
		return []string{"app", "push", "email"}
	}
	return []string{}
}

// opRun is one write run with --json: its token, the command, and what the
// command says it did.
type opRun struct {
	token   string
	command string
	// noop, set by a command that changed nothing: the row that records the op.
	noop *noopRow
	// fields are the command's own members of the success object.
	fields map[string]any
}

type noopRow struct {
	command         string
	account, report *ids.ID
}

// primary reports whether a log row of command is the op's own row: the
// command run, with its words after (reports close's outcome and --kind).
func (r *opRun) primary(command string) bool {
	return command == r.command || strings.HasPrefix(command, r.command+" ")
}

// opOf is the token a log row of command carries, or nil.
func (e *Env) opOf(command string) *string {
	if e.op == nil || !e.op.primary(command) {
		return nil
	}
	return &e.op.token
}

// claimOp takes the token's lock in tx and refuses a token used already:
// called by a write before it changes the bucket, so a refused op leaves
// no object behind. The unique index still decides at the log row.
func (e *Env) claimOp(ctx context.Context, tx pgx.Tx) error {
	if e.op == nil {
		return nil
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1, hashtext($2::text))`, opLock, e.op.token); err != nil {
		return err
	}
	var used bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM ops_log WHERE op_id = $1)`, e.op.token).Scan(&used); err != nil {
		return err
	}
	if used {
		return errOpUsed
	}
	return nil
}

// noop records that the op ran and changed nothing.
func (e *Env) noop(command string, account, report *ids.ID) {
	if e.op != nil {
		e.op.noop = &noopRow{command: command, account: account, report: report}
	}
}

// set adds members to the success object.
func (e *Env) set(fields map[string]any) {
	if e.op != nil {
		e.op.fields = fields
	}
}

// recordNoop writes the op's row for a write that changed nothing. It
// names no comment and no note: the readers of comment rows (the repeat
// counts, the backfill, the last hold) never take it for a change.
func (e *Env) recordNoop(ctx context.Context) error {
	n := e.op.noop
	command := n.command
	if e.kindTag != "" && strings.HasPrefix(command, "reports ") {
		command += e.kindTag
	}
	_, err := e.Pool.Exec(ctx, ownLog+`INSERT INTO ops_log (at, command, account_id, report_id, op_id, changed)
		SELECT $1::timestamptz, $2::text, $3::uuid, $4::uuid, $5::text, false FROM own`, e.Clock.Now(), command, n.account, n.report, e.op.token)
	return err
}

// logEntry is one row of `log`.
type logEntry struct {
	ID       int64   `json:"id"`
	At       jtime   `json:"at"`
	Command  string  `json:"command"`
	Account  *acct   `json:"account"`
	ReportID *ids.ID `json:"report_id"`
	Rule     *int    `json:"rule"`
	Note     *string `json:"note"`
	account  *ids.ID
	at       time.Time
	changed  bool
}

// opEntry is an op's log row: log's shape, its token and whether it changed
// anything.
type opEntry struct {
	logEntry
	OpID    string `json:"op_id"`
	Changed bool   `json:"changed"`
}

const logColumns = `id, at, command, account_id, report_id, rule, note, changed`

func scanLogEntry(row pgx.Row) (*logEntry, error) {
	var x logEntry
	var note *string
	err := row.Scan(&x.ID, &x.at, &x.Command, &x.account, &x.ReportID, &x.Rule, &note, &x.changed)
	x.At, x.Note = jt(x.at), safep(note)
	return &x, err
}

// line is the entry as `log` prints it.
func (x *logEntry) line() string {
	line := fmt.Sprintf("%6d  %s  %s", x.ID, x.at.UTC().Format(time.RFC3339), x.Command)
	if x.Account != nil {
		h := "deleted account"
		if x.Account.Handle != nil {
			h = "@" + *x.Account.Handle
		}
		line += "  " + h
	}
	if x.ReportID != nil {
		line += "  report " + x.ReportID.String()
	}
	if x.Rule != nil {
		line += fmt.Sprintf("  rule %d", *x.Rule)
	}
	if x.Note != nil {
		line += "  " + *x.Note
	}
	if !x.changed {
		line += "  (no change)"
	}
	return line
}

// opRow reads the op's log row, or nil.
func (e *Env) opRow(ctx context.Context, token string) (*opEntry, error) {
	x, err := scanLogEntry(e.Pool.QueryRow(ctx, `SELECT `+logColumns+` FROM ops_log WHERE op_id = $1`, token))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	x.Account = e.acctp(ctx, x.account)
	return &opEntry{logEntry: *x, OpID: token, Changed: x.changed}, nil
}

// opStatus is an op's state from its row: "done", "cancelled" or "unknown".
func opStatus(row *opEntry) string {
	switch {
	case row == nil:
		return "unknown"
	case row.Command == "ops cancel":
		return "cancelled"
	}
	return "done"
}

// logOp is `log --op <token> [--json]`.
func (e *Env) logOp(ctx context.Context, flags map[string]string) error {
	token := flags["op"]
	if flags["limit"] != "" || flags["before"] != "" {
		return errors.New("--op is not combinable with --limit or --before")
	}
	if !validToken(token) {
		return errors.New("--op is 16 to 64 characters of a-z, 0-9 and -")
	}
	row, err := e.opRow(ctx, token)
	if err != nil {
		return err
	}
	status := opStatus(row)
	if e.JSON {
		var r any
		if row != nil {
			r = row
		}
		return e.printJSON(map[string]any{"op": token, "status": status, "row": r})
	}
	if row == nil {
		e.printf("op %s: unknown\n", token)
		return nil
	}
	e.printf("op %s: %s  %s\n", token, status, strings.TrimLeft(row.line(), " "))
	return nil
}

// opsCancel is `ops cancel --op <token> [--json]`: a row that takes the
// token, unless an op has it already; then nothing is written and the op's
// state is said.
func (e *Env) opsCancel(ctx context.Context, flags map[string]string) (map[string]any, error) {
	token := flags["op"]
	if !validToken(token) {
		return nil, errors.New("ops cancel --op <token>: 16 to 64 characters of a-z, 0-9 and -")
	}
	if e.ReadOnly {
		return nil, errors.New("--database is for the commands that only read")
	}
	err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1, hashtext($2::text))`, opLock, token); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO ops_log (at, command, op_id, changed) VALUES ($1, 'ops cancel', $2, false)`, e.Clock.Now(), token)
		return err
	})
	if err != nil && !db.IsUnique(err, opIndex) {
		return nil, err
	}
	row, err := e.opRow(ctx, token)
	if err != nil {
		return nil, err
	}
	if row == nil {
		return nil, errors.New("the op's log row is missing")
	}
	return map[string]any{"ok": true, "op": token, "status": opStatus(row), "row": row}, nil
}

// runJSON runs a write with --json: its human output is dropped, and one
// JSON object goes to stdout, the success or the error.
func (e *Env) runJSON(ctx context.Context, args []string) error {
	out := e.Out
	e.Out = io.Discard
	r := &opRun{}
	e.op = r
	res, err := e.jsonWrite(ctx, args, r)
	e.Out = out
	if err == nil {
		return e.printJSON(res)
	}
	m := errorObject(r.token, err)
	if r.token != "" {
		// An error after the commit (or a repeat of an op that ran): the
		// caller must never conclude that nothing happened.
		lctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		if row, lerr := e.opRow(lctx, r.token); lerr == nil && row != nil {
			m["log_id"] = row.ID
			m["changed"] = row.Changed
		}
	}
	if perr := e.printJSON(m); perr != nil {
		return perr
	}
	return ErrReported
}

func errorObject(token string, err error) map[string]any {
	var op any
	if token != "" {
		op = token
	}
	return map[string]any{"v": jsonVersion, "ok": false, "op": op, "code": errorCode(err), "message": err.Error(), "changed": false}
}

// jsonWrite checks the --json flags, runs the write and builds its success
// object.
func (e *Env) jsonWrite(ctx context.Context, args []string, r *opRun) (map[string]any, error) {
	pos, flags, err := parse(args)
	if err != nil {
		return nil, coded("invalid", err.Error())
	}
	r.command = writeCommand(pos)
	token, given := flags["op"]
	if !given {
		return nil, coded("invalid", "--op <token> is needed with --json")
	}
	if !validToken(token) {
		return nil, coded("invalid", "--op is 16 to 64 characters of a-z, 0-9 and -")
	}
	r.token = token
	if r.command == "ops cancel" {
		if _, ok := flags["expect-env"]; ok {
			return nil, coded("invalid", "--expect-env is for the writes, not ops cancel")
		}
		if _, ok := flags["expect-tells"]; ok {
			return nil, coded("invalid", "--expect-tells is for the writes, not ops cancel")
		}
		if len(pos) != 2 {
			return nil, coded("invalid", "ops cancel --op <token> [--json]")
		}
		return e.opsCancel(ctx, flags)
	}
	// Before anything is read or changed.
	if want, ok := flags["expect-env"]; ok && want != e.ServerEnv {
		return nil, coded("wrong_env", fmt.Sprintf("refused: this server's env is %q, not %q. Nothing changed", e.ServerEnv, want))
	}
	tells := tellsOf(e.Notices)
	if want, ok := flags["expect-tells"]; ok {
		list, err := parseTells(want)
		if err != nil {
			return nil, err
		}
		if !sameSet(list, tells) {
			now := "none"
			if len(tells) > 0 {
				now = strings.Join(tells, ",")
			}
			return nil, coded("wrong_tells", fmt.Sprintf("refused: this change would tell by %s, not %s. Nothing changed", now, want))
		}
	}
	if e.ReadOnly {
		return nil, coded("invalid", "--database is for the commands that only read")
	}
	if err := e.dispatch(ctx, pos, flags); err != nil {
		return nil, err
	}
	if r.noop != nil {
		if err := e.recordNoop(ctx); err != nil {
			return nil, err
		}
	}
	row, err := e.opRow(ctx, token)
	if err != nil {
		return nil, err
	}
	if row == nil || row.Command == "ops cancel" {
		return nil, coded("internal", "the change went through but its op was not recorded")
	}
	m := map[string]any{"ok": true, "op": token, "command": r.command, "env": e.ServerEnv, "changed": row.Changed, "log_id": row.ID, "tells": tells}
	for k, v := range r.fields {
		m[k] = v
	}
	return m, nil
}

// parseTells reads --expect-tells: a comma list of channels, or "none".
func parseTells(s string) ([]string, error) {
	if s == "none" {
		return []string{}, nil
	}
	var out []string
	for _, p := range strings.Split(s, ",") {
		p = strings.TrimSpace(p)
		if p != "app" && p != "push" && p != "email" {
			return nil, coded("invalid", "--expect-tells is a comma list of app, push and email, or none")
		}
		out = append(out, p)
	}
	return out, nil
}

func sameSet(a, b []string) bool {
	x, y := slices.Clone(a), slices.Clone(b)
	slices.Sort(x)
	slices.Sort(y)
	return slices.Equal(slices.Compact(x), slices.Compact(y))
}

// errorCode classifies an error for the contract: the typed ones by type,
// the others by the forms their texts take.
func errorCode(err error) string {
	var c *codedError
	if errors.As(err, &c) {
		return c.code
	}
	if db.IsUnique(err, opIndex) {
		return "op_used"
	}
	if errors.Is(err, comments.ErrNoComment) {
		return "not_found"
	}
	if errors.Is(err, modevents.ErrMoved) {
		return "refused"
	}
	msg := err.Error()
	has := func(parts ...string) bool {
		for _, p := range parts {
			if strings.Contains(msg, p) {
				return true
			}
		}
		return false
	}
	switch {
	case has("at revision", "pass --rev", "(read it again)", "not as you read it", "not the one you read", "changed since you read it"):
		return "stale_rev"
	case strings.HasPrefix(msg, "no such "), strings.HasPrefix(msg, "no account has the handle"), has("is gone (purged"):
		return "not_found"
	case strings.HasPrefix(msg, "refused:"), has("the bucket (PLAIN_BUCKET_*)"):
		return "refused"
	case strings.HasPrefix(msg, "--"), strings.HasPrefix(msg, "unknown command"), msg == "no command",
		has(" is needed", " is only for ", " are not for ", "is not a flag", "were both given", "was given twice", "needs a value", "is not base64url"):
		return "invalid"
	}
	return "internal"
}

// decisionOf is a decision as a write's object shows it, read again after
// the write (its revision and state as they stand); ev when it is gone.
func (e *Env) decisionOf(ctx context.Context, ev *modevents.Event, phase bool) map[string]any {
	if ev == nil {
		return nil
	}
	if now, err := modevents.Get(ctx, e.Pool, ev.ID); err == nil && now != nil {
		ev = now
	}
	m := map[string]any{"id": ev.ID, "rev": ev.Rev, "state": ev.State}
	if phase {
		m["phase"] = ev.Phase
	}
	return m
}

// standingBan is the account's active ban decision, or nil.
func (e *Env) standingBan(ctx context.Context, account ids.ID) *modevents.Event {
	ev, err := modevents.Scan(e.Pool.QueryRow(ctx, `SELECT `+modevents.Columns+` FROM mod_events
		WHERE account_id = $1 AND kind = 'ban' AND state = 'active' ORDER BY at DESC LIMIT 1`, account))
	if err != nil {
		return nil
	}
	return ev
}

// generationOf is the account's generation now (account history's), or nil
// when it cannot be read.
func (e *Env) generationOf(ctx context.Context, account ids.ID) *string {
	var deleted bool
	var stamp string
	if err := e.Pool.QueryRow(ctx, `SELECT NOT EXISTS (SELECT 1 FROM accounts WHERE id = $1), `+modevents.GenerationSQL, account).Scan(&deleted, &stamp); err != nil {
		return nil
	}
	g := modevents.FormatGeneration(account, !deleted, stamp)
	return &g
}
