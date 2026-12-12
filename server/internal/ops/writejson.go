package ops

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/comments"
	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/effects"
	"plainbrowser.com/server/internal/ids"
	"plainbrowser.com/server/internal/modevents"
)

// The moderation writes' machine-readable mode (docs/moderation-cli.md,
// "Writes with --json"). A caller names each write with an op token
// (--op). One owner, withOp, handles every path that uses a token: the
// eight writes and ops cancel. Before anything is read or changed it takes
// the token's advisory lock (session-level, on a connection of its own,
// held until the command ends), then refuses a token used already. Under
// the lock the write records the token on a log row in its own transaction:
// on the command's own row (the primary row: the one whose command is the
// command run), or, when the command wrote no row of its own, on a row of
// its own with changed true or false. The unique index on ops_log.op_id
// (0034) stays the backstop that decides.
//
// A write that changes the bucket (ban, unban, appeals reverse) first
// commits a claim: the token's row, pending (changed NULL), with a digest
// of its arguments. Its transaction then makes that row final, under FOR
// UPDATE, and only while it is still pending. A failure after the bucket
// changed leaves the row pending: what stands is not known, and the row
// says so for good, whatever becomes of the process or its lock. The same
// command with the same token and arguments resumes it: the bucket effect
// is repeated (it is idempotent) and the row made final. A claim row is
// never deleted: a refused write marks its claim abandoned (an ops cancel
// row), so its token is used up for good. Every statement on a claim names
// it whole (claimIs): its row, token, command, arguments and the account
// it resolved to.

// ErrReported is Run's error once it printed the command's error as a
// JSON object (--json): the caller exits non-zero and prints nothing more.
var ErrReported = errors.New("the error was printed as JSON on stdout")

// codedError is an error with its contract code.
type codedError struct{ code, msg string }

func (e *codedError) Error() string { return e.msg }

func coded(code, msg string) error { return &codedError{code: code, msg: msg} }

const (
	opUsedMsg   = "refused: that op was used already (log --op says how). Nothing changed"
	internalMsg = "internal error; nothing more is known"
)

// errOpUsed: the token is on a log row already (an earlier run of the op,
// or an ops cancel).
var errOpUsed = coded("op_used", opUsedMsg)

// opIndex is 0034's unique index on ops_log.op_id.
const opIndex = "ops_log_op_id"

// opLock is the advisory lock class of an op's token (withOp).
const opLock = 31034

// claims are the writes that change the bucket: their op is claimed first.
var claims = map[string]bool{"ban": true, "unban": true, "appeals reverse": true}

// An op token is YYYYMMDD-<16 to 48 of a-z and 0-9>. ops_log rows go after
// a year (devices' retention), and with them the record that a token was
// used or cancelled: a token is taken only within a window much shorter
// than that, so it never outlives its row. The window is 30 days back to
// one day ahead of the server's date (UTC), whole days, ends included: the
// day ahead allows for an operator's clock ahead of the server's.
var opTokenRE = regexp.MustCompile(`^([0-9]{8})-[a-z0-9]{16,48}$`)

const (
	opDaysBack  = 30
	opDaysAhead = 1
)

// tokenSyntax reports whether s has the token's form (its date unchecked).
func tokenSyntax(s string) bool { return opTokenRE.MatchString(s) }

const tokenForm = "--op is YYYYMMDD-<16 to 48 of a-z and 0-9>"

// checkToken refuses a token not of the form, or dated outside the window.
func (e *Env) checkToken(s string) error {
	m := opTokenRE.FindStringSubmatch(s)
	if m == nil {
		return coded("invalid", tokenForm)
	}
	day, err := time.Parse("20060102", m[1])
	if err != nil {
		return coded("invalid", tokenForm+": its date is not a date")
	}
	now := e.Clock.Now().UTC()
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	if day.Before(today.AddDate(0, 0, -opDaysBack)) || day.After(today.AddDate(0, 0, opDaysAhead)) {
		return coded("invalid", fmt.Sprintf("refused: the op's date is outside %d days back to %d day ahead of the server's date (%s). Nothing changed",
			opDaysBack, opDaysAhead, today.Format("20060102")))
	}
	return nil
}

