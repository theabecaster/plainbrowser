package ops

import (
	"context"
	"errors"
	"strings"
	"time"

	"plainbrowser.com/server/internal/claims"
	"plainbrowser.com/server/internal/ids"
)

// claimsRun is plain-server claims … (site-claim-design §2.7).
func (e *Env) claimsRun(ctx context.Context, pos []string, flags map[string]string) error {
	if e.Claims == nil {
		return errors.New("claims: not available here")
	}
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	switch arg(1) {
	case "mode":
		if err := e.Claims.SetMode(ctx, arg(2)); err != nil {
			return err
		}
		e.printf("claims mode %s\n", arg(2))
		return e.logRow(ctx, "claims mode "+arg(2), nil, nil, nil, "")
	case "list":
		return e.claimsList(ctx, flags["host"], flags["account"])
	case "show":
		return e.claimsShow(ctx, arg(2))
	case "probe":
		return e.claimsProbe(ctx, arg(2))
	case "revoke":
		note := flags["note"]
		if note == "" || !noteOK(note) {
			return errors.New("--note <text> is required")
		}
		if who := flags["account"]; who != "" {
			id, err := e.account(ctx, who)
			if err != nil {
				return err
			}
			n, err := e.Claims.RevokeAccount(ctx, id, note)
			if err != nil {
				return err
			}
			e.printf("%d claims revoked\n", n)
			return e.logRow(ctx, "claims revoke --account", &id, nil, nil, note)
		}
		host := arg(2)
		id, err := e.Claims.Revoke(ctx, host, note)
		if err != nil {
			return err
		}
		e.printf("revoked %s\n", host)
		return e.logRow(ctx, "claims revoke "+host, &id, nil, nil, note)
	case "deny":
		host, op := arg(2), arg(3)
		note := flags["note"]
		if host == "" || (op != "add" && op != "remove") || note == "" || !noteOK(note) {
			return errors.New("claims deny <host> add|remove [--exact yes] --note <text>")
		}
		n, err := e.Claims.Deny(ctx, host, op == "add", flags["exact"] == "yes", note)
		if err != nil {
			return err
		}
		e.printf("deny %s %s: %d claims ended\n", host, op, n)
		return e.logRow(ctx, "claims deny "+host+" "+op, nil, nil, nil, note)
	}
	return errors.New("unknown command\n" + Usage)
}

func noteOK(s string) bool { return len(s) <= 280 && !strings.ContainsAny(s, "\n\r") }

func (e *Env) claimsList(ctx context.Context, host, who string) error {
	q := `SELECT c.host, c.state, coalesce(c.end_reason, ''), coalesce(a.handle, ''), c.created_at FROM site_claims c
		LEFT JOIN accounts a ON a.id = c.account_id WHERE ($1 = '' OR c.host = $1) AND ($2::uuid IS NULL OR c.account_id = $2)
		ORDER BY c.host, c.created_at`
	var account *ids.ID
	if who != "" {
		id, err := e.account(ctx, who)
		if err != nil {
			return err
		}
		account = &id
	}
	rows, err := e.Pool.Query(ctx, q, host, account)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var h, state, reason, handle string
		var at time.Time
		if err := rows.Scan(&h, &state, &reason, &handle, &at); err != nil {
			return err
		}
		e.printf("%-40s %-8s %-16s @%-20s %s\n", h, state, reason, handle, at.Format(time.RFC3339))
	}
	return rows.Err()
}

func (e *Env) claimsShow(ctx context.Context, host string) error {
	if host == "" {
		return errors.New("claims show <host>")
	}
	if err := e.claimsList(ctx, host, ""); err != nil {
		return err
	}
	var next time.Time
	if err := e.Pool.QueryRow(ctx, `SELECT next_check FROM site_claim_hosts WHERE host = $1`, host).Scan(&next); err == nil {
		e.printf("next look %s\n", next.Format(time.RFC3339))
	}
	rows, err := e.Pool.Query(ctx, `SELECT at, action, coalesce(detail, '') FROM site_claim_log WHERE host = $1 ORDER BY id DESC LIMIT 50`, host)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var at time.Time
		var action, detail string
		if err := rows.Scan(&at, &action, &detail); err != nil {
			return err
		}
		e.printf("%s %-8s %s\n", at.Format(time.RFC3339), action, detail)
	}
	return rows.Err()
}

// claimsProbe asks the three resolvers now and prints their answers. Live
// DNS: run by hand only. It changes nothing.
func (e *Env) claimsProbe(ctx context.Context, host string) error {
	if claims.Check(host, func(string) bool { return true }) != claims.Claimable {
		return errors.New("claims probe <host>: not a claimable host")
	}
	l := e.Claims.Checker.Check(ctx, host)
	for i, r := range l.Results {
		e.printf("resolver %d: %s ad=%v values=%d\n", i+1, r.Kind, r.AD, len(r.Values))
	}
	return nil
}
