# Messages: production deploy checklist

Status: 2026-12-05, package 1 of `docs/research/messages-review-2026-12-05.md` (B1, B2); updated
2026-12-06 for round 2's package 1 (B1, N1, N17): the `server-prod` branch, how to promote it
(section 9), and the order (server first, then the client). The server code is ready; this is
what the lead does by hand. Secret values never go in this file, a commit, a log or a chat: set
them in Railway's variables only.

## 1. Railway

- **Project** `plainbrowser-prod`, same workspace and plan as `plainbrowser-dev`. Set the
  usage alert and the hard usage limit (operations 9.1).
- **Service** `plain-server`: GitHub repo, root directory `/server`, watch paths `/server/**`,
  Railpack (`go build -o plain-server ./cmd/plain-server`), one replica. Branch:
  **`server-prod`**, never `messages` or `main` directly. `server-prod` moves only by a
  fast-forward the lead pushes after the checklist in section 9, so `messages`'s day-to-day
  pushes never reach production by themselves. (Dev's service follows `messages`.)
- **Deploy healthcheck path: `/startz`** (Settings, Deploy). It answers 200 only after the
  migrations and startup finished, so a bad build never takes traffic and the last good one
  keeps serving. Timeout: the default 300 s. Change dev's path from `/healthz` to `/startz`
  too.
- **Postgres**: Railway's Postgres template in the same project. Turn on point-in-time
  recovery in its Backups tab (operations 7.1). Note its volume size for
  `PLAIN_DB_VOLUME_BYTES`.
- **Bucket**: a Railway bucket in the same project, like dev's. Its credentials fill the
  `PLAIN_BUCKET_*` variables.
- **Uptime monitor** (operations 9.1): add `https://api.plainbrowser.com/healthz` and
  `https://api.plainbrowser.com/readyz` to the external monitor.

## 2. Variables

By name only. The server refuses to start in prod if a required one is missing, and names it.

| Variable | Value comes from |
|---|---|
| `PLAIN_ENV` | `prod`. Required in every environment |
| `DATABASE_URL` | Reference to the Postgres service's `DATABASE_URL` (private network) |
| `PLAIN_RATE_KEY` | New: `openssl rand -base64 32 \| tr '+/' '-_' \| tr -d '='`. Never dev's |
| `PLAIN_TOMBSTONE_KEY` | New, the same way. Never change it once accounts exist |
| `PLAIN_TRUST_PROXY` | `1` (required: per-address limits behind Railway's edge) |
| `PLAIN_TRUST_CLOUDFLARE` | `1` (the apex comes through the Cloudflare Worker; section 4) |
| `PLAIN_AGENT_ACCOUNT`, `PLAIN_AGENT_SECRET_HASH` | The agents' account, both or neither (§9, "The agents' account"). Unset: its sign-in is off |
| `PLAIN_APPLE_TEAM_ID`, `PLAIN_APPLE_KEY_ID`, `PLAIN_APPLE_PRIVATE_KEY` | Apple Developer, Keys: a new Sign in with Apple key for the prod App ID; the `.p8` text (required) |
| `PLAIN_APNS_KEY_ID`, `PLAIN_APNS_PRIVATE_KEY` | Apple Developer, Keys: an APNs key enabled for production; the `.p8` text (required) |

The `.p8` variables take any of: the file's text as downloaded, the same with its line breaks
written as `\n`, the whole file base64-encoded (`base64 -i AuthKey_XXXX.p8 | tr -d '\n'`), or
the base64 body without the BEGIN and END lines. The ids are 10 uppercase letters and digits.
The server parses both keys before it touches the database (review N1), and names the variable
that is wrong. On 12-06 production logged "apple: key is not PEM": a key that lost its line
breaks. `plain-server check-config` runs that check alone (section 9).
| `PLAIN_BUCKET_ENDPOINT`, `PLAIN_BUCKET_NAME`, `PLAIN_BUCKET_ACCESS_KEY_ID`, `PLAIN_BUCKET_SECRET_ACCESS_KEY`, `PLAIN_BUCKET_REGION`, `PLAIN_BUCKET_PATH_STYLE` | The prod bucket's credentials, as references; region and path style as on dev (required) |
| `PLAIN_RESEND_API_KEY` | New Resend key (section 6) (required) |
| `PLAIN_SUPPORT_EMAIL` | The published support address, as on dev (required) |
| `PLAIN_DB_VOLUME_BYTES` | The Postgres volume size in bytes (required; the `disk` check) |
| `PLAIN_BLOCKED_WORDS` | The Site Comments word list, private: base64 of the gzip of the list (required; section 10). `builtin` runs the public built-in list. Malformed or unset: the deploy stops before migrating |
| `PLAIN_REPORT_ALERT_EMAIL` | Optional. The operator's address for report alerts and the daily digest (moderation §6.1a). Unset: no email, one start log line says so. It must receive mail; see `docs/moderation-cli.md`, "Receiving mail at plainbrowser.com" |
| `PLAIN_OPERATOR` | Optional, for `plain-server` commands: who decides, recorded on every decision and appeal answer (`decided_by`, `answered_by`). Unset: `owner` |
| `GET_PLAIN_URL` | The public TestFlight link (later the App Store link). Unset: `/get` says Plain isn't available yet |
| `RAILWAY_HEALTHCHECK_TIMEOUT_SEC` | Unset (300) |

Leave unset (the prod defaults are right): `PORT` (Railway sets it), `PLAIN_ADDR`,
`PLAIN_HEALTH_ADDR`, `PLAIN_HOST_ROUTING` (on), `PLAIN_API_HOST` (`api.plainbrowser.com`),
`PLAIN_WEB_HOST` (`plainbrowser.com`), `PLAIN_APP_SCHEME`, `PLAIN_APPLE_AUDIENCES`,
`PLAIN_PASSKEY_RP_ID`, `PLAIN_PASSKEY_ORIGIN`, `PLAIN_AASA_APPS` (from the team id),
`PLAIN_APNS_TEAM_ID`, `PLAIN_APNS_TOPIC` (the prod bundle id), `PLAIN_MAIL` (`resend`),
`PLAIN_MAIL_FROM` (`Plain <signin@plainbrowser.com>`), `PLAIN_MAIL_DAILY_BUDGET` (90),
`PLAIN_STORAGE_BUDGET_BYTES` (50 GiB), `PLAIN_HISTORY_READ_ACCOUNT_BYTES` (256 MiB a day),
`PLAIN_HISTORY_READ_TOTAL_BYTES` (4 GiB a day; review N17), `PLAIN_DB_MAX_CONNS`, `PLAIN_LOG_LEVEL`,
`PLAIN_SHUTDOWN_GRACE_S`, `GET_PLAIN_AUTO`, `PLAIN_AUTO_HOLD_REPORTERS` (3; moderation §5.5).

Set while the app is in App Review (and kept for later submissions): `PLAIN_REVIEW_EMAIL`,
`PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_EMAIL`, `PLAIN_REVIEW_TEAM_CODE`, from
`scripts/review-account.sh railway` (docs/app-review-guide.md, "The review accounts"). Remove all
four to turn the review sign-in off.

Never set in prod: `PLAIN_DEV_AUTH_SECRET` (prod refuses to start with it). Set only by the
restore runbook: `PLAIN_RESTORE_ID`, `PLAIN_DB_MOVED` (operations 7.6).

`PLAIN_MOD_NOTICES` was removed (2026-12-12): notices are always on; delete the variable from Railway when convenient (it is ignored).

## 3. Domains and DNS

**`api.plainbrowser.com`**
1. Railway, prod service, Networking: add custom domain `api.plainbrowser.com`.
2. Cloudflare DNS: the `CNAME` and `TXT` records Railway shows. The `CNAME` is **DNS only**
   (grey cloud): the event stream outlives Cloudflare's 100 s proxy limit.

**`plainbrowser.com` (the apex), through the Worker** (B2)
1. Railway, prod service, Networking: add custom domain `plainbrowser.com`. Keep its `CNAME`
   target and `TXT` record.
2. Cloudflare, SSL/TLS: mode **Full** (Railway's docs: Full (strict) does not work with a
   proxied Railway domain).
3. In `~/plainbrowser-site/wrangler.jsonc`: replace the `plainbrowser.com` custom domain with
   the route `{ "pattern": "plainbrowser.com/*", "zone_name": "plainbrowser.com" }`, keep the
   `www.plainbrowser.com` custom domain, and set `"SERVER_ROUTES": "on"`.
4. Cloudflare DNS: the apex `CNAME` (flattened) to Railway's target, **Proxied** (orange
   cloud), and Railway's `TXT` record. Removing the custom domain in step 3 deletes the
   Worker's own apex record; add this one in the same sitting.
5. `cd ~/plainbrowser-site && PLAIN_SERVER="" node build.mjs && npx wrangler deploy`. The page's
   Get and Support links then use the apex.
6. The Worker serves `/` and `/a/*` and passes every other path to Railway with the Host kept.
   The server answers there: `/get`, `/get/go`, `/get.png`, `/join`, `/@<handle>`, `/support`,
   `/c`, `/brand/mark@2x.png`, `/.well-known/apple-app-site-association`. Anything else on the
   apex is a 404; `/v1/…` on the apex is a 404 (the API answers only on `api.`).

## 4. Client addresses behind Cloudflare

On the apex, Railway's `X-Real-IP` is a Cloudflare edge address. With
`PLAIN_TRUST_CLOUDFLARE=1` the server reads `CF-Connecting-IP`, and only when that edge address
is in Cloudflare's published ranges (`server/internal/httpx/cloudflare.go`, from
cloudflare.com/ips on 2026-12-05). A request from anywhere else keeps its own address. If
Cloudflare publishes new ranges, update that list.

