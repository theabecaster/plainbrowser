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

### `plain-team feedback group confirm <num> <num>… --json`

Puts open reports in one confirmed group (a report already in a group moves). Only a confirmed
group gets one "fixed" line per person.

```json
{"v": 1, "now": "…", "ok": true, "group": 3, "reports": [12, 15]}
```

### Reading and answering chats: `plain-team chats …` (2026-12-10, tfd-chat-access)

Abe reads every Plain Team chat and may answer in it himself (owner, 2026-12-10). Off by
default: `PLAIN_TEAM_CHAT_READ=on` on the bot's service turns it on, and with it off the bot
keeps nothing and these commands refuse with `reading chats is off (PLAIN_TEAM_CHAT_READ=on turns
it on)`.

What the bot keeps (`chat_log`, 30 days by the maintenance pass, deleted at once with the
account): each question a person asks after their device showed the welcome that says Abe can
read the chat ("I can read this chat and may answer myself", its mark `"notice": 2`), and the
answer the chat showed. A question answered on the phone comes as a `team_log` body; a cloud
question carries `"log": true` and the bot keeps it with the answer it sent. The bot sends that
welcome once to every account it knows (outbox key `notice2-<account>`, at the welcomes' pace)
when reading is on; the app decides on its own device whether it was shown. Questions from
before stay on the phone. Nothing kept for reading is given to the assistant: only Abe's own
replies are, and only for a person who said yes to AI answers.

Every command writes an audit row (`chat_audit`: time, `--operator`, account, `list` | `show` |
`reply`), kept 1 year; a deleted account's rows stay without its id. At most 60 `show` and 30
`reply` an hour, refused with `<n> shows in the last hour, the most allowed: try again later`.
There is no export. Each command first deletes what is past its time, as the maintenance pass
does, so a stopped bot never shows a chat older than 30 days. `<account>` is the account id or the short id (its first 8 characters) that
`list` shows, when only one kept chat starts with it. `--operator <name>` (1 to 32 of
`A-Z a-z 0-9 . _ -`, `-` when absent) names who ran it.

#### `plain-team chats list [--operator <name>] --json`

Metadata only, newest first, at most 50: no text.

```json
{"v": 1, "now": "…", "ok": true, "chats": [{"account": "1f0c2a9e", "last_at": "…", "turns": 6, "report": false}]}
```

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
wrong (one line on stderr).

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
