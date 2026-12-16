package ops

// The team command (docs/research/team-friend-design.md §7.4, §8.4, §8.6,
// §13.2): Plain Team, everyone's first friend.
//
//	plain-server team status
//	plain-server team backfill [--dry-run] [--account <id>]
//
// No switch for cloud answers (lead ruling 2026-12-15): they follow the
// configuration (PLAIN_TEAM_AI_PROVIDER and its processor name). backfill makes the
// friendship and a greeting for existing accounts, at most 200 a UTC day;
// --account limits it to one (the staff-only rollout). The team_backfill
// job runs the same backfill each hour.

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

const teamUsage = "plain-server team status | team backfill [--dry-run] [--account <id>]"

func (e *Env) teamRun(ctx context.Context, pos []string, flags map[string]string) error {
	arg := func(i int) string {
		if i < len(pos) {
			return pos[i]
		}
		return ""
	}
	switch arg(1) {
	case "status":
		if len(pos) == 2 {
			return e.teamStatus(ctx)
		}
	case "backfill":
		if len(pos) == 2 {
			return e.teamBackfill(ctx, flags["account"], flags["dry-run"] == "1")
		}
	}
	return errors.New(teamUsage)
}

func (e *Env) teamAccount() ids.ID {
	if e.Auth == nil {
		return ids.Nil
	}
	return e.Auth.Cfg.TeamAccount
}

// teamStatus prints Plain Team's state from the database: the account, the
// provider, its devices and oldest unread row, the greetings, the watchdog.
func (e *Env) teamStatus(ctx context.Context) error {
	team := e.teamAccount()
	if team == ids.Nil {
		e.printf("account   none (PLAIN_TEAM_ACCOUNT is not set)\n")
	} else {
		e.printf("account   %s  %s\n", team, e.handleOf(ctx, team))
	}
	if e.Auth != nil {
		assist, provider := e.Auth.TeamAssistFor(ctx)
		if provider != "" {
			assist += " (" + provider + ")"
		}
		e.printf("assist    %s\n", assist)
	}
	now := e.Clock.Now()
	if team != ids.Nil {
		var devs int
		var oldest *time.Time
		if err := e.Pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM device_queues WHERE account_id = $1),
			(SELECT min(r.at) FROM device_queues q JOIN queue_rows r ON r.device_id = q.device_id AND r.q > q.acked_through
				WHERE q.account_id = $1)`, team).Scan(&devs, &oldest); err != nil {
			return err
		}
		unread := "none"
		if oldest != nil {
			unread = age(now, *oldest) + " old"
		}
		e.printf("devices   %d  oldest unread row: %s\n", devs, unread)
	}
	var pending, done, expired, cancelled, backfillToday int
	var oldestPending *time.Time
	if err := e.Pool.QueryRow(ctx, `SELECT count(*) FILTER (WHERE state = 'pending'), count(*) FILTER (WHERE state = 'done'),
		count(*) FILTER (WHERE state = 'expired'), count(*) FILTER (WHERE state = 'cancelled'),
		min(coalesce(armed_at, created_at)) FILTER (WHERE state = 'pending'),
		count(*) FILTER (WHERE source = 'backfill' AND created_at >= $1) FROM team_greetings`,
		now.UTC().Truncate(24*time.Hour)).Scan(&pending, &done, &expired, &cancelled, &oldestPending, &backfillToday); err != nil {
		return err
	}
	oldest := ""
	if oldestPending != nil {
		oldest = ", oldest " + age(now, *oldestPending)
	}
	e.printf("greetings %d pending%s, %d done, %d expired (tried again daily), %d cancelled; backfill today %d of %d\n", pending, oldest, done,
		expired, cancelled, backfillToday, devices.BackfillPerDay)
	var failing, alerted *time.Time
	var problems []string
	if err := e.Pool.QueryRow(ctx, `SELECT failing_since, problems, alerted_at FROM team_state`).Scan(&failing, &problems, &alerted); err != nil {
		return err
	}
	switch {
	case failing == nil:
		e.printf("watchdog  ok\n")
	case len(problems) == 0:
		e.printf("watchdog  ok again; the \"working again\" mail waits for the day's alert budget\n")
	default:
		mailed := "not mailed yet"
		if alerted != nil {
			mailed = "mailed " + age(now, *alerted) + " ago"
		}
		e.printf("watchdog  failing %s: %s (%s)\n", age(now, *failing), strings.Join(problems, ", "), mailed)
	}
	return nil
}

// teamBackfill greets existing accounts (§7.4), logged.
func (e *Env) teamBackfill(ctx context.Context, account string, dryRun bool) error {
	var only *ids.ID
	if account != "" {
		id, err := ids.Parse(account)
		if err != nil {
			return errors.New("--account takes an account id")
		}
		only = &id
	}
	dv := &devices.Service{Pool: e.Pool, Clock: e.Clock, Auth: e.Auth}
	res, err := dv.Backfill(ctx, only, dryRun)
	if err != nil {
		return err
	}
	verb := "greeted"
	if dryRun {
		verb = "would greet"
	}
	for _, id := range res.Greeted {
		e.printf("%s %s\n", verb, id)
	}
	e.printf("%s %d of %d eligible; %d left today\n", verb, len(res.Greeted), res.Eligible, max(res.LeftToday, 0))
	if dryRun {
		return nil
	}
	note := fmt.Sprintf("%d greeted", len(res.Greeted))
	return e.logRow(ctx, "team backfill", only, nil, nil, note)
}