## 5. Apple Developer portal

1. **Sign in with Apple** on the App ID `dev.abrahamgonzalez.plainbrowser`: enabled (primary
   App ID). Server-to-Server Notification Endpoint:
   `https://api.plainbrowser.com/v1/auth/apple/notifications` (auth §4.6).
2. **Services ID:** none in phase 1. The native flow's `client_id` is the App ID itself; a
   Services ID comes only with web or Android sign-in (auth §4.7).
3. **Keys:** a Sign in with Apple key for that App ID, and an APNs key whose environment
   includes **Production**. One key may carry both; then both variable pairs hold it.
4. **Associated domains:** the TestFlight build's entitlements already list
   `webcredentials:plainbrowser.com`; Apple fetches the association file from the apex (section
   3), which lists `<TEAM_ID>.dev.abrahamgonzalez.plainbrowser` and its `.share`.

## 6. Resend and email

1. Resend: the domain `plainbrowser.com` verified (its SPF and DKIM records in Cloudflare). A
   **new** API key, sending access only, restricted to that domain, for prod alone.
2. DMARC (the review's minor; codes may land in spam without it): Cloudflare DNS `TXT` at
   `_dmarc.plainbrowser.com`: `v=DMARC1; p=none; rua=mailto:<the support address>`. After two
   weeks of clean reports, move to `p=quarantine`.
3. From: `Plain <signin@plainbrowser.com>`, the server's default.
4. Resend's free tier sends 100 a day; the server's budget is 90. On a paid plan, raise
   `PLAIN_MAIL_DAILY_BUDGET` with it.

## 7. Health

- `/startz`: Railway's deploy check (section 1).
- `/healthz`: the process is up. `/readyz`: every check, with codes (operations 9.2); the
  monitor alerts on it. A fresh prod shows `{"status":"ok"}`.
- Bad deploys: fix forward, never roll back past a migration, never restart the old
  deployment once a new one migrated (operations 9.6, section 9).
- Round 2 adds `history_reads` (history downloads near the day's budget) and `history_space`
  (stored history near its 8 GiB cap) to `/readyz`.

## 8. Smoke test after the deploy

From any machine (no secrets involved):

```sh
api=https://api.plainbrowser.com web=https://plainbrowser.com
curl -s $api/startz; echo            # {"status":"ok"}
curl -s $api/readyz; echo            # {"status":"ok"}
for p in /get /join /@ana /support /c /get.png /brand/mark@2x.png \
         /.well-known/apple-app-site-association; do
  printf '%s ' $p; curl -s -o /dev/null -w '%{http_code} %{content_type}\n' $web$p
done                                  # each 200
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' $web/get/go   # 302 to TestFlight
curl -s -o /dev/null -w '%{http_code}\n' $web/                          # 200, the site
curl -s -o /dev/null -w '%{http_code}\n' https://www.plainbrowser.com/  # 301
curl -s -o /dev/null -w '%{http_code}\n' $web/v1/account                # 404
curl -s -o /dev/null -w '%{http_code}\n' $api/get                       # 404
curl -s -o /dev/null -w '%{http_code}\n' -X POST -H 'Plain-Client: ios/1/1' \
  -H 'Content-Type: application/json' -d '{}' $api/v1/auth/dev         # 404: no dev routes
curl -s -o /dev/null -w '%{http_code}\n' -X POST -H 'Content-Type: application/json' \
  -d '{"payload":"x"}' $api/v1/auth/apple/notifications                 # 400: endpoint alive
curl -s $web/.well-known/apple-app-site-association; echo               # the prod app and .share ids
dig +short TXT _dmarc.plainbrowser.com                                  # the DMARC record
```

Then in a TestFlight build, on a phone:

1. Continue with Email to a real inbox: the code arrives in the inbox (not spam), with Plain's
   mark. Sign in, pick a username.
2. A second account with Sign in with Apple on another phone; add each other; send a message
   and a photo both ways.
3. Lock one phone and send to it: the notification arrives.
4. Open an invite link and a `plainbrowser.com/@username` link from Messages: each opens Plain.
5. `railway ssh -- ./plain-server status`: every job `ok`; the next day `expire_history` too.

## 9. Promoting the server (`server-prod`)

Production deploys the `server-prod` branch. On 12-06 it stood at `e7990a79`, at migration
0015; `messages` adds 0016 (`ended_sessions`), 0017 (settings record and history log) and 0018
(their foreign keys cascade), with the routes TestFlight builds need: `/v1/account/settings`,
`/v1/history/*`, the session-end reasons and the unread reads.

### Order

1. **Server first.** Promote, wait for the deploy, run the smoke checks below.
2. **Then the client.** Only after the new routes answer in production, cut or release a
   TestFlight build from `messages`. A client newer than the server gets 404 for settings and
   history (round 2, B1); a server newer than the client is fine: every change is additive.

3. **Uploads in parts: mandatory order** (0053; `docs/messages-api.md` §9 "Parts"). No app that asks
   for `"resumable": true`, or sends a message before its attachment is final, goes to anyone,
   TestFlight included, before the build with 0053 serves production **and the build before it has
   stopped** (Railway shows its deployment as removed, not only the new one as active). A build
   without 0053 answers a download of an unfinished upload in parts with 410, as it does for a direct one,
   and apps 1.0 and 1.1.0 take that as gone for good. Its `attachments` job fails uploads in parts after an hour, gives their quota back
   and lets their ranges go before their objects. No switch guards this; the order does.
   0053 keeps readers and writers of `attachments` out for under 90 ms with a million rows in memory
   (261 MB, PostgreSQL 18, six runs), nearly all of it the scan for its index; from a cold disk it takes
   as long as reading the table.
   **The way back.** A redeploy of the build before it does not start: the database is newer than that
   binary ("Fix forward"). The old code plus the unchanged file `0053_attachment_parts.sql` does, and
   direct uploads, finalize, download and cleanup work there. From then on every deploy carries that
   file unchanged. While such a build runs, a download of an unfinished upload in parts answers 410;
   its row is `failed` an hour after its reserve and gone a day later. Finished ones stay as they are. Nothing
   removes the objects under `parts/`: a build with parts does, at its daily sweep, once they are 8
   days old. If none comes back, empty `parts/` by hand.

### What a deploy does

Railway builds the commit, starts it beside the running build, and sends traffic over only when
its `/startz` answers 200. At start, in this order: `config.Load` (every variable and both `.p8`
keys; a failure stops here, with nothing migrated, and the old build keeps serving untouched),
then the migrations (each in its own transaction, under an advisory lock; 0018 waits at most 3
seconds at a time for the `accounts` lock and is retried, so it never stalls sign-ups behind
it), then the database
check, then the API opens and `/startz` turns 200.

During the overlap the old build still serves on the new schema. 0016 to 0018 are additive: new
tables only, and 0018 changes only 0017's new foreign keys. The old build never reads them. Its
Delete Account knows nothing of them, so 0018 makes their rows go with the account row (without
it that delete failed on the new foreign keys; `TestUpgradeFromProduction` covers both). Its
streams drop the new `history` and `settings` events; a phone catches up at its next sync.

**The policy pages ship with this build.** It serves the privacy policy and terms it embeds,
which describe in-app notices, appeals and the ban emails (R3 and R4 of
docs/research/mod-notices-design.md §12). Deploy it only after the owner's word on that wording
and with the app that shows Notices; an earlier deploy first takes those sentences back to the R0
text (§10, §12).

**0031 and 0032 (moderation decisions) during the overlap.** No step waits for the old build to
stop. 0031 (`report_revisions`) runs first, in a transaction of its own: a `rev` column
(constant default, no rewrite) and a trigger on the three report tables, a column on
`sanctions` (exclusive locks), and triggers on `comments`, `accounts` and `ops_log` (a share lock each:
reads and row locks go on, writes to that table wait). Those count every change of a target in
`target_changes`, whichever build writes it: a comment's insert, delete, state (any write of
held or removed, even one that leaves it: the previous build's removal of a removed comment
under another rule) and whether it has text; the previous build's log row of a comment hold,
remove or restore, which it commits after the state (this build's rows, written with their
decision, mark their transaction and are not counted); an account's ban. Each counted change also
sets the target's stamp (`target_stamps`, a new table: no lock on an existing one), which the
operator's tokens name. It also adds an insert trigger on `comments`, `comment_reports` and
`reports`, on the same locks: an id a decision, hold or keep still names is refused to a new row
from either build, as the unique violation the old handlers already answer as a reused id (409),
so the old build cannot give an expired comment's or a purged report's id to someone else's new
row. It lets every insert through until 0032's tables exist, then guards from 0032's commit on,
with no gap. Its locks last until it commits, a few statements. While it waits for a lock,
writes to that table queue behind it; it gives up any one wait after 3 seconds, rolls back and
is tried again, like 0018, which lets them through. 0032 (`mod_notices`) alters no existing
table; its backfill takes row locks only (the banned accounts' rows, the held and removed
comments' rows, then the reports'; the log is read once per kind, not once per comment): a ban,
unban or comment change the old build has under way is waited for, so each decision notes the
count of the very state it records. The old build knows nothing of
decisions: a ban, unban, hold, removal, deletion or expiry it makes in the overlap has none.
Each decision notes its target's count when it is made and at each new revision, so one the old
build changed since no longer agrees with its target: every command and answer on it is refused
(`the target changed since this decision`), and its pending push or email is cancelled
(`moved_on`), until the backfill decides it again from what the target is. The daily
`expire_mod_events` job runs the backfill, which gives each its decision or repairs it (and tells
the person as the live command would; a ban the old build lifted and gave again ends its old
decision without a toast, push or email, since the account is still closed) within a day; `plain-server notices backfill` does the
same at once and is safe to run at any time, beside every live command (each target under the
locks the live paths take). The old build's `expire_reports` cannot delete a report a decision
rests on: the new build moves that report's `hold_released_at` to 7 days before the decision's
180-day cap, which the old query already honours, and puts it back once no decision needs the
report. The old build's `reports hold <id> off` writes now over it: 0031's `report_kept` trigger
(on `reports` and `comment_reports`, beside the id triggers and on the same locks; `report_keeps`
comes with 0031 too) records that release, whatever its value, as the one put back and
keeps the later of it and the moved time (only the keep's own writes, marked in their
transaction, pass unrecorded),
so neither build's purge deletes the report while a decision rests on it. A ban the old build
makes keeps its report from its own transaction: 0031's `sanctions_kept` trigger (on `sanctions`,
on the same locks; from 0031's commit on, so a ban made while 0032 runs is not missed) gives the
report a keep and moves its
release time, so the old purge skips it, and the new build's purge and release of keeps leave it
until the backfill gives the ban its decision, which holds the report. A hold or removal the old
build makes keeps the comment's reports the same way (0031's `comments_kept` on `comments`),
until the backfill gives the comment its decision. An appeal of a decision
the old build changed is answered 409 `moved` until the backfill decides again, and an unseen
reversal whose ban was given again asks for no toast. Its `reports close` moves the report's `rev` (the trigger), so a close typed on the new
build against an older revision is refused.

