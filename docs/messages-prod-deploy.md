# Messages: production deploy checklist

Status: 2026-12-05, package 1 of `docs/research/messages-review-2026-12-05.md` (B1, B2). The
server code is ready; this is what the lead does by hand. Secret values never go in this file,
a commit, a log or a chat: set them in Railway's variables only.

## 1. Railway

- **Project** `plainbrowser-prod`, same workspace and plan as `plainbrowser-dev`. Set the
  usage alert and the hard usage limit (operations 9.1).
- **Service** `plain-server`: GitHub repo, root directory `/server`, watch paths `/server/**`,
  Railpack (`go build -o plain-server ./cmd/plain-server`), one replica. Branch: the one the
  TestFlight build is cut from (`main` once Messages merges), never `messages`'s day-to-day
  pushes.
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
| `PLAIN_APPLE_TEAM_ID`, `PLAIN_APPLE_KEY_ID`, `PLAIN_APPLE_PRIVATE_KEY` | Apple Developer, Keys: a new Sign in with Apple key for the prod App ID; the `.p8` text (required) |
| `PLAIN_APNS_KEY_ID`, `PLAIN_APNS_PRIVATE_KEY` | Apple Developer, Keys: an APNs key enabled for production; the `.p8` text (required) |
| `PLAIN_BUCKET_ENDPOINT`, `PLAIN_BUCKET_NAME`, `PLAIN_BUCKET_ACCESS_KEY_ID`, `PLAIN_BUCKET_SECRET_ACCESS_KEY`, `PLAIN_BUCKET_REGION`, `PLAIN_BUCKET_PATH_STYLE` | The prod bucket's credentials, as references; region and path style as on dev (required) |
| `PLAIN_RESEND_API_KEY` | New Resend key (section 6) (required) |
| `PLAIN_SUPPORT_EMAIL` | The published support address, as on dev (required) |
| `PLAIN_DB_VOLUME_BYTES` | The Postgres volume size in bytes (required; the `disk` check) |
| `GET_PLAIN_URL` | The public TestFlight link (later the App Store link). Unset: `/get` says Plain isn't available yet |
| `RAILWAY_HEALTHCHECK_TIMEOUT_SEC` | Unset (300) |

Leave unset (the prod defaults are right): `PORT` (Railway sets it), `PLAIN_ADDR`,
`PLAIN_HEALTH_ADDR`, `PLAIN_HOST_ROUTING` (on), `PLAIN_API_HOST` (`api.plainbrowser.com`),
`PLAIN_WEB_HOST` (`plainbrowser.com`), `PLAIN_APP_SCHEME`, `PLAIN_APPLE_AUDIENCES`,
`PLAIN_PASSKEY_RP_ID`, `PLAIN_PASSKEY_ORIGIN`, `PLAIN_AASA_APPS` (from the team id),
`PLAIN_APNS_TEAM_ID`, `PLAIN_APNS_TOPIC` (the prod bundle id), `PLAIN_MAIL` (`resend`),
`PLAIN_MAIL_FROM` (`Plain <signin@plainbrowser.com>`), `PLAIN_MAIL_DAILY_BUDGET` (90),
`PLAIN_STORAGE_BUDGET_BYTES` (50 GiB), `PLAIN_DB_MAX_CONNS`, `PLAIN_LOG_LEVEL`,
`PLAIN_SHUTDOWN_GRACE_S`, `GET_PLAIN_AUTO`.

Never set in prod: `PLAIN_DEV_AUTH_SECRET` (prod refuses to start with it). Set only by the
restore runbook: `PLAIN_RESTORE_ID`, `PLAIN_DB_MOVED` (operations 7.6).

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
- Bad deploys: fix forward, never roll back past a migration (operations 9.6).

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
5. `railway ssh -- plain-server status`: every job `ok`; the next day `expire_history` too.
