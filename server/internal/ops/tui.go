package ops

import (
	"context"
	"encoding/base64"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/devices"
)

// What a client of the --json contract (docs/moderation-cli.md) needs
// beyond the commands a person types: a list of what this build can do,
// free text carried without a shell reading it, and the sites list.

// Capabilities names what this build offers beyond the commands before
// it. A client shows a feature only when its name is here, so a client
// newer than the server hides what the server cannot do. A change that
// adds one adds its name (docs/moderation-cli.md, "capabilities"):
//
//	b64      --note-b64 and --reason-b64 <base64url>
//	sites    comments sites [--json]
//	guards   a repeated ban, unban or comments remove changes nothing
//	targets  --account and --rev on every comments and appeals change
//	appeals  appeals list|show|uphold|reverse
//	silent   comments remove --silent, comments unsilence
//	mistake  --mistake on comments restore and unban
//	history  account history, and the repeat marker
//	report_rev  a report's "rev", and --rev on reports close (needed)
//	report_kind --kind on reports show, close and hold (needed when an id names two kinds)
//	write_json  --json --op on reports close, comments hold|remove|restore, ban, unban and
//	            appeals uphold|reverse; log --op; ops cancel
var Capabilities = []string{"b64", "sites", "guards", "targets", "appeals", "silent", "mistake", "history", "report_rev", "report_kind", "target_rev", "incarnation", "generation", "write_json", "dry_run"}

// capabilities is `capabilities [--json]`. "notices" is added while the
// app's routes are on (PLAIN_MOD_NOTICES): only then is a person told in
// the app; "tells" names the channels.
func (e *Env) capabilities() error {
	caps := append([]string(nil), Capabilities...)
	tells := tellsOf(e.Notices)
	if len(tells) > 0 {
		caps = append(caps, "notices")
	}
	if e.JSON {
		return e.printJSON(map[string]any{"version": e.Version, "env": e.ServerEnv, "capabilities": caps, "tells": tells})
	}
	e.printf("%s\n", strings.Join(caps, "\n"))
	return nil
}

// b64Flags are the flags that may carry free text as base64url (design of
// the --json contract: only these two).
var b64Flags = map[string]string{"note-b64": "note", "reason-b64": "reason"}

// decodeB64Flags turns --note-b64 and --reason-b64 <base64url> into --note
// and --reason with the decoded text. base64url holds no character a shell
// reads, so the text reaches the command as written whatever carried the
// command line. Any other --*-b64 flag, a flag given both ways, bad
// base64, text that is not UTF-8 or that holds a NUL is an error, and
// nothing runs.
func decodeB64Flags(flags map[string]string) error {
	for name, value := range flags {
		plain, ok := b64Flags[name]
		if !ok {
			if strings.HasSuffix(name, "-b64") {
				return errors.New("--" + name + " is not a flag; only --note-b64 and --reason-b64 are")
			}
			continue
		}
		if _, both := flags[plain]; both {
			return errors.New("--" + plain + " and --" + name + " were both given")
		}
		raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(value, "="))
		if err != nil || !utf8.Valid(raw) || strings.ContainsRune(string(raw), 0) {
			return errors.New("--" + name + " is not base64url of UTF-8 text")
		}
		delete(flags, name)
		flags[plain] = string(raw)
	}
	return nil
}

type siteRow struct {
	Host       string  `json:"host"`
	State      string  `json:"state"`
	Reason     *string `json:"reason"`
	ChangedAt  *jtime  `json:"changed_at"`
	OptedOut   bool    `json:"opted_out"`
	OptedOutAt *jtime  `json:"opted_out_at"`
	OptOutNote *string `json:"opt_out_note"`
}

// commentsSites is `comments sites [--json]`: Site Comments' global mode
// and every host the owner set slow or off (comments host) or opted out
// (comments optout). A host not listed is open. It writes nothing.
func (e *Env) commentsSites(ctx context.Context) error {
	var mode string
	if err := e.Pool.QueryRow(ctx, `SELECT comments_mode FROM settings`).Scan(&mode); err != nil {
		return err
	}
	rows, err := e.Pool.Query(ctx, `SELECT coalesce(h.host, o.host), coalesce(h.state, 'open'), h.reason, h.changed_at,
			o.host IS NOT NULL, o.requested_at, o.note
		FROM comment_hosts h FULL OUTER JOIN comment_optouts o ON o.host = h.host ORDER BY 1`)
	if err != nil {
		return err
	}
	sites, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (siteRow, error) {
		var s siteRow
		var changed, opted *time.Time
		var reason, optNote *string
		err := row.Scan(&s.Host, &s.State, &reason, &changed, &s.OptedOut, &opted, &optNote)
		s.Host = devices.Safe(s.Host)
		s.Reason, s.OptOutNote = safep(reason), safep(optNote)
		s.ChangedAt, s.OptedOutAt = jtp(changed), jtp(opted)
		return s, err
	})
	if err != nil {
		return err
	}
	if e.JSON {
		if sites == nil {
			sites = []siteRow{}
		}
		return e.printJSON(map[string]any{"now": jt(e.Clock.Now()), "mode": mode, "sites": sites})
	}
	e.printf("comments mode: %s\n", strings.ReplaceAll(mode, "_", "-"))
	for _, s := range sites {
		line := s.Host + "  " + s.State
		if s.Reason != nil {
			line += "  (" + *s.Reason + ")"
		}
		if s.OptedOut {
			line += "  opted out"
			if s.OptOutNote != nil {
				line += "  (" + *s.OptOutNote + ")"
			}
		}
		e.printf("%s\n", line)
	}
	e.printf("%d sites set; every other site is open\n", len(sites))
	return nil
}