**0044 (tombstones keyed by tag and account) during the overlap.** One transaction: the
tag-only primary key goes and `(tag, account_id)` takes its place, with an index on
`account_id`; the exclusive lock on `tombstones` (a small table) lasts while the key's index
builds, its wait capped at 3 seconds and retried like 0018. Sign-up and link look a tag
up alone (`EXISTS ... WHERE tag = $1`): the new key's leading column, true while any banned
account holds it, on both builds. Every per-account read (the ban counts, `status`,
`reconcile_bans`, reports) and the old build's unban (`DELETE ... WHERE account_id = $1`) work
unchanged. The old build's two inserts name `ON CONFLICT (tag)`, which matches no unique index
now, so each is refused (42P10) and rolls back before it writes the row or the bucket: its `ban`
(step 6: no moderation command during the overlap) and its restore step, which runs only at a
start, after the migrations, and the old build cannot start on this schema
(`TestUpgradeFromProduction` checks each). Rows a second ban of a shared tag lost before 0044
come back with the new build's first `reconcile_bans` run (hourly) for a live banned account; a
deleted one's do not (docs/feedback.md). The old build's run writes none.

**0047 (countdown replace in place) during the overlap.** Two added columns, constant defaults,
no rewrite: `devices.activity_in_place boolean NOT NULL DEFAULT false` (an exclusive lock on
`devices` for the catalog change only, its wait capped at 3 seconds and retried like 0018) and
`countdowns.inherits text`. The old build never reads either; its push registration leaves
`activity_in_place` at false, so devices it registers keep end + start. Order: server or app first,
either is safe (an old server ignores the app's new field; a new server with old apps never moves
a card), but the in-place move needs both. A replace while the old build still runs jobs can have
it send a moved countdown's push without `"k"` (docs/decisions.md, "Countdowns: a replace changes
the Live Activity in place", deploy overlap). Numbered after team-friend-design's 0046: if this
lands first, it is renamed 0046.

