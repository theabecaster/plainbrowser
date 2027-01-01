# Messages: production deploy checklist

How production is set up, and how a new server build gets there (section 9): the server first,
then the client. The lead does this by hand. Secret values never go in this file, a commit, a log
or a chat: set them in Railway's variables only.

## 1. Railway

- **Project** `plainbrowser-prod`, same workspace and plan as `plainbrowser-dev`. Set the
  usage alert and the hard usage limit (operations 9.1).
- **Service** `plain-server`: GitHub repo, root directory `/server`, watch paths `/server/**`,
  Railpack (`go build -o plain-server ./cmd/plain-server`), one replica. Branch:
  **`server-prod`**, never `messages` or `main` directly. `server-prod` moves only by a
  fast-forward the lead pushes after the checklist in section 9, so day-to-day
  pushes never reach production by themselves. (Dev's service follows `messages`: push the commit
  to test there.)
- **Deploy healthcheck path: `/startz`** (Settings, Deploy). It answers 200 only after the
  migrations and startup finished, so a bad build never takes traffic and the last good one
  keeps serving. Timeout: the default 300 s. Dev uses the same path.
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
| `PLAIN_BUCKET_ENDPOINT`, `PLAIN_BUCKET_NAME`, `PLAIN_BUCKET_ACCESS_KEY_ID`, `PLAIN_BUCKET_SECRET_ACCESS_KEY`, `PLAIN_BUCKET_REGION`, `PLAIN_BUCKET_PATH_STYLE` | The prod bucket's credentials, as references; region and path style as on dev (required) |
| `PLAIN_RESEND_API_KEY` | New Resend key (section 6) (required) |
| `PLAIN_SUPPORT_EMAIL` | The published support address, as on dev (required) |
| `PLAIN_DB_VOLUME_BYTES` | The Postgres volume size in bytes (required; the `disk` check) |
| `PLAIN_BLOCKED_WORDS` | The Site Comments word list, private: base64 of the gzip of the list (required; section 10). `builtin` runs the public built-in list. Malformed or unset: the deploy stops before migrating |
| `PLAIN_REPORT_ALERT_EMAIL` | Optional. The operator's address for report alerts and the daily digest (moderation §6.1a). Unset: no email, one start log line says so. It must receive mail; see `docs/moderation-cli.md`, "Receiving mail at plainbrowser.com" |
| `PLAIN_OPERATOR` | Optional, for `plain-server` commands: who decides, recorded on every decision and appeal answer (`decided_by`, `answered_by`). Unset: `owner` |
| `GET_PLAIN_URL` | The public TestFlight link (later the App Store link). Unset: `/get` says Plain isn't available yet |
| `RAILWAY_HEALTHCHECK_TIMEOUT_SEC` | Unset (300) |

The `.p8` variables take any of: the file's text as downloaded, the same with its line breaks
written as `\n`, the whole file base64-encoded (`base64 -i AuthKey_XXXX.p8 | tr -d '\n'`), or
the base64 body without the BEGIN and END lines. The ids are 10 uppercase letters and digits.
The server parses both keys before it touches the database, and names the variable
that is wrong. "apple: key is not PEM" means a key that lost its line
breaks. `plain-server check-config` runs that check alone (section 9).

Leave unset (the prod defaults are right): `PORT` (Railway sets it), `PLAIN_ADDR`,
`PLAIN_HEALTH_ADDR`, `PLAIN_HOST_ROUTING` (on), `PLAIN_API_HOST` (`api.plainbrowser.com`),
`PLAIN_WEB_HOST` (`plainbrowser.com`), `PLAIN_APP_SCHEME`, `PLAIN_APPLE_AUDIENCES`,
`PLAIN_PASSKEY_RP_ID`, `PLAIN_PASSKEY_ORIGIN`, `PLAIN_AASA_APPS` (from the team id),
`PLAIN_APNS_TEAM_ID`, `PLAIN_APNS_TOPIC` (the prod bundle id), `PLAIN_MAIL` (`resend`),
`PLAIN_MAIL_FROM` (`Plain <signin@plainbrowser.com>`), `PLAIN_MAIL_DAILY_BUDGET` (90),
`PLAIN_STORAGE_BUDGET_BYTES` (50 GiB), `PLAIN_HISTORY_READ_ACCOUNT_BYTES` (256 MiB a day),
`PLAIN_HISTORY_READ_TOTAL_BYTES` (4 GiB a day), `PLAIN_DB_MAX_CONNS`, `PLAIN_LOG_LEVEL`,
`PLAIN_SHUTDOWN_GRACE_S`, `GET_PLAIN_AUTO`, `PLAIN_AUTO_HOLD_REPORTERS` (3; moderation §5.5).

