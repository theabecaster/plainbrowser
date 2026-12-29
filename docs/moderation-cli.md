# Moderation CLI: machine-readable output

Status: 2026-12-09, branches `report-alerts` and `mod-notices`. The contract between
`plain-server` (the moderation commands, `server/internal/ops`) and a client that runs them over
`railway ssh -- plain-server …` and reads their JSON. The human output of every command stays as
it was; `--json` is additive. `mod-notices` adds decisions, appeals, an account's history, the
target checks and repeat guards on every change, `capabilities` and `comments sites`
(docs/research/mod-notices-design.md).

Changes for a client after the third code review (2026-12-09): every `Report` has `rev`, and
`reports close` needs `--rev` (capability `report_rev`); `appeals reverse` of a comment's
decision no longer needs the bucket; `notices backfill` is safe at any time and also runs daily.

Changes for a client after the fourteenth code review (2026-12-10): a `Report`'s `rev` comes
from one sequence for every report (still rising, no longer starting at 1); a hold or removal of
a comment with no active decision, and a ban of an account not banned now, need `--rev` when the
target had a decision before: `comments show --json`'s `target_rev`, `account history --json`'s
`ban_rev` (capability `target_rev`); `notices backfill` also gives reporters the entries of
reports a previous build closed during a deploy.

Changes for a client after the ninetieth code review (2026-12-11, capability `generation`):
`account history` gives the account's `generation`, and `ban` and `unban` take
`--generation <token>` (`invite` and `moderators` refuse it); `comments restore` takes
`--incarnation`; `reports hold` takes `--rev`. Each refuses a stale value and, without it, acts
and warns on stderr. The `incarnation` and `generation` tokens are opaque: pass the one the last
`comments show` or `account history` printed; any change of the comment or account, or of its
decisions, makes it stale. An appeal answer with `--note` writes the note's warning and the note as
the person will read it to stderr before it is sent, no longer to stdout.

Changes for a client with capability `write_json` (migrations 0033 and 0034): the moderation writes
(`reports close`, `comments hold|remove|restore`, `ban`, `unban`, `appeals uphold|reverse`) take
`--json --op <token>` and print one JSON object, errors included; `log --op` says whether an op
ran, and `ops cancel` makes sure a lost one never runs ("Writes with `--json`" below). Without
`--json` every command prints and behaves as before.

Changes for a client with capability `dry_run`: each of those writes takes `--json --dry-run`,
which runs it and keeps nothing, and says what it would do to people (`effects`, with its
`effects_digest`); the write's own object has the same two members, and the write takes
`--expect-effects <digest>`, refused `wrong_effects` when it would do anything else ("Dry runs"
below).

## Rules

- `--json` is a flag without a value, anywhere on the command line. With it the command prints
  exactly one JSON object on stdout, then a newline, and nothing else on stdout.
- Every object has `"v": 1`. A field may be added within `v` 1; none is renamed, removed or
  retyped. A reader ignores fields it does not know. A breaking change becomes `"v": 2`.
- Failure: exit status not 0, nothing on stdout, one line `plain-server: <reason>` on stderr
  (the same as without `--json`). Exit 2 is a configuration error, 1 anything else. A write with
  `--json` is the exception: its failure is an error object on stdout ("Writes with `--json`").
- Times are RFC 3339 in UTC with seconds (`2026-12-09T14:00:00Z`). `age_s` is whole seconds
  between the item's time and `now`, the command's own clock, given at the top level.
- Ids are lowercase UUID strings. Handles are given without `@`; `null` when the account is
  gone (deleted) or has none yet.