**0048 (countdown redraw push) during the overlap.** The `countdown_jobs` kind check gains
`'redraw'` and the one-pending-job unique index covers it: a constraint swap and an index rebuild
on a small table (lock wait capped at 3 seconds). Each accepted countdown with cards gets one
`redraw` job, 30 s after its push-to-start or in-place move: one channel push, priority 10 (a
priority-5 one was not drawn within 45 s on the test iPhone; it counts toward Apple's hourly budget), the published content again with a new stamp, sent once (a restart never sends it
again) and only while the countdown runs with no +5, zero, end or move sent since; it is counted
in `countdown_usage.channel_pushes`. Cost: at most one more push per channel of a countdown with
cards (a channel per APNs environment, so at most two). The old build never inserts the kind; if it
runs jobs during the overlap it claims a redraw, fails it (unknown kind, a worker error in its
log) and sends nothing, and the new build then ends that redraw unsent ("once"): during the
overlap some cards miss their redraw. Order: either first; the redraw only helps a phone that
wrote the card's record late (countdown-card-closed). A redraw that loses its claim to a slow batch
(60 s lease) or a database error before its call is not tried again: at most once, by design.

**0051 and 0052 (site claims) during the overlap.** Additive: new tables, and added columns that
may be NULL and have no default, so no existing table is rewritten or scanned and the time does not
grow with its rows. 0051 takes an exclusive lock on `settings` (one row; every comments read and
sign-up reads it) until it commits. 0052 takes a share row exclusive lock on `comments` (the new
foreign key: reads go on, writes wait) and an exclusive one on `push_jobs`. Each lock wait is capped
at 3 seconds and retried like 0018. The old build never reads the new tables or columns, and names
its columns in every insert and select on those tables. A comment it deletes takes its hide with it (`ON DELETE CASCADE`). Its
Delete Account and its ban know nothing of claims: the hourly `reconcile_site_claims` ends those.
A claim's push the old build picks up shows a raw `%@` for the site's name; that needs a claim
proved within the overlap. Order: the server first. The app offers This Is My Site only after the
server says `site_tools` or answers the claims list.
There is no switch: `claims revoke` and `claims deny` are the tools.

### Fix forward

Once a deploy has migrated, the old build cannot start again (`db.ErrSchemaAhead`). So:
- A deploy that fails **before** migrating (a config error): fix the variable, redeploy.
- A deploy that fails **after** migrating: the old deployment keeps serving until it stops.
  **Never restart, redeploy or roll back to it.** Fix forward on `messages`, run the checklist,
  promote again.
- A bug in a promoted build: fix on `messages`, promote. Never move `server-prod` backwards.

### Pre-promote checklist (the lead, from a clean checkout)

```sh
cd ~/plainbrowser && git fetch origin
# 0. The candidate: one commit, fixed now. Every step below checks it, and the push sends it.
sha=$(git rev-parse origin/messages); echo "candidate $sha"
# 1. A fast-forward, from what production runs. Prints "ff ok".
git merge-base --is-ancestor origin/server-prod $sha && echo "ff ok"
# 2. The schema production is at, and what this promotion adds. Expect production's newest
#    migration (prodVersion in server/internal/db/db_test.go), then what this promotion adds.
git ls-tree --name-only origin/server-prod server/internal/db/migrations/ | tail -1
git diff --stat origin/server-prod $sha -- server/internal/db/migrations/
#    Any migration past prodVersion: read it first. It must be additive and safe for the old build
#    during the overlap (no dropped or renamed column or table the old build uses, no new
#    NOT NULL column without a default, no foreign key the old build's deletes would trip).
# 3. Every server test, on a throwaway Postgres (the script makes and removes it).
wt switch --create promote-check --base $sha --no-cd
cd ~/plainbrowser/.claude/worktrees/promote-check/server
scripts/test.sh -race ./...
# 4. The dry run: production's state (migrations up to prodVersion, pinned to the checksums
#    production applied), then every later migration; the old build refused on the new schema;
#    its Delete Account still works; a migration waits out a busy accounts table instead of
#    failing. With no migration past prodVersion the dry run says so and skips.
scripts/test.sh -v -run 'TestUpgradeFromProduction|TestProductionMigrationsUnchanged|TestMigrationWaitsOutAnAccountWrite' ./internal/db/
# 5. Optional: production's variables parse (both keys, every required setting). Nothing is
#    printed but "config ok" and the word list's source, count and hash (section 10), or the
#    names of what is wrong; the database is not opened. A bad key fails the deploy before
#    migrating anyway, so this only saves a failed deploy. Required for section 10's step 2.
railway run --environment production --service plain-server -- go run ./cmd/plain-server check-config
cd ~/plainbrowser && wt remove promote-check; git branch -D promote-check 2>/dev/null   # nothing left behind
# 6. During the overlap (from the push until the old deployment stops), run no moderation command
#    (ban, unban, comments, reports, appeals, invite, moderators) on either build. A second guard
#    beside 0031's triggers, which keep what the old build does consistent anyway.
# 7. Read-only, on production's database: the bans older builds logged with a free-text note
#    (this build writes only `account` or `comments`). The lead decides what to do with any rows.
#    plain-server ban-notes   (read only; production's own build must have the command, so run it
#    after the first promotion that brings it, inside the production service where the database is reachable)
```

**The day on the policy pages.** The privacy policy and the terms say the day they go live. Run
`scripts/legal-date.py YYYY-MM-DD` for that day: it writes both languages, the `docs/` copies, the
hashes, the server's test and the bot's `chatReadPolicy` together. With no day it checks that they agree.

**Plain Team, chat reading:** the owner approved the reading-log policy sentences on 2026-12-11;
they are in both policy copies, and the build's `chatReadPolicy` is the pages' day. Reading has no switch (lead ruling
2026-12-15): the bot keeps the reading log from its first start, so deploy `plain-team` only after
this server, whose policy pages carry those sentences, is promoted.

The tests pin production's schema (`prodVersion` and `productionSums` in
`server/internal/db/db_test.go`). After each promotion, move `prodVersion` to the newest
migration and add its checksums.

### Promote

```sh
cd ~/plainbrowser
git push origin $sha:refs/heads/server-prod   # the checked commit; fast-forward only; never --force
```

Push `$sha` from the checklist's shell, not `origin/messages`: another lane may have pushed to
`messages` since. If the push is refused as not a fast-forward, stop: `server-prod` has a commit
`messages` lacks. Then watch the deploy in Railway:
`/startz` 200 within the 300 s healthcheck.

### Smoke checks after the promotion

```sh
api=https://api.plainbrowser.com
curl -s $api/startz; echo                                             # {"status":"ok"}
curl -s $api/readyz; echo                                             # {"status":"ok"}
for p in /v1/account/settings /v1/history/records; do                 # 401, no longer 404
  printf '%s ' $p; curl -s -o /dev/null -w '%{http_code}\n' -H 'Plain-Client: ios/1/1' $api$p
done
```