// scan reads args as parse does, without refusing anything: the words,
// and every value each flag was given. A command with --json answers in
// JSON whatever else is wrong with its arguments.
func scan(args []string) (pos []string, flags map[string][]string) {
	flags = map[string][]string{}
	for i := 0; i < len(args); i++ {
		name, ok := strings.CutPrefix(args[i], "--")
		switch {
		case !ok:
			pos = append(pos, args[i])
		case switches[name]:
			flags[name] = append(flags[name], "1")
		case i+1 < len(args) && !strings.HasPrefix(args[i+1], "--"):
			flags[name] = append(flags[name], args[i+1])
			i++
		default:
			// A flag with no value counts too: an --op given twice is
			// never echoed, one of them empty or not.
			flags[name] = append(flags[name], "")
		}
	}
	return pos, flags
}

// scannedToken is the one --op value of the token's form, or "".
func scannedToken(args []string) string {
	_, flags := scan(args)
	var found []string
	for _, v := range flags["op"] {
		if tokenSyntax(v) {
			found = append(found, v)
		}
	}
	if len(found) == 1 && len(flags["op"]) == 1 {
		return found[0]
	}
	return ""
}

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
// an error included, is then one JSON object on stdout. It reads args
// whatever else is wrong with them.
func JSONWrite(args []string) bool {
	pos, _ := scan(args)
	return writeCommand(pos) != "" && slices.Contains(args, "--json")
}

// PrintJSONError writes err as the contract's error object, for a failure
// before Run (configuration, database, bucket). With a token, q (nil when
// the database could not be opened) looks its row up, as after any error:
// with none to look in, what stands is not known ("changed": null).
func PrintJSONError(ctx context.Context, w io.Writer, args []string, err error, q db.Querier) {
	if isDryRun(args) {
		// A dry run takes no token and changes nothing, whatever failed.
		b, _ := json.Marshal(dryError(err))
		fmt.Fprintf(w, "%s\n", b)
		return
	}
	token := scannedToken(args)
	m := errorObject(token, err)
	if token != "" {
		if q == nil {
			m["changed"] = nil
		} else {
			lookUp(ctx, q, token, m, false)
		}
	}
	b, _ := json.Marshal(m)
	fmt.Fprintf(w, "%s\n", b)
}

// isDryRun reports whether args ask for a dry run (--dry-run anywhere,
// read as scan reads flags), whatever else is wrong with them.
func isDryRun(args []string) bool {
	_, flags := scan(args)
	return len(flags["dry-run"]) > 0
}