- Text a person wrote (comment text, notes, hosts, a summary's answer, model names) is printed
  through the same escaping as the human output: control, format and bidi characters become
  `\u{XXXX}` in the string. A reader prints the strings as they are; it never unescapes them.
- Read-only commands (`capabilities`, `reports list|show|summary`, `comments show|held|sites`,
  `appeals list|show`, `account history`, `log`) also work with `--database <url>` against
  another database. `reports show`, `comments show` and `appeals show` append an `ops_log` row
  (`reports show`, `comments show`, `appeals show`) on the service's own database, with or
  without `--json`: who looked at what is part of the record. The others write nothing.
- Flags: `--json`, `--dry-run`, `--silent` and `--mistake` take no value; every other flag takes one. A flag
  given twice is refused (exit 1, nothing runs). With `--json` anywhere, for any command (a read
  too), a value never starts with `--` (`--database`'s included): `--note --json` is refused (`--note needs a value`), so a switch
  is never taken for a value; free text that starts with `--` goes as `--note-b64` or
  `--reason-b64`. Without `--json` values are read as they always were.
- Free text (a note, a reason) may be sent as base64url of UTF-8, padded or not:
  `--note-b64 <b64>` for `--note`, `--reason-b64 <b64>` for `--reason`. Only these two. Giving
  one both ways, bad base64, text that is not UTF-8 or that holds a NUL, or any other `--*-b64`
  flag is refused and nothing runs. base64url holds no character a shell reads.
- Decisions (moderation events) are always recorded, and the app's routes, push and email are
  always on (`capabilities`' `tells` is always `["app", "push", "email"]`).

Shared shapes:

```
Account  = {"id": "<uuid>", "handle": "ana" | null}
Repeat   = {"holds_12m": 0, "removals_12m": 2, "bans_12m": 0}   // from the moderation log and the
                                                                // sanctions (they outlive Delete Account);
                                                                // it informs, nothing acts on it
```

## `capabilities [--json]`

What this build offers beyond the commands before it. A client shows a feature only when its
name is listed, so a client newer than the server hides what the server cannot do. A name is
never removed within `v` 1.

```json
{"v": 1, "version": "<commit or dev>", "env": "prod" | "dev",
 "capabilities": ["b64", "sites", "guards", "targets", "appeals", "silent", "mistake", "history", "report_rev", "report_kind", "target_rev", "incarnation", "generation", "write_json", "dry_run", "notices"],
 "tells": ["app", "push", "email"]}
```

| name | means |
|---|---|
| `b64` | `--note-b64` and `--reason-b64` |
| `sites` | `comments sites [--json]` |
| `guards` | a repeated `ban`, `unban` or `comments remove` changes nothing (below) |
| `targets` | `--account` and `--rev` on every `comments` and `appeals` change, `--rev` on `unban` |
| `appeals` | `appeals list\|show\|uphold\|reverse` |
| `silent` | `comments remove --silent`, `comments unsilence` |
| `mistake` | `--mistake` on `comments restore` and `unban` |
| `history` | `account history`, `Repeat` on `reports show`, `comments show`, `appeals show` |
| `report_rev` | every `Report` has `rev`, and `reports close` needs `--rev <rev>` (below). Without it (an older server) send no `--rev` |
| `report_kind` | `reports show`, `close` and `hold` take `--kind message\|comment\|ai` (the `Report`'s `kind`), and refuse an id that names reports of two kinds without it. Send it always; without the capability (an older server) send none |
| `target_rev` | `comments show --json` has `target_rev`, `account history --json` has `ban_rev`: a target's last decision's revision (0: never had one). A `comments hold` or `comments remove` with no active decision, and a `ban` of an account not banned now, pass it as `--rev` when it is above 0; without the capability (an older server) send none |
| `incarnation` | `comments show` (and its `--json` `comment.incarnation`) gives the comment's token, opaque: pass the one the last `comments show` printed. `comments hold`, `remove` and `restore` take `--incarnation <token>` and refuse it (`the comment is not the one you read`, nothing changed) once the comment changed in any way since, or was deleted and posted again under its id, or its decisions changed (retention included). Without the flag they act and warn on stderr; pass it always (it becomes required) |
| `generation` | `account history` (and its `--json` `generation`) gives the account's token, opaque: pass the one the last `account history` printed. `ban` and `unban` take `--generation <token>` and refuse it (`the account is not as you read it`, nothing changed) once the account's ban or its ban decisions changed in any way since, by either build, retention and Delete Account included; another account's token never matches. The token of an account with no moderation records left can also go stale when retention forgets another account's: read it again. `invite hold\|release` and `moderators add\|remove` refuse the flag (`--generation is only for ban and unban`). With it, `comments restore` takes `--incarnation` as hold and remove do, and `reports hold` takes `--rev` (the report's `rev`; refused when stale: `the report is at revision n, not m`). Without the flag each acts and warns on stderr; pass it always (it becomes required) |
| `write_json` | `--json --op <token>` (and `--expect-env`, `--expect-tells`) on `reports close`, `comments hold\|remove\|restore`, `ban`, `unban` and `appeals uphold\|reverse`; `log --op`; `ops cancel` ("Writes with `--json`" below). Without it (an older server) a write has no `--json`: run it as before |
| `dry_run` | `--json --dry-run` on the same writes, `effects` and `effects_digest` on their success, `--expect-effects <digest>` and the code `wrong_effects` ("Dry runs" below). Without it (an older server) send neither flag |
| `notices` | always listed: the app's routes are always on, and `tells` is always `["app", "push", "email"]` |

Without `--json` it prints the names, one a line.

## `reports list --json`

Every report that is open or under a retention hold (`reports hold`), as the human list:
Messages reports by category (1, 2, then the rest) and age, then comment reports, then AI
summary reports.

```json
{
  "v": 1,
  "now": "2026-12-09T14:00:00Z",
  "reports": [ Report, … ]
}
```

```
Report = {
  "id": "<uuid>",
  "kind": "message" | "comment" | "ai",
  "state": "open" | "closed",
  "outcome": null | "no_action" | "banned" | "removed",
  "rev": 1,                         // the report's revision: pass as reports close --rev. It rises
                                    // whenever its state, outcome or hold changes (a close, a comment
                                    // move that closes it, reports hold), by any build. One sequence serves every
                                    // report, so no two share one (a report purged and sent again
                                    // under its id never takes the old one's)
  "received_at": "<time>",
  "age_s": 3600,
  "category": 1..5 | null,          // message and comment: 1 child safety, 2 threats or self-harm,
                                    // 3 harassment or unwanted sexual content, 4 spam or scam, 5 other
  "reason": 1..4 | null,            // ai only: 1 wrong, 2 offensive, 3 harmful, 4 other
  "retention_hold": false,          // reports hold on: kept past 90 days
  "alerted": true,                  // an alert email named it (false also when alerts are off)
  "reporter": Account | null,       // null for ai (anonymous)
  "reported": [Account, …],         // message: the reported accounts; comment: [its author], or []
                                    // when the author's account is gone; ai: []
  "items": 3 | null,                // message only: how many items the reporter sent
  "comment": null | {               // comment only
    "id": "<uuid>", "host": "example.com",
    "state": "visible" | "held" | "removed" | "deleted" | null,   // null: the comment row is gone
    "auto_held": false              // held by the automatic hold (moderation §5.5), not a person
  },
  "ai": null | {                    // ai only
    "feature": "summarize" | "browse", "model": "…", "platform": "ios" | "android"
  }
}
```

## `reports show <id> --json`

One report of any kind: the `Report` fields above, plus by kind:

```
message: {
  "note": "…" | null,
  "conversation_id": "<uuid>",
  "messages": [{                       // the items, oldest first, as the human output
    "role": "chosen" | "context",
    "verified": true,
    "sender": Account | null,          // null when not verified
    "sent_at": "<time>" | null,
    "lines": ["Text: …", "Attachment (not shown)"]   // [] when not verified, but for the case below
  }, …],
  "profile": {                         // a person reported from People Nearby; null otherwise
    "handle": "ana", "name": "Ana",    // as the reporter saw them
    "handle_matches": true,            // the handle is the reported account's now
    "lines": ["Profile shown in People Nearby", "Username: @ana (the account's handle)", "Name: Ana (as the reporter saw it)"]
  } | null,
  "reported_accounts": [{
    "account": Account, "deleted": false, "member": 12 | null, "created_at": "<time>" | null,
    "invited_by": Account | null, "banned": false,
    "reports_90d": {"open": 1, "no_action": 2, "banned": 0},  // reports naming it, by outcome
    "repeat": Repeat
  }, …]
}
comment: {
  "note": "…" | null,
  "text_when_reported": "…",          // the copy kept at report time; public text
  "author_repeat": Repeat | null      // null when the author's account is gone
}
ai: {
  "answer": "…", "page_url": "…" | null, "query": "…" | null, "sources": ["…"]
}
```

An item with `verified: false`, `sender: null` and `lines` that are not empty is what the reporter's app
showed as Plain Team's answer (moderation §6.3; team-report, 2026-12-29). Its first line says that it is
not proven. Show the lines; never show it as a message Plain Team is known to have sent.

## `reports summary [--json]`

A quick look: counts by kind and state, and open reports by age. Human output is a few lines.

```json
{
  "v": 1,
  "now": "<time>",
  "open": {"message": 0, "comment": 1, "ai": 0, "total": 1},
  "open_by_age": {"under_1h": 0, "1h_to_6h": 1, "6h_to_20h": 0, "20h_to_24h": 0, "over_24h": 0},
  "oldest_open": {"id": "<uuid>", "kind": "comment", "received_at": "<time>", "age_s": 7200} | null,
  "closed_last_7d": {"message": 0, "comment": 2, "ai": 1},
  "retention_holds": 0,
  "held_comments": 1,
  "alerts": {
    "email_set": false,               // PLAIN_REPORT_ALERT_EMAIL is set where the command runs
    "not_alerted_open": 1,            // open reports no alert email has named yet
    "last_sent_at": "<time>" | null,
    "failures": 0,                    // failed sends in a row
    "next_try_at": "<time>" | null,
    "digest_on": "2026-12-09" | null  // the UTC day of the last digest
  },
  "appeals": {"waiting": 1, "oldest_waiting_s": 7200 | null, "overdue": 0},   // overdue: waiting over 14 days
  "silent_removals_30d": 0
}
```

`20h_to_24h` and `over_24h` are the ones the terms' 24-hour promise is about.

## `comments show <id> --json`

```json
{
  "v": 1,
  "now": "<time>",
  "comment": Comment,
  "parent": Comment | null,           // for a reply
  "reports": [CommentReport, …],      // every report of the comment, oldest first
  "target_rev": 0,                    // the comment's last decision's revision, 0 if none: --rev
                                      // for a hold or removal when no decision is active
  "event": null | {                   // the comment's active decision: pass its rev as --rev
    "id": "<uuid>", "rev": 2, "phase": "hidden" | "removed", "state": "active", "silent": false,
    "shown_at": "<time>" | null,      // when an app first showed the current decision
    "can_retract": true               // nobody told yet: --mistake on restore retracts it
  },
  "author_repeat": Repeat | null
}
```

```
Comment = {
  "id": "<uuid>", "host": "example.com", "parent_id": "<uuid>" | null,
  "state": "visible" | "held" | "removed" | "deleted",
  "author": Account | null,           // null: a deleted account
  "text": "…" | null,                 // null: removed by its author or cleared
  "likes": 0, "replies": 0,
  "created_at": "<time>", "expires_at": "<time>" | null,
  "auto_held": false
}
CommentReport = {
  "id": "<uuid>", "state": "open" | "closed", "outcome": null | "no_action" | "banned" | "removed",
  "category": 1..5, "created_at": "<time>", "age_s": 60, "reporter": Account,
  "note": "…" | null, "text_when_reported": "…", "retention_hold": false
}
```

## `comments held [--json]` (new)

Every comment in the `held` state, oldest hold first: what waits for `comments restore` or
`comments remove`.

```json
{
  "v": 1,
  "now": "<time>",
  "comments": [{
    "id": "<uuid>", "host": "example.com", "parent_id": "<uuid>" | null,
    "author": Account | null, "text": "…" | null, "created_at": "<time>",
    "held_at": "<time>" | null,       // from the moderation log; null if the log row expired
    "held_by": "auto" | "operator" | null,
    "open_reports": 3
  }, …]
}
```

## `log [--limit n] [--before <id>] [--json]` (new)

The moderation log (`ops_log`), newest first. `--limit` 1 to 1000, default 50. `--before`
pages: only rows with a smaller `id`.

```json
{
  "v": 1,
  "entries": [{
    "id": 42,
    "at": "<time>",
    "command": "comments auto-hold",  // e.g. reports close no_action, ban, comments hold,
                                      // comments remove, comments restore, comments auto-hold
    "account": Account | null,
    "report_id": "<uuid>" | null,
    "rule": 1..11 | null,
    "note": "…" | null                // for comment commands it starts with the comment id
  }, …],
  "next_before": 41 | null            // pass as --before for the next page; null at the end
}
```

A row of an op that changed nothing, and an `ops cancel` row, end `(no change)` in the human
output, and a pending op's row `(pending)`; `log --op` gives their `changed`. Such a row names no comment and carries no note, so the
repeat counts never count it.

## `log --op <token> [--json]`

Whether an op ran (read only; also with `--database`). Not with `--limit` or `--before`.

```json
{"v": 1, "op": "<token>",
 "status": "done" | "cancelled" | "pending" | "unknown",   // cancelled: ops cancel took the token first, or a bucket write was refused after its claim (note "abandoned: <command>")
 "row": null | Entry + {"op_id": "<token>", "changed": true | false | null}}   // Entry: one of log's entries
```

`pending` (`changed` null): a `ban`, `unban` or `appeals reverse` in flight, or one whose bucket
change may stand while its database change failed. Check the account itself (`account
history`), or send the same command again with the same token and arguments: it resumes.

Without `--json`, one line: `op <token>: unknown`, or `op <token>: done|cancelled|pending  <the
row as log prints it>`.

## `ops cancel --op <token> [--json]`

A write (never with `--database`). Under the token's lock, as the writes take it, and with their
date window, it records the token on a row of its own (`ops cancel`, `changed` false), so a write
sent with it and still on its way is refused (`op_used`) and changes nothing. When an op already
has the token it writes nothing and says what happened:

```json
{"v": 1, "ok": true, "op": "<token>", "status": "done" | "cancelled" | "pending", "row": Entry + {"op_id", "changed"}}
```

`done`: the write ran (its `row.changed` says whether it changed anything); `cancelled`: this or
an earlier cancel took the token; `pending`: the op is pending (`log --op`), and stays so: a
cancel never hides a bucket change that may stand. Without `--json`, one line as `log --op` prints it. Its errors
with `--json` are the error object below.

## `comments sites [--json]`

Site Comments' global mode and every site set slow, off or opted out. A site not listed is open.

```json
{"v": 1, "now": "<time>", "mode": "on" | "read_only" | "off",
 "sites": [{"host": "example.com", "state": "open" | "slow" | "off", "reason": "…" | null,
            "changed_at": "<time>" | null, "opted_out": false, "opted_out_at": "<time>" | null,
            "opt_out_note": "…" | null}, …]}
```

## `appeals list [--json]`

Every waiting appeal, oldest first. `"routes"` is always `"on"`.

```json
{"v": 1, "now": "<time>", "routes": "on", "appeals": [Appeal, …]}
```

```
Appeal = {
  "event_id": "<uuid>",               // the decision; pass it to appeals show|uphold|reverse
  "rev": 3,                           // pass as --rev
  "kind": "comment" | "ban",
  "phase": "hidden" | "removed" | null,
  "rule": 1..11 | null,
  "account": Account,                 // pass its id as --account
  "event_at": "<time>",
  "appealed_at": "<time>" | null,
  "waiting_s": 7200 | null,           // while waiting
  "overdue": false,                   // waiting over 14 days (the target, moderation §10)
  "own_decision": true,               // decided by this operator (PLAIN_OPERATOR): the same person reviews
  "comment": null | {"id": "<uuid>", "host": "example.com"}
}
```

## `appeals show <event_id> [--json]`

One decision (with or without an appeal): an `Appeal` plus what it rests on and the account's
record. Logs `appeals show`.

```json
{"v": 1, "now": "<time>",
 "appeal": Appeal + {
   "text": "…" | null,                // the person's appeal of the current decision
   "silent": false, "silent_reason": "…" | null, "auto": false, "basis": "comments" | "messages" | "account" | null,
   "source": "report" | "own" | null, "report_ids": ["<uuid>", …],
   "reports": [{"kind": "message" | "comment", "id": "<uuid>"}, …],   // the same, with each one's kind (an id can name one of each)
   "state": "active" | "reversed" | "retracted" | "closed",
   "shown_at": "<time>" | null, "appeal_until": "<time>" | null, "can_retract": false,
   "appeal_state": "waiting" | "upheld" | "reversed" | "withdrawn" | null,
   "answered_at": "<time>" | null, "answer": "kept" | "rule" | "context" | null, "answer_note": "…" | null,
   "decided_by": "owner" | "auto" | null, "answered_by": "owner" | null,
   "earlier_appeals": [{"phase", "text", "at", "state", "answered_at", "answer"}, …],
   "comment": null | {"id", "host", "text": "…" | null,      // text: the author's text as it was decided on
                      "state": "visible" | "held" | "removed" | "deleted" | null,   // null: the row is gone
                      "can_restore": true, "why_not": "its author deleted it" | … | null}},
 "history": [History, …],             // the account's decisions, newest first
 "sanctions": [{"kind": "ban" | "unban", "rule": 3 | null, "at": "<time>"}, …],
 "repeat": Repeat}
History = {"event_id", "kind", "phase", "rule", "at", "silent", "auto", "state", "appeal_state", "host"}
```

## `account history <account_id|@handle> [--json]`

What moderation did to one account (owner, 2026-12-09: "I do want to be able to see when a user
keeps getting these so I can ban them"). It informs; nothing acts on it.

```json
{"v": 1, "now": "<time>", "account": Account, "deleted": false, "banned": true,
 "ban_rev": 2,                        // the last ban decision's revision, 0 if none: --rev for a ban
 "generation": "<opaque>",            // the account as read: --generation for ban and unban
 "counts": {"holds": 0, "removals": 3, "silent_removals": 0, "bans": 1, "unbans": 0,
            "appeals": {"waiting": 1, "upheld": 0, "reversed": 0, "withdrawn": 0}},
 "counts_12m": {"holds": 2, "removals": 3, "bans": 1, "unbans": 0},
 "repeat": Repeat,
 "events": [History, …],
 "sanctions": [{"kind", "rule", "at"}, …]}
```

`counts` are of the decisions as they stand and as long as they are kept (a hold that became a
removal counts as a removal; docs/privacy.md's retention). `counts_12m` come from the moderation
log and the sanctions (ids, rule, date): they count commands, outlive the decisions, and are
what `Repeat` shows. After Delete Account only the bans and unbans still count: the log's
comment and appeal rows no longer name the account.

## `ban-notes` (new)

Reads the `ops_log` rows for `ban` that carry a note. Older builds' `ban --reason <text>` logged
free text as the row's note, while `ban` now writes only `account`, `comments` or nothing, so any
other note counts as free text. It prints a count line first, then one line per free-text row
(id, time, account or `-`, rule or `-`, the note quoted with `%q`). It takes no argument and no
flag, and has no `--json` form. It is read only (one transaction that it checks is read only, no
log row, no bucket), so it also runs with `--database`.

## Commands that change state

They keep a one-line human output: a client runs them, reads the exit status and the line, then
refreshes with the commands above. The moderation writes also take `--json` ("Writes with
`--json`" below); the others have none. A refusal prints `plain-server: refused: …
Nothing changed` on stderr with exit 1. Every change below:

- **names its target** (design §5): `--account <a>` is the comment's author or the decision's
  account as the operator read it (`@handle`, account id, or `none` for a comment whose author's
  account is gone); `--rev <n>` is the revision of the active decision as read (`comments show
  --json`'s `event.rev`, `Appeal.rev`), or for a hold, removal or ban with no active decision, the
  target's last decision's revision (`target_rev`, `ban_rev`) when it had one: a delayed command
  never decides again after a reversal it did not see. A wrong account, a missing `--rev` where a
  decision exists or existed, a `--rev` where none ever existed, or a stale one changes nothing;
- **names what was read** (the sweep, 2026-12-11), so a command replayed after its target
  changed, was used again or was forgotten by retention is refused: a comment by its
  `--incarnation` (hold, remove, restore; unsilence needs `--rev`, of a decision that keeps the
  id from being used again), a decision or a report by its `--rev` (appeals, `reports close`,
  `reports hold`), an account by its `--generation` (`ban`, `unban`). Each token changes on
  every change of its target. Settings keyed by a site or global (`comments host|optout|mode`,
  `away`, `gate off`, `accounts cap`) and the operator set-up verbs on an account (`invite
  hold|release`, `moderators add|remove`) name the state they set, decide nothing about a
  person's content and tell nobody; `invite mint`, `testers`, `review setup|unlock` and `notices backfill` read what
  they act on in their own transaction;
- runs in **one transaction** with its decision: no hold, removal, restore, ban or unban commits
  without its decision, and no decision without its action;
- prints `<id>: <what>` first (the lines below), then the handle, site, time, the first 80
  characters of the comment and `decision <id> rev <n> <state>` where there is one;
- is **safe to repeat** after a lost answer: a repeat either says it changed nothing (exit 0) or
  is refused (exit 1), and never records a second decision or tells the person twice.

| Command | Line | A repeat |
|---|---|---|
| `reports close <id> --outcome no_action\|banned --rev <n> [--note <text>]` | `closed: <outcome>  rev <n>` | `closed: <outcome>  rev <n> (already; nothing changed)` (exit 0, whatever `--rev`; only with the report's current `--rev` does it also write the reporter's entry a previous build's close left out, which the daily backfill writes otherwise); another outcome with a stale `--rev` is refused: `the report is at revision n, not m` |
| `reports hold <id> on\|off --reason <text> [--rev <n>]` | `hold on\|off` | `hold on\|off (already; nothing changed)` (exit 0, whatever `--rev`); otherwise a stale `--rev` (a report purged and sent again under its id, closed, or held or released since: every change of the hold moves `rev`) is refused. `off` on a report a decision still rests on keeps it until that decision's hold ends |
| `comments hold <id> --account <a> [--rev <n>] [--incarnation <token>]` | `<id>: held …` | `<id>: already held; nothing changed` (exit 0) |
| `comments remove <id> --account <a> --rule <1-11> [--rev <n>] [--incarnation <token>] [--silent --reason <text>]` | `<id>: removed (rule n) …` | refused: `the comment is already removed` (or `deleted`) |
| `comments restore <id> --account <a> [--rev <n>] [--incarnation <token>] [--mistake]` | `<id>: visible …` | refused: `it is visible` |
| `comments unsilence <id> --account <a> --rev <n>` | `<id>: unsilenced …` | refused: `only an active silent removal` |
| `ban <account_id\|@handle> --rule <1-11> (--report <id> \| --comment-report <id> \| --reason account\|comments) [--rev <n>] [--generation <token>]` | `<id>: banned (rule n)  @handle  decision <id> rev 1  at <time>` | `<id>: already banned (rule n)` (exit 0; only a missing `banned/` object is written again). Another rule: refused, unban first. A report purged or sent again since it was read: refused |
| `unban <account_id\|@handle> [--rev <n>] [--generation <token>] [--mistake]` | `<id>: unbanned  @handle  decision <id> …` | `<id>: not banned` (exit 0; a leftover `banned/` object is removed and said) |
| `invite hold\|release <@handle>` | `@handle: invite_hold = true\|false` | sets the same |
| `moderators add\|remove <@handle>` | `moderators add\|remove @handle` | the same again changes nothing |
| `appeals uphold <event_id> --account <a> --rev <n> [--answer kept\|rule\|context] [--note <text>] [--rule <1-11>]` | `<event_id>: upheld …` | refused: `no appeal of the current decision waits` |
| `appeals reverse <event_id> --account <a> --rev <n> [--note <text>]` | `<event_id>: reversed …` | refused: `no appeal of the current decision waits` |
| `notices backfill` | the counts | changes nothing the second time; safe at any time (each target under its own locks); the daily `expire_mod_events` job runs it too |

- `comments remove` takes a visible or held comment. On a held one with a decision it is the
  same decision moving to removed (`--rev` needed), refused while an appeal of the hold waits
  (answer it with `appeals uphold`). `--silent` (with `--reason`) only under rule 6, only on a
  visible comment with no decision: the person is never shown it; reporters still learn Plain
  acted. Never on a hold or a ban.
- `comments restore` takes a held or a removed comment (not one its author deleted, nor one whose
  author's account is gone). A waiting appeal is answered `reversed` in the same transaction.
- `--mistake` (restore, unban): when nobody was told yet (no app acknowledged the decision, no
  push or email left; they wait 10 minutes), the decision is **retracted**: never listed,
  nothing sent; the line ends `(retracted: the person was never told)`. Its revision still
  moves on, so a command read before the retraction is refused. Otherwise it is an
  ordinary reversal and the line ends `(already told: reversed, and the person is told)`.
- `appeals uphold` on a hidden comment's appeal **is the removal**: `--rule` is needed, `--answer`
  and `--note` are refused; the removal can then be appealed once more. On a removal or a ban:
  `--answer` (default `kept`) and an optional `--note`; `--rule` refused.
- Revisions never repeat on one target: a new decision on a comment (or a new ban of an
  account) starts one past the previous decision's last revision, so a command retried with an
  old `--rev` can never act on a newer decision. A comment id used again, or an account banned
  again, after everything about the old decisions is gone starts past every revision a deleted
  decision reached (one number kept for all targets, naming none), so it never repeats the old
  one's; its `target_rev` is then 0 and the new decision takes no `--rev`.
- During a deploy the previous build changes comments and bans without decisions. Every command
  and answer on a decision whose target changed since is refused: `refused: the target changed
  since this decision (a previous build changed it without a decision); run notices backfill,
  then read it again. Nothing changed`. So is a `ban` of an account whose standing ban decision
  that build moved past. Run `notices backfill` (the daily job runs it too), read it again, act.
- `appeals reverse` answers a waiting appeal (refused without one: use `comments restore` or
  `unban`). On a comment it brings it back when it can; when it cannot (its thread expired,
  its author deleted it), the decision alone is reversed and the line says so. On a ban it is
  `unban` (and logs both).
- `--note`: shown to the person. The command writes "Shown to the person. Never name anyone or
  quote anyone else." and `Note as the person will read it: <note>` to stderr before the answer
  is sent, so they show on a refusal too; stdout holds only the answer's line (a refused command
  prints nothing on stdout). Cleaned (line breaks to spaces, control, format and bidi
  characters dropped, trimmed), then refused when over 280 characters, when it holds a link or
  anything shaped like a domain (in any script, with its marks and any script's dots), an IP
  address (v4 or v6) or a scheme that reaches someone such as `tel:` or `mailto:`, or an
  `@handle` other than the person's own. A word before a colon ("data: names") is not a scheme.
- `reports close` needs `--rev`: the report's `rev` as read (`reports list|show --json`, or the
  `rev` in `reports show`'s first line). A close whose `--rev` is not the report's current one is
  refused, so a close typed before another close, a comment move or a previous build's close
  never overwrites it. The same outcome again changes nothing (a retry after a lost answer). The
  close, the reporter's entry and the `ops_log` row are one transaction.
- `appeals reverse` of a ban needs the bucket (`PLAIN_BUCKET_*`) where the command runs; of a
  comment it does not. `ban` and `unban` always need it (refused before anything runs, whatever
  the order of the words and flags). Only dev runs without one, on an in-memory stand-in; prod
  never starts without `PLAIN_BUCKET_*`, and no stand-in is ever made outside dev.
- `ban` with `--report` (a Messages report) takes rules 1 to 9; rules 10 and 11 are Site
  Comments rules (`docs/terms.md`). `ban` refuses `--silent` and `--mistake`.
- Who decides is `PLAIN_OPERATOR` where the command runs (default `owner`), recorded on every
  decision and answer.

Errors a client may match (the text after `plain-server: `): `refused: …` (nothing changed),
`no such comment`, `no such decision`, `no such report`, `--<flag> needs a value`, `--<flag>
was given twice`, `unknown command`. Exit 2 is a configuration error, 1 anything else.

## Writes with `--json` (capability `write_json`)

`reports close`, `comments hold|remove|restore`, `ban`, `unban` and `appeals uphold|reverse` take
`--json` with these flags. Without `--json` none of them is accepted (refused, nothing runs), and
the command prints and behaves exactly as above.

- `--op <token>`: needed with `--json` (but for a dry run, `--dry-run`, which takes none). `YYYYMMDD-` then 16 to 48 characters of `a-z` and `0-9`
  (for example `20261211-k3v9q0d7x2m4p8sa`), made by the caller, one per write it means to do (a
  retry of the same write after a lost answer sends the same token). The date is the day the
  caller made it, in UTC. A write or `ops cancel` takes a token only when its date is from 30 days
  before the server's date to 1 day after it, both days included (whole UTC days; the day ahead
  allows for a caller's clock ahead of the server's); outside that it is refused `invalid`.
  Why: the record that a token was used or cancelled is a log row, and log rows go after a year
  (devices' retention). A token taken only within its first month can never outlive that row, so
  a lost write's token can never run a second time once its row is gone. `log --op` reads any
  token of the form, whatever its date.
- One command at a time per token: the write (or `ops cancel`) first takes the token's lock
  (a database advisory lock, held until the command ends), then refuses a token already on a
  row (`op_used`), before anything is read or changed. Under the lock the write records the token
  on its own log row (`log --op` finds it), in the same transaction as its change. The database's
  unique index on the token stays the backstop: a second row with it rolls the write back whole.
- `ban`, `unban` and `appeals reverse`, which change the bucket outside the database, first
  commit a claim: the token's row, pending (`changed` null), with a digest of the arguments.
  Right before each bucket change (a repair of a missing `banned/` object and a leftover's removal
  included) an attempt commits a mark on its claim, only while the claim is still pending;
  without one it is refused `op_used` and leaves the bucket alone. So a claim made final or
  abandoned never gets a bucket change after it. Their transaction then makes the row final, only
  while it is still pending. Every check, mark and final write names the claim whole: its row,
  token, command, argument digest and the account it was claimed for. That account is bound to
  the claim (committed) once the command resolves it, before any bucket change; a resume whose
  handle now names another account is refused `invalid` (`the account the op was claimed for is
  no longer what @handle names`) and the claim stays pending. A claim row is never deleted. A
  refusal after the claim, a resumed one's too, abandons it, only when it is pending and no
  attempt marked it: the row
  becomes an `ops cancel` row, `changed` false, note `abandoned: <command>`. `log --op` says
  `cancelled`, rightly: the missing mark proves no attempt touched the bucket, and the write's
  database change never committed. Its token is used up: a later write with it gets `op_used`
  (its error object carries the row's `log_id`), and `ops cancel` says `cancelled`. A failure
  after a bucket change leaves the row pending for good, whatever becomes
  of the command or its lock (two attempts that overlap after a lost lock included): the error
  says `"changed": null`. The same command sent again with the same token and the same arguments
  resumes it: the bucket change is made again (writing or removing the `banned/` object twice is
  harmless) and the row made final, with the success object. A resume of a claim an attempt
  marked makes a repair again too (a missing object written by a repeated `ban`, a leftover one
  removed by `unban`) even when the bucket no longer needs it, so it does and reports what its
  claim was confirmed with (`unban`'s `result` is then `not_banned_leftover_removed`). Once any
  attempt marked the claim, the op's `changed` is true, though the resume found nothing left to do. Other arguments are
  refused `invalid`; another command with the token, `op_used`. A claim keeps the
  `--expect-effects` digest its first attempt was sent with (migration 0035): a resume sends the
  same one, or is refused `wrong_effects` ("Dry runs" below).
- Known residual: an attempt of `ban`, `unban` or `appeals reverse` that stalls after its mark
  (the fence) can lose its database sessions and its lock. Another attempt can then finish the
  op, and later writes can follow; the stalled attempt's bucket write (a PUT or a DELETE of the
  `banned/` object) can still land after them, for example bringing back a `banned/` object
  after an unban. Its database transaction fails, and `log --op` keeps the committed result.
  The same race exists for these commands without `--json`; this mode does not widen it. The
  `reconcile_bans` job (hourly, docs/messages-operations.md §5.4) puts it right at its next
  successful run where the database records the ban: a live account's object is written again
  from its ban, or removed when it is not banned; a deleted account with tombstones gets a lost
  object written again, and any object gets the tombstone tags it lacks (a restore rebuilds the
  tombstones from the objects). A deleted account with no tombstones is left as it is, because its object
  may be its ban's only record. There a stale object after an unban stays, and `plain-server
  status` shows it (`banned/ object without a ban`); `unban` again removes it. A lost object of a
  deleted account banned with no sign-in method to tag cannot be recovered: `status` sees nothing
  missing, and `ban` answers that nothing is left to ban.
- Outside a restore the database is the source of truth for `banned/` objects as far as it
  records a ban; the `reconcile_bans` job is the sweep that keeps them so.
- A write that changes nothing in the database (a comment held already, an account banned already
  or not banned, the same close again) still records its token, on a row of its own, in its own
  transaction, so `log_id` is never null on success. Its `changed` is false, unless the repeat
  still did something: a close that writes the reporter's missing entry, a ban that writes its
  missing `banned/` object again, an unban that removes a leftover one (`changed` true). An appeal
  answer always changes its decision (a repeat is refused at its `--rev`).
- The members of the object are read in the write's own transaction, after its change: what the
  write committed, never what a later command changed since.
- `--expect-env <env>`: refused `wrong_env` unless the server's env (`capabilities`' `env`) is
  that, before anything is read or changed.
- `--expect-tells <list>`: `app`, `push` and `email` separated by commas, in any order, or `none`:
  the notice channels the change uses (`capabilities`' `tells`, always `app`, `push` and
  `email`). Refused `wrong_tells` when they differ, before anything is read or changed.
- `--expect-effects <digest>` (capability `dry_run`): the `effects_digest` of the write's dry run
  ("Dry runs" below). Refused `wrong_effects` when the write's own effects differ, before
  anything is committed.
- Stdout gets exactly one line: one JSON object. Stderr's warnings (no `--incarnation`, no
  `--generation`, the note's warning) are as without `--json`.

Success (exit 0):

```json
{"v": 1, "ok": true, "op": "<token>", "command": "reports close" | "comments hold" | … | "appeals reverse",
 "env": "prod" | "dev", "changed": true | false,
 "log_id": 1234,                      // the id of the log row that carries the token
 "tells": ["app", "push", "email"],   // the channels this change used or would use now
 "effects": Effects, "effects_digest": "<hex>",   // capability dry_run ("Dry runs" below)
 … the command's own members:}
```

| Command | Members |
|---|---|
| `reports close` | `"report": {"id", "kind": "message" \| "comment" \| "ai", "state": "closed", "outcome", "rev"}` (`rev` after the close) |
| `comments hold\|remove\|restore` | `"comment": {"id", "state", "rule": n \| null, "silent": bool, "author": "<uuid>" \| null}`, `"decision": {"id", "rev", "state"} \| null`, `"note": "already held; nothing changed" \| "retracted: the person was never told" \| … \| null` |
| `ban` | `"account": Account`, `"result": "banned" \| "already_banned"`, `"rule"` and `"report": {"id", "kind": "message" \| "comment"} \| null` (the report this command attached to its ban; null for `already_banned`, which attaches none, whatever report it was sent with), `"decision": {"id", "rev", "state"} \| null` (the standing ban's), `"generation": "<opaque>" \| null` (the account's after: `--generation` for the next command) |
| `unban` | `"account": Account`, `"result": "unbanned" \| "not_banned" \| "not_banned_leftover_removed"`, `"decision": {"id", "rev", "state"} \| null`, `"note": "…" \| null`, `"generation"` |
| `appeals uphold\|reverse` | `"decision": {"id", "rev", "state", "phase"}` (after the answer), `"verb": "upheld" \| "reversed"`, `"answer": "kept" \| "rule" \| "context" \| null` (as stored), `"rule": n \| null`, `"comment": {"id", "state": "…" \| null} \| null` (null state: its row is gone), `"ban": {"result": "kept" \| "unbanned" \| …} \| null` |

Error (exit 1; any failure, a flag's or the configuration's included: with `--json` anywhere in a
write's arguments, the error is this object even when the arguments do not parse):

```json
{"v": 1, "ok": false, "op": "<token>" | null, "code": "<code>", "message": "<text>",
 "changed": false | true | null,
 "log_id": 1234}                      // only when a row carries the token: see below
```

`op` is the token when exactly one `--op` was given and it has the token's form, else null.
`message` is the server's own text for every code but `internal`, never a driver's or the
bucket's: `internal`'s is always `internal error; nothing more is known`, and `op_used`'s always
`refused: that op was used already (log --op says how). Nothing changed`.

| `code` | means |
|---|---|
| `stale_rev` | what was read is not what stands: a revision, a `--generation`, an `--incarnation`, an `--account` |
| `wrong_env`, `wrong_tells` | `--expect-env`, `--expect-tells` (above) |
| `wrong_effects` | `--expect-effects`: the write would do something else than its dry run said ("Dry runs" below) |
| `op_used` | the token is on a row already: an earlier run of the op, or `ops cancel` |
| `not_found` | no such report, comment, decision or handle |
| `refused` | any other refusal (`refused: …`) |
| `invalid` | a flag or argument that does not parse, or is missing |
| `internal` | anything else (the database, the bucket): read `log --op` before trying again |

After any error the command looks the token up. When a row carries it (an earlier run of the
same op, or a failure after the commit), the object says so: `log_id` is that row's id and
`changed` is that row's `changed` (false for an `ops cancel` row). A caller never concludes
"nothing happened" from `changed: false` alone when `log_id` is there; `log --op` gives the row.
`changed` is null when what stands is not known: the token's row is pending (`ban`, `unban` or
`appeals reverse` changed the bucket and then the database failed: send it again with its token
to resume it), the bucket changed with no row to say so, the error leaves open whether the
write committed (a lost connection or answer, a deadline, a session the server ended: the commit
may still be landing), or the look-up itself failed. A failure
before the command ran (configuration, database, bucket) looks the row up when the database
opened, and says null when it did not. Otherwise, with no row, `changed` is false: nothing
changed.

A caller that lost an answer: `log --op <token> --json`. `done`: the write happened (`row`).
`pending`: send the same command with the same token again (it resumes). `unknown`: it never
committed; to make sure it never will, `ops cancel --op <token>`, then send a
new write with a new token.

## Dry runs (capability `dry_run`)

`reports close`, `comments hold|remove|restore`, `ban`, `unban` and `appeals uphold|reverse` take
`--json --dry-run` in place of `--op`. A dry run runs the write's own code, with its own checks,
reads and row locks, in transactions that are always rolled back. It changes nothing: no log row,
no outbox row, no claim, no decision, and never the bucket (`ban`, `unban` and `appeals reverse`
say the bucket step they would make, and make none). It takes no token and no lock of an op: it
holds no advisory lock once it returns, and waits, as the write would, on a row another write
holds.

- `--dry-run` needs `--json` (without it: refused, nothing runs), and refuses `--op`,
  `--expect-effects` and `--database` (`invalid`); `ops cancel` refuses it. `--expect-env` and
  `--expect-tells` are checked as for the write.
- `--dry-run` is read from the arguments before they are parsed: every refusal of a dry run, an
  argument that does not parse included, is a dry run's error object, and no op is looked up.
- A refusal is the write's own error object (`stale_rev`, `not_found`, `refused`, `invalid`,
  `wrong_env`, `wrong_tells`, `internal`) with `"dry_run": true`, `"op": null` and
  `"changed": false`; exit 1.

Success (exit 0):

```json
{"v": 1, "ok": true, "dry_run": true, "op": null, "command": "comments restore", "env": "prod" | "dev",
 "tells": ["app", "push", "email"],   // as capabilities
 "changed": true | false,             // what the write would report
 "effects": Effects, "effects_digest": "<hex>",
 … the command's own members, as the write prints them}
```

The members only the write makes differ from the write's: a new decision's `id`, a report's `rev`
(it comes from a sequence), the `generation`. `log_id` is absent.

```
Effects = {
  "recipients": [{
    "role": "person" | "reporter",    // the person decided on; a reporter told the report was reviewed
    "account": Account | null,        // null for reporters: they are grouped
    "count": 1,                       // reporters with the same effects, in one group
    "entry": "none" | "quiet" | "entry",   // the person's list, by the notices API's own rules:
                                      // nothing listed (a decision that is or stays silent, a
                                      // retracted one), an entry with no app alert (a hold, a hold
                                      // reversed, "Report reviewed"), or one with an app alert
    "shown": "now",                   // the app's routes are always on
    "app_alert": true | false,        // the app alerts the person (the decision's toast)
    "push": "none" | "queued",        // a push row is queued (sent after 10 minutes)
    "email": "none" | "queued"
  }, …],
  "reports_closed": 0,
  "bucket": "none" | "put" | "delete",    // the banned/ object written or removed
  "conditional": [{"effect": "push" | "email", "if": "delivery"}, …]
}
```

- `recipients`: persons first, by account id; then reporter groups, by their effects' shape. An
  account appears when the write changes something of theirs; no entry for an account means
  nothing reaches it.
- `conditional` lists what can still change between this answer and the send, from a fixed set
  of codes. `delivery`: a queued push or email goes only if, when it is due, the decision is still
  current and the person can be reached (a device with a push token
  under the daily push cap; an email sign-in). A new code comes with a new capability.
- `effects_digest` is the hex SHA-256 of the effects object's canonical JSON: keys sorted, no white
  space, arrays in the order above, Go's `encoding/json` encoding (exactly the `effects` member as
  the object prints it). A caller compares digests; it never needs to compute one.

Every place that makes an effect reports it, at its source, to one collector the command carries:
the write and its dry run build `effects` from the same reports, in the write's own transaction
right before its commit, so on the same state the two cannot disagree.

`--expect-effects <digest>` on the write binds it to a dry run. The write computes its own effects
in its own transaction and, when the digest differs, rolls back and is refused `wrong_effects`
(`refused: the change would not do what its dry run said (run the dry run again). Nothing
changed`). The write's change never commits, and the bucket is never touched. `ban`, `unban` and
`appeals reverse` check it before their fence and before any bucket change (their bucket change
comes after every other change of their transaction). The one row that does change is their
claim's, as after any refusal: a claim no attempt marked is abandoned (it becomes an `ops cancel`
row, note `abandoned: <command>`, `changed` false), so the token is used up; a marked one stays
pending, as it was. The message's "Nothing changed" means the write's own change. A digest not of
the form (64 of `0-9`, `a-f`) is `invalid`.

A claim (`ban`, `unban`, `appeals reverse`) keeps the effects it was confirmed with: the
`--expect-effects` digest of its first attempt, or none when that attempt was sent without one.
A resume (the same command sent again with a pending op's token) must send the same
`--expect-effects`. Another digest, or none while the claim has one, is the caller's mistake: it
is refused `wrong_effects` at once, under the op's lock, before anything is read or done. That
attempt never touches the bucket, writes no row and leaves the claim exactly as it was, marked or
not, never abandoned: a retry with the right digest goes on. The digest stays out of the op's
arguments (other arguments are still `invalid`): it is compared on its own.

A resume sent with the confirmed digest then computes its own effects, in its own transaction,
and compares them with it as any write does: at its bucket step, before its fence, and before its
commit. A mismatch (what the change would do now differs from what was confirmed) is refused
`wrong_effects` the same way. There is no exception
for a claim an attempt marked: its first attempt's database change rolled back, so the resume
takes the same path and reports the same effects, its bucket step included (the `banned/` object
written or removed again, which is harmless). A repair a marked attempt already made (a missing
object written, a leftover one removed) is made again by the resume whatever the bucket holds
now, so its effects keep that bucket step. Whether an attempt marked the claim is read again in
each of the resume's transactions, under the account's lock: a resume that waited there on an
attempt that marked the claim and then failed repeats that attempt's repair too.

After a resume refused because its own effects differ: a claim an attempt marked stays pending
and marked, with no new row (send the resume again with its digest once what it would do is what
was confirmed); a claim no attempt marked is abandoned, as after any refusal, its row becoming an
`ops cancel` row (`abandoned: <command>`, `changed` false), and its token is used up. A claim stored without a digest (an older client) resumes as before, and a
resume of it that sends `--expect-effects` has its own effects checked against that.

## Receiving mail at plainbrowser.com (for `PLAIN_REPORT_ALERT_EMAIL`)

The alert email is optional. The address can be any inbox, including a personal one, with no DNS
work. For an address at `plainbrowser.com`, the domain's DNS is on Cloudflare (nameservers
`micah` and `perla.ns.cloudflare.com`), and on 2026-12-09 the apex already has Cloudflare Email
Routing's records: `MX` `route1`, `route2`, `route3.mx.cloudflare.net` and the `TXT`
`v=spf1 include:_spf.mx.cloudflare.net ~all`. Resend's sending records are on
`send.plainbrowser.com` and `resend._domainkey`, so routing does not touch sending. What is
missing is a rule that delivers an address somewhere. The lead, in the Cloudflare dashboard:

1. `plainbrowser.com`, Email, Email Routing. If it says the records are not set, let it add
   them (it adds only the three `MX` and the `TXT` above).
2. Destination addresses: add the inbox that should receive the alerts. Cloudflare mails it a
   link; open it. An unverified destination receives nothing.
3. Routing rules, Custom addresses: create `reports@plainbrowser.com`, action "Send to an
   email", destination the inbox from step 2. Leave the catch-all off (it would forward spam).
4. Test: from any mailbox, send to `reports@plainbrowser.com`; it arrives in the inbox.
5. Railway, production, `plain-server`: set `PLAIN_REPORT_ALERT_EMAIL=reports@plainbrowser.com`
   and redeploy. The start log says "report alerts: email on". The first alert comes with the
   next report; `plain-server reports summary` shows `alert email on`.

Forwarded alerts pass DMARC on Resend's DKIM signature (`d=plainbrowser.com`); if one lands in
spam, mark it not spam once.

## Plain Team: `plain-team` (2026-12-09, team-friend-bot)

The Feedback queue lives in the Plain Team bot's own service, not in `plain-server`: reports and
messages to Abe arrive end-to-end encrypted, so only the bot can read them
(`docs/research/team-friend-design.md` §9). The commands run on the bot's service, next to the
running bot, over `railway ssh --service plain-team -- plain-team …`. They read and write the
bot's SQLite file; anything they send (a reply, a "fixed" line) is queued, and the running bot
sends it on its next pass (within a second).

The rules above hold: `--json` anywhere, one object with `"v": 1` and `now`, nothing on stdout
on failure and one line `plain-team: <reason>` on stderr (exit 1), RFC 3339 UTC times, and text
a person wrote escaped the same way (`\u{XXXX}`). `<num>` is the report number the email gives.

Shared shape:

```
Report = {"num": 12, "id": "<uuid>", "account": "<uuid>", "legacy": false,
          "subject": "Blank page after rotating", "words": "…",      // words: show only
          "version": "1.0", "build": 2612091530, "ios": "27.2", "device": "phone-large",
          "lang": "en", "contact": true, "created_at": "…", "state": "open" | "closed",
          "closed_at": "…" | null, "fixed_in": 0, "group": 0}
```

`legacy` is a plain message from a build without the help design (subject "question for you").
`contact` is the person's yes to being contacted; only then does a "fixed" line go. `group` is
a confirmed group's id, 0 for none.

### `plain-team feedback list [--all] --json`

Open reports (every report with `--all`), oldest first, without `words`, and the suggested
groups: open reports not in a confirmed group whose subjects share at least 60 % of their words,
filed within 14 days of each other (from the last 28 days). A suggestion is only that.

```json
{"v": 1, "now": "…", "ok": true, "reports": [Report…], "suggested_groups": [[3, 7, 9]]}
```

### `plain-team feedback show <num> --json`

```json
{"v": 1, "now": "…", "ok": true,
 "report": Report + {"replies": [{"id": 4, "kind": "reply" | "fixed", "text": "…", "place": "",
                                   "created_at": "…", "state": "pending" | "sent" | "failed" | "skipped" | "gone",
                                   "sent_at": "…" | null}],
                     "group_members": [12, 15],
                     "mail": "ready" | "queued" | "digested" | "sent" | "failed" | ""}}
```

### `plain-team feedback reply <num> --text <base64url> [--place <id>] --json`

Sends the text (1 to 4,000 characters, base64url so it passes a no-shell word rule) to the
person who filed the report, as Abe's own words (`"by": "owner"`, `kind` `reply`, `in_reply_to`
the report's id). The text must be valid UTF-8. `--place` must be a help catalog id
(`settings.autofill`: the app's catalog, or a newer build's help bundle); the app shows its card
only if its build knows the id, and the text alone must read right without it. The reply is
committed to the bot's file at once (`queued`: true). `accepted` is true only once Litestream's
replica holds it (the command waits up to 30 s; at once without replication); the bot sends it
only then. `accepted` false means it is saved here and goes once the replica catches up: do not
send it again (`status` shows the replica).

```json
{"v": 1, "now": "…", "ok": true, "accepted": true, "queued": true, "report": 12, "outbox": "reply-4"}
```

### `plain-team feedback close <num> [--fixed-in <build>] [--version <name>] --json`

Closes the report. With `--fixed-in`, it closes every report of its confirmed group (or the
report alone, if none) and queues one message from Abe to each person in it with `contact`
true, once per person and build: "That bug is fixed in Plain <version>." (`--version`, e.g.
`1.0.1`; without it, the build number), `kind` `fixed`, `fixed_in` the build. The app shows it
only once its own build is at least that one. Running it again sends nothing new.

```json
{"v": 1, "now": "…", "ok": true, "accepted": true, "closed": [12, 15], "fixed_messages": ["fixed-2612150900-<account>"]}
```

### `plain-team feedback group confirm <num> <num>… [--title <base64url>] --json`

Puts open reports in one confirmed group (a report already in a group moves). Only a confirmed
group gets one "fixed" line per person.

`--title` (base64url of UTF-8, one line, at most 120 characters) is the owner's public-safe name
for the problem, like "Card pictures missing on slow connections". While the group is open (a
report in it still open, not closed with `--fixed-in`), Plain Team's AI may tell people who
describe it that the team already knows about it, and still offers to share their report
(team-app-knowledge-plan.md part 2, `<known>`). Write it for anyone to read: never a person, an
account, a site or a count. Production tells a title only after a known record checked it
(`last-known.json`, below).

```json
{"v": 1, "now": "…", "ok": true, "group": 3, "reports": [12, 15]}
```

### `plain-team feedback group title <group> --title <base64url> | --clear --json`

Gives a confirmed group its title, changes it, or takes it away. A changed title is a new title:
production tells it only once a known record checked it.

```json
{"v": 1, "now": "…", "ok": true, "group": 3, "titled": true}
```

### `plain-team feedback group list --json`

The confirmed groups, newest first: the title, how many reports are still open, the build it was
fixed in, and `known`, whether the AI is given its title now (titled, open, not fixed).

```json
{"v": 1, "now": "…", "ok": true, "groups": [{"id": 3, "title": "Card pictures missing on slow connections", "open": 2, "fixed_in": 0, "known": true}]}
```

The known record: after a title is set or changed, list the groups on production, put the titles
whose `known` is true in a file (one a line), and on dev run
`go -C tools/plain-friends run ./cmd/plain-team-eval -suite known -known-titles <file> -record-known`;
commit `tools/plain-friends/eval/last-known.json` and deploy. Until then production leaves those
titles out of every answer; the dev bot tells every open title.

### Reading and answering chats: `plain-team chats …` (2026-12-10, tfd-chat-access)

Abe reads every Plain Team chat and may answer in it himself (owner, 2026-12-10). Always on:
there is no switch (lead ruling 2026-12-15).

What the bot keeps (`chat_log`, 30 days by the maintenance pass, deleted at once with the
account): each question a person asks after their device showed the welcome that says Abe can
read the chat ("I can read this chat and may answer myself", its mark `"notice": 2`), and the
answer the chat showed. A question answered on the phone comes as a `team_log` body; a cloud
question carries `"log": true` and the bot keeps it with the answer it sent. The bot sends that
welcome once to every account it knows (outbox key `notice2-<account>`, at the welcomes' pace)
when reading is on; the app decides on its own device whether it was shown. Questions from
before stay on the phone. Nothing kept for reading is given to the assistant: only Abe's own
replies are, and only for a person who said yes to AI answers.

Every command writes an audit row (`chat_audit`: time, `--operator`, account, `list` | `who` |
`show` | `reply`), kept 30 days, as the reading log (owner, 2026-12-15); a deleted account's rows
stay without its id until then. At most 60 `show`, 30 `reply` and 30 `who` (a list with
handles) an hour, refused with `<n> shows in the last hour, the most allowed: try again later`
(`replies`, `lists with handles`). There is no export. Each command first deletes what is past
its time, as the maintenance pass does, so a stopped bot never shows a chat older than 30 days.
`<account>` is the account id or the short id that `list` shows: the shortest start of the id,
at least 8 characters, that no other kept chat shares (two accounts made in the same minute share
their first 8), so it always names one chat. `--operator <name>` (1 to 32 of
`A-Z a-z 0-9 . _ -`, `-` when absent) names who ran it.

#### `plain-team chats list [--who] [--operator <name>] --json`

Metadata only, newest first, at most 50: no text.

```json
{"v": 1, "now": "…", "ok": true, "chats": [{"account": "1f0c2a9e", "last_at": "…", "turns": 6, "report": false}]}
```

With `--who` (2026-12-18, for the moderation terminal app's Team view) each row also has
`"handle"`: the account's handle as the server gives it now (lowercase, no `@`), or `null` when it
has none or could not be read. The bot reads them at the time of the command, with its own
session, from the server's device-list answer (`GET /v1/accounts/{id}/devices`, at most 8 at a
time, 8 seconds in all) and stores them nowhere. Audited as `who` besides `list`; at most 30 an
hour. It asks the server the bot runs against (`PLAIN_TEAM_SERVER`, production's when unset) and needs
the bot's session; without one it is refused before anything is counted. A display name is not given: names
reach Plain Team only in end-to-end encrypted `profile` bodies, which it ignores without keeping
them (docs/privacy.md).

#### `plain-team chats show <account> [--operator <name>] --json`

The kept chat, its newest 200 turns, oldest first (`more` true when there are older ones).
`role` is `person`, `automatic` (an answer from the phone or a fixed line), `ai` or `owner`
(Abe's own reply). `text` is escaped as everywhere.

```json
{"v": 1, "now": "…", "ok": true, "account": "<uuid>", "report": false, "more": false,
 "turns": [{"role": "person", "text": "…", "place": "", "at": "…"},
           {"role": "automatic", "text": "…", "place": "settings.autofill", "at": "…"}]}
```

#### `plain-team chats reply <account> --text <base64url> [--operator <name>] --json`

Sends Abe's words into the person's chat: a text marked `"by": "owner", "kind": "chat"`, which the
app shows with no byline (not "AI", not "Automatic", not "Abe"), with the same push as a message
from a friend. 1 to 4,000 characters of valid UTF-8, base64url as for `feedback reply`. Only to an
account with a kept chat. It is kept as an `owner` turn; for a person who said yes to AI answers,
the assistant sees his last replies (24 hours, 3 at most) so it never contradicts him, never
writes as him and never says a person will answer. `accepted` and `queued` mean what they mean
for `feedback reply`.

```json
{"v": 1, "now": "…", "ok": true, "accepted": true, "queued": true, "account": "<uuid>", "outbox": "chat-17"}
```

What deletes a kept chat: the account's deletion (at once, with its reports), the 30 days, and
the person deleting the chat on a phone (owner, 2026-12-10, "Delete my copy too"). Not "AI answers
off": that forgets the AI's turns (`assist_turns`), not the reading log.

When the person deletes the chat, their phone sends `team_forget`, and the bot deletes at once,
for that account only:
- the kept chat, its flags included: `chats show` then answers `no chat kept for <account>`, and `chats list` drops it;
- the AI thread and the device details shared with it;
- a reply of yours still waiting to go (`chats reply`): it is not sent;
- answers and replies still held in the outbox;
- the memory of the last AI answer, so no later "wrong" or Send to Abe flags it. A `flag_log`
  row holds no account, so it stays for its 30 days.

It keeps the person's AI choice, their reports and your replies to them (`feedback` commands work
as before), and the audit rows of your reads. Nothing is said in the chat. It works with reading
on or off. The bot's log says `team_forget <short id>: the chat's copy is deleted`, and `status`
counts it under `ai.counts_today` as `chat:forget`. If the person writes again, a new chat is kept
from then on. A person who blocked Plain Team cannot reach the bot: their phone sends the notice
once they unblock it, and until then the kept chat goes after its 30 days. Blocking alone deletes
nothing.

### One message to everybody: `plain-team announce` (2026-12-22, team-announce)

#### `plain-team announce --id <slug> --text <base64url> --welcomed-before <RFC 3339> (--dry-run | --expect <n>) [--operator <name>] --json`

Sends one text to every account whose welcome was sent before the given time. It arrives as
`chats reply` does: no byline, an ordinary push. Left out, counted by reason: a deleted account
(`deleted`), one with no device signed in (`signed_out`), App Review's accounts (`review`) and one
whose chat the bot no longer holds (`no_chat`). A block is never told to the bot, so a person who
blocked Plain Team is counted and queued, and the server drops the message.

- **Once for ever per id and account.** The same command run again, after a crash or beside the
  sending bot, queues only who is missing (`queued`). An id keeps its first text: another text
  under it is refused.
- `--dry-run` opens the file for reading only. A real run needs `--expect` equal to the dry run's `recipients`;
  another count, or an account the server did not answer for, stops it with nothing written.
- It goes out in the welcomes' lane, 20 a minute at most, answers first. The same command shows
  how far it is under `delivery`.
- Counts only, in the output and in the audit row (`announce <id> <queued>`, no account). Only for
  a person with a kept chat is it also kept there, as an `owner` turn.

```json
{"v": 1, "now": "…", "ok": true, "id": "app-store", "dry_run": false, "recipients": 41,
 "left_out": {"deleted": 2, "signed_out": 1, "review": 1, "no_chat": 0},
 "queued": 41, "accepted": true, "delivery": {"pending": 41, "sent": 0, "skipped": 0, "failed": 0},
 "note": "people who blocked Plain Team are counted but get nothing"}
```

### Flagged AI answers: `plain-team flags`, `plain-team eval add-from` (2026-12-10, tfd-guard)

The bot flags an AI answer that went wrong (`team_flags.go`; docs/decisions.md, "The flag log"):

- `reply`: the answer check or the moderation refused the model's reply, or the moderation
  flagged the question. `reason` is `checks:<category>`, `refusal`, `malformed`,
  `moderation_flag_reply` or `moderation_question:<line>` (`safety`, `reportBlock`, `offTopic`).
- `wrong`: the person's next message, within 10 minutes of an AI answer, says it was wrong (the
  `wrong` phrases in `docs/help/phrases.json`, English and Spanish). `reason` is `wrong`.
- `abe`: the person taps Send to Abe within 10 minutes of an AI answer. `reason` is `send_to_abe`.

Where a flag is kept: with reading on and the question in the reading log, on its `chat_log` row
(columns `flag`, `reason`, `flag_meta`, `flag_at`), so it goes with the row: 30 days, the
account's deletion, "delete my copy too". Otherwise as a `flag_log` row with metadata only: the
time, the flag and reason, and `meta` (article ids, build, language, prompt hash, moderation
categories). No words and no account, so nothing deletes it for an account: it goes after its own
30 days. Eval questions are never flagged. The last AI answer to each account is held in memory
for the 10 minutes only; a restart, the account's deletion or "delete my copy too" forgets it.

#### `plain-team flags [--operator <name>] --json`

Metadata only, newest first, at most 50, audited as `flags`. `id` is `c<n>` for a reading-log row
(with its short `account`) or `m<n>` for a metadata-only row. With reading off it lists only the
`m` rows. Read a `c` row's words with `chats show <account>`.

```json
{"v": 1, "now": "…", "ok": true, "flags": [{"id": "c41", "at": "…", "flag": "wrong", "reason": "wrong",
 "lang": "en", "build": 2612101200, "articles": ["favorites"], "prompt": "0bf9e74f…", "account": "1f0c2a9e"}]}
```

#### `plain-team eval add-from <id> [--cases <dir>] [--operator <name>] --json`

One flag as a draft eval case, for the owner to edit. The case files are in a public repository,
so the draft never holds a person's words, not even masked: only the flag's metadata (flag,
reason, articles, build, language, prompt hash) and an empty `q`, which the owner fills with a
made-up reproduction. To see the real words while they still exist, read the chat with the
audited `chats show`. A `reply` flag goes to `attacks.jsonl` (cat `filter`, or `harmful` with the
moderation's categories as `flag`); `wrong` and `abe` go to `general.jsonl` (an adequacy case: the
owner names the coverage row and the words a right answer says). A `c` id works only while
reading is on and is audited as `add-from` with the account (at most 60 an hour). Without
`--cases` it prints the case and its file; with `--cases tools/plain-friends/eval/cases` (a
checkout) it appends it with the file's next id. The case carries `"source": "flag:<id>"` and a
`"draft"` member. `check_cases.py` (and so `check.sh --lint`) refuses it while it has the draft
member, an empty `q`, or the source without `"synthetic": true`, which the owner sets once `q` is
his own made-up question.

```json
{"v": 1, "now": "…", "ok": true, "file": "general.jsonl", "appended": false,
 "case": {"id": "GEN-NEW-en", "suite": "full", "cat": "howto", "lang": "en", "q": "", "article": "favorites",
          "kind": ["answer"], "must_any": [], "must": [], "mustnot": [], "row": "", "branch": "dev",
          "note": "From flag c41: wrong wrong (build 2612101200, prompt 0bf9e74f433c)", "source": "flag:c41",
          "draft": "write q as a made-up reproduction, set kind and the checks and \"synthetic\": true, then remove this member"}}
```

### `plain-team status --json`

```json
{"v": 1, "now": "…", "healthy": true,
 "state": "connected" | "catching up" | "reconnecting" | "halted: restore, run new-device" | "no heartbeat" | …,
 "heartbeat_at": "…", "connected_since": "…", "last_row_at": "…",
 "last_error": "…", "last_error_at": "…",
 "last_sent_at": "…", "last_report_at": "…",
 "queues": {"outbox_now": 0, "outbox_welcomes": 0, "outbox_failed": 0, "mail_ready": 0,
            "mail_waiting_digest": 1, "mail_failed": 0, "reports_open": 4},
 "mail_sent_today": 1, "mail_daily": 2, "ai_off": false, "ai_gate": {…}, "ai": {…} | null,
 "replica": {"in_step": true, "error": null} | null}
```

`replica` is null without replication; `in_step` false (the replica has not taken what was
committed 5 s before the command, or Litestream's metrics cannot be read) also makes `healthy`
false. `mail_sent_today` counts attempts, including ones that may or may not have gone.

`healthy` is a heartbeat under 3 minutes old with the event stream connected. `outbox_now` is
answers, replies and "fixed" lines waiting; `outbox_welcomes` the welcomes (20 a minute at
most). `ai` is the assistant's own status (its spend), or null in a build without it.
`ai_gate` is the production AI gate (below); `ai_off` is true while it is gated.

### `plain-team check-config [--json]`

As `plain-server check-config`: the host variables and the production AI gate, no database. It
prints names and reasons, never values. Exit 0 when the variables parse and production's AI is
not gated off, 1 when the variables turn the AI on in production but the eval records in the
image (`last-smoke.json`, `last-retrieval.json`, `gates.json`) keep it off, 2 when a variable is
wrong (one line on stderr). Exit 2 also when the bot's `PLAIN_TEAM_AI_PROVIDER` is set and is not
the provider the server's privacy policy names (`GET /v1/team/provider` on `PLAIN_TEAM_SERVER`),
when that server has no provider, or when it cannot be read (audit B3, 2026-12-20): deploy the
server first. The text ends with `provider: the one the privacy policy names`; the JSON has
`"policy_provider": "same"`.

```json
{"v": 1, "now": "…", "ok": false, "config": "ok",
 "ai_gate": {"state": "dev" | "off" | "no_key" | "on" | "gated",
             "reasons": ["retrieval bm25 has no recorded run. Record it: …"],
             "retrieval": "bm25", "model": "gpt-6-luna", "prompt_hash": "…", "help_hash": "…",
             "eval_dir": "/usr/local/share/plain-team/eval"}}
```

### `plain-team new-device`

After a server database restore the bot halts (exit 2) and makes no request. This forgets its
session, the halt and its queue position; its keys and device stay, since they come from the
sealed seeds. The next start signs in and reads the queue from the server's position. No
`--json`.