Then section 8's checks, and on a TestFlight build: Read Receipts on one phone shows on the
other; a second phone signed in to the account gets the history.

### The agents' account, `@plain.dev` (2026-12-17, plain-dev-cli)

The agents on the owner's Mac write to him from `@plain.dev` with the `plain-dev` CLI (auth §4B,
`docs/decisions.md` "plain-dev: agents write to the owner"). The lead runs these steps, in this
order, only after the same steps passed on dev. Every value goes from one program into another
through a pipe; none goes into a file in the repo, a commit, a log or a chat. The account ids
come from the lead's private notes.

**Before:** `server-prod` holds the agent sign-in (this section's server change) and is promoted as
above. Check: `curl -s -o /dev/null -w '%{http_code}\n' -X POST $api/v1/auth/agent` answers 404
(the route exists and is off).

1. **The CLI, on the owner's Mac only** (never on another box), from a checkout of the merged
   commit: `cd tools/plain-friends && go build -tags plaindev -o ~/.local/bin/plain-dev . &&
   codesign -s - -f ~/.local/bin/plain-dev`. Check: `plain-dev status` exits 5, "not
   provisioned for prod".
2. **The account:** `railway ssh --service plain-server -- ./plain-server agent setup plain.dev`.
   Check: one line, `agent  @plain.dev  account <id>  created`; a second run refuses ("runs
   once"). The id goes into the private notes as the value of `PLAIN_AGENT_ACCOUNT`.
3. **The Keychain item and the hash:** `{ echo "account=<@plain.dev id>"; echo "owner=<owner
   id>"; } | plain-dev provision | sed -n 's/^PLAIN_AGENT_SECRET_HASH=//p' | railway variable set
   PLAIN_AGENT_SECRET_HASH --stdin --skip-deploys -s plain-server -e production`. The secret
   stays in the Keychain; only its hash leaves the Mac.
4. **The account id:** `echo "<@plain.dev id>" | railway variable set PLAIN_AGENT_ACCOUNT --stdin
   --skip-deploys -s plain-server -e production`, then redeploy `plain-server`. Check:
   `railway ssh --service plain-server -- ./plain-server check-config` prints `agent sign-in on`.
5. **Keys:** `plain-dev enroll`. Check: `enrolled: device list v1`.
6. **The request:** `plain-dev send --from lead "Hi, Night Shift here: your agents' line. We'll
   text when we need you; reply whenever."` (the owner's words, 2026-12-17; the CLI adds the
   sender's prefix, `[plainbrowser/lead] ` since 2026-12-19, `[lead] ` before; the account's
   display name is "Night Shift").
   Check: `sent 1 (a request: …)`. The owner taps Accept in Plain; until then every later send
   exits 8. Check: `plain-dev status` shows `owner accepted`.
7. **The skill:** install `build/plain-dev-cli-proof/SKILL.md` as
   `~/.claude/skills/plain-dev/SKILL.md`.

**Revoke** (a leak, a misuse): `railway variable delete PLAIN_AGENT_SECRET_HASH -s plain-server -e
production` and redeploy. The route answers 404 and every session it gave stops working (a new
hash later never revives them); the server starts with the account variable alone (check-config then exits 2, so delete both before
the next ordinary deploy, or set a new hash). The owner can also block `@plain.dev` in Plain.
**Rotate the secret:** `plain-dev rotate-secret` prints the next hash; set it as in step 3,
redeploy `plain-server`, then `plain-dev rotate-secret confirm` (sessions made under the old hash
end for good). **A new device:** `plain-dev rotate-device`. **The owner's key
changed** (a new phone, Start Fresh): every command exits 5 and says so; the lead asks the owner,
then runs `plain-dev repin` and compares `plain-dev status`'s safety number with his. **A new
build of the CLI** (built and signed as in step 1, from a checkout of the merged commit; the
item is untouched): the owner, at the Mac, runs `plain-dev adopt` once and enters his login
password when macOS asks (only right after the lead installed that build: a prompt at any other
time is refused). **Start over:** `plain-dev forget` deletes the account on the server and the
item; then steps 2 to 6 again (the owner accepts the new account's request). If the item was lost
without `forget`, the old account cannot sign in or be deleted by the CLI; there is no operator
command for it yet.

## 10. The private word list (`PLAIN_BLOCKED_WORDS`)

Production's Site Comments word list is private configuration, not code
(`docs/research/private-tuning-design.md`; decisions 2026-12-09). The server reads
`PLAIN_BLOCKED_WORDS` once, at start, in `config.Load`, before the database. So a change to the
variable does nothing until a deploy or redeploy, and a malformed or missing value stops that
deploy before it migrates while the old deployment keeps serving.

Rules for every step:
- **Never print, paste or commit the list or the value.** The only things to read and compare
  are the entry count and the 12-digit hash. `server/scripts/blocked-words-encode.sh` writes the
  value to a file with mode 600 and prints only those; the start log and `check-config` print
  `word list: source=env entries=<n> sha256=<hash>`.
- **Never pipe the encoder into Railway.** Encode to a file first; a failed encoder must never
  set an empty value.
- **The list's home is the private operator repository** (`tuning/blocked-words.txt`), never
  this one. `tuning/DEPLOYED` records the commit and hash of the list production last
  **started** with, written only after a proven start, so its newest entry is always the last
  good list.
- The value file is throwaway: make it in a fresh temp folder and delete it after the set.
- Each refused test post counts toward the account's 10 `blocked_text` refusals a day; past
  them every post of that account answers "You can post again in …" until midnight UTC.

The steps: 0 and 1 change nothing that serves. 2 is the promotion that reads the variable. 3
(shrinking the public list) waits for the lead's word. 4 is every later list change.

### Step 0: the private list (no production change)

```sh
cd ~/plainbrowser && git fetch origin
sha=<the commit to promote: holds the PLAIN_BLOCKED_WORDS change, not the shrink>
# A checkout of $sha: the encoder and check-config below are its code.
wt switch --create words-check --base $sha --no-cd
w=~/plainbrowser/.claude/worktrees/words-check
# The built-in list at $sha holds production's entries (249; the headers differ): prints
# "same list". Nothing is printed from either file.
entries() { git show "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v -e '^#' -e '^$'; }
cmp -s <(entries origin/server-prod:server/internal/comments/blocked-words.txt) \
  <(entries $sha:server/internal/wordlist/blocked-words.txt) && echo "same list"
# The private list: production's 249 plus one canary, a made-up token no list holds, so a
# refusal of it can only come from the variable.
list=<private repo>/tuning/blocked-words.txt
git show origin/server-prod:server/internal/comments/blocked-words.txt > "$list"
printf 'plaincanary%s\n' "$(openssl rand -hex 4)" >> "$list"
# Encode. Prints "words: entries=250 sha256=<hash>"; refuses a list that fails the loader, a
# folded duplicate, an entry not refused in its three forms, or a refused innocent sentence.
vdir=$(mktemp -d)
$w/server/scripts/blocked-words-encode.sh "$list" "$vdir/value"
# The independent check: the same hash from the file itself, so the value holds every entry.
sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$list" | grep -v -e '^#' -e '^$' \
  | perl -pe 'chomp if eof' | shasum -a 256 | cut -c1-12
```

Commit the list in the private repository. Keep `$vdir` and the worktree for step 1. Note the
canary token privately; step 2 needs it.

### Step 1: set the variable, without a deploy

The running build ignores the variable. Run from a directory linked to `plainbrowser-prod`:

```sh
railway status        # must name the project plainbrowser-prod; stop if not
railway variable set PLAIN_BLOCKED_WORDS --stdin --skip-deploys -s plain-server -e production < "$vdir/value"
rm -rf "$vdir"
# Production's variables, parsed by the new code, without a database:
(cd $w/server && railway run -e production -s plain-server -- go run ./cmd/plain-server check-config)
#   config ok
#   word list: source=env entries=250 sha256=<the hash step 0 printed>
cd ~/plainbrowser && wt remove words-check; git branch -D words-check 2>/dev/null
```

**Back out:** `railway variable delete PLAIN_BLOCKED_WORDS -s plain-server -e production`.
`delete` has no `--skip-deploys`: it may redeploy the running build, which ignores the variable.
Never delete it once step 2 is live: the next start would fail (then step 4's back-out).

### Step 2: promote the build that reads it

Section 9's checklist and promotion with this `$sha`; its step 5 (`check-config`) is required
for this promotion and must print step 1's line. The build still embeds the full 249, so with
the variable it runs the 249 plus the canary. Then:

```sh
railway logs -s plain-server -e production -n 2000 --filter '"word list"'
#   source=env entries=250 sha256=<the same hash>
curl -s https://api.plainbrowser.com/readyz; echo        # {"status":"ok"}
```

Live, in Plain on a phone signed in to a production account the lead owns, on
plainbrowser.com's comments:
1. Post the canary: "This comment can't be posted." Only the variable holds it, so this proves
   the variable is enforced.
2. Post one word of the built-in list: refused the same way.
3. Post a clean comment: it appears. Delete it.

Then record the list's commit and hash in `tuning/DEPLOYED` (private repo).

**Back out:** a deploy that fails at config never migrated and the old deployment still
serves: fix the variable (step 1) and redeploy the failed build (`railway redeploy -s plain-server -e production`, after `railway deployment list --limit 1` shows it is $sha). After a good deploy: fix
forward (section 9). This change adds no migration.

### Step 3: the small public list (only when the lead says)

A later commit swaps the embedded file for a small generic default. Promote it as in step 2.
Proof: the same `word list` line (the list comes from the variable, so the hash does not
change); live, the canary and one word that is in the private list and **not** in the new
built-in list are both refused. **Back out:** revert that commit and promote.

### Step 4: change the private list

Remove the canary, add entries (spam phrases and variants seen in reports). Then:

```sh
vdir=$(mktemp -d)
server/scripts/blocked-words-encode.sh "$list" "$vdir/value"      # note the new hash
railway status                                                     # plainbrowser-prod
railway variable set PLAIN_BLOCKED_WORDS --stdin --skip-deploys -s plain-server -e production < "$vdir/value"
rm -rf "$vdir"
# railway redeploy restarts the LATEST deployment as it is, even a failed or newer one. So the
# latest (first) row must be SUCCESS and its commit origin/server-prod's head; if not, stop.
railway deployment list -s plain-server -e production --limit 1 --json
git rev-parse origin/server-prod
railway redeploy -s plain-server -e production
railway deployment list -s plain-server -e production --limit 1    # the new one: SUCCESS
railway logs -s plain-server -e production -n 2000 --filter '"word list"'   # the new hash
```

Live: one new entry is refused. Only then record the commit and hash in `tuning/DEPLOYED`.

**Back out, and a container that cannot start because the variable is gone:** check out the
list at `DEPLOYED`'s newest entry (the last good one), then the same encode, set and redeploy.

A redeploy after a promotion that has migrated is still the same build, so it is safe; never
redeploy an older build (section 9, "Fix forward").

## 11. Plain Team (`plain-team`, 2026-12-09, team-friend-bot)

**Live in production since 2026-12-16.** `PLAIN_TEAM_ACCOUNT` is set on the production
`plain-server`, `plain-team` follows `server-prod`, and every account gets Plain Team's thread
(step 11). The production anchor (`FixedChoices.plainTeam(for: .prod)`) is in the builds since then.

**The production account.** `@plain.team` was made again for this launch, with the team seeds' key:
it is no longer the App Review bot's account, and that bot is retired. Never delete it or make it
again: the app's anchor names its id and public key, so a new account would be a stranger to every
installed build.

**App Review.** The reviewer writes to Plain Team like anyone. Plain Team greets an account only at
its first identity, and the backfill skips review accounts. So a reviewer account whose Messages
keys are older than today's `@plain.team` has no greeting and no chat until it is made new, before
each submission: `scripts/review-account.sh reset`, then `./plain-server review setup`, then
`review status` says `friends  true` and `greeting none yet` (`docs/app-review-guide.md`).

The steps below are how the service was set up. They are kept for a rebuild and for the rules in
steps 6 and 9 to 11, which still apply.

The help assistant account's bot (`docs/research/team-friend-design.md` §8) as its own Railway
service. Do these by hand, in this order; nothing here is created by the branch. Values never go
in a file, a commit, a log or a chat: generate them locally and pipe them into
`railway variables set … --skip-deploys` from stdin.

**Before:** the server side of the design is deployed (`POST /v1/auth/team`, `team_greet` rows,
migration 0046 `plain_team`), and the Plain Team account exists in production with its handle. The
bot's binary is built with `-tags plainteam` (the Dockerfile's default) and always links the AI
layer. There is no off switch (lead ruling 2026-12-15): production refuses to start without
`PLAIN_TEAM_AI_PROVIDER` and `PLAIN_TEAM_AI_KEY`, and while its production AI gate is shut (step 9)
it never calls a provider. A provider outage needs no switch: an answer that does not come in 6 s
falls back to the phone's own help, with no error line.

1. **Bucket** for the replica: a new private Railway bucket in `plainbrowser-prod`, separate
   from the server's. Its credentials fill `PLAIN_TEAM_BUCKET_*` below.
2. **Service** `plain-team` in `plainbrowser-prod`: GitHub repo, root directory
   `/tools/plain-friends`, config file `/tools/plain-friends/deploy/railway.json` (Dockerfile
   build, one replica, restart on failure), branch `server-prod` (it moves only with the
   server's promotion, section 9). Settings, Resources: **0.25 vCPU, 256 MB**. Settings: no
   public domain, no healthcheck path (the bot serves no HTTP).
3. **Volume**: attach one to `plain-team`, mount path `/data`, 1 GB. A volume makes Railway stop
   the old deployment before starting the new one, so there are never two bots.
4. **Keys and the secret** (32 random bytes each, base64url: `openssl rand -base64 32 | tr '+/'
   '-_' | tr -d '='`): `PLAIN_TEAM_SECRET` (the same value, set on `plain-server` too, which
   stores only its hash), `PLAIN_TEAM_ACCOUNT_KEY_SEED`, `PLAIN_TEAM_DEVICE_KEY_SEED`,
   `PLAIN_TEAM_PREKEY_SEED`. The three seeds are Plain Team's identity: keep a copy in the
   private runbook's sealed store. Changing a seed is a key change every person sees (the
   rotation plan, §7.3), so they are set once.
5. **The age key** for the replica: `age-keygen` locally; `PLAIN_TEAM_AGE_IDENTITY` is the
   `AGE-SECRET-KEY-…` line, `PLAIN_TEAM_AGE_RECIPIENT` the `age1…` public key. Keep the
   identity in the sealed store too: without it the replica cannot be restored.
6. **Variables** on `plain-team`, by name:

| Variable | Value |
|---|---|
| `PLAIN_TEAM_ACCOUNT_ID` | The Plain Team account's id (`plain-server`'s `PLAIN_TEAM_ACCOUNT`) |
| `PLAIN_TEAM_SECRET`, `PLAIN_TEAM_ACCOUNT_KEY_SEED`, `PLAIN_TEAM_DEVICE_KEY_SEED`, `PLAIN_TEAM_PREKEY_SEED` | Step 4 |
| `PLAIN_TEAM_MAIL_KEY` | A reference to `plain-server`'s Resend key, `${{plain-server.PLAIN_RESEND_API_KEY}}` (owner, 2026-12-15: no new key) |
| `PLAIN_TEAM_MAIL_TO` | The owner's inbox for bug reports (the lead's private notes hold it; never in the repo) |
| `PLAIN_TEAM_MAIL_DAILY` | Unset (2) on Resend's free plan; raise it after Resend Pro |
| `PLAIN_TEAM_AI_PROVIDER`, `PLAIN_TEAM_AI_KEY` | **Required in production** (the bot does not start without them); the key is the one the owner made. `PLAIN_TEAM_AI_MODEL`: unset for the provider's default |
| `PLAIN_TEAM_AI_CONCURRENCY`, `PLAIN_TEAM_AI_TOTAL_DAY` | Unset: 4 calls at once and 1,000 answers a day. Production: `PLAIN_TEAM_AI_TOTAL_DAY` = `3000` (owner, 2026-12-21); for a launch at ten times today's caps, 12 and 5,000 (design §8.5) |
| `PLAIN_TEAM_BUCKET_NAME`, `PLAIN_TEAM_BUCKET_ENDPOINT`, `PLAIN_TEAM_BUCKET_REGION`, `PLAIN_TEAM_BUCKET_ACCESS_KEY_ID`, `PLAIN_TEAM_BUCKET_SECRET_ACCESS_KEY` | Step 1, as references |
| `PLAIN_TEAM_AGE_IDENTITY`, `PLAIN_TEAM_AGE_RECIPIENT` | Step 5 |
| `PLAIN_TEAM_ENV` | Production: unset. The dev service only: `dev`, exactly. With it, a Plain Dev build (whose build number has no bundle of its own) is answered from `help-dev.json`; anything else is production |
| `PLAIN_TEAM_AI_MODERATION` | Unset (`on`): questions and replies go through OpenAI's free moderation first, when the provider is OpenAI; `off` skips it |
| `PLAIN_TEAM_AI_DAILY_USD`, `PLAIN_TEAM_AI_MONTHLY_USD` | Production: `PLAIN_TEAM_AI_DAILY_USD` = `6` (owner, 2026-12-21, raised from `2` the same day) and `PLAIN_TEAM_AI_MONTHLY_USD` = `30` (owner, 2026-12-21; unset means 0.50 and 10). The month's cap is five full days at the day's cap. The provider's own hard limit is $50 a month per environment (owner, 2026-12-21), so the bot stops first and the provider never cuts in. Past either cap people see "Can't answer right now, sorry. You can still send it to the team:". The dev service: `PLAIN_TEAM_AI_MONTHLY_USD` = `5` |
| `PLAIN_TEAM_EVAL_ACCOUNTS` | Production: unset (production ignores it and logs that once). The dev service: the eval account's id, as `plain-team-eval enroll` prints it (comma-separated if more than one) |
| `PLAIN_TEAM_EVAL_MONTHLY_USD`, `PLAIN_TEAM_EVAL_RUN_USD` | Production: unset. The dev service: `10` and `1.50`, the defaults (the monthly one was 5 until 2026-12-18, owner); a value can only lower them, so a `5` left set keeps the cap at 5; a value can only lower them, and `0` turns the eval off |
| `PLAIN_TEAM_RETRIEVAL` | Production: unset or `bm25`, never anything else until the owner changes `production_retrieval` in `tools/plain-friends/eval/gates.json` in the same step. The bot's AI stays off unless `eval/last-retrieval.json` has a record for this mode at the bar (step 9). The dev service: `hybrid` (or `embed`). Unknown values mean `bm25`; `embed` and `hybrid` need the OpenAI key |
| `PLAIN_TEAM_EMBED_DIR` | Unset on both: article vectors are cached beside the database (`/data`, the volume). Set it only to move the cache |
| `PLAIN_TEAM_EVAL_GRADER_SMOKE`, `PLAIN_TEAM_EVAL_GRADER_RELEASE` | Production: unset. The dev service: unset (`gpt-6-luna` and `gpt-6.1-terra`); a model with no price in `assist/prices.go` is refused |

   On **`plain-server`**, for Plain Team's cloud answers (`GET /v1/account/status`, `team_assist`). With `PLAIN_TEAM_ACCOUNT` set, `PLAIN_TEAM_AI_PROVIDER` (the bot's value) and its processor name are **required**: the server refuses to start without them (no switch, lead ruling 2026-12-15):