// lookUp sets the error object's log_id and changed from the token's row:
// a pending row, a failed look, or no row after a bucket change (bucket)
// leave what stands unknown.
func lookUp(ctx context.Context, q db.Querier, token string, m map[string]any, bucket bool) {
	lctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	row, err := opRowIn(lctx, q, token)
	switch {
	case err != nil:
		m["changed"] = nil
	case row != nil:
		m["log_id"] = row.ID
		if row.Changed == nil {
			m["changed"] = nil
		} else {
			m["changed"] = *row.Changed
		}
	case bucket:
		m["changed"] = nil
	}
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
// write's own transaction recorded and captured.
type opRun struct {
	token   string
	command string
	// fields are the command's own members of the success object, captured
	// in the write's transaction.
	fields map[string]any
	// logID and changed are the op's row, written in that transaction;
	// recorded says one was.
	logID    int64
	changed  bool
	recorded bool
	// bucket: the bucket was changed (or a change of it tried): when the
	// database then failed, whether anything stands is not known.
	bucket bool
	// claim: the op's row is a pending claim, made final by the write's
	// transaction (claims); created: this run made it; args: the digest of
	// the arguments.
	claim, created bool
	args           string
	// claimID is the claim's row; account the account bound to it
	// (bindAccount), nil before.
	claimID int64
	account *ids.ID
	// otherAccount: the claim is bound to another account (bindAccount
	// refused); it is not this attempt's to end.
	otherAccount bool
	// dry: a dry run (--dry-run): no token, every transaction rolled back,
	// the bucket left alone (dryrun.go).
	dry bool
	// rec collects the write's effects; effects and digest are its own
	// transaction's, read before its commit (settle).
	rec     *effects.Recorder
	effects map[string]any
	digest  string
	// expect is --expect-effects: the write's own effects must have that
	// digest (settle), a resume's too.
	expect string
}

// claimIs names an attempt's claim whole, still pending: $1 to $5 are
// claimArgs.
const claimIs = `id = $1 AND op_id = $2 AND command = $3 AND op_args = $4 AND op_account IS NOT DISTINCT FROM $5::uuid AND changed IS NULL`

func (r *opRun) claimArgs(more ...any) []any {
	return append([]any{r.claimID, r.token, r.command, r.args, r.account}, more...)
}

// primary reports whether a log row of command is the op's own row: the
// command run, with its words after (reports close's outcome and --kind).
func (r *opRun) primary(command string) bool {
	return command == r.command || strings.HasPrefix(command, r.command+" ")
}

// opOf is the token a log row of command carries, or nil.
func (e *Env) opOf(command string) *string {
	if e.op == nil || e.op.token == "" || !e.op.primary(command) {
		return nil
	}
	return &e.op.token
}

// opWritten notes the op's row, written in the transaction under way.
func (e *Env) opWritten(id int64, changed bool) {
	e.op.logID, e.op.changed, e.op.recorded = id, changed, true
}

// recordOp writes the op's row for a write that wrote no row of its own
// (it changed nothing, or only what its row cannot say), in that write's
// transaction. It names no comment and carries no note: the readers of
// comment rows (the repeat counts, the backfill, the last hold) never take
// it for a hold or a removal.
func (e *Env) recordOp(ctx context.Context, q db.Querier, command string, account, report *ids.ID, changed bool) error {
	if e.op == nil {
		return nil
	}
	// The write's own transaction: its effects are the write's.
	e.op.rec.Main(q)
	if e.op.dry {
		// A dry run writes no row: what the write would say.
		e.opWritten(0, changed)
		return nil
	}
	if e.kindTag != "" && strings.HasPrefix(command, "reports ") {
		command += e.kindTag
	}
	var id int64
	var err error
	if e.op.claim {
		// Changed, too, when an attempt of the op may have changed the
		// bucket (op_bucket): a resume never says "no change" after one.
		err = q.QueryRow(ctx, ownLog+`UPDATE ops_log SET at = $6::timestamptz, command = $7::text, account_id = $8::uuid, report_id = $9::uuid,
			changed = $10::boolean OR coalesce(op_bucket, false), op_account = NULL FROM own WHERE `+claimIs+`
			RETURNING ops_log.id, ops_log.changed`,
			e.op.claimArgs(e.Clock.Now(), command, account, report, changed)...).Scan(&id, &changed)
	} else {
		err = q.QueryRow(ctx, ownLog+`INSERT INTO ops_log (at, command, account_id, report_id, op_id, changed)
			SELECT $1::timestamptz, $2::text, $3::uuid, $4::uuid, $5::text, $6::boolean FROM own RETURNING id`,
			e.Clock.Now(), command, account, report, e.op.token, changed).Scan(&id)
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return errOpUsed
	}
	if err != nil {
		return err
	}
	e.opWritten(id, changed)
	return nil
}

// claimHold is the bucket writes' first check in their transaction, under
// the account's lock: the op's claim is still pending; and whether an
// attempt marked it. It takes no lock on
// the row: the fence (committed apart) and the final write (only while
// pending) decide.
func (e *Env) claimHold(ctx context.Context, tx pgx.Tx) error {
	if e.op == nil || !e.op.claim {
		return nil
	}
	// The claim's mark too, read fresh on every transaction attempt under
	// the account's lock: an attempt that marked it while this one waited
	// for that lock (one that lost its op lock) may have made the bucket
	// step, so this one repeats it (Recorder.Repeat), the repairs included.
	var marked bool
	err := tx.QueryRow(ctx, `SELECT coalesce(op_bucket, false) FROM ops_log WHERE `+claimIs, e.op.claimArgs()...).Scan(&marked)
	if errors.Is(err, pgx.ErrNoRows) {
		return errOpUsed
	}
	if err != nil {
		return err
	}
	if e.op.rec != nil {
		e.op.rec.Repeat = marked
	}
	return nil
}

// bindAccount binds the account a claimed op resolved to (who) to its
// claim, committed before any bucket change. A claim bound to another
// account (a handle that names another account since) is refused: a
// resume acts on the account the op was claimed for, or on none.
func (e *Env) bindAccount(ctx context.Context, id ids.ID, who string) error {
	if e.op == nil || !e.op.claim {
		return nil
	}
	r := e.op
	tag, err := e.Pool.Exec(ctx, `UPDATE ops_log SET op_account = $5 WHERE id = $1 AND op_id = $2 AND command = $3 AND op_args = $4
		AND changed IS NULL AND (op_account IS NULL OR op_account = $5)`, r.claimID, r.token, r.command, r.args, id)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 1 {
		r.account = &id
		return nil
	}
	var pending bool
	var bound *ids.ID
	err = e.Pool.QueryRow(ctx, `SELECT changed IS NULL, op_account FROM ops_log WHERE id = $1 AND op_id = $2`, r.claimID, r.token).Scan(&pending, &bound)
	if err == nil && pending && bound != nil && *bound != id {
		r.otherAccount = true
		return coded("invalid", fmt.Sprintf("refused: the account the op was claimed for is no longer what %s names. Nothing changed", who))
	}
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	return errOpUsed
}

// fence runs right before every bucket change of a claimed op (a repair and
// a leftover's removal included), committed on its own: it marks the claim
// op_bucket, and only while the claim is pending. A claim finalized or
// removed meanwhile never gets a bucket change after it (op_used).
func (e *Env) fence(ctx context.Context) error {
	if e.op == nil || !e.op.claim {
		return nil
	}
	if e.BeforeFence != nil {
		e.BeforeFence()
	}
	tag, err := e.Pool.Exec(ctx, `UPDATE ops_log SET op_bucket = true WHERE `+claimIs, e.op.claimArgs()...)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errOpUsed
	}
	e.op.bucket = true
	if e.AfterFence != nil {
		e.AfterFence()
	}
	return nil
}