Set while the app is in App Review (and kept for later submissions): `PLAIN_REVIEW_EMAIL`,
`PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_EMAIL`, `PLAIN_REVIEW_TEAM_CODE`, from
`scripts/review-account.sh railway` (docs/app-review-guide.md, "The review accounts"). Remove all
four to turn the review sign-in off.

Never set in prod: `PLAIN_DEV_AUTH_SECRET` (prod refuses to start with it). Set only by the
restore runbook: `PLAIN_RESTORE_ID`, `PLAIN_DB_MOVED` (operations 7.6).

## 3. Domains and DNS

**`api.plainbrowser.com`**
1. Railway, prod service, Networking: add custom domain `api.plainbrowser.com`.
2. Cloudflare DNS: the `CNAME` and `TXT` records Railway shows. The `CNAME` is **DNS only**
   (grey cloud): the event stream outlives Cloudflare's 100 s proxy limit.

**`plainbrowser.com` (the apex), through the Worker**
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
cloudflare.com/ips). A request from anywhere else keeps its own address. If
Cloudflare publishes new ranges, update that list.

## 5. Apple Developer portal

1. **Sign in with Apple** on the App ID `dev.abrahamgonzalez.plainbrowser`: enabled (primary
   App ID). Server-to-Server Notification Endpoint:
   `https://api.plainbrowser.com/v1/auth/apple/notifications` (auth §4.6).
2. **Services ID:** none. The native flow's `client_id` is the App ID itself; a
   Services ID comes only with web or Android sign-in (auth §4.7).
3. **Keys:** a Sign in with Apple key for that App ID, and an APNs key whose environment
   includes **Production**. One key may carry both; then both variable pairs hold it.
4. **Associated domains:** the TestFlight build's entitlements already list
   `webcredentials:plainbrowser.com`; Apple fetches the association file from the apex (section
   3), which lists `<TEAM_ID>.dev.abrahamgonzalez.plainbrowser` and its `.share`.

## 6. Resend and email

1. Resend: the domain `plainbrowser.com` verified (its SPF and DKIM records in Cloudflare). A
   **new** API key, sending access only, restricted to that domain, for prod alone.