| Variable | Value |
|---|---|
| `PLAIN_TEAM_AI_PROCESSOR_OPENAI`, `PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC`, `PLAIN_TEAM_AI_PROCESSOR_GEMINI` | The company that processes the questions for that provider, as the Privacy Policy page names it (its `{PROVIDER}`; the app never shows it, owner 2026-12-10). One line, at most 64 characters. Not a secret. The one `PLAIN_TEAM_AI_PROVIDER` names is required; the others may stay unset. Dev: _(lead)_. Production: _(lead)_ |
| `PLAIN_TEAM_AI_RETENTION_DAYS` | Required with `PLAIN_TEAM_ACCOUNT`: within how many days the provider deletes what it gets, as its terms say: the policy page's `{N}`. 1 to 365. Dev and production: `30` (owner, 2026-12-15: the provider keeps what it gets 30 days). Not a secret. Set it again if the provider or its terms change; nothing in the code holds the number |

   `plain-server check-config` prints `plain team: provider <id>, processor name set` when
   `PLAIN_TEAM_ACCOUNT` is set, and exits 2 naming the variable when either is missing.

   The bot's `PLAIN_TEAM_AI_PROVIDER` must be the server's: `plain-team check-config` reads the
   server's from `GET /v1/team/provider` and exits 2 when they differ (audit B3, 2026-12-20).
   Change both together, server first.

   Leave unset: `PLAIN_TEAM_SERVER` (`https://api.plainbrowser.com`), `PLAIN_TEAM_DB`
   (`/data/plain-team.db`), `PLAIN_TEAM_HELP_DIR` (the image's help bundles,
   `/usr/local/share/plain-team/help`: every `tools/plain-friends/help/help-<build>.json` committed
   after a TestFlight build, and `help-dev.json`), `PLAIN_TEAM_REPLICA_METRICS` (the start script sets Litestream's
   local metrics address when the bucket is set), `PLAIN_TEAM_EVAL_DIR` (the image's eval
   records, `/usr/local/share/plain-team/eval`: `gates.json`, `last-smoke.json`,
   `last-retrieval.json`, `last-notes.json`).