// abandonClaim ends this attempt's claim (made or resumed), after a refusal, only while it
// is pending and no attempt marked it op_bucket: under FOR UPDATE, so an
// attempt's fence either comes first (and the claim stays pending) or
// finds no pending claim (and leaves the bucket alone). The row stays, an
// `ops cancel` row with the note "abandoned: <command>": log --op says
// cancelled, rightly so, as no bucket change was ever made under it and
// its database change never committed; the token is used up for good.
func (e *Env) abandonClaim(ctx context.Context) error {
	r := e.op
	return db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
		// The claim named whole, pending and unmarked; its account is this
		// attempt's, or this attempt bound none (then another attempt that
		// bound it has not marked it, and its fence will find no claim).
		var untouched bool
		err := tx.QueryRow(ctx, `SELECT op_bucket IS NOT TRUE FROM ops_log WHERE id = $1 AND op_id = $2 AND command = $3 AND op_args = $4
			AND ($5::uuid IS NULL OR op_account = $5::uuid) AND changed IS NULL FOR UPDATE`, r.claimArgs()...).Scan(&untouched)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && !untouched) {
			return nil
		}
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE ops_log SET command = 'ops cancel', note = 'abandoned: ' || command, changed = false, op_account = NULL
			WHERE id = $1`, r.claimID)
		return err
	})
}

// argsDigest is a digest of what decides a write's effect: its words and
// flags, but the --json ones.
func argsDigest(pos []string, flags map[string]string) string {
	var keys []string
	for k := range flags {
		switch k {
		case "json", "op", "expect-env", "expect-tells", "expect-effects", "dry-run":
			continue
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)
	h := sha256.New()
	for _, p := range pos {
		fmt.Fprintf(h, "%q ", p)
	}
	for _, k := range keys {
		fmt.Fprintf(h, "--%q %q ", k, flags[k])
	}
	return hex.EncodeToString(h.Sum(nil))
}

// set adds members to the success object.
func (e *Env) set(fields map[string]any) {
	if e.op != nil {
		e.op.fields = fields
	}
}

// withOp is the one owner of a token: it takes the token's advisory lock
// on a connection of its own and holds it until fn returns, so every
// command that uses the token runs one at a time, in the same lock order
// (this lock first, before any other). Under it, used says whether a row
// has the token already.
func (e *Env) withOp(ctx context.Context, token string, fn func(used bool) error) error {
	conn, err := e.Pool.Acquire(ctx)
	if err != nil {
		return err
	}
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock($1, hashtext($2::text))`, opLock, token); err != nil {
		conn.Release()
		return err
	}
	defer func() {
		uctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		if _, err := conn.Exec(uctx, `SELECT pg_advisory_unlock($1, hashtext($2::text))`, opLock, token); err != nil {
			// A connection that may still hold the lock never goes back to
			// the pool: closing it ends the session, and the lock with it.
			_ = conn.Conn().Close(uctx)
		}
		conn.Release()
	}()
	var used bool
	if err := conn.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM ops_log WHERE op_id = $1)`, token).Scan(&used); err != nil {
		return err
	}
	return fn(used)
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
	changed  *bool
}

// opEntry is an op's log row: log's shape, its token and whether it changed
// anything.
type opEntry struct {
	logEntry
	OpID    string `json:"op_id"`
	Changed *bool  `json:"changed"` // null: pending
	args    *string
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
	switch {
	case x.changed == nil:
		line += "  (pending)"
	case !*x.changed:
		line += "  (no change)"
	}
	return line
}

// opRow reads the op's log row, or nil.
func (e *Env) opRow(ctx context.Context, q db.Querier, token string) (*opEntry, error) {
	return opRowIn(ctx, q, token)
}

func opRowIn(ctx context.Context, q db.Querier, token string) (*opEntry, error) {
	var args *string
	var x logEntry
	var note *string
	err := q.QueryRow(ctx, `SELECT `+logColumns+`, op_args FROM ops_log WHERE op_id = $1`, token).
		Scan(&x.ID, &x.at, &x.Command, &x.account, &x.ReportID, &x.Rule, &note, &x.changed, &args)
	x.At, x.Note = jt(x.at), safep(note)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if x.account != nil {
		a, err := acctIn(ctx, q, *x.account)
		if err != nil {
			return nil, err
		}
		x.Account = &a
	}
	return &opEntry{logEntry: x, OpID: token, Changed: x.changed, args: args}, nil
}

// opStatus is an op's state from its row: "done", "cancelled", "pending"
// (in flight, or uncertain: check the account itself) or "unknown".
func opStatus(row *opEntry) string {
	switch {
	case row == nil:
		return "unknown"
	case row.Changed == nil:
		return "pending"
	case row.Command == "ops cancel":
		return "cancelled"
	}
	return "done"
}

// logOp is `log --op <token> [--json]` (read only: the token's form is
// checked, not its date).
func (e *Env) logOp(ctx context.Context, flags map[string]string) error {
	token := flags["op"]
	if flags["limit"] != "" || flags["before"] != "" {
		return errors.New("--op is not combinable with --limit or --before")
	}
	if !tokenSyntax(token) {
		return errors.New(tokenForm)
	}
	row, err := e.opRow(ctx, e.Pool, token)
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

// opsCancel is `ops cancel --op <token> [--json]`: under the token's lock,
// a row that takes the token, unless an op has it already; then nothing is
// written and the op's state is said. A pending op stays pending: a cancel
// never hides a bucket change that may stand.
func (e *Env) opsCancel(ctx context.Context, token string) (map[string]any, error) {
	if e.ReadOnly {
		return nil, coded("invalid", "--database is for the commands that only read")
	}
	if err := e.checkToken(token); err != nil {
		return nil, err
	}
	var row *opEntry
	err := e.withOp(ctx, token, func(used bool) error {
		if !used {
			err := db.Tx(ctx, e.Pool, pgx.TxOptions{}, func(tx pgx.Tx) error {
				_, err := tx.Exec(ctx, `INSERT INTO ops_log (at, command, op_id, changed) VALUES ($1, 'ops cancel', $2, false)`, e.Clock.Now(), token)
				return err
			})
			if err != nil && !db.IsUnique(err, opIndex) {
				return err
			}
		}
		var err error
		row, err = e.opRow(ctx, e.Pool, token)
		return err
	})
	if err != nil {
		return nil, err
	}
	if row == nil {
		return nil, coded("internal", "the op's log row is missing")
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
	var obj map[string]any
	if r.dry {
		obj = dryError(err)
	} else {
		token := r.token
		if token == "" {
			token = scannedToken(args)
		}
		obj = e.reconcile(ctx, token, err, r)
	}
	if perr := e.printJSON(obj); perr != nil {
		return perr
	}
	return ErrReported
}

// reconcile is the error object, after a look at the token's row: a row
// that has it (an earlier run of the op, or a failure after the commit)
// says what stands, so a caller never concludes that nothing happened when
// something did. With no row, a bucket changed meanwhile, or a look that
// failed, leaves it unknown: "changed": null.
func (e *Env) reconcile(ctx context.Context, token string, err error, r *opRun) map[string]any {
	m := errorObject(token, err)
	if token == "" {
		if r.bucket {
			m["changed"] = nil
		}
		return m
	}
	lookUp(ctx, e.Pool, token, m, r.bucket || ambiguous(err))
	return m
}

// ambiguous reports whether err leaves open that the write committed: a
// lost connection, a deadline, a server that ended the session, anything
// but a refusal of the server's own text or an error the database reported
// for a statement (whose transaction is then rolled back, by rule). With no
// row found, such an error says "changed": null, never false: the commit
// may still be landing.
func ambiguous(err error) bool {
	if code, _ := classify(err); code != "internal" {
		return false
	}
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		sev := pg.SeverityUnlocalized
		if sev == "" {
			sev = pg.Severity
		}
		return sev != "ERROR"
	}
	return true
}

func errorObject(token string, err error) map[string]any {
	var op any
	if token != "" {
		op = token
	}
	code, msg := classify(err)
	return map[string]any{"v": jsonVersion, "ok": false, "op": op, "code": code, "message": msg, "changed": false}
}

// jsonWrite checks the --json flags, runs the write under withOp and
// builds its success object from what the write's transaction captured.
func (e *Env) jsonWrite(ctx context.Context, args []string, r *opRun) (map[string]any, error) {
	// A dry run is read from the arguments before they are parsed, as
	// PrintJSONError reads it: every refusal of one, a flag's that does not
	// parse included, is the dry run's error object (no op, never a look-up).
	r.dry = isDryRun(args)
	pos, flags, err := parseStrict(args)
	if err != nil {
		return nil, coded("invalid", err.Error())
	}
	if flags["json"] != "1" {
		return nil, coded("invalid", "--json is a switch: it takes no value and is no flag's value")
	}
	r.command = writeCommand(pos)
	expect, expecting := flags["expect-effects"]
	if r.dry {
		switch {
		case r.command == "ops cancel":
			return nil, coded("invalid", "--dry-run is for the writes, not ops cancel")
		case flags["dry-run"] != "1":
			return nil, coded("invalid", "--dry-run is a switch: it takes no value and is no flag's value")
		case expecting:
			return nil, coded("invalid", "--expect-effects is for the write, not its dry run")
		}
		if _, ok := flags["op"]; ok {
			return nil, coded("invalid", "--dry-run takes no --op: a dry run uses no token and records nothing")
		}
		return e.dryRun(ctx, pos, flags, r)
	}
	token, given := flags["op"]
	if !given {
		return nil, coded("invalid", "--op <token> is needed with --json")
	}
	if !tokenSyntax(token) {
		return nil, coded("invalid", tokenForm)
	}
	r.token = token
	if r.command == "ops cancel" {
		for _, f := range []string{"expect-env", "expect-tells", "expect-effects"} {
			if _, ok := flags[f]; ok {
				return nil, coded("invalid", "--"+f+" is for the writes, not ops cancel")
			}
		}
		if len(pos) != 2 {
			return nil, coded("invalid", "ops cancel --op <token> [--json]")
		}
		return e.opsCancel(ctx, token)
	}
	if err := e.checkToken(token); err != nil {
		return nil, err
	}
	if expecting {
		if !digestRE.MatchString(expect) {
			return nil, coded("invalid", "--expect-effects is the effects_digest of a dry run: 64 of 0-9 and a-f")
		}
		r.expect = expect
	}
	tells, err := e.checkExpect(flags)
	if err != nil {
		return nil, err
	}
	r.args = argsDigest(pos, flags)
	ctx = e.track(ctx, r)
	if err := e.withOp(ctx, token, func(used bool) error {
		if used {
			row, err := e.opRow(ctx, e.Pool, token)
			if err != nil {
				return err
			}
			// Only the same command's pending claim resumes, and only with
			// the same arguments: never another effect under the op.
			if row == nil || row.Changed != nil || !claims[r.command] || row.Command != r.command {
				return errOpUsed
			}
			if row.args == nil || *row.args != r.args {
				return coded("invalid", "refused: the op is pending with other arguments; run it again as it was sent. Nothing changed")
			}
			r.claim, r.claimID = true, row.ID
			// The effects the claim was confirmed with: a resume sends the
			// same --expect-effects, or none when the claim has none (an
			// older client). Another one is the caller's mistake, found
			// under the op's lock before anything is done: refused at once,
			// the claim left exactly as it is (never abandoned), so a retry
			// with the right digest goes on. The resume's own effects are
			// then compared with that digest as any write's are (settle),
			// and a mismatch there is an ordinary refusal: an unmarked claim
			// is abandoned, a marked one stays pending.
			var marked bool
			var confirmed *string
			if err := e.Pool.QueryRow(ctx, `SELECT coalesce(op_bucket, false), op_effects FROM ops_log WHERE id = $1`, row.ID).Scan(&marked, &confirmed); err != nil {
				return err
			}
			if confirmed != nil && *confirmed != r.expect {
				return coded("wrong_effects", wrongEffectsMsg)
			}
			// A claim an attempt marked: a bucket step of it may be done. Its
			// resume makes the step again (writing or removing the banned/
			// object twice is harmless), the repairs included, so it does,
			// and reports, what its claim was confirmed with.
			r.rec.Repeat = marked
		} else if claims[r.command] {
			var confirmed *string
			if r.expect != "" {
				confirmed = &r.expect
			}
			if err := e.Pool.QueryRow(ctx, ownLog+`INSERT INTO ops_log (at, command, op_id, changed, op_args, op_effects)
				SELECT $1::timestamptz, $2::text, $3::text, NULL, $4::text, $5::text FROM own RETURNING id`,
				e.Clock.Now(), r.command, token, r.args, confirmed).Scan(&r.claimID); err != nil {
				return err
			}
			r.claim, r.created = true, true
		}
		err := error(nil)
		if e.AfterClaim != nil {
			err = e.AfterClaim()
		}
		if err == nil {
			err = e.dispatch(ctx, pos, flags)
		}
		if err != nil {
			if r.claim && !r.otherAccount && !e.SkipAbandon {
				// When no attempt may have changed the bucket, the claim is
				// abandoned, a resumed one too (a failure here leaves it
				// pending).
				dctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
				defer cancel()
				_ = e.abandonClaim(dctx)
			}
			return err
		}
		if !r.recorded {
			return coded("internal", "the op was not recorded")
		}
		return nil
	}); err != nil {
		return nil, err
	}
	if e.AfterWrite != nil {
		e.AfterWrite()
	}
	if r.effects == nil {
		// Never: every write's own transaction settles its effects. The
		// write committed: the error object's look-up says so.
		return nil, coded("internal", "the write's effects were not read")
	}
	m := map[string]any{"ok": true, "op": token, "command": r.command, "env": e.ServerEnv, "changed": r.changed, "log_id": r.logID, "tells": tells,
		"effects": r.effects, "effects_digest": r.digest}
	for k, v := range r.fields {
		m[k] = v
	}
	return m, nil
}

// checkExpect checks --expect-env and --expect-tells, and that the database
// is the service's own, before anything is read or changed; it returns the
// channels a change would tell by now.
func (e *Env) checkExpect(flags map[string]string) ([]string, error) {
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
	return tells, nil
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

// classify is an error's contract code and the message shown with it. The
// server's own messages (refusals, "no such", revisions, flags) pass
// through; a database, bucket or any other error is "internal" with a
// fixed message: no driver's text ever reaches the caller.
func classify(err error) (code, msg string) {
	var c *codedError
	var pg *pgconn.PgError
	switch {
	case errors.As(err, &c):
		switch c.code {
		case "internal":
			return c.code, internalMsg
		case "op_used":
			return c.code, opUsedMsg
		}
		return c.code, c.msg
	case db.IsUnique(err, opIndex):
		return "op_used", opUsedMsg
	case errors.As(err, &pg), errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return "internal", internalMsg
	case errors.Is(err, comments.ErrNoComment):
		return "not_found", err.Error()
	case errors.Is(err, modevents.ErrMoved):
		return "refused", err.Error()
	case errors.Is(err, auth.ErrNothingToBan):
		return "refused", err.Error()
	}
	msg = err.Error()
	has := func(parts ...string) bool {
		for _, p := range parts {
			if strings.Contains(msg, p) {
				return true
			}
		}
		return false
	}
	switch {
	case has("did not answer", "did not confirm"):
		return "internal", internalMsg
	case has("at revision", "pass --rev", "(read it again)", "not as you read it", "not the one you read", "changed since you read it"):
		return "stale_rev", msg
	case strings.HasPrefix(msg, "no such "), strings.HasPrefix(msg, "no account has the handle"), has("is gone (purged"):
		return "not_found", msg
	case strings.HasPrefix(msg, "refused:"), has("the bucket (PLAIN_BUCKET_*)"):
		return "refused", msg
	case strings.HasPrefix(msg, "--"), strings.HasPrefix(msg, "unknown command"), msg == "no command",
		has(" is needed", " is only for ", " are not for ", "is not a flag", "were both given", "was given twice", "needs a value", "is not base64url"):
		return "invalid", msg
	}
	return "internal", internalMsg
}

// acctIn is acct read with q (a write's transaction).
func acctIn(ctx context.Context, q db.Querier, id ids.ID) (acct, error) {
	var h *string
	err := q.QueryRow(ctx, `SELECT handle FROM accounts WHERE id = $1`, id).Scan(&h)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return acct{}, err
	}
	return acct{ID: id, Handle: h}, nil
}

// decisionIn is a decision as a write's object shows it, read in the
// write's transaction after its change; nil for none.
func decisionIn(ctx context.Context, q db.Querier, ev *modevents.Event, phase bool) (map[string]any, error) {
	if ev == nil {
		return nil, nil
	}
	now, err := modevents.Get(ctx, q, ev.ID)
	if err != nil {
		return nil, err
	}
	if now != nil {
		ev = now
	}
	m := map[string]any{"id": ev.ID, "rev": ev.Rev, "state": ev.State}
	if phase {
		m["phase"] = ev.Phase
	}
	return m, nil
}

// standingBanIn is the account's active ban decision, or nil.
func standingBanIn(ctx context.Context, q db.Querier, account ids.ID) (*modevents.Event, error) {
	return modevents.Scan(q.QueryRow(ctx, `SELECT `+modevents.Columns+` FROM mod_events
		WHERE account_id = $1 AND kind = 'ban' AND state = 'active' ORDER BY at DESC LIMIT 1`, account))
}

// generationIn is the account's generation (account history's) as the
// write's transaction leaves it.
func generationIn(ctx context.Context, q db.Querier, account ids.ID) (string, error) {
	var deleted bool
	var stamp string
	if err := q.QueryRow(ctx, `SELECT NOT EXISTS (SELECT 1 FROM accounts WHERE id = $1), `+modevents.GenerationSQL, account).Scan(&deleted, &stamp); err != nil {
		return "", err
	}
	return modevents.FormatGeneration(account, !deleted, stamp), nil
}

// accountFields are ban's and unban's account members, read in their
// transaction.
func accountFields(ctx context.Context, q db.Querier, account ids.ID, ev *modevents.Event) (map[string]any, error) {
	a, err := acctIn(ctx, q, account)
	if err != nil {
		return nil, err
	}
	dec, err := decisionIn(ctx, q, ev, false)
	if err != nil {
		return nil, err
	}
	gen, err := generationIn(ctx, q, account)
	if err != nil {
		return nil, err
	}
	return map[string]any{"account": a, "decision": dec, "generation": gen}, nil
}
