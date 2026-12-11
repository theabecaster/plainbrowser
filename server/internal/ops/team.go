package ops

// The team command (docs/research/team-friend-design.md §7.4, §8.4, §8.6,
// §13.2): Plain Team, everyone's first friend.
//
//	plain-server team status
//	plain-server team assist on --provider openai|anthropic|gemini
//	plain-server team assist articles
//	plain-server team backfill [--dry-run] [--account <id>]
//
// assist is the kill switch the app reads from GET /v1/account/status:
// "articles" keeps answers to the help on the phone, "on" allows cloud
// answers from the provider its consent card names. backfill makes the
// friendship and a greeting for existing accounts, at most 200 a UTC day;
// --account limits it to one (the staff-only rollout).

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"plainbrowser.com/server/internal/auth"
	"plainbrowser.com/server/internal/config"
	"plainbrowser.com/server/internal/devices"
	"plainbrowser.com/server/internal/ids"
)

const teamUsage = "plain-server team status | team assist on --provider openai|anthropic|gemini | team assist articles | team backfill [--dry-run] [--account <id>]"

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
	case "assist":
		if len(pos) == 3 {
			return e.teamAssist(ctx, arg(2), flags["provider"])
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

// teamProcessor is the processor's name for provider, "" when none.
func (e *Env) teamProcessor(provider string) string {
	if e.Auth == nil {
		return ""
	}
	return e.Auth.Cfg.TeamProcessors[provider]
}

// teamAssist sets the kill switch, logged.
func (e *Env) teamAssist(ctx context.Context, value, provider string) error {
	switch value {
	case "on":
		if !slices.Contains(auth.TeamProviders, provider) {
			return errors.New("team assist on needs --provider " + strings.Join(auth.TeamProviders, "|"))
		}
		// The consent card names who processes the questions: with no name
		// the app would get articles anyway (auth.TeamAssistFor), so say so.
		if e.teamProcessor(provider) == "" {
			return errors.New("team assist on --provider " + provider + " needs " + config.ProcessorVar(provider) +
				" (the processor's name the consent card shows)")
		}
		if _, err := e.Pool.Exec(ctx, `UPDATE team_state SET assist = 'on', provider = $1`, provider); err != nil {
			return err
		}
		e.printf("team assist: on (%s)\n", provider)
		return e.logRow(ctx, "team assist", nil, nil, nil, "on "+provider)
	case "articles":
		if provider != "" {
			return errors.New("team assist articles takes no --provider")
		}
		if _, err := e.Pool.Exec(ctx, `UPDATE team_state SET assist = 'articles', provider = NULL`); err != nil {
			return err
		}
		e.printf("team assist: articles\n")
		return e.logRow(ctx, "team assist", nil, nil, nil, "articles")
	}
	return errors.New(teamUsage)
}

// teamStatus prints Plain Team's state from the database: the account, the
// switch, its devices and oldest unread row, the greetings, the watchdog.
func (e *Env) teamStatus(ctx context.Context) error {
	team := e.teamAccount()
	if team == ids.Nil {
		e.printf("account   none (PLAIN_TEAM_ACCOUNT is not set)\n")
	} else {
		e.printf("account   %s  %s\n", team, e.handleOf(ctx, team))
	}
	assist, provider := auth.TeamAssist(ctx, e.Pool)
	if provider != "" {
		if e.teamProcessor(provider) == "" {
			assist += " (" + provider + "), but " + config.ProcessorVar(provider) + " is unset: the app gets articles"
		} else {
			assist += " (" + provider + ")"
		}
	}
	e.printf("assist    %s\n", assist)
	if e.Auth != nil {
		e.printf("ai off    %d storefronts, and wherever the app sends none\n", len(e.Auth.Cfg.TeamOffStorefronts))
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
	var pending, done, cancelled, backfillToday int
	var oldestPending *time.Time
	if err := e.Pool.QueryRow(ctx, `SELECT count(*) FILTER (WHERE state = 'pending'), count(*) FILTER (WHERE state = 'done'),
		count(*) FILTER (WHERE state = 'cancelled'), min(created_at) FILTER (WHERE state = 'pending'),
		count(*) FILTER (WHERE source = 'backfill' AND created_at >= $1) FROM team_greetings`,
		now.UTC().Truncate(24*time.Hour)).Scan(&pending, &done, &cancelled, &oldestPending, &backfillToday); err != nil {
		return err
	}
	oldest := ""
	if oldestPending != nil {
		oldest = ", oldest " + age(now, *oldestPending)
	}
	e.printf("greetings %d pending%s, %d done, %d cancelled; backfill today %d of %d\n", pending, oldest, done, cancelled,
		backfillToday, devices.BackfillPerDay)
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