7. **Deploy** (`railway up` is not used; the service follows `server-prod`). The log says
   "bound to device …" or "published identity …", then "event stream connected". If the bucket
   is unset it says the state lives on the volume only: set it before people rely on the bot.
8. **Check**: `railway ssh --service plain-team -- plain-team status --json` shows `"healthy":
   true` within a minute. Send a test report from a TestFlight build on a staff account: it is
   mailed at once (the day's first), `plain-team feedback list` shows it, and a `feedback reply`
   comes back in the chat as Abe.
9. **Before the first production deploy** (the gate keeps the AI from calling out until the
   records pass), and after any change to the prompt, the model, the help's articles, places,
   controls, phrases or fixed lines, or `PLAIN_TEAM_RETRIEVAL`: on dev, run the smoke eval with
   `-record-smoke`, the retrieval eval with `-retrieval -mode <production's mode> -record`, and the
   notes eval with `-suite notes -record-notes` (`go -C tools/plain-friends run
   ./cmd/plain-team-eval …`), commit `last-smoke.json`, `last-retrieval.json` and
   `last-notes.json` (the retrieval run makes no model call and may run beside the others on a
   second eval account, `-account FILE`, enrolled and listed in `PLAIN_TEAM_EVAL_ACCOUNTS`; two
   runs on one account are refused, `FILE.lock`), deploy, then `railway ssh --service plain-team -- plain-team check-config`
   must exit 0. The smoke and retrieval records name the **answer hash** (the help without its
   release notes) and the **bot hash** (the code that decides or changes an answer:
   `assist/bothash.go`), so any change to the checks, fixed lines or fixtures needs them again too. Exit 1 means the bot's production AI gate keeps the AI off; the output names
   the missing or failing record. The bot keeps running either way: until the gate passes,
   people see "Can't answer right now, sorry. You can still send it to the team:", and reports and replies work as before. The start log and
   `plain-team status` (`ai_gate`) say the same. TestFlight builds never wait for this.

10. **After every TestFlight build** (part of the build routine, lead; the pipeline's record job makes the
   cut's commit on `dev`, `docs/development.md`, "TestFlight", so pull `dev` first): the lead promotes
   `server-prod` right after every cut. The cut commits the build's bundle,
   `tools/plain-friends/help/help-<build>.json`, and changes `help-dev.json` (its release note).
   The bot reads both only from its image, so it needs a deploy:
   - Until then, a question from the new build is answered from the **closest earlier build's
     help** the image has, never a newer build's (`DirSource.Help`, `assist/help.go`). The bot
     does not know what the new build added, renamed, moved or removed: it may say it is not
     sure, or describe something as it was. It does not say which version the person has unless its notes settle
     it. The log says `no help for build … yet: using build …'s` for each such question.
   - Still no answer for a build older than every help file, or whose number is no cut time
     (`yyMMddHHmm`; an Xcode Cloud build has a counter, so it waits for the deploy): the person sees "Can't answer right now, sorry. You can still send it to the
     team:". The phone gives no help answers of its own (owner, 2026-12-17). The same line shows
     for everyone while the AI gate is shut, and the earlier help does not change that.
   - **A cut that only adds the note** leaves the answer hash as it was: the gate stays open.
     The new build's note is left out of every answer (the bot says nothing about it, and the
     start log names it) until it has a record: on dev, after the dev deploy of the cut commit,
     `plain-team-eval -suite notes -record-notes` (the release rows and the place test on every
     note line, a few minutes), commit `last-notes.json`, promote, deploy.
   - **A cut that also changes an article, place, control, phrase or fixed line** changes the
     answer hash: an image without step 9's smoke and retrieval records made again shuts the
     gate, and then nobody gets an AI answer (the line above); without the notes record only the
     release notes are left out. So make the records on dev first and promote them
     with the cut. Until that deploy the running bot answers the new build from the earlier help.

11. **Plain Team for every account** (owner, 2026-12-16: "once it's live all users should have
   plain team as a thread on messages"). A new account is Plain Team's friend from sign-up and is
   greeted when it first opens Messages; an account from before Plain Team is made its friend and
   greeted at its first Messages start too. Accounts made before Plain Team that already use
   Messages get both from the backfill, in this order, **the same day as the first deploy**, on
   `plain-server` (`railway ssh --service plain-server -- ./plain-server …`):
   1. Plain Team's bot is healthy: step 8 shows `"healthy": true`.
   2. `team backfill --dry-run`: the accounts it would greet today, "would greet N of M
      eligible", and the day's greetings left. It writes nothing.
   3. `team backfill --account <the owner's account id>` (the id is in the lead's private notes,
      never in the repo). `team status` counts the greeting `done` once the bot has sent the
      welcome (within a minute while the bot is healthy).
   4. Look at the owner's phone: Plain Team is in the Messages list with its welcome, there was no
      friend request to accept, and nothing had to be searched.
   5. Nothing more: the hourly `team_backfill` job does the rest by itself within the hour. It
      waits, with no switch, until Plain Team has a device signed in and has delivered one welcome
      it wrote (step 3's), so it never starts before that check. Only to not wait for the hour:
      `team backfill` for everyone, oldest first.
   - **The day limit:** at most 200 backfill greetings a UTC day, across the command and the
     `team_backfill` job. Production had 10 accounts on 2026-12-12, of which at most 8 can be
     greeted (Plain Team and the review account never are), so one run covers everyone. The dry
     run's M is the real number.
   - **No daily runs by hand.** The `team_backfill` job runs the backfill each hour. Eligible means
     a session seen in the last 14 days (so the welcome lands well inside the queue's 30 days): an
     account away longer is greeted the hour it is seen again. A greeting that could not be done
     (its tries spent, or nobody signed in) is tried again once a day by the `team_greetings` job;
     `team status` counts those as expired. Only a block, a ban or Delete Account end a greeting,
     and a chat the person deleted is never written into again.
   - **No push.** The backfill wakes no phone, at any hour: the friendship is made without a
     request, the bot's chat create is not a request (they are friends), and Plain Team's first
     message in a chat is never pushed (design §7.1.5). The thread is simply there the next time
     the person opens Messages. The bot sends at most 20 welcomes a minute.

**After Plain Team is live** (the next bot commit, each with its own smoke and records):
- The dash fix: an em dash or en dash is a word break in the name and place checks, with a test
  and an eval case built from BRA-097-en's first reply in smoke 24 ("…tap Open Copied Link—the
  link appears in the first row.", stopped as an unknown place). Today such a right reply is
  stopped and asked again, or the app's own help answers; nothing wrong is ever sent.
- The welcome in Spanish for people whose Plain is in Spanish (owner, 2026-12-16), app side: a
  build with the anchor shows its own welcome words in the app's language.
- A day-long look at the bot's event stream resets (design §8.4).

**What survives what.** A redeploy or crash: the volume keeps everything. A lost volume: the
start script restores the file from the bucket. The bot acknowledges a queue row, sends a
welcome, reply or "fixed" line, hands a mail to Resend, and answers an operator's reply
"accepted" only once Litestream's replica holds the commit (it commits a marker after the work,
finds it in the shadow WAL on the volume, and waits until the replica's position in Litestream's
local metrics passes it), so whatever the restore lacks is still on the server and comes
again, and nothing that went is sent a second time. Answers to questions are the exception: they
live 5 s, and the app drops a second answer. If Litestream's metrics cannot be read, nothing is
acknowledged and `status` says the replica is not in step: rows wait on the server (30 days),
and the server's watchdog names the oldest. Both lost: the bot signs in as the same device (its keys
come from the seeds), reads what the server still queues, and keeps no reports or replies that
were already acknowledged; tell the owner. A server database restore: the bot halts (exit 2,
`state` "halted"); after the restore is settled, `plain-team new-device`, then redeploy.

**Rollback.** Remove the service's active deployment (Railway, `plain-team`, Deployments). The
app keeps answering from its own help; reports wait on the server (queue rows live 30 days), and
the volume keeps the bot's state for the next deploy.
