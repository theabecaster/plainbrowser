# Moderation CLI: machine-readable output

Status: 2026-12-09, branch `report-alerts`. The contract between `plain-server` (the
moderation commands, `server/internal/ops`) and the moderation terminal app (lane `mod-tui`),
which runs them over `railway ssh -- plain-server …`. The human output of every command stays
as it was; `--json` is additive.

## Rules

- `--json` is a flag without a value, anywhere on the command line. With it the command prints
  exactly one JSON object on stdout, then a newline, and nothing else on stdout.
- Every object has `"v": 1`. A field may be added within `v` 1; none is renamed, removed or
  retyped. A reader ignores fields it does not know. A breaking change becomes `"v": 2`.
- Failure: exit status not 0, nothing on stdout, one line `plain-server: <reason>` on stderr
  (the same as without `--json`). Exit 2 is a configuration error, 1 anything else.
- Times are RFC 3339 in UTC with seconds (`2026-12-09T14:00:00Z`). `age_s` is whole seconds
  between the item's time and `now`, the command's own clock, given at the top level.
- Ids are lowercase UUID strings. Handles are given without `@`; `null` when the account is
  gone (deleted) or has none yet.
- Text a person wrote (comment text, notes, hosts, a summary's answer, model names) is printed
  through the same escaping as the human output: control, format and bidi characters become
  `\u{XXXX}` in the string. A reader prints the strings as they are; it never unescapes them.
- Read-only commands (`reports list|show|summary`, `comments show|held`, `log`) also work with
  `--database <url>` against another database. `reports show` and `comments show` append an
  `ops_log` row (`reports show`, `comments show`) on the service's own database, with or without
  `--json`: who looked at what is part of the record. The others write nothing.

Shared shapes:

```
Account  = {"id": "<uuid>", "handle": "ana" | null}
```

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
    "lines": ["Text: …", "Attachment (not shown)"]   // [] when not verified
  }, …],
  "reported_accounts": [{
    "account": Account, "deleted": false, "member": 12 | null, "created_at": "<time>" | null,
    "invited_by": Account | null, "banned": false,
    "reports_90d": {"open": 1, "no_action": 2, "banned": 0}   // reports naming it, by outcome
  }, …]
}
comment: {
  "note": "…" | null,
  "text_when_reported": "…"           // the copy kept at report time; public text
}
ai: {
  "answer": "…", "page_url": "…" | null, "query": "…" | null, "sources": ["…"]
}
```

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
  }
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
  "reports": [CommentReport, …]       // every report of the comment, oldest first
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

## Commands that change state

They keep their human output (one line) and have no `--json`: a TUI runs them and reads the exit
status, then refreshes with the commands above.

- `reports close <id> --outcome no_action|banned [--note <text>]`
- `reports hold <id> on|off --reason <text>`
- `comments hold <id>`, `comments remove <id> --rule <1-11>`, `comments restore <id>`
- `ban <account_id|@handle> --rule <1-11> (--report <id> | --comment-report <id> | --reason <text>)`:
  with `--report` (a Messages report) the rule is 1 to 9; rules 10 and 11 are Site Comments
  rules (`docs/terms.md`).
- `unban <account_id>`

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
