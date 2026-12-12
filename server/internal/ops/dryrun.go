package ops

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"slices"
	"sort"

	"github.com/jackc/pgx/v5"

	"plainbrowser.com/server/internal/db"
	"plainbrowser.com/server/internal/effects"
)

// Dry runs and effects (docs/moderation-cli.md, "Dry runs"). A write's
// effects, what a person can see of it, are reported where they are made
// (package effects) to one Recorder the command's context carries. The
// write's own transaction (the one that writes its log row, or changes the
// bucket) settles them right before its commit: the effects object and its
// digest. A dry run (--dry-run) runs the same path with every transaction
// rolled back at its end (db.WithFinish), the bucket left alone, no token,
// no claim, no op lock: so the two build the same object from the same
// reports. A write given --expect-effects compares its digest with that one
// before anything is committed, and before any bucket change.

// digestRE is an effects_digest: hex SHA-256.
var digestRE = regexp.MustCompile(`^[0-9a-f]{64}$`)

const wrongEffectsMsg = "refused: the change would not do what its dry run said (run the dry run again). Nothing changed"

// The codes of a conditional effect: a fact that can still change between
// the dry run (or the write) and the send.
const (
	// condDelivery: a queued push or email goes only if, when it is due, the
	// decision is still current, the notices send (PLAIN_MOD_NOTICES all),
	// and the person can be reached (a device with a push token, a daily
	// push cap not reached, an email sign-in).
	condDelivery = "delivery"
)

// track gives ctx the write's Recorder and the finish that settles its
// effects in its own transaction (and rolls every transaction of a dry run
// back).
func (e *Env) track(ctx context.Context, r *opRun) context.Context {
	r.rec = &effects.Recorder{}
	r.rec.OnBucket = func(ctx context.Context, tx any) (bool, error) {
		if r.dry {
			return true, nil
		}
		if r.expect == "" || r.skipExpect {
			return false, nil
		}
		// Every effect a person sees is made before the bucket step:
		// checked here, before the fence and the change.
		q, _ := tx.(db.Querier)
		return false, e.settle(ctx, q)
	}
	ctx = effects.With(ctx, r.rec)
	return db.WithFinish(ctx, func(ctx context.Context, tx pgx.Tx) (bool, error) {
		if r.rec.IsMain(tx) {
			if err := e.settle(ctx, tx); err != nil {
				return false, err
			}
		}
		return r.dry, nil
	})
}

// settle reads the effects of the write's own transaction q, and refuses a
// write whose effects are not the ones --expect-effects names.
func (e *Env) settle(ctx context.Context, q db.Querier) error {
	r := e.op
	obj, err := e.effectsObject(ctx, q, r.rec.Of(q))
	if err != nil {
		return err
	}
	digest, err := effectsDigest(obj)
	if err != nil {
		return err
	}
	if !r.dry && r.expect != "" && !r.skipExpect && digest != r.expect {
		return coded("wrong_effects", wrongEffectsMsg)
	}
	r.effects, r.digest = obj, digest
	return nil
}

// effectsDigest is the hex SHA-256 of the effects object's canonical JSON:
// encoding/json's, keys sorted, no white space, exactly the effects member
// as the object prints it.
func effectsDigest(obj map[string]any) (string, error) {
	b, err := json.Marshal(obj)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:]), nil
}

// effectsObject is the contract's effects member, from one transaction's
// effects, the accounts read with q: the persons decided on first, by
// account id, each with its account; then the reporters grouped by their
// effects' shape, without accounts, in the shape's order.
func (e *Env) effectsObject(ctx context.Context, q db.Querier, s effects.Set) (map[string]any, error) {
	shown := "when_notices_on"
	if slices.Contains(tellsOf(e.Notices), "app") {
		shown = "now"
	}
	queued := func(b bool) string {
		if b {
			return "queued"
		}
		return "none"
	}
	shape := func(p effects.Recipient) map[string]any {
		role := "person"
		if p.Reporter {
			role = "reporter"
		}
		return map[string]any{"role": role, "entry": p.Entry, "shown": shown, "app_alert": p.Alert, "push": queued(p.Push), "email": queued(p.Email)}
	}
	people := slices.Clone(s.People)
	sort.Slice(people, func(i, j int) bool { return people[i].Account.String() < people[j].Account.String() })
	recipients := []any{}
	push, email := false, false
	for _, p := range people {
		a, err := acctIn(ctx, q, p.Account)
		if err != nil {
			return nil, err
		}
		m := shape(p)
		m["account"] = map[string]any{"id": a.ID.String(), "handle": a.Handle}
		m["count"] = 1
		recipients = append(recipients, m)
		push, email = push || p.Push, email || p.Email
	}
	groups := map[string]map[string]any{}
	var keys []string
	for _, p := range s.Reporters {
		m := shape(p)
		b, err := json.Marshal(m)
		if err != nil {
			return nil, err
		}
		k := string(b)
		if g, ok := groups[k]; ok {
			g["count"] = g["count"].(int) + 1
			continue
		}
		m["account"], m["count"] = nil, 1
		groups[k] = m
		keys = append(keys, k)
		push, email = push || p.Push, email || p.Email
	}
	sort.Strings(keys)
	for _, k := range keys {
		recipients = append(recipients, groups[k])
	}
	conditional := []any{}
	if push {
		conditional = append(conditional, map[string]any{"effect": "push", "if": condDelivery})
	}
	if email {
		conditional = append(conditional, map[string]any{"effect": "email", "if": condDelivery})
	}
	return map[string]any{"recipients": recipients, "reports_closed": s.ReportsClosed, "bucket": s.Bucket, "conditional": conditional}, nil
}

// dryRun is a write with --json --dry-run: its checks as the write's, then
// the write's own path, every transaction rolled back, the bucket left
// alone; no token, no claim, no lock of an op.
func (e *Env) dryRun(ctx context.Context, pos []string, flags map[string]string, r *opRun) (map[string]any, error) {
	tells, err := e.checkExpect(flags)
	if err != nil {
		return nil, err
	}
	if err := e.dispatch(e.track(ctx, r), pos, flags); err != nil {
		return nil, err
	}
	if !r.recorded || r.effects == nil {
		return nil, coded("internal", "the dry run did not reach the write's end")
	}
	m := map[string]any{"ok": true, "dry_run": true, "op": nil, "command": r.command, "env": e.ServerEnv, "tells": tells,
		"changed": r.changed, "effects": r.effects, "effects_digest": r.digest}
	for k, v := range r.fields {
		m[k] = v
	}
	return m, nil
}

// dryError is a dry run's error object: the write's, with no token, and
// nothing changed.
func dryError(err error) map[string]any {
	m := errorObject("", err)
	m["dry_run"] = true
	return m
}