2. DMARC (codes may land in spam without it): Cloudflare DNS `TXT` at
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
- `/readyz` also has `history_reads` (history downloads near the day's budget) and `history_space`
  (stored history near its 8 GiB cap).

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

Production deploys the `server-prod` branch.

### Order

1. **Server first.** Promote, wait for the deploy, run the smoke checks below.
2. **Then the client.** Only after the new routes answer in production, let a build that needs them
   out (`docs/development.md`, "TestFlight": "The server first"). A client newer than the server gets
   404 for the new routes; a server newer than the client is fine: every change is additive.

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

4. **Long keeping: the same order** (0054; `docs/messages-api.md` §6 "Long keeping"). No app that
   sends `keep_long` goes out before the build with 0054 serves production and the build before it
   has stopped: that one's `expire_queue` deletes every row past 30 days. 0054 adds three columns
   without rewriting or scanning a table.

### What a deploy does

Railway builds the commit, starts it beside the running build, and sends traffic over only when
its `/startz` answers 200. At start, in this order: `config.Load` (every variable and both `.p8`
keys; a failure stops here, with nothing migrated, and the old build keeps serving untouched),
then the migrations (each in its own transaction, under an advisory lock; one that needs a lock on a busy table waits at most 3
seconds at a time and is retried, so it never stalls sign-ups behind
it), then the database
check, then the API opens and `/startz` turns 200.

**The policy pages ship with the build.** It serves the privacy policy and terms it embeds. Deploy a
change of their wording only after the owner's word on it, and with the app that does what they say.

**During the overlap the old build still serves on the new schema.** So every migration must be safe
beside it:
- **Additive.** New tables, and new columns that may be NULL or have a constant default: no rewrite
  and no scan of an existing table. No dropped or renamed column or table the old build uses, no new
  key that its inserts, `ON CONFLICT` clauses or deletes trip over.
- **Rows that hang on an account cascade** (`ON DELETE CASCADE`): the old build's Delete Account
  knows nothing of a new table.
- **Short locks.** `lock_timeout` of 3 seconds in the migration; `db.Migrate` rolls back and tries
  again, which lets waiting writes through.
- **A new job or push kind** may be claimed by the old build, which fails it. The new build must live
  with that.
- **Moderation.** The old build may change a comment, a report or a ban without what the new build
  records with it. The triggers of 0031 count such a change, commands refuse a decision whose target
  changed (`the target changed since this decision`), and the daily `expire_mod_events` job repairs
  it. `plain-server notices backfill` does the same at once and is safe at any time. Run no
  moderation command during the overlap (checklist, step 6).

`TestUpgradeFromProduction` checks the migrations past production's, the old build's refusal to
start on the new schema and its Delete Account.

### Fix forward

Once a deploy has migrated, the old build cannot start again (`db.ErrSchemaAhead`). So:
- A deploy that fails **before** migrating (a config error): fix the variable, redeploy.
- A deploy that fails **after** migrating: the old deployment keeps serving until it stops.
  **Never restart, redeploy or roll back to it.** Fix forward on `dev`, run the checklist,
  promote again.
- A bug in a promoted build: fix on `dev`, promote. Never move `server-prod` backwards.

### Pre-promote checklist (the lead, from a clean checkout)

```sh
cd ~/plainbrowser && git fetch origin
# 0. The candidate: one commit, fixed now. Every step below checks it, and the push sends it.
sha=$(git rev-parse origin/dev); echo "candidate $sha"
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
#    migrating anyway, so this only saves a failed deploy. Required for section 10's step 3.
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

**Plain Team, chat reading:** the reading-log sentences are in both policy copies, and the build's
`chatReadPolicy` is the pages' day. Reading has no switch: the bot keeps the reading log from its
first start, so never run `plain-team` beside a server whose policy pages lack those sentences.

The tests pin production's schema (`prodVersion` and `productionSums` in
`server/internal/db/db_test.go`). After each promotion, move `prodVersion` to the newest
migration and add its checksums.

### Promote

```sh
cd ~/plainbrowser
git push origin $sha:refs/heads/server-prod   # the checked commit; fast-forward only; never --force
```

Push `$sha` from the checklist's shell, not `origin/dev`: another lane may have pushed to
`dev` since. If the push is refused as not a fast-forward, stop: `server-prod` has a commit
`dev` lacks. Then watch the deploy in Railway:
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

### The agents' account, `@plain.dev`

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
   text when we need you; reply whenever."` (the owner's words; the CLI adds the
   sender's prefix, `[plainbrowser/lead] `; the account's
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

Production's Site Comments word list is private configuration, not code. The server reads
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

Steps 0 to 2 made the private list, set the variable and promoted the build that reads it. They are
done: production starts from the variable, so **never delete `PLAIN_BLOCKED_WORDS`** (the next start
would fail). Step 3 (shrinking the public list) waits for the lead's word. Step 4 is every later
list change.

### Step 3: the small public list (only when the lead says)

A later commit swaps the embedded file for a small generic default. Promote it as in section 9; its
step 5 (`check-config`) is required for this promotion.
Proof: the same `word list` line (the list comes from the variable, so the hash does not
change); live, the canary (a made-up token that only the private list holds) and one word that is in the private list and **not** in the new
built-in list are both refused. **Back out:** revert that commit and promote.

### Step 4: change the private list

Remove the canary, add entries (spam phrases and variants seen in reports). Then:

```sh
list=<private repo>/tuning/blocked-words.txt
vdir=$(mktemp -d)
# Prints "words: entries=<n> sha256=<hash>"; refuses a list that fails the loader, a folded
# duplicate, an entry not refused in its three forms, or a refused innocent sentence.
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

Live, on plainbrowser.com's comments, with a production account the lead owns: one new entry is
refused ("This comment can't be posted."), a clean comment appears (delete it). Only then record the commit and hash in `tuning/DEPLOYED`.

**Back out, and a container that cannot start because the variable is gone:** check out the
list at `DEPLOYED`'s newest entry (the last good one), then the same encode, set and redeploy.

A redeploy after a promotion that has migrated is still the same build, so it is safe; never
redeploy an older build (section 9, "Fix forward").

## 11. Plain Team (`plain-team`)

**Live in production.** `PLAIN_TEAM_ACCOUNT` is set on the production
`plain-server`, `plain-team` follows `server-prod`, and every account gets Plain Team's thread
(step 11). The app holds its anchor (`FixedChoices.plainTeam(for: .prod)`).

**The production account.** `@plain.team` has the team seeds' key. Never delete it or make it
again: the app's anchor names its id and public key, so a new account would be a stranger to every
installed build.

**App Review.** The reviewer writes to Plain Team like anyone. Plain Team greets an account only at
its first identity, and the backfill skips review accounts. So a reviewer account whose Messages
keys are older than today's `@plain.team` has no greeting and no chat until it is made new, before
each submission: `scripts/review-account.sh reset`, then `./plain-server review setup`, then
`review status` says `friends  true` and `greeting none yet` (`docs/app-review-guide.md`).

The steps below are how the service was set up. They are kept for a rebuild and for the rules in
steps 6 and 9 to 11, which still apply.

The help assistant account's bot is its own Railway
service. Do these by hand, in this order. Values never go
in a file, a commit, a log or a chat: generate them locally and pipe them into
`railway variables set … --skip-deploys` from stdin.

**Before:** the server side is deployed (`POST /v1/auth/team`, `team_greet` rows,
migration 0046 `plain_team`), and the Plain Team account exists in production with its handle. The
bot's binary is built with `-tags plainteam` (the Dockerfile's default) and always links the AI
layer. There is no off switch: production refuses to start without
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
   private runbook's sealed store. Changing a seed is a key change every person sees, so they are set once.
5. **The age key** for the replica: `age-keygen` locally; `PLAIN_TEAM_AGE_IDENTITY` is the
   `AGE-SECRET-KEY-…` line, `PLAIN_TEAM_AGE_RECIPIENT` the `age1…` public key. Keep the
   identity in the sealed store too: without it the replica cannot be restored.
6. **Variables** on `plain-team`, by name:

| Variable | Value |
|---|---|
| `PLAIN_TEAM_ACCOUNT_ID` | The Plain Team account's id (`plain-server`'s `PLAIN_TEAM_ACCOUNT`) |
| `PLAIN_TEAM_SECRET`, `PLAIN_TEAM_ACCOUNT_KEY_SEED`, `PLAIN_TEAM_DEVICE_KEY_SEED`, `PLAIN_TEAM_PREKEY_SEED` | Step 4 |
| `PLAIN_TEAM_MAIL_KEY` | A reference to `plain-server`'s Resend key, `${{plain-server.PLAIN_RESEND_API_KEY}}` |
| `PLAIN_TEAM_MAIL_TO` | The owner's inbox for bug reports (the lead's private notes hold it; never in the repo) |
| `PLAIN_TEAM_MAIL_DAILY` | Unset (2) on Resend's free plan; raise it after Resend Pro |
| `PLAIN_TEAM_AI_PROVIDER`, `PLAIN_TEAM_AI_KEY` | **Required in production** (the bot does not start without them); the key is the one the owner made. `PLAIN_TEAM_AI_MODEL`: unset for the provider's default |
| `PLAIN_TEAM_AI_CONCURRENCY`, `PLAIN_TEAM_AI_TOTAL_DAY` | Unset: 4 calls at once and 1,000 answers a day. Production: `PLAIN_TEAM_AI_TOTAL_DAY` = `3000` |
| `PLAIN_TEAM_BUCKET_NAME`, `PLAIN_TEAM_BUCKET_ENDPOINT`, `PLAIN_TEAM_BUCKET_REGION`, `PLAIN_TEAM_BUCKET_ACCESS_KEY_ID`, `PLAIN_TEAM_BUCKET_SECRET_ACCESS_KEY` | Step 1, as references |
| `PLAIN_TEAM_AGE_IDENTITY`, `PLAIN_TEAM_AGE_RECIPIENT` | Step 5 |
| `PLAIN_TEAM_ENV` | Production: unset. The dev service only: `dev`, exactly. With it, a Plain Dev build (whose build number has no bundle of its own) is answered from `help-dev.json`; anything else is production |
| `PLAIN_TEAM_AI_MODERATION` | Unset (`on`): questions and replies go through OpenAI's free moderation first, when the provider is OpenAI; `off` skips it |
| `PLAIN_TEAM_AI_DAILY_USD`, `PLAIN_TEAM_AI_MONTHLY_USD` | Production: `PLAIN_TEAM_AI_DAILY_USD` = `6` and `PLAIN_TEAM_AI_MONTHLY_USD` = `30` (unset means 0.50 and 10). The month's cap is five full days at the day's cap. The provider's own hard limit is $50 a month per environment, so the bot stops first and the provider never cuts in. Past either cap people see "Can't answer right now, sorry. You can still send it to the team:". The dev service: `PLAIN_TEAM_AI_MONTHLY_USD` = `5` |
| `PLAIN_TEAM_EVAL_ACCOUNTS` | Production: unset (production ignores it and logs that once). The dev service: the eval account's id, as `plain-team-eval enroll` prints it (comma-separated if more than one) |
| `PLAIN_TEAM_EVAL_MONTHLY_USD`, `PLAIN_TEAM_EVAL_RUN_USD` | Production: unset. The dev service: `10` and `1.50`, the defaults; a value can only lower them, and `0` turns the eval off |
| `PLAIN_TEAM_RETRIEVAL` | Production: unset or `bm25`, never anything else until the owner changes `production_retrieval` in `tools/plain-friends/eval/gates.json` in the same step. The bot's AI stays off unless `eval/last-retrieval.json` has a record for this mode at the bar (step 9). The dev service: `hybrid` (or `embed`). Unknown values mean `bm25`; `embed` and `hybrid` need the OpenAI key |
| `PLAIN_TEAM_EMBED_DIR` | Unset on both: article vectors are cached beside the database (`/data`, the volume). Set it only to move the cache |
| `PLAIN_TEAM_EVAL_GRADER_SMOKE`, `PLAIN_TEAM_EVAL_GRADER_RELEASE` | Production: unset. The dev service: unset (`gpt-6-luna` and `gpt-6.1-terra`); a model with no price in `assist/prices.go` is refused |

   On **`plain-server`**, for Plain Team's cloud answers (`GET /v1/account/status`, `team_assist`). With `PLAIN_TEAM_ACCOUNT` set, `PLAIN_TEAM_AI_PROVIDER` (the bot's value) and its processor name are **required**: the server refuses to start without them (no switch):

| Variable | Value |
|---|---|
| `PLAIN_TEAM_AI_PROCESSOR_OPENAI`, `PLAIN_TEAM_AI_PROCESSOR_ANTHROPIC`, `PLAIN_TEAM_AI_PROCESSOR_GEMINI` | The company that processes the questions for that provider, as the Privacy Policy page names it (its `{PROVIDER}`; the app never shows it). One line, at most 64 characters. Not a secret. The one `PLAIN_TEAM_AI_PROVIDER` names is required; the others may stay unset. Dev: _(lead)_. Production: _(lead)_ |
| `PLAIN_TEAM_AI_RETENTION_DAYS` | Required with `PLAIN_TEAM_ACCOUNT`: within how many days the provider deletes what it gets, as its terms say: the policy page's `{N}`. 1 to 365. Dev and production: `30` (the provider keeps what it gets 30 days). Not a secret. Set it again if the provider or its terms change; nothing in the code holds the number |

   `plain-server check-config` prints `plain team: provider <id>, processor name set` when
   `PLAIN_TEAM_ACCOUNT` is set, and exits 2 naming the variable when either is missing.

   The bot's `PLAIN_TEAM_AI_PROVIDER` must be the server's: `plain-team check-config` reads the
   server's from `GET /v1/team/provider` and exits 2 when they differ.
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
     team:". The phone gives no help answers of its own. The same line shows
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

11. **Plain Team for every account.** A new account is Plain Team's friend from sign-up and is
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
     `team_backfill` job. Plain Team and the review account are
     never greeted. The dry run's M is the real number.
   - **No daily runs by hand.** The `team_backfill` job runs the backfill each hour. Eligible means
     a session seen in the last 14 days (so the welcome lands well inside the queue's 30 days): an
     account away longer is greeted the hour it is seen again. A greeting that could not be done
     (its tries spent, or nobody signed in) is tried again once a day by the `team_greetings` job;
     `team status` counts those as expired. Only a block, a ban or Delete Account end a greeting,
     and a chat the person deleted is never written into again.
   - **No push.** The backfill wakes no phone, at any hour: the friendship is made without a
     request, the bot's chat create is not a request (they are friends), and Plain Team's first
     message in a chat is never pushed. The thread is simply there the next time
     the person opens Messages. The bot sends at most 20 welcomes a minute.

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
