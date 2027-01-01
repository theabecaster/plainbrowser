# Messages: wire contract v1

Every
cryptographic object named here (device lists, prekeys, commits, envelopes, report manifests) is
defined byte for byte in `docs/messages-protocol.md`; this file says how they travel. JSON
fixtures: `docs/messages-fixtures/` (section 16), shared by the Swift and Go tests and later
Android.

## 1. Purpose

Every endpoint, event and push payload between the Plain app (and its extensions) and the Go
server, version 1: requests, responses, errors, who may call what, ordering, locks, limits and
what each side does on every failure. A server and a client written only from this file and the
protocol spec interoperate.

## 2. Depends on

| Spec | Assumption made here |
|---|---|
| `docs/messages-protocol.md` | All byte layouts, signature and sealing rules, classes and `notify` values, membership states, limits |
| `docs/messages-auth.md` | Owns sign-up, sign-in (Apple, passkey), linking, handle check and claim (`/v1/account/handle…`), sessions, sign-out (`POST /v1/auth/sign-out`), account deletion (`POST /v1/account/delete`) and their rate limits. A session token is `Authorization: Bearer <43 characters>`. Sessions start **unbound** and are bound to a device by this file's enrollment endpoints (§4); an unbound session gets 403 `device_required` elsewhere. Re-authentication "within 5 minutes" is a check auth offers. Auth's times are integer milliseconds too. Auth's own error codes are its §10. When a bound session ends in any way, auth runs this file's "device signed out" operation (§4) |
| `docs/messages-moderation.md` | Invite codes (12 Crockford base32 characters, 7-day life, mint limits, stored hashed), report manifest fields and limits, the `account_guard` lock row, `GET /v1/account/status`, and the ban (`account_banned`). `send_banned` is reserved for phase 2 and never returned in phase 1. This file carries invites and reports (§11, §12) in those terms |
| `docs/messages-operations.md` | Retention jobs (queue rows, staging and final attachments, dedup keys, idempotency keys), deletion lists, monitoring, and the restore step, which signs every device out and raises every `last_seq` (operations 7.4) |

## 3. Conventions

- **Base URL:** `https://api.plainbrowser.com` (prod), and the `dev` environment's own host for
  Plain Dev. Every path starts with `/v1`. A breaking change gets `/v2`.
- **Transport:** HTTPS only, HTTP/2. Bodies are UTF-8 JSON, `Content-Type: application/json`,
  except the event stream (`text/event-stream`) and an attachment's part (`application/octet-stream`, §9).
- **JSON:** I-JSON (RFC 7493): duplicate member names are refused (400 `malformed`), integers are
  0 to 2^53 − 1 unless stated, no fractions except `relevance-score`. Request members are required
  unless marked optional. The server ignores unknown request members; clients ignore unknown
  response members, unknown row kinds (after acknowledging them) and unknown event types.
- **Encodings:** 16-byte ids (accounts, devices, conversations, client ids, attachments, reports)
  are lowercase UUID strings. Prekey ids and every other binary value are base64url without
  padding, except `sha256` in attachment requests (standard base64, as S3 expects). Times are
  integer Unix milliseconds. Handles are lowercase without `@`.
- **Headers on every request:**

| Header | Value |
|---|---|
| `Authorization` | `Bearer <token>` (auth spec). Absent only on endpoints marked "no session" |
| `Plain-Client` | `ios/<CFBundleVersion>/<protocol version>`, e.g. `ios/412/1`. An unsupported protocol gets 426 `upgrade_required` |
| `Idempotency-Key` | A UUIDv7, required on the endpoints marked "idem" below. Rules under the table |

- **Idempotency keys.** The request hash is SHA-256 over the method, the path and the body bytes.
  The server inserts (account, key, request hash, state `running`) in the same transaction as the
  operation's effect and stores the response there before commit, so a key's effect and its
  answer commit together. A repeat with the same key and hash returns the stored response; while
  another request with the key is `running`, 409 `idempotency_in_progress` (retry after 1 s); the
  same key with another hash, 409 `idempotency_conflict`. Only 2xx answers and final refusals
  (400, 404, 410, 422) are stored, for 24 h. Answers that depend on time or state that can change
  (401, 403, 409, 429, 5xx) store nothing, so a retry with the same key runs again after
  re-authentication, a wait or a rebuild. A client keeps one key per intended operation while its
  outcome is unknown, and uses a fresh key only after a stored final refusal or after rebuilding the
  request body (for example a list re-signed after `version_conflict`).
- **Errors:** a non-2xx body is `{"error": "<code>", "message": "<English for logs>", ...details}`
  (the shape the auth and moderation specs use). Clients act on `error` only. Codes and client
  actions: §14. 429 and `not_ready` carry `Retry-After` (seconds) and `retry_after_s`.
- **Request size limits:** 413 `too_large` above them:

| Endpoint | Limit |
|---|---|
| `POST /v1/bundles`, `POST …/commits` | 4 MiB |
| `POST /v1/reports` | 2 MiB |
| `POST …/typing` | 256 KiB |
| `PUT /v1/account/profile` | 256 KiB |
| `PUT /v1/attachments/{id}/parts` | The part, at most 1 MiB (400 `malformed` above it) |
| everything else | 64 KiB |

- **Retries:** every write is safe to repeat: bundles by client id and hash, commits by commit hash,
  creating endpoints by `Idempotency-Key`, prekey uploads because identical prekeys are a no-op,
  and the rest because they set a state.

### Who may call what

The server checks, on every request, after the session (auth spec):

| Endpoint group | Allowed caller |
|---|---|
| Enrollment (§4: identity, device enroll, replace) | An unbound session of the account. A bound session too, for replace, and for device enroll when the list removes the session's own device (a phone that lost its database or keys but kept its token, storage S11.4): the session then moves to the new device id in the same transaction. A session already bound to the request's `device_id` gets 200 with the current version, however old the first answer is |
| `PUT /v1/account/devices`, prekeys, push | A bound session; prekeys and push for its own device only |
| Device lists, list history, handle lookup | Any bound session. An unbound session may read its **own** account's list and history, which enrollment needs |
| Queue, ack, single row, events | A bound session, for **its own device's** queue only |
| `GET …/commits` | A current member, or a former member for commits up to its removal or leave |
| `POST …/commits` | A bound session whose account is the commit's `actor_account` and whose device is its `actor_device` |
| Bundles, typing | A bound session whose account and device match every envelope's sender (the server fills `sender_*` from the session; protocol bindings check them) |
| `GET /v1/conversations/{id}` | A current member, or a former member as of its removal or leave (§5) |
| Read, visible, mute, accept, request delete | A current member |
| Attachment reserve | A current member, not in a request (§8) |
| Attachment finalize, parts, give up | The reserving account and device; to anyone else the upload does not exist (404) |
| Attachment download | An account that was a member at any time from the attachment's finalize until now (a removed member keeps what was shared before its removal) |
| Blocks, invites, reports | A bound session, for its own account |
| People Nearby (§8A) | A bound session, for its own account; resolve only while the caller has a live token |
| Site Comments reads (`read`, `replies`, `get`, `one`; §16a) | Anyone: no session, and `Authorization` is never read |
| Site Comments writes (§16a) | A bound session; delete for the comment's author only |
| Moderation notices (§12b) | Any session of the account, banned, unbound or without a handle too; its own entries only |

Anything else is 403 `forbidden` (404 `not_found` where existence itself is private: conversations
and attachments to non-members).

**Recheck under the locks.** A request is authenticated before it takes any lock, and a session can
end while it waits. So every transaction that writes, once it holds its locks, reads again that the
caller's session row exists and that its device is not signed out or removed (the caller's
`account_identity` row is in every such lock set, and ending a session's device takes it `FOR
UPDATE`); otherwise 401 `session_invalid` and nothing is written.

## 3A. Email sign-in

Auth §4A owns the rules. The wire:

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/auth/email/start` | none | `{"email"}` | 204. 400 `email_invalid`, 429 `rate_limited` (`retry_after_s`; also a source's 5 an hour and 10 a day), 502 `email_send_failed`, 503 `email_unavailable` |
| `POST /v1/auth/email/start` | any (ban OK) | `{"purpose": "reauth"}` | 204; the code goes to the account's address. 403 `email_no_method` |
| `POST /v1/auth/email/finish` | none | `{"email", "code", "allow_create"?}` | 201 or 200 SignedIn (auth §9). 401 `email_code_wrong` or `email_code_expired`. `allow_create: false` ("Sign in again"): 404 `no_account` instead of a new account. 429 `signups_paused` when a new account would pass the day's limit (auth §11) |
| `POST /v1/auth/email/finish` | any (ban OK) | `{"purpose": "reauth", "code"}` | 204 |
| `POST /v1/dev/email-code` | none, dev only | `{"secret", "email"}` | 200 `{"code"}`; 404 otherwise |

`GET /v1/auth/methods` adds `"email": true|false`.

## 3B. Plain Team

Plain Team is everyone's first friend, an account a bot runs. The server knows it as `PLAIN_TEAM_ACCOUNT`; with that unset none of this applies.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/auth/team` | none | `{"account_id", "device_id", "secret"}` (`secret`: 32 bytes, base64url) | 200 SignedIn, as the review-code sign-in answers, never a new account. `device_id` a live device of Plain Team: the session is bound to it at once and that device's earlier session ends (the device keeps its queue). `device_id` no device ever: an unbound session, to enroll it. 401 `team_secret_wrong` (another account, a wrong or short secret), 401 `session_invalid` (a device that is gone or another account's), 429 `rate_limited` (the shared finish limits per source address, auth §11; failures never lock the account), 404 when `PLAIN_TEAM_SECRET` is unset. The server keeps only the secret's hash and compares in constant time; every try is logged with the kind `team_sign_in`, never the secret |
| `GET /v1/team/provider` | none | | 200 `{"provider": "openai"\|"anthropic"\|"gemini"}`, the server's `PLAIN_TEAM_AI_PROVIDER` (the provider whose processor the privacy policy names), or `{"provider": null}` on a server with no Plain Team. For the bot's `check-config`, which fails when its own provider differs. No company name |
| `GET /v1/account/status` | any (ban OK) | | The active answer adds `"team_assist": "on"\|"articles"` (`on` wherever the server has a Plain Team: no switch) and, only while it is `on`, `"team_ai_provider": "openai"\|"anthropic"\|"gemini"` (the id the person's yes is tied to; never shown). No company's name goes to the app (the policy page names the processor, filled from `PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>`). It is `articles` only on a server with no Plain Team (`PLAIN_TEAM_ACCOUNT` unset); a server with one and no `PLAIN_TEAM_AI_PROVIDER`, processor name or `PLAIN_TEAM_AI_RETENTION_DAYS` does not start. A missing `team_assist` means `articles` |

The rules around it, all server-side:

- **Sign-up:** while Plain Team is an active account, every account-creating transaction makes the
  two `accepted` both ways (§8; no switch). An account made before Plain
  Team gets them at its first identity, or from the backfill. Plain Team is never added again after a block, a ban or a deleted chat.
- **The greeting:** the first `POST /v1/account/identity` of an account that has no block either
  way with Plain Team and has never had a greeting (an account from before Plain Team, not a
  review account, is made its friend there first) stores one (pending) and
  queues one `team_greet` row (§6) to Plain Team's devices only, in the same transaction. Start
  Fresh (identity replace), a new device and `plain-server team backfill` never make a second
  one. A ban, a block either way or Delete Account cancels a pending greeting in its own
  transaction and turns its queued `team_greet` rows `void`; a block before any greeting leaves a
  cancelled one, so an unblock or a backfill never greets; a ban does the same (source `ban`,
  migration 0049), and a block or ban cancels an expired greeting as it does a pending one. The first identity takes the account
  row and its guard first, the order a ban takes them, so the two never cross. The greeting is
  done when the server stores a message bundle in that DM from Plain Team, or from the person
  (they wrote first: the bot answers instead, and the queued row is voided). One still pending an
  hour after its row gets another row, at most 3 times; an hour after the third it expires. An
  account whose devices are all signed out has it expired. An expired greeting is armed again
  (tries from 0, a new row) once a day while the account has a live identity and a device signed
  in, no block or ban, and no message from Plain Team in any chat (team_dms): so only a ban, a block
  or Delete Account end it, and a chat the person deleted is never written into again. A message
  in the DM from either side marks an expired greeting done too. Delete Account removes the row.
- **Backfill:** `plain-server team backfill` and the `team_backfill` job each hour make the
  friendship and a greeting for accounts from before Plain Team that have a live identity and a
  session seen in the last 14 days (so the welcome lands well inside the queue's 30 days), 200 a
  UTC day across both.
- **No push for the welcome:** Plain Team's first message bundle in a DM makes no push job (it
  still counts as unread). Later ones push as any message.
- **Refusals:** a group create or add naming Plain Team, and Plain Team's DM create toward a
  banned account or one whose greeting was cancelled, answer 403 `not_allowed` ("Couldn't add").
  The person may still open the chat themselves. Plain Team's first message bundle in a DM whose
  greeting was cancelled (a welcome the bot already held) answers 403 `not_allowed` too, unless
  the person has written in that DM: then it is an answer and goes.

## 3C. The agents' account

`@plain.dev`, the account the owner's Mac's agents write to him from (auth §4B). The server knows
it as `PLAIN_AGENT_ACCOUNT`; with that or `PLAIN_AGENT_SECRET_HASH` unset the route is 404.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/auth/agent` | none | `{"account_id", "device_id", "secret"}` (`secret`: 32 bytes, base64url) | 200 SignedIn as `POST /v1/auth/team` answers, only for the account with the handle `plain.dev`. 401 `agent_sign_in_refused` for every refusal, a malformed body included. 429 `rate_limited` (5 tries an hour per address and 5 in all, auth §11). 404 when either variable is unset, and then its sessions answer 401 `session_invalid`. The server keeps only the hash |

## 4. Accounts, devices and prekeys

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/account/identity` (idem) | `device_id`, `account_key`, `list` {`dl`, `sig`} (version 1, this device only), `prekeys` [{`pk`, `sig`}] (5 windows) | 200 `{"version": 1}`. First device of a new account; binds the session to `device_id`. 409 `identity_exists` if the account already has a key |
| `POST /v1/devices` (idem) | `device_id`, `list` (current + 1, adding `device_id`; it may remove other devices in the same version, protocol §5 "Returning"), `prekeys` | 200 `{"version": n}`. A new device of an existing account, or a phone returning after its session ended; binds the session. 409 `version_conflict` with the current list. 400 `too_many_devices` when the new list holds more than 5 |
| `POST /v1/account/identity/replace` (idem) | `device_id` (new), `account_key`, `list`, `prekeys`; optional `ended` (up to 16 base64url tokens, auth §7.8) | 200 `{"version": n}`. Protocol §6; binds the session to the new `device_id`. 403 `reauth_required`. 429 `rate_limited` with `retry_after_s` after 3 replacements in 24 hours (review accounts exempt; checked before the grant is spent), unless `ended` proves this phone was the account's before the run's first, once in any 24 hours (auth §7.8). Ends every other session of the account, bound or unbound, with the reason `device_replaced`, and queues one email to the account's address (§4D) |
| `PUT /v1/account/devices` | `list` {`dl`, `sig`} | 200 `{"version": n}`. Removals and other changes by a bound device. 409 `version_conflict` with the current list |
| `GET /v1/accounts/{account_id}/devices` | — | 200, below. 404 `not_found` |
| `GET /v1/accounts/{account_id}/devices/history?after=v&limit=n` | — | 200 `{"lists": [{"dl", "sig"}]}`: lists with version > `v`, ascending, `limit` ≤ 100 (default 100). Includes lists signed by retired keys (protocol §5, §10) |
| `POST /v1/devices/me/prekeys` | `prekeys` [{`pk`, `sig`}], 1 to 10; optional `keep_long` (bool, §6 "Long keeping") | 200 `{"windows_ahead": n}`, with `row_life_s` when `keep_long` is true. A prekey identical to a stored one is a no-op; a different one overlapping a stored window is 400 `bad_window`, but for the replacement in "Long keeping" |
| `PUT /v1/devices/me/push` | `token` (hex), `environment` (`sandbox`, `production`: the APNs host of the profile the build was signed with, read by the app from that profile, not from its build configuration), `push_secret`, `filtering` (bool), optional `activity_token` and `activity_tag` (countdowns, §5 "Countdowns"), optional `activity_in_place` (bool, below) | 204. A token names one install: any other device row holding the same token loses it (and its activity token and tag) in the same transaction |
| `DELETE /v1/devices/me/push` | — | 204. The activity token and tag go with the push token |
| `GET /v1/handles/{handle}` | — | 200 `{"account_id", "handle"}`; 404 `not_found`. Exact match only. 60 lookups an hour per account |

**`activity_in_place`**: this install's Live Activity reads the content
state's `"k"`, so a sender's replace may move its card in place. Builds from b77 send `true` on every
registration; an absent field (b68 to b76) stores `false`, and every registration stores what it
says, so a downgrade turns it off. Stored in `devices.activity_in_place` (migration 0047).

**`activity_token` and `activity_tag`** (countdowns tier B, `docs/research/chat-timer-plan.md`): `activity_token` is the Live Activities push-to-start token from
`Activity<CountdownActivityAttributes>.pushToStartTokenUpdates`, lowercase or uppercase hex of 16 to
100 bytes (200 hex characters, what the push client sends). `activity_tag` is the device's opaque
per-install `accountTag` (1 to 64 characters of `[A-Za-z0-9_-]`, computed as a truncated HMAC of the
signed-in account ID under a 32-byte per-install Keychain secret so two devices of one account carry
distinct tags and cannot be linked through APNs), stored per device row only (`devices.activity_tag`),
never logged, and copied into that device's push-to-start `attributes` as `"a"`. Both have three
states: **absent** keeps the stored value (old builds, plain token refreshes, or an unreadable
install secret failing closed), **`null`** clears it (Live Activities turned off, Don't Allow), a
**string** sets it. Another shape is 400 `malformed`. `activity_token` follows the device's
`environment` (no environment of its own); `activity_tag` goes whenever `activity_token` goes:
`activity_token: null`, an `environment` change that clears `activity_token`, `DELETE`, sign-out,
removal, the restore step, an APNs 410 on either token, or another device row taking over the push
token or activity token. An APNs 410 (or `BadDeviceToken`, `DeviceTokenNotForTopic`) on a
push-to-start clears only `activity_token` and `activity_tag`, and only if the stored token is still
the one that failed. A device with an `activity_token` and no `activity_tag` is not picked as a
target at bundle accept (it gets the normal message push and spends no start quota); if its tag is
cleared before the start runs, the send-time guard skips it with outcome `no_tag` and sends no push.
The app sends both at every `pushToStartTokenUpdates` yield, at sign-in
and at device registration (omitting both if the per-install secret cannot be read, leaving stored
values untouched); Sign Out erases the install secret so a new sign-in registers a new tag.

`GET /v1/accounts/{account_id}/devices` answers:

```json
{"account_id": "…", "handle": "ben", "deleted": false,
 "list": {"dl": "<base64url DL>", "sig": "<base64url>"},
 "devices": [{"device_id": "…", "dormant": false, "signed_out": false,
              "prekeys": [{"pk": "<base64url PK>", "sig": "…"}]}]}
```

`prekeys` holds the active prekey whose window contains server time and the next one (protocol §7).
A deleted account answers `deleted: true` with no `devices`, and with its last `list` while its
list history is kept (operations 5.4), so its old commits can still be checked (protocol §10). An account that has not
published an identity yet (sign-up finished, enrollment did not) answers `list: null` and no
`devices`; the app then publishes the first identity (`POST /v1/account/identity`), whatever
auth's `created` said.

**Server checks** (protocol §5 to §7): signatures, version and `prev_hash` compare-and-set, the
5-device cap, `issued_at` skew, device ids never reused, the publishing device in the list (except
when it removes itself), prekey windows and overlaps. Any failure is 400 (`bad_signature`,
`bad_version`, `bad_window`, `device_id_reused`, `too_many_devices`, `clock_ahead`) and changes
nothing.

**Enrollment side effects**, in the enrolling transaction: the session is bound; for every
conversation the account is in, the server enqueues the conversation's head commit as a `commit`
row to the new device (protocol §10, bootstrap). Locks: the conversations it read (2), then the
account's `account_identity` (3, `FOR UPDATE`); then it reads the account's conversations again,
and if the set changed (an add committed in between), it rolls back and starts over. Adds take the
added account's `account_identity` `FOR SHARE`, so none can commit after that re-read.

**Sign-out** is auth's `POST /v1/auth/sign-out`. When the account key is present and another device
remains, the app first publishes a list without the device (`PUT /v1/account/devices`; a list
cannot be empty, so the last device only signs out). Either way the server marks the
**device signed out**: its prekeys are retired, it is dormant for good, its push token and queue
are deleted, and no prekey or session is accepted for it again. The server runs the same
operation, in the same transaction, whenever a bound session ends any other way: revocation or
expiry (auth §7.5) and the restore step (operations 7.4). The device id stays in the list until a
list removes it; the phone returns as a new device and drops its old entry in its enrollment list
(protocol §5 "Returning"). `GET …/devices` reports such a device with `dormant: true` and
`signed_out: true`; the account's next enrollment removes it (protocol §5 "Dormant entries").
A device whose own list removes it loses its session in that transaction (auth §7.5), so its
`POST /v1/auth/sign-out` afterwards answers 401 `session_invalid`, which the app takes as signed out.

## 4A. The account's own profile

The sealed blob of protocol §9A: the account's name and photo, opaque to the server.

| Method and path | Body | Answer |
|---|---|---|
| `GET /v1/account/profile` | — | 200 `{"revision": n, "blob": "<base64url>", "updated_at": ms}`; with none stored, `{"revision": 0, "blob": null, "updated_at": null}` (never 404, so a 404 means a server without the route) |
| `PUT /v1/account/profile` | `{"base": n, "blob": "<base64url>"}` | 200 `{"revision": n + 1}`. 409 `revision_conflict` with `revision` (the current one) when `base` is not the current revision. A repeat whose `base + 1` is the current revision and whose blob is byte-equal to the stored one answers 200 with that revision (a lost answer, retried). 400 `bad_request` for a blob under 45 or over 163,840 bytes, or not version 1 |

- **Caller:** any session of the account, bound or not, in `pending_handle` or active
  (auth's `NeedAccount`); not a banned account (403 `account_banned`). Answers carry
  `Cache-Control: no-store`; refusals use auth's codes (auth §10).
- **Body limit:** 256 KiB (§3 table); 413 `too_large` above.
- **Rate limits:** `GET` 120 an hour, `PUT` 30 an hour, per account (auth §11). Checked before
  the transaction.
- **Writes:** in one transaction, with the account row `FOR UPDATE` and the caller's session
  checked live under it (§3 "Recheck under the locks"): compare `base`, then store the blob,
  `revision + 1` and `updated_at`. A stored write sends `profile` `{"revision"}` to the account's
  other devices' streams (every device when the caller is unbound), in the same transaction; a
  repeat or a conflict sends nothing.
- **[app]** Every connect reads the profile again (an activation, a reconnect), at most every
  `FixedChoices.messagesProfileRecheck` (30 s); the `profile` event, and a `profile` body
  (protocol §9) from another device of the account that names another name, read it at once.
  An older server without the event: the body still carries the rename.
- **Deletion:** the row goes in auth §8 step 3. The restore step (operations 7.4) leaves it: a
  restored, older revision answers the next write with `revision_conflict`, and the app reads
  again.

## 4B. The account's settings

The sealed record of protocol §9B (docs/messages-account-data.md §3): Read Receipts, pins,
"marked unread", deleted conversations, verified and accepted keys. Opaque to the server.

| Method and path | Body | Answer |
|---|---|---|
| `GET /v1/account/settings` | — | 200 `{"revision": n, "blob": "<base64url>"}`; with none stored `{"revision": 0, "blob": null}` |
| `PUT /v1/account/settings` | `{"base": n, "blob": "<base64url>"}` | 200 `{"revision": n + 1}`. 409 `revision_conflict` with `revision` when `base` is not the current revision; a repeat whose `base + 1` is current and whose blob is byte-equal answers 200 with that revision. 400 `malformed` for a blob under 45 or over 65,536 bytes, or not version 1 |

- **Caller:** a bound session (`NeedBound`); 403 `device_required` otherwise.
- **Writes:** under the caller's lock 3 (shared) and the live session check, then a leaf advisory
  lock on the account's settings. A stored write sends `settings` `{"revision"}` to the account's
  other open streams (§6 "Event stream").
- **Limits:** body 128 KiB; `GET` 240 and `PUT` 120 an hour per account.
- **Deletion:** with the account (operations 5.1).

## 4C. The history log

The sealed records of protocol §9C (docs/messages-account-data.md §4): every envelope the
account's devices accepted, kept once per record id, numbered per account by `pos` from 1.

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/history/records` | `{"records": [{"id": "<16 bytes, base64url>", "blob": "<base64url>"}]}`, 1 to 100 | 200 `{"head", "floor", "stored"}`. An id already stored or forgotten is skipped; new ones take the next `pos`. 400 `malformed` for an id not 16 bytes or a blob under 45 or over 32,829 bytes or not version 1. 507 `history_full` when what the write adds (after skipping ids already stored, and after the account's own trim) would take the server's total past its cap; a retry of records already stored is never 507 |
| `GET /v1/history/records?after=pos&limit=n&bytes=b` | — | 200 `{"records": [{"pos", "id", "blob"}], "head", "floor"}`: records above `after`, ascending, `limit` 1 to 500 (default 200), `bytes` optional (§6 "Page size in bytes"), from one snapshot. 429 `quota` past the day's read budget (below), with `retry_after_s` to the end of the UTC day |
| `POST /v1/history/forget` | `{"ids": [...]}`, 1 to 200 | 204, never 507 since migration 0027. The records go and their ids are not stored again. Forgotten ids are bounded at 200,000 per account, counting only ids not forgotten before: at the bound, the account's ids forgotten more than 90 days ago (past the queue's 30-day row life and the 35-day snapshot re-upload window; 217 days while a device of the account keeps long, §6) make room; if none are that old, the records still go and only the new ids are not remembered, so a late copy could be stored again (the app forgets it again when it sees it). Before 0027 the bound answered 507 `history_full` and deleted nothing; the app drops a batch refused that way, so it never holds back later forgets |

- **Caller:** a bound session (`NeedBound`); 403 `device_required` otherwise. Each account sees
  only its own log.
- **Writes:** under the caller's lock 3 (shared), the live session check, then a leaf advisory
  lock on the account's log. A write that stored anything sends `history` `{"head"}` to the
  account's other open streams.
- **Caps:** each record counts its blob plus 256 bytes for its row (the tuple and its two index
  entries), so the caps hold real disk space. 64 MiB per account: above it the oldest records go,
  just enough of them, and `floor` becomes the highest `pos` cut. 8 GiB for the whole server: a
  running total in 16 shards (`history_space`, kept by a trigger on `history_logs`), read without a
  global lock, so uploads of different accounts never wait on each other; concurrent uploads can
  pass the cap together by at most their own batches. Above it uploads answer 507 and are logged;
  sending messages is not affected.
- **Limits:** body 4 MiB; uploads and forgets 1,200 an hour, reads 600 an hour per account.
- **Read budgets:** history bytes sent per UTC day, about what the pages
  cost on the wire: 256 MiB per account (`PLAIN_HISTORY_READ_ACCOUNT_BYTES`, four full restores of
  the 64 MiB cap) and 4 GiB for the whole service (`PLAIN_HISTORY_READ_TOTAL_BYTES`, egress inside
  the cost cap). A page is charged with what it holds, between the read and the answer, so
  concurrent reads pass a budget by at most one page; it counts whether or not the client stayed
  for it. A page without records is not charged. Past either, reads answer 429 `quota` until the UTC day ends; uploads, forgets and
  everything else go on. The app keeps its cursor and reads on at a later catch-up or `history`
  event, signed in, with no error shown: history arrives late, never lost. `/readyz` shows
  `history_reads` from 80 % of the service's budget (operations 9.2).
- **Deletion:** the records, the forgotten ids and the head go with the account (operations 5.1).

## 4D. A new device's journey

**Start Fresh** (`identity/replace`, §4): limited to 3 in 24 hours per account, counted from
`retired_account_keys` under the account lock; review accounts (`email_identities.review`) are
exempt. One more in any 24 hours goes to a phone whose `ended` list proves it was the account's
before the run's first Start Fresh (auth §7.8). The replacing transaction ends every other session of the account and writes one
`start_fresh_mail` row; the minute job `start_fresh_mail` sends one text-only email ("Your Plain
messages were reset": what happened, then three steps if it was not you; no link) to the account's address when it has one and it is not a
review address, counted against the daily send budget. The row goes once the email is sent or
can never be (no address, a review address, the account gone); a failed send (the budget, the mail
provider, a restart mid-send) is tried again after 10 minutes, each wait twice the last, 9 tries
(about 42 hours) before it is dropped and logged.

**Use Another Device** (protocol §6A): a relay of bytes the server cannot open.

| Method and path | Caller | Body | Answer |
|---|---|---|---|
| `GET /v1/account/joins/status` | any session with a handle | — | 200 `{"can_join": "ready" \| "update" \| "none"}`: `ready` when a device of the account that is not signed out reported `joins`; `update` when such devices exist and none did; `none` otherwise and for review accounts |
| `POST /v1/account/joins` | unbound session | `{"join_id" (16 bytes), "kind" (1 iPhone, 2 iPad), "commit" (32 bytes)}` | 201 `{"expires_in_s": 600}`. A session keeps 2 live unanswered joins; a third deletes the oldest unanswered one (an answered join stays until it is read or expires). 403 `join_unavailable` for a review account, `forbidden` for a bound session. Sends `join` `{join_id, kind, expires_in_s}` to the account's streams |
| `DELETE /v1/account/joins/{join_id}?reason=cancelled\|failed` | the registering session | — | 204. Sends `join_ended` `{join_id, reason}` |
| `GET /v1/account/joins/live` | bound | — | 200 `{"joins": [{join_id, kind, expires_in_s}]}`: live joins not yet answered |
| `GET /v1/account/joins/{join_id}` | bound, same account | — | 200 `{kind, commit, at_cap}`; one 404 `not_found` for expired, answered or another account's. `at_cap`: the account has 5 live devices (signed-out and dormant ones do not count: enrollment drops or evicts them) |
| `PUT /v1/account/joins/{join_id}` | bound, a device in the current list | `{"enc" (32 bytes), "blob" (16 to 512 bytes)}` | 204 once; 409 `join_used` after. Sends `join_ended` `{join_id, "sent"}` |
| `GET /v1/account/joins/mine/blob` | the registering session | — | 204 until one of its joins is answered, then 200 `{join_id, enc, blob}` until it enrolls, deletes it, or it expires (reading does not consume it) |
| `PUT /v1/devices/me/joins` | bound | — | 204: this build can scan a join code |

`POST /v1/devices` takes `"joins": true` too. Enrolling deletes the session's joins
(`join_ended` `used`); a session that ends (Sign Out, an expiry, a replacement) takes its joins
with it (`join_ended` `cancelled`, in the same transaction); `identity/replace` and account
deletion delete the account's. Joins live 10
minutes; every read checks the expiry and the minute job `expire_joins` deletes them. The
`join` and `join_ended` events are ephemeral (§6 "Event stream"): a device that opens Plain later
reads `/joins/live`.

## 5. Conversations, commits and bundles

### Endpoints

| Method and path | Body | Answer |
|---|---|---|
| `GET /v1/conversations` | — | `{"conversations": [{"id", "kind", "membership_version", "state", "muted_until"}]}`: every conversation the account is in |
| `GET /v1/conversations/{id}` | — | `{"id", "kind", "membership_version", "last_seq", "members": [{"account_id", "role", "state"}], "muted_until"}`. A former member gets the conversation as of the commit that took it out ("Former members", below) |
| `GET /v1/conversations/{id}/commits?after=v&through=w&limit=n` | — | `{"membership_version", "commits": [{"seq", "commit", "sig"}]}`, versions in (`v`, `w`], ascending, `limit` ≤ 100 (default 100); `through` optional (default: head; a number above 2^53 − 1 counts as that limit). Kept for the conversation's life |
| `POST /v1/conversations/{id}/commits` | `commit`, `sig`, optional `bundle` (class `control`, at the commit's `new_version`, normally a `group_meta`) | 200 `{"seq", "membership_version", "bundle_seq", "duplicate"}`; `bundle_seq` is null without a bundle |
| `POST /v1/bundles` | a bundle object, optional `countdown` or `countdown_change` ("Countdowns" below) | 200 `{"seq", "accepted_at", "duplicate"}`, plus `"countdown": "accepted"` or `"skipped"` when the bundle carried a countdown member (a duplicate answers what the first accept did) |
| `POST /v1/conversations/{id}/typing` | `membership_version`, `envelopes` (class `ephemeral`, `ct` 528 bytes) | 202. Not stored; delivered to open streams only. 1 per 3 s per device per conversation |
| `POST /v1/conversations/{id}/accept` | — or `{"proof": {"ap", "sig"}}` (§8, optional) | 204, or 200 `{"proof": true}` when the proof was checked and is stored. Ends this account's `request` state (§8) |
| `DELETE /v1/conversations/{id}/request` | — | 204. DM requests only (§8) |

**Names.** A conversation's `kind` is `dm` or `group`. A member's `role` is `member` or `admin`
(the commit's role 1 and 2, protocol §10). A member's `state`, and the `state` of `GET
/v1/conversations`, is that account's own state in the conversation: `accepted`, `request` or
`deleted` (§8; the same strings as the `conversation_state` row, §6). `GET /v1/conversations/{id}`
also carries `generation` (§8): the current DM request generation, or null. A member of a DM whose
accept statement the server holds also has `proof` `{"ap", "sig"}` (§8).

**Commits.** A commit with `pred_version` 0 creates the conversation: 409 `exists` (with the
existing version 1 commit) if the id is taken, and a DM's id must be the DM id of its two members
(protocol §4). Idempotency: the server keeps every applied commit's hash with the hash of its companion
bundle (or none); a repeat of an applied commit (same `commit_hash`) with the same companion
answers its first result with `duplicate: true`, **before** the freshness check; with another
companion or none where there was one, 409 `idempotency_conflict`. Otherwise the commit must extend
the head (409 `membership_stale` with `membership_version` and the missing `commits`). A commit
that fails protocol §10's checks (bytes, signature, an actor or change the rules do not allow) is
400 `malformed` and changes nothing. A group
create or add that names an account that blocked the actor, or that the actor blocked, or one
over its group-request limit (§8), is 403 `not_allowed` ("Couldn't add @ana."). Create and add run
the same checks.

**Former members.** An account that a commit took out of a group, by a removal or its own leave,
gets the same answer shape for `GET /v1/conversations/{id}`, drawn only from commits it may read
itself: `membership_version` and `last_seq` are those of the commit that took it out, `members`
holds only its own entry, with its last `role`, and `muted_until` and `generation` are null. Its
`state` is always `request`: the server keeps none for it, and `request` promises nobody anything.
Nothing that happens later changes the answer, until the account is added again. A phone that was
away builds the chat from the row that added the account, and the row that took it out closes it.
`GET /v1/conversations` does not list the group, and an account that was never a member gets 404.

### The bundle object

```json
{"client_id": "…", "conversation_id": "…", "membership_version": 3,
 "membership_hash": "<base64url>", "excluded": [], "retract_seq": null,
 "hash": "<base64url SHA-256>",
 "envelopes": [{"device_id": "…", "prekey_id": "…", "class": "message", "notify": "normal",
                "enc": "…", "ct": "…"}]}
```

- `class` per envelope: `message`, `control` or `self`. The non-`self` envelopes of one bundle all
  have one class, the bundle's class; a bundle of only `self` envelopes is a `self` bundle (a
  `sync`, protocol §9).
- `retract_seq`: the `seq` of the message an `unsend` retracts, else null. Required when any
  envelope has `notify` `retract`.
- **Bundle hash** = SHA-256 of:

```
label("plain.bundle.v1")
id    client_id
id    conversation_id
u64   membership_version
hash  membership_hash
u64   retract_seq            0 when null
u8    e ; e x id excluded            sorted, unique
u16   n                              1..160
n x { id device_id ; id prekey_id ; u8 class ; u8 notify ; key enc ; u32 len ; ct }   sorted by device_id
```

The server recomputes it; a mismatch is 400 `hash_mismatch`.

### What the server checks, in order

1. Shape: 1 to 160 envelopes, one per device; class and `notify` pairs allowed (protocol §8);
   `ct` one of the legal lengths (32784 only for a single-envelope `control` bundle); `enc` 32
   bytes. Else 400 (`malformed`, `bad_class_notify`, `bad_length`).
2. `hash` matches. Else 400 `hash_mismatch`.
3. `client_id` is a UUIDv7 at most 10 minutes ahead (400 `clock_ahead`) and at most 30 days behind
   (410 `expired`).
4. Dedup key `(account, device, client_id)`: same hash, 200 with the first answer and `duplicate:
   true`; other hash, 409 `id_reused` with the first `seq`.
5. Sanctions (moderation): 403 `account_banned`. (`send_banned` with `until` is reserved for
   phase 2 and never returned in phase 1.)
6. The conversation exists (404 `not_found`); the sender is a current member (403 `not_member`);
   `membership_version` and `membership_hash` are the head (409 `membership_stale` with the
   head's `membership_version` and the `commits` above the bundle's version; when the bundle's
   version is the head's or higher, the head commit alone. Protocol §10 rule 9 says what a
   client does when the head is below its own).
7. Audience (protocol §8): a `message` bundle covers exactly the required devices, the sender's
   own included; `excluded` names only member accounts, never the sender; `control` and `self`
   envelopes address only allowed devices. Else 409 `devices_changed` with, per differing
   account, its current `list`, `devices` and prekeys (as in §4).
8. Each `prekey_id` is an active (not retired) prekey of that device whose `not_before − 10 min`
   has passed and whose `not_after + 10 min` has not (checked here against the transaction's
   time, whether or not the retirement job has run). Else 409 `prekey_stale` with those devices' current prekeys.
9. `retract_seq` names a message of this conversation sent by this account within 24 h (400
   `bad_retract`).
10. Requests and rates (§8; moderation limits; §15 for `control` and `self` bundles): 403
    `request_pending`, 429 `rate_limited`.

Every refusal writes nothing, so the client may change the bundle and resend with the same
`client_id`. Steps 4 to 10 run inside the transaction below, under its locks.

### Countdowns (tier B)

The feature's rules: `docs/research/chat-timer-plan.md`. Two optional
top-level members of the bundle object, beside its envelopes and outside its hash:

| Member | Shape | Rides on |
|---|---|---|
| `countdown` | `{"key", "duration_s"}`: `key` is the countdown's `countdownKey` = base64url(SHA-256(`label("plain.countdown.v1")` ‖ conversation id ‖ sender account ‖ client id)[0:16]) (22 characters; MessagesCore `CountdownBody.key`), `duration_s` an integer 60 to 14,400 | a `message` bundle whose non-`self` envelopes are all `normal` or `ping`, not an unsend |
| `countdown_change` | `{"key", "add_s": 300}` (+5 Min), `{"key", "cancel": true}` or `{"key", "unsend": true}`: exactly one of the three | `add_s`, `cancel`: a `message` bundle (the change message). `unsend`: the countdown sender's unsend bundle of the countdown message itself (`retract_seq` = its seq) |

**Never a refusal.** The bundle is checked and accepted exactly as without them. Countdown
metadata the server does not take is **skipped**: the answer says `"countdown": "skipped"`, nothing
is started or changed, the message's pushes are as usual, and the client never retries it. Skipped:
a member out of shape (not an object, a missing or extra action, a key that is not 22 base64url
characters, `duration_s` not an integer in range, `add_s` other than 300; any JSON number is
accepted on the wire for `duration_s` and `add_s` so a bad number never refuses the message); both
members at once; the wrong bundle class; a start whose `key` is not the key of (this
conversation, the sending account, this bundle's `client_id`); a change whose key names no
countdown, or one of another conversation or another sender; `add_s` or `cancel` when the
countdown is not running at the bundle's `accepted_at` (cancelled, replaced, unsent, or past its
end), a fourth extension; an `unsend` of a countdown already unsent or with another `retract_seq`;
the quotas and the breaker below. Changes apply in `seq` order:
the conversation lock serializes them, and each is checked against the end the server holds at
that bundle's `accepted_at`. A JSON `null` member is the same as an absent one; a member name in
another case is unknown and ignored, as every unknown member (S20).

**End.** `ends_at` = the countdown message's `accepted_at` + `duration_s` + 300 s per accepted
extension (at most 3). One countdown runs in a conversation at a time: a start while another
sender's countdown there still runs is skipped (no row, no push-to-start; the message goes as an
ordinary one), and a start while the same sender's own runs ends that one (`replaced`, its end
push at once) and runs instead, so the Lock Screen follows the bubbles. Both compare in
whole milliseconds, as the phones do.

**Quotas** (all skip, never refuse): at most 2 running with cards per sender (a start past it is
still recorded, card-less, so +5, Cancel and the one-running rule agree with the phones); a
recipient device gets at most 6 starts an hour (beyond that the countdown is taken without that
device; this is what bounds a start, Cancel or replace loop on one phone); no new start with
recipients while 8,000 channels are live (Apple allows 10,000 per environment). No hourly or daily
cap per sender.

**Fan-out.** The push-to-start goes to every device the bundle itself was addressed to, of an
account other than the sender's, whose account would get a push for a `normal` message now
(accepted, not muted, not blocked either way, not banned), that has both an `activity_token` and an
`activity_tag`. For those devices the message's own push is **passive** (list only, no sound, §13);
everyone else gets the message's push as usual. No qualifying recipient device: the countdown is
recorded (for its changes and quotas) and nothing is sent.

### Locks and the accepting transaction

One global lock order for every transaction in this spec (auth's and moderation's account-level
order comes first where they apply). Rows are always locked in this order, each group sorted by
id:

1. `account_guard` rows, `FOR UPDATE`: the acting account's (moderation: serializes its quota
   checks), plus every account whose own limits the operation consumes (a group create or add
   locks each added account's, for its 5-request limit; a block locks both accounts').
2. `conversations` row(s), `FOR UPDATE`.
3. `account_identity` rows (one per account: key, list version, list hash), `FOR SHARE` to read
   lists and dormancy, `FOR UPDATE` to publish a list, upload prekeys, revoke or replace.
4. `prekeys` rows, `FOR SHARE` to seal against, `FOR UPDATE` to retire.
5. `device_queues` rows (each device's `last_q`), `FOR UPDATE`.

A transaction that aborts on a deadlock or serialization error is retried up to 3 times, then
answers 503 `unavailable`.

Accepting a bundle:

1. Lock 1; lock 2 (the conversation); lock 3 for every member account; lock 4 for the prekeys
   used. Run checks 4 to 10.
2. `UPDATE conversations SET last_seq = last_seq + 1 RETURNING last_seq` gives `seq`.
3. Insert the dedup key (kept 37 days) and the message's counting rows (§7).
4. Lock 5 for every recipient device; `UPDATE device_queues SET last_q = last_q + 1 RETURNING
   last_q` gives each queue number; insert the rows. Envelope rows between two accounts where one
   blocked the other are not inserted (§8).
5. Insert one notification job per recipient row whose precedence allows a push (notifications
   spec §5). For a `retract`, recount (§7).
6. Commit. Then `NOTIFY queue, '<device id>'` per recipient device (below, "Notifications").

A commit and its optional bundle are one transaction that takes its whole lock set once, in
order: 1 (the actor's and every added account's `account_guard`), 2, 3 (old and new members), 4
(the bundle's prekeys), 5 (every device receiving the `commit` row or an envelope). It writes a
`commit` row for every device of every account in the old or new member list, then the bundle at
the new version. List publications, revocations and prekey uploads take 3 (`FOR UPDATE`), then 4, then
5 for the `device_list` rows and for `keep_long`. Prekey retirement takes 4, then reads the device's `last_q` as the
watermark. Enrollment takes 2 for each conversation of the account (sorted), then 3, then 5.

Because each device's counter row stays locked until commit, its queue numbers become visible in
increasing order with no gaps, and every bundle sees a stable audience and stable prekeys.

## 6. Queue, acknowledgement and the event stream

### Rows

Every device has one queue across all its conversations, numbered from 1 by `q`, contiguous. A
conversation's `seq` only grows, below 2^53, and may jump (a restore raises it, operations 7.4);
clients never assume it is contiguous. Row kinds:

| `kind` | Members |
|---|---|
| `envelope` | `q`, `seq`, `at`, `conversation_id`, `sender_account`, `sender_device`, `client_id`, `class`, `notify`, `retract_seq` (or null), `prekey_id`, `enc`, `ct` |
| `commit` | `q`, `seq`, `at`, `conversation_id`, `commit`, `sig` |
| `device_list` | `q`, `at`, `account_id`, `list` {`dl`, `sig`} |
| `account_deleted` | `q`, `at`, `account_id` |
| `team_greet` | `q`, `at`, `account_id`: Plain Team's devices only (§3B): greet this account. Every other app files it as processed and ignores it |
| `conversation_state` | `q`, `at`, `conversation_id`, `state` (`accepted`, `request`, `deleted`), `generation` (DM requests, else null), `muted_until` (or null). This account's state changed on another device or by the server |
| `request_accepted` | `q`, `at`, `conversation_id`, `account_id`, optional `proof` `{"ap", "sig"}` (§8): the recipient of the sender's request accepted it; the sender's outbox may release held items |
| `block` | `q`, `at`, `account_id`, `blocked` (bool): this account blocked or unblocked someone on another device |
| `void` | `q`, `at`: a row withdrawn after it was queued (a deleted request, a block, an envelope whose sender deleted the account, operations 5.1) |

`notify` on an `envelope` row may be `normal` where the sealed header says `ping` (the ping cap);
never any other difference (protocol §8, opening step 4). Rows are never removed below `head`
except by acknowledgement, expiry, or revocation of the device; anything withdrawn becomes `void`.

### Endpoints

| Method and path | Answer |
|---|---|
| `GET /v1/queue?after=q&limit=n&bytes=b` | `{"rows": [...], "head": h, "expired_through": x, "retired_prekeys": [{"prekey_id", "watermark"}]}`: rows with number > `after`, ascending, `limit` 1 to 500 (default 200), `bytes` optional ("Page size in bytes" below). All four members come from one `REPEATABLE READ` snapshot. `expired_through`: the expiry job deletes only a contiguous prefix: the largest `x` such that every
unacknowledged row ≤ `x` is past its life (rule 4); all rows ≤ `expired_through` are gone, none above
it were expired. `retired_prekeys` lists this device's retired prekeys not yet 31 days past `not_after` (longer with "Long keeping") |
| `GET /v1/queue/rows/{q}` | The one row, for the NSE's fetch hint (protocol §8). 404 `not_found` if acknowledged or expired. Does not acknowledge |
| `POST /v1/queue/ack` `{"through": q}` | 200 `{"acked_through": q}`. Deletes rows ≤ `q`. Lower than the stored value: no change. Above `head`: 400 `ack_ahead` |

**Page size in bytes.** `bytes` (once, 1,024 to 1,048,576, else 400 `malformed`) is the largest
answer body the client wants, JSON and base64 included. The page then ends before the first row that
would pass it, or at `limit`. It always holds at least one whole row when one is waiting, so a single
large row can exceed `bytes`. While the last row's `q` is below `head`, the client asks again; an
empty page ends the read, also below `head`. Without `bytes`, only `limit` ends a page.
`GET /v1/history/records` (§4C) takes it the same way, with `pos` for `q`; there an empty page below
`head` is normal, since forgetting the newest records leaves `head` where it was.

A server that does not know `bytes` ignores it. A client that sends it must therefore take any page
`limit` allows, however much larger than it asked for, and lower `limit` when such a page does not
get through.

**What the app asks for [app]** (`PagePace`, values in `FixedChoices`). With nothing known of the
link, the queue's first page asks for 4,096 bytes. Its speed decides the next: a link that brings
200 short texts within 12 s gets pages without `bytes`, at once; a slower one gets what comes in 12
s, at most four times the last page, and up to a quarter more when that brings all that waits. The
speed is the least the link can have: a TLS record shows its first byte with its last, so a short
page cannot tell the round trip from the speed, and the next one is then only as large as surely
comes in 12 s. The speed holds for 2 minutes while Plain is in front, and ends with a change of
network. In front the next page is asked for as soon as one is here, not after it is stored. A read
in the background asks without `bytes`, one page after the other. When Plain comes to the front, the
read there waits for a page such a one already asked for, and asks from where it ends, or at once
when it is cut off. The page is cancelled only once the length in its header and the speed of its
pieces say that the rest cannot come within the 60 s a request may take; its read then goes on
behind the one in front. A page that is cut off lowers both `bytes` and `limit`. The second cut-off
in a row, of a page asked for with 4,096 bytes or fewer or with one row, means one large row: the
next try has a connection of its own and may take as long as that row needs at 5 kbit/s. A try whose
connection never came up counts for nothing. The size never changes what is processed or
acknowledged. The history log uses the same speed (account data §4.4).

**What shows together [app].** A page asked for with `bytes` can end between a message and its edit
or unsend. When more rows wait behind it, it stays in memory while the next page comes, and both are
applied as one batch: stored, acknowledged, counted and shown together. It waits 2 s at most from
its arrival, and only where the next page comes in that time (a link that gets whole pages, or the
rows left at the least speed). It is applied alone at once when the time is over, the next page
fails, the queue began again, the link turns out slow, the network changes or Plain leaves the
front; an answer still on its way is then the next page. Rows the stream brings meanwhile wait with
it. When the queue began again, nothing is acknowledged until the place is reset. A slow link shows
page by page, and a page that reaches `head` never waits. Asking with `after` past a held page
acknowledges nothing.

Rules:

1. **[app]** A row is processed when it is committed to `messages.sqlite` as a message, a pending
   or held record, a failure record (protocol §11), a state change, or an ignored `void` or unknown
   kind. Acknowledge through `q` only when every row ≤ `q` is processed. Extensions never
   acknowledge. An acknowledgement whose answer was lost goes again with the next batch and on
   the next connect, so the last batch's is not left out. Showing what is committed waits for
   neither the acknowledgement nor the read position (§7), and nor do the next rows. Both go in
   rounds, one at a time (storage S6.8).
2. **[app]** No attachment holds the acknowledgement (storage S6.4). The commit that stores a
   message stores a durable record of each of its attachments too; the bytes are fetched after it.
   A fetch that fails for good (410 `gone`, 403, a wrong hash) records the attachment as
   unavailable; after a transient failure (network, 5xx) it is fetched again.
3. **[app]** The device may treat `q` as processed without a row only when `q` ≤
   `expired_through`. If `expired_through` exceeds its last processed `q`, the list shows "Some
   messages sent while you were away are no longer available." once, unless another device of the
   account was there (storage S6.12b), and membership chains recover from their gap on the next
   `commit` row (protocol §10 rule 4).
4. **[server]** Unacknowledged rows are deleted 30 days after insert (182 with "Long keeping");
   all of a revoked or signed-out device's rows at once.
5. Pushes are wake-ups. The queue is the only source of messages.

**Long keeping.** A device that sends `"keep_long": true` with `POST /v1/devices/me/prekeys` asks
the server to keep what waits for it for 26 weeks. The answer's `row_life_s` (15,724,800: 182 days)
is the yes. An answer without it is from a server that does not know `keep_long`: nothing below
holds, and the device stays at 5 windows. Every upload says it again: one without `keep_long` ends
long keeping. A device with no new prekey to upload sends one the server already holds. A device
that never asks is answered as if none of this existed.

For a device that asked, and until it is signed out or removed:

- **Rows** live 182 days. The life belongs to the device, not to the row: rows already waiting when
  it asks get it too, and rows past 30 days go at the next `expire_queue` after an upload that does
  not ask. Either way only a contiguous prefix expires. Attachments keep their 30 days (§9), and
  `client_id`, dedup keys and `unread_items` their own times.
- **`retired_prekeys`** also lists a prekey until 183 days past `not_after` while its `watermark` is
  above both the acknowledged row and `expired_through`. A device that reads its queue sees the same
  short list as any other.
- **The session** ends after 365 days without use instead of 90 (auth §7.3), from the moment the
  device asks.
- **Windows:** at most 27 that have not ended, the current one included; one more is 400 `bad_window`.
- **Replacing a prekey:** an upload with `keep_long` may carry a new prekey for exactly the window of
  a stored one. It takes the stored one's place when the window starts more than 14 days ahead and
  the stored one is at least 24 hours old; otherwise 400 `bad_window`, and nothing of the upload is
  stored. No envelope is lost: senders are handed the current window and the next only. The 24 hours
  keep a late copy of an older upload from putting back a prekey whose private half is gone.
- **Limits on rows past 30 days**, applied daily. An envelope of a group that the account held as a
  request when it came, and has not accepted since, becomes `void` in place. The queue keeps at most
  50,000 envelopes in 64 MiB (each row's stored body and 100 bytes), and at most 500,000 rows of
  every kind in 128 MiB. Past a limit the oldest rows go and `expired_through` rises. Rows younger
  than 30 days neither go nor count.

**Rows that fail [app].** No row blocks the rows behind it for good, and none is passed over
because something failed for a moment:

- A row that does not read here (a known kind with members of a newer format) is processed as an
  unknown kind is, and logged. An `envelope` whose `q`, `seq`, `at`, `conversation_id`,
  `sender_account`, `sender_device`, `client_id` and `class` read ends as `undecryptable`
  (protocol §11), so a message leaves its placeholder.
- A `row` event that is cut off, empty or has no `q` ends the stream: the client reads the queue
  again and reconnects (client rule 6). No later row is processed before it.
- A row is refused for good when the server answers 404 `not_found` for what it needs (a group the
  account was removed from before the row was read), or when the store refuses its values (a
  constraint, a wrong type, too big). It is filed as processed, a message as `undecryptable`.
  The messages of a group that was never stored here have no chat to leave a placeholder in.
- Exception: a `device_list` or `account_deleted` row the store refuses waits like any other
  failure. Passing it over could leave a removed device trusted.
- The commits an envelope names are refused for good with 400 `malformed`, 403 `forbidden` or 404
  `not_found`: the envelope is filed the same way. Refused so, the device list of a commit's actor
  stays as it is known here, and the commit is judged by that. A bare status without the server's
  own code, and `account_banned`, are any other failure.
- Any other failure (no network, 5xx, 401, 426, 429, a full or locked store) keeps the row and
  every row after it unacknowledged, and is tried again with the backoff of client rule 6.
- A page whose rows move the cursor nowhere and do not reach `head` ends the paging. The next try
  waits as after a failure.
- A page the link cut off (a timeout, a lost connection) is asked for again with a smaller `limit`,
  down to 1, after the usual wait; the size grows back as the pages' own speed allows. The pages of
  `GET /v1/history/records` do the same.
- A `head` below the cursor means the same as `ack_ahead`: the device's queue started again (a
  restore). The client goes back to cursor 0 and acknowledges nothing before it has read from there;
  what it holds already it skips. `ack_ahead` to an acknowledgement makes it read at once, also with
  the stream open, and once until an acknowledgement is taken again.

### Event stream

`GET /v1/events` with `Accept: text/event-stream` and the cursor as `Last-Event-ID: <q>` (or
`?after=q` on the first connect).

| Event | `id` | `data` | Meaning |
|---|---|---|---|
| `meta` | — | `{"head", "expired_through", "retired_prekeys", "generation"}` | First event, written at once; again after paging catches up |
| `row` | `q` | a row | Rows after the cursor, ascending, then live ones |
| `typing` | — | `{"conversation_id", "sender_account", "sender_device", "prekey_id", "enc", "ct"}` | An `ephemeral` envelope. Never replayed |
| `read` | — | `{"conversation_id", "seq"}` | This account's read position moved |
| `settings` | — | `{"revision"}` | Another device of the account wrote the settings record (§4B) |
| `history` | — | `{"head"}` | Another device of the account added history records (§4C) |
| `profile` | — | `{"revision"}` | Another device of the account wrote the account's profile (§4A) |
| `attachment_ready` | — | `{"attachment_id"}` | An upload in parts became its object (§9): `GET /v1/attachments/{id}` answers now. Sent once to the devices that may download it at that moment, not across a block or into a deleted request; never replayed, and dropped by a stream with 32 of them unread. Only a hint: a client that misses it asks again as after any 503. A direct upload sends none |
| comment `: hb` | — | — | Heartbeat, 25 s after the last bytes written |
| `rollover` | — | `{}` | Written at 14 minutes; the server then closes |
| `resync` | — | `{"head"}` | The stream fell 256 rows behind; the server closes |
| `replaced` | — | `{"generation"}` | A newer stream for this device opened; the server closes |
| `revoked` | — | `{}` | The session or device ended; the server closes |

**Stream generations.** Each connect runs `UPDATE devices SET stream_gen = stream_gen + 1
RETURNING stream_gen` and, once committed, `NOTIFY stream, '<device id>:<gen>'`. Every process closes, with
`replaced`, any stream it holds for that device with a lower generation, on that notification
and on its 30-second recheck. Generations only grow, so an older connection can never close a
newer one, across processes and deploy overlaps alike.

**Notifications.** A commit that holds a `NOTIFY` takes one lock for the whole database until the
disk has the commit, so the transactions of ordinary requests hold none. Once a transaction has
committed, its process wakes its own streams and push worker directly, and sends the
notifications on one connection of its own, many in one statement, for any other process. They
are hints: the rows are in the queue already. While that connection is gone they wait for it, at
most 30 s and 16 MB; typing and the other events that are never stored do not wait. What is
dropped, or lost with a process that ends in between, delays only: the other process's streams
and push worker find the rows on their own timers.

Server rules:

1. On connect: `meta`, then rows after the cursor from Postgres. More than 256 pending: `resync`,
   close.
2. Each stream has one goroutine and a buffered channel of 256 events. A full channel is a slow
   consumer: `resync` if it can be written, then close.
3. Wake-ups come from `LISTEN queue`; every stream also re-reads its queue, its generation and its
   session every 30 s, so a lost notification only delays.
4. Railway ends requests at 15 minutes and after 5 minutes without data
   ([limits](https://docs.railway.com/networking/public-networking/specs-and-limits#technical-specifications)):
   heartbeats every 25 s and the 14-minute `rollover` stay inside both.
5. A cursor above the device's `head` names rows the server never numbered: 400 `ack_ahead`, no
   stream. A process that is full or shutting down answers 503 `unavailable` with `Retry-After`;
   the client waits that long, then follows client rule 6. A process that shuts down (a deploy)
   writes `rollover` to its open streams, so clients move to the new process at once.
6. `meta` is also written again whenever `expired_through` or `retired_prekeys` changed since
   the last one. Rows that were pending at connect come from the first `meta`'s snapshot.

Client rules **[app]**:

1. Holds a stream only while Plain is active and signed in; never in the extensions.
2. After `rollover`: reconnect at once from the last processed `q`, no backoff.
3. After `resync`: page with `GET /v1/queue` to `head`, then reconnect.
4. After `replaced`: do not reconnect until the app next becomes active. Only the app process
   ever opens streams, one at a time, so `replaced` means a newer connection of this same app
   (a network change) already took over, or a bug.
5. After `revoked` or 401: do not reconnect; show "Sign in again to get messages."
6. Any other close, error or 60 s without a byte: reconnect with backoff 0.5, 1, 2, 5, 15, 30 s
   (then 30 s), each ±20 % random jitter; reset after a stream has stayed up 60 s.
7. A `row` event is processed like a `GET /v1/queue` row; a repeated `q` is skipped.
8. The sending device's own `self` row is processed like any other row. A POST answer and that
   row may arrive in either order; the answer gives only `seq` and time, and stored content
   changes only from the queue (storage S6.15, S6.18).

## 7. Read positions, unread, mute and the visible signal

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/conversations/{id}/read` | `{"seq": s}` | 200 `{"seq": account_read}`. 400 `bad_seq` if `s` > the conversation's `last_seq` |
| `GET /v1/unread` | — | `{"badge", "conversations": [{"id", "unread", "pings", "read_seq", "last_seq"}], "reads": [{"id", "seq"}]}`; `last_seq` is the highest `seq` the count covered (storage S6.11); `reads` is the account's read position (`account_read`) in each conversation it is a member of, unread or not, so a device that was away learns what was read elsewhere |
| `PUT /v1/conversations/{id}/mute` | `{"until": ms}` or `{"until": null}` (always) | 204 |
| `DELETE /v1/conversations/{id}/mute` | — | 204 |
| `POST /v1/conversations/{id}/visible` | — | 204. A 15 s signal; the app repeats it every 10 s while the conversation is on screen, and starts it again when Plain returns from the background with the conversation still there (1 s retries until the stream is up) |

- **Read positions.** Per (device, conversation) the server keeps the maximum `seq` read, and per
  (account, conversation) a separate monotonic `account_read` = the maximum ever reported by any
  of its devices. Removing a device never lowers `account_read`. A read moves the `read` event to
  the account's other streams and the push rows (notifications spec §5).
- **Counting rows.** When a bundle is accepted, the server inserts one `unread_items` row
  (account, conversation, seq, ping) per recipient **account** (not device) whose row in the
  notifications spec's precedence table (§5) says "Counts: yes", judged at that moment (blocks,
  requests, mutes and `notify` included). `ping` is true when any envelope to that account carried
  `ping` (after the ping cap). `badge` = the number of the account's rows with `seq` > its
  `account_read`, across conversations; `pings` counts those with `ping`. Rows are deleted when
  `account_read` passes them, after 30 days, by a retract, and, for the blocker, when it blocks the
  sender. A later mute or unmute does not change rows already written.
- **Retract.** A bundle with `retract_seq` deletes that seq's `unread_items` for every account,
  in the accepting transaction, then pushes per the notifications spec. A retract of a seq with no
  rows changes nothing (idempotent).
- Mute, accept and request state changes are also written as `conversation_state` rows to the
  account's other devices (§6).

## 8. Requests and blocks

- The server keeps `accepted(a, b)`: account `a` accepted `b`. It is set when `a` creates a DM with
  `b`, sends a `message` bundle in their DM, or accepts a request from `b`.
- **DM requests.** A DM `b` creates with `a` without `accepted(a, b)` is a request for `a` from its
  creation, generation 1, counted as one new request of `b` (a phone that read the DM before its first message would list it as accepted, which nothing turns back). For a DM whose request was deleted, a DM message from `b`
  to `a` without `accepted(a, b)` makes the DM a request for `a`. While it is one, `b` may have one `message` bundle in it (a unique row per conversation and
  sender, inserted in the accepting transaction; a second is 403 `request_pending`), at most two
  `control` bundles that are not a retract per generation while the DM is a request or a deleted
  request for `a` (the profile that goes with the message, and one more; a third is 403
  `request_pending`, which the app holds until the accept; a retract always goes), and may not
  reserve attachments (403 `request_pending`), except one `card_image` per generation for that
  message's link card, reserved before the message (§9). `POST …/accept` sets `accepted(a, b)`, ends the
  request and enqueues `request_accepted` to `b`'s devices. `DELETE …/request` sets the state
  `deleted`: `a`'s **envelope** rows for it become `void` (structural rows stay), and a later message
  from `b` is a new request. Each DM request has a `generation`, raised when a new request starts;
  the pending-message row is keyed (conversation, sender, generation), so a new generation starts
  with a fresh allowance. `DELETE …/request` takes `{"generation": g}` and, under the conversation
  lock, changes nothing unless the state is still `request` **and** `g` is current, so a delayed
  retry can delete neither a newer request nor an accepted conversation. `conversation_state` rows
  carry the `generation`. `a` replying in the DM accepts it
  (the same transition as `POST …/accept`, with the `request_accepted` row). `GET
  /v1/conversations/{id}` shows the current `generation`. A request its recipient deleted at
  generation 3 or later is not started again: `b`'s next `message` bundles are accepted as
  usual (`b` is not told) and reach none of `a`'s devices, as under a block; `a` writing or
  accepting ends it (`dmRequestMax`).
- **[app]** A lost `request_accepted` row must not leave a DM waiting for good. At each connect
  the app reads `GET /v1/conversations/{id}` for up to 20 of its DMs still waiting for an accept
  (newest first, the next 20 at the next connect) and treats the other member's `accepted` as
  that row: the wait ends, held items go. The row and the answer carry the
  accepting device's signed statement ("Accept proofs", below); without one both are the server's
  word, taken only until the cut-over.
  `request` and `deleted` change nothing, so a deleted request or a block shows as before.
  `accepted` counts only once a `message` of the app's account in the DM was taken (a server from
  before requests at creation lists the other side as accepted until then) and when
  `GET /v1/accounts/{id}/devices` does not say `deleted` (a deleted account's memberships read
  `accepted`). A
  send the server took without `request_pending` never ends a wait by itself: the accept may
  not have come (the request's one message, controls).
- **Accept proofs.** `ap` is the accept statement of protocol §10A, signed by the
  accepting device; `sig` its signature. Both base64url.
  - **[app, acceptor]** `POST …/accept` carries `{"proof": {"ap", "sig"}}` whenever the person
    accepts on this device a DM the other account created (Accept, and the accept a reply with a
    photo or file makes first). 200 `{"proof": true}` says the server holds it. A failure, a lost
    answer too, fails the Accept for the person, who taps again; nothing finishes it at a later
    connect. An Accept that finished here while the server did not say it holds the statement
    (204 from a server before proofs) leaves the statement owed, and each connect sends a fresh
    one. A reply's message needs no statement: it is the proof (protocol §10A). The same POST
    goes with no tap for a DM made by someone whose group this person accepted on this device
    and never left (protocol §10A "Accepted before, in a group"); the DM is `accepted` already,
    and the server stores the proof and sends the row.
  - **[server]** With a proof: the conversation is a DM, `ap` parses, names this conversation, the
    hash of its create commit, the caller's account and session device as acceptor and the other
    member (the create commit's actor) as requester, `issued_at` is within 10 minutes, and `sig`
    verifies under the device's key; else 400 (`malformed`, `bad_signature`, `clock_ahead`) and
    nothing changes. Then, in one transaction: a `request` or `deleted` state is accepted as
    before; the proof is stored on the caller's membership (the newest replaces an older one);
    and when no proof with this `request_hash` was stored before, a `request_accepted` row with
    it goes to the requester's devices, also when the state was `accepted` already (an accept by
    reply or by an older build, proved late; an older app there sees a second row and does what
    it did at the first). Without a proof nothing differs from before, and the row has no
    `proof`. The server's check is hygiene: the requester's phone decides.
  - **[app, requester]** A `request_accepted` row, the connect's `GET /v1/conversations/{id}`,
    the same read when a phone first learns of a DM or creates one, and People Nearby's "did they
    accept" all go through one check (protocol §10A). Proof ends the wait, once. A `proof` that
    does not check, or does not even read as `{"ap", "sig"}`, is never an accept, at any date.
    No `proof`: the bare row or state counts until `messagesAcceptProofRequiredFrom`
    (2027-03-15, when every TestFlight build from before proofs has expired) and for nothing
    after. Past that day a DM with no proof waits, whatever the server said before or says
    now: the wait is worked out when it is read, and this account's name and photo pass one
    check just before they are posted (protocol §10A).
  - Every device of the requester gets the row; a new or restored phone reads the proof with the
    conversation, and a friend's messages from the history log prove the same.
- **Group requests.** Adding `a` to a group by `b` without `accepted(a, b)` makes `a`'s membership
  a request: `a` is a member (so the chain holds) and its rows are queued without pushes. Accept
  ends it. Deleting a group request is a signed `leave` commit by `a` (others see "Ana left").
  Adding `a` again after it was taken out decides afresh, by who adds it now. **[app]** So a phone
  that holds the group asks `GET /v1/conversations/{id}` for its own state at such an add, as at a
  first one; with 404 `not_found` it is a request.
  An account may hold at most 5 group requests from accounts it has not accepted; a further add is
  403 `not_allowed`.
- A request's envelopes never push (notifications spec §5). A new request queues one push of
  kind `r` (§13) to the recipient's devices, once per (recipient, sender) pair, never when either
  blocked the other or the recipient reported the sender, and at most 10 a day per recipient
  (docs/decisions.md, "Friend-request notifications"). Moderation's limits on new requests apply in
  the accepting transaction (lock 1).

| Method and path | Answer |
|---|---|
| `PUT /v1/blocks/{account_id}` | 204 |
| `DELETE /v1/blocks/{account_id}` | 204 |
| `GET /v1/blocks` | `{"accounts": [...], "restores": k}` |
| `GET /v1/friends` | `{"friends": [{"account_id", "handle"}]}`, by account id |

A block takes both accounts' `account_guard` and `account_identity` rows `FOR UPDATE` (orders 1
and 3); every bundle holds the members' `account_identity` `FOR SHARE` and reads blocks under it,
so a send either commits before the block (and its rows are voided by it) or sees it. Push workers
re-check block, mute and request state when they claim a job and drop it if they changed. Typing
is dropped between blocked accounts at fan-out. A block stops **content** both ways at the server: no `envelope` rows between the two accounts'
devices in any conversation, already queued ones become `void`, and no pushes. Structural rows
(`commit`, `device_list`, `account_deleted`) still flow, so membership and keys stay consistent.
The blocked side is not told; its sends succeed. A block is mirrored to the account's other
devices as a `block` row.

**[app]** After every sign-in and enrollment (blocks need a bound session), before it registers a
push token, opens a stream or reads its queue, and again when its queue lost rows to the 30-day
expiry, the app calls `GET /v1/blocks`. The answer is the account's list, and the device's own
copy becomes it: an unblock made on another phone while this one was away holds here too, and a
returning phone never blocks someone again. `restores` is the
number of restores the database had (operations 7.4, `max(k)` of `restores`, 0 for none). When it
is above the value this device saved at its last read (or above 0 on a device that never saved
one), the device instead `PUT`s every account it holds as blocked that the answer lacks: the
restore lost them, and the device's database is the second copy of its blocks (operations 7.5).
An answer without `restores` (an older server) is also taken as a restore: the union, as before.

**Friends.** `GET /v1/friends` (bound) lists the account's
friends: the other member of each DM in which both members' state is `accepted` and each accepted
the other (`accepted(a, b)` and `accepted(b, a)`), with an active handle and an account key not
deleted. A request not answered, a deleted request and a group make nobody a friend; deleting a
chat on a phone changes nothing here, so a friend stays one on every phone of the account. Blocks
are left in (the app's own list hides them). **[app]** Read with the account's data (each connect)
and kept in the store; the friends the app offers are this list joined with the active DMs of the
phone, so a friend whose chat was deleted is still offered (New Message), and a tap starts the DM
again. A 404 (a server from before) leaves the stored list as it was.

## 8A. People Nearby

A phone with the Passport's People Nearby open advertises a random 16-byte token over Wi-Fi (Bonjour) and publishes `id` = SHA-256(`"plain.nearby.id.v1\0"` ‖ token) with
`card`: ChaCha20-Poly1305 under SHA-256(`"plain.nearby.card.v1\0"` ‖ token), the id as associated
data, over `{"name", "handle", "k"}`. The server never sees the token or the card's contents.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `PUT /v1/nearby` | bound | `{"id", "card"}`: 32 bytes, 1 to 512 bytes, base64url | 200 `{"expires_at"}` (10 minutes on). The caller's other tokens stop at once. An id another account holds, or any ended or expired id until it is swept (1 hour after it expired), is 409 `exists`. 60 an hour per account |
| `POST /v1/nearby/resolve` | bound | `{"ids": [...]}`: 1 to 16 ids | 200 `{"people": [{"id", "account_id", "handle", "card"}]}` for each live id of an active, unbanned account with an active handle, not the caller, and with no block between them either way; other ids are left out. A caller with no live token of its own is 403 `not_allowed` (the app publishes again). 600 ids an hour per account |
| `POST /v1/nearby/around` | bound | `{"id", "lan"}`: the caller's own live id, and `lan` = the first 16 bytes of SHA-256(`"plain.nearby.lan.v1\0"` ‖ its local subnet, "192.168.1.0/24" or an IPv6 /64), base64url | 200 `{"people": [...]}` in resolve's shape: the other live ids whose phone asked `around` from the same network within 15 s (the same public IPv4 address, or IPv6 /64, and the same `lan`: one carrier address shared by many homes is not one network), of an active, unbanned account with an active handle, never across a block, at most 16, freshest first. The caller's row keeps HMAC-SHA256 of that network under the rate key (`"plain.nearby.network.v1\0"` ‖ address length ‖ address bytes ‖ `lan`) and the time, never the address; a trigger clears both whenever a row is ended or anonymized, whichever build writes it. An id that is not the caller's live one is 403 `not_allowed`. 900 an hour per account. The app asks only on Wi-Fi or a wired network, every 2 s for the view's first minute and every 5 s after |
| `DELETE /v1/nearby/{id}` | bound | — | 204: that id ends if it is the caller's (kept, ended, until swept); anyone else's is left alone, with the same 204. Only the one id, so a late end from an earlier session never ends a newer one |

The app checks that the card opens under the heard token and that its handle is the answer's.
`around`'s cards stay sealed (the app never heard their tokens), so it shows those people by
handle until their phone is heard. No resolution is stored or logged. A row forgets its network
when it ends, when a newer token ends it, and at the sweep once it expired. Delete Account ends
the account's rows and clears their account, card and network.

**Live adds** (no server change): Add from People Nearby sends `met` (protocol, share-profile
§5.4) with `n` = the first 16 bytes of SHA-256(`"plain.nearby.met.v1\0"` ‖ the person's id),
base64url. Their phone recognizes the meet codes of its own ids for 10 minutes (never consumed:
several people may add one phone) and shows the add live, with the request to accept in place,
only while People Nearby is shown, only from someone it found nearby, and only for a `met` in the
DM between the two. The server can compute a meet code, so a live add is a convenience, never a
proof of nearness.

## 9. Attachments

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/attachments` (idem) | `{"conversation_id", "size", "sha256", "kind"}`; `kind` `image`, `video`, `card_image` (a size class: a `file` body's object reserves as `video`, protocol §9 "File ref") | 200 `{"attachment_id", "upload": {"url", "method": "PUT", "headers": {...}, "expires_at"}}` |
| `POST /v1/attachments/{id}/finalize` | — | 200 `{"attachment_id", "size", "expires_at"}` |
| `PUT /v1/attachments/{id}/parts` | One part, "Parts" below | 200 `{"received_bytes", "complete"}` |
| `DELETE /v1/attachments/{id}` | — | 204; only an unfinished upload in parts |
| `GET /v1/attachments/{id}/parts` | — | 200 `{"attachment_id", "size", "received": [[start, end], …], "complete", "final", "unit", "max", "ends_at"}` |
| `GET /v1/attachments/{id}` | — | 200 `{"url", "url_expires_at", "expires_at"}`; `expires_at` is the object's deletion time, the same value finalize gave |

**Reserve.** Checks: member, not a request (403 `request_pending`; one exception below), `size` ≤ 25 MiB for `image`
and `card_image` and ≤ 100 MiB for `video` (encrypted sizes, protocol §9), and the account's day
quota, 1 GiB and 200 reservations counted at reserve (429 `quota`), and the service's storage
budget: when the bytes the bucket holds (rows whose objects are not gone) plus this
size pass `PLAIN_STORAGE_BUDGET_BYTES` (default 50 GiB), 429 `quota` with `retry_after_s` 3600. `upload.headers` are exactly the
signed ones: `Content-Length` and `x-amz-checksum-sha256`; storage refuses any other body. The URL names a random, single-use staging key and expires in 5 minutes.

**A request's card picture**. In a DM that is, or would be, a request for the
other member, the sender may reserve exactly one `card_image` per request generation (the
current one while it is a request, else the one its next message starts), and only before that
generation's one message. Everything else there stays 403 `request_pending`: `image`, `video`, a
second `card_image`, any reserve after the message, the recipient's own, a pair with a block
either way, and a request deleted `dmRequestMax` times. Size, day quota and storage budget as
above. The row records the generation (`attachments.request_generation`, unique per conversation,
account and generation). The server can't see which message names the object; the bound is the
count. The recipient, a member, may download it before accepting. A client facing a server
without this rule sends the card without its picture.

**States.** `reserved` → `finalizing` → `final`, or `failed`. The final key is
`final/<attachment_id>`, fixed at reserve and written only by the server.

**Finalize**, safe to repeat and to run twice at once. Each attempt is fenced by an attempt id:

1. In a transaction with the attachment row `FOR UPDATE`: `final` → answer the stored result;
   `failed` → 410 `gone`; `reserved`, or `finalizing` whose attempt started more than 2 minutes ago
   → set `finalizing` with a new attempt id and start time; `finalizing` with a younger attempt →
   409 `idempotency_in_progress` (retry after 1 s). Commit.
2. `HEAD` the final object; if it exists with the reserved size and checksum, go to 4.
3. `HEAD` the staging object. Missing: answer 409 `not_uploaded` and leave the row `finalizing`
   (the client uploads again while its URL lives, or reserves again). Wrong size or checksum:
   conditionally set `failed` (only if the attempt id is still this one), delete staging, 422
   `checksum_mismatch`. Else `CopyObject` staging → final (one fixed key, so a repeat copy is
   harmless) and check the copy.
4. In a transaction: `UPDATE … SET state = 'final', finalized_at = now(), expires_at = now() + 30
   days WHERE id = $1 AND state = 'finalizing' AND attempt = $a`. One row: record it against the
   conversation, commit, delete staging (best effort), answer. Zero rows (another attempt or the
   cleanup won): re-read and answer from the row's state; if it is `failed`, delete the final
   object.

The cleanup job (operations spec) deletes staging objects of `final` and `failed` rows; marks
`reserved` rows, and `finalizing` rows whose attempt is older than 10 minutes, `failed` when the
reservation is older than 1 hour, or an upload in parts has ended (conditionally on the attempt id it read), releases their quota
and deletes their staging and final objects; and deletes final objects 30 days after
`finalized_at`, which is set once.

**Parts.** For a connection that breaks before a whole upload is through. `"resumable": true` in the
reserve, same checks and quota, answers `{"attachment_id", "expires_at", "parts": {"unit", "max",
"ends_at"}}` and no `upload`. An older server ignores the member and answers with `upload`: the
client then uploads directly. An account may have 50 such uploads and 512 MiB of their sizes
unfinished; one more is 429 `quota` (3600 s). `expires_at` is a lower bound of the object's
deletion time.

- A part is a range of the encrypted object: `Content-Type: application/octet-stream` and
  `Content-Range: bytes <first>-<last>/<size>`, `<last>` included. It starts on a multiple of
  `unit` and is a multiple of `unit` long, at most `max`; the one that ends the object may be
  shorter. `unit` is the size over 2,048, rounded up to 4 KiB, so 4 KiB up to 8 MiB; `max` is 1 MiB,
  rounded down to a multiple of `unit`. Anything else, or a body that is not as long as its range,
  is 400 `malformed`.
- Parts come in any order, up to 4 at once per account (429 `rate_limited`, 1 s). When the parts of
  all accounts on their way would hold over 64 MiB: 503 `unavailable`, `Retry-After` 5 s. Parts over
  64 KiB hold at most 48 MiB of it, counted apart, so a phone on a slow link gets its small ones
  through. A 200 means the part is kept. A body cut short leaves nothing. A part that reached the
  server whole is kept even when its caller is gone, but not when the upload ended before it was
  stored: 410 `gone`.
- A client counts only on a 200. After a lost answer the part may or may not be there, also when its
  last byte was sent: what stands between client and server may drop a request whose caller is gone.
  So a client always asks for the ranges then.
- A stored range does not change. The same range with the same bytes is 200 again; the same range
  with other bytes, or one that overlaps, is 409 `part_conflict`. While another request writes in
  the range: 409 `idempotency_in_progress`, for at most 2 minutes.
- `GET …/parts` says what arrived, as joined ranges `[start, end)`. A client asks after every
  lost answer and every restart and sends the rest, in parts of any size the grid allows.
- An unfinished upload ends at `ends_at`; then it is 410 `gone`, and what it held is free again within
  minutes. That is 1 hour after the reserve, as for a direct upload, and each new part moves it: to 1
  hour after that part, or to 24 hours once an eighth of the size or 1 MiB is stored, whichever is
  less. 7 days after the reserve it ends in any case. A repeated part moves nothing. When all parts are
  in, `ends_at` is the 7 days.
- `ends_at` in `GET …/parts` is the end as it stands now. A client counts on it: a stored part never
  moves it earlier; only a part the store lost can. A part counts when it is stored, not when it is
  sent: one still on its way at the end is 410 and not kept. The reserve's `ends_at` is the first of
  these moments. A repeated reserve under the same key answers it again, so it can lie in the past
  while the upload goes on, or belong to one that ended: a client asks `GET …/parts`, and after 410
  reserves under a new key.
- `DELETE` gives an upload up, at any time before it is `final` (then 409 `already_final`), and may be
  repeated. A direct upload is 404. The size leaves the day quota if no part was stored; the
  reservation stays counted.
- When all parts are in (`complete`), the server puts them together by itself, within seconds, as
  `final/<attachment_id>`; the client need not stay. With a slow store it can take minutes, and
  finalize goes on answering `idempotency_in_progress`. An attempt is fenced like a finalize's.
  Every part's SHA-256 and the whole's are checked before the object exists. A whole that is not
  the reserved size and SHA-256 makes the upload `failed`: reserve again.
- Finalize asks for the outcome: 409 `not_uploaded` while parts are missing,
  `idempotency_in_progress` while they are put together, 200 as for a direct upload once it is
  `final`, 410 `gone` when it failed. A part the store lost is missing again (`complete` false):
  after `not_uploaded` a client asks for the ranges and sends the gap.
- A well-formed part, or a question, for an upload that is `final` is 200 with everything received:
  its answer was lost. The part's bytes are not compared with the object's.
- The server keeps each part's range and the SHA-256 of its encrypted bytes, and does not log a part
  that succeeds.

**Clients.** Photos reserve as `image`, videos and files as `video`; the server never sees a type or
a name. The client seals a file to disk chunk by chunk and uploads it from the file, so a 100 MB
video is never in memory; each try is sealed under a fresh key and reserves again, with three
exceptions: parts, below, and these two. A reserve without an answer is repeated with the same
`Idempotency-Key`, body and sealed file, until its address has run out; after a PUT without an
answer or with a 5xx, and after a finalize without an answer or whose answer could not be stored,
finalize is asked first, and only `not_uploaded` repeats the reserve and the PUT. `gone`,
`not_found` and `checksum_mismatch` there start the item over within the same try. The sealed files
kept for that are at most `messagesOpenReservesMaxBytes`. An item whose object ends within
`messagesUploadedObjectMargin` when the message's body is written is uploaded again. A transient
failure (network, 5xx, 429, `not_uploaded`, a 400, 403 or 408 of the PUT) retries on
`FixedChoices.messagesTransferRetries`, each wait moved by up to 20 % either way
(`messagesTransferJitter`), and on each reconnect; past it the message shows "Not Delivered" with
Retry. Each item of a message counts its own tries. A 429 or 5xx with `Retry-After` sets a time,
that one or a little later (`messagesTransferServerSpread`), before which no reconnect, Retry or
relaunch asks again, and no other item: it is looked at right before each reserve and finalize.
That of a 5xx is believed for at most 60 s (`messagesServerWaitLimit`): after a longer one the item asks
again 60 to 70 s later, and no try is counted. `quota` refuses by size, so it holds only objects at least as large as the one refused. A stored
time further off than any the server or the ladder can ask for (the device's clock went back) is
over.

An item whose whole PUT got no answer, or a 400 or 408 (a body that stood still), goes on in parts,
and so does one the app was ended in. On a link known to be slow an item goes in parts from its
first try, with one reserve: the last text, part or whole object of this phone took over
`messagesSlowPost` (a text's connection set-up left out) and brought fewer than
`messagesUploadSlowBytes` a second, or was cut off, less than `messagesUploadSpeedKept` ago, and it
began on this network. A text that is slow while a part or whole object of a message is under way
does not count: it waits for the upload's bytes on a good link too. A reserve is never asked twice
for this: when the first slow request is the item's own reserve, it goes whole. A reserve without an
answer is repeated as it was. After a cut, finalize is asked first; on `not_uploaded` the same sealed
file is reserved again with `resumable`, under another key. An `upload` in the answer means an older
server: it gets the whole PUT. The upload is kept on the phone before its first part leaves (storage
S12.7), so every later try, also after a relaunch, begins with `GET …/parts`: `complete` is
finalized, and needs no local file; else the first gap is sent, one part under way at a time
("Places", below). The message's bundle goes only once each of its objects is `final`.

- A part is as large as the link carries in `messagesPartAim`, at most `messagesPartGrowth` times the
  last one (`messagesPartFirstGrowth` until `messagesPartsUntilKnown` were answered on this network), in
  whole units. The first part, and the one after a part without an answer or a 400, is one unit. After a
  503 the next ones are at most `messagesPartCrowdedBytes`. Once the pace is known, a part chosen by it
  may hear nothing for `messagesRequestTimeout`; any other has the time its size needs on a slow link.
- No answer, 400, `idempotency_in_progress`, 429 and 5xx on a part: the retry ladder, then the question.
  The ladder starts over when the server has more than when a try was last counted. A `Retry-After` on a
  part, a question or a `DELETE` holds all of these, and no reserve; one on a finalize holds finalizes
  and reserves, and no part. A full quota holds no part.
- 404 or 405: everything is kept, no try is counted, and the server is asked once more after
  `messagesPartsUnknownWait`: while one build replaces another, some requests meet the older one.
- The upload is replaced, sealed under a fresh key, after a second 404 or 405 with no part stored in
  between, `gone`, `checksum_mismatch`, two `part_conflict` in a row, a `size` that is not the
  sealed file's, an object that was `final` already and ends within `messagesUploadedObjectMargin`,
  or when a part is missing and the sealed file is gone or damaged. After
  `messagesUploadReplacements` of these the item is "Not Delivered"; a reconnect does not bring it
  back, and Retry starts the count over.
- Finalize while the parts are put together is asked again after each of `messagesPartsFinalWaits`, or
  after the `Retry-After` where that is longer, then on the ladder. A `Retry-After` past the rest of
  these waits ends the try and holds this upload's finalize, no other's. After `not_uploaded` the gap
  is sent; a second time without more than the server ever had, on the ladder.
- An upload that ends on the phone (replaced, given up, its message deleted or unsent) gets one `DELETE`,
  best effort. After a sign-out there is none.
- **Places.** At most `messagesUploadPlaces` items go up in parts, and at most one is larger than
  `messagesUploadSmallBytes`. An item has its place from before it is sealed and reserved until it
  is finalized or its upload ends, also between tries and after a relaunch; the others wait with
  nothing sealed, and no try is counted. A free place and each turn to send a part go to the
  smallest (by size; by bytes left; the part's size is set at its turn), and every
  `messagesUploadFairTurn`th to the one that waited longest. When none is free, the upload of a
  message that is "Not Delivered", or waits for an accept or for a friend's keys, is given up; never
  one that still has tries. Whole PUTs take no place. Of one message, an open upload goes before an
  earlier item that has to go up again.
- Parts, their question and their finalize have connections of their own, so a text never waits behind
  a part on its connection.
- Before each part, a text, reaction, edit or unsend that would go now goes first, for at most
  `messagesHistoryHoldLimit`. Texts behind the photo in its own chat still wait for it.
- Each try of an open upload asks first whether the friend can get it, as a whole one does. A message
  that waits for its friend holds no place and no turn.
- In a background wake no upload starts in parts or goes on, none is finalized, and no try is counted.
  It is looked for right before each request, so a wake that begins while a try waits ends the try there.
- "Not Delivered" keeps the upload, so Retry goes on from the stored parts, until its end has
  passed (the `ends_at` last heard, or counted from a part stored since) or another item needs its place.

Downloads stream to a file with the ref's sealed `size` as the limit, check the SHA-256 over the
whole object before opening a chunk, and refuse the object whole on any mismatch. One that was cut
keeps its bytes and asks for the rest with `Range: bytes=<n>-` (the presigned URL signs only the
host): a 206 counts only when its `Content-Range` starts at n and names the ref's size, and one that
ends before the object does is followed by a request for what is still missing. One that ends before
its own `Content-Range` says is a cut. A 200 starts the file over. A whole object put together from
parts that fails the check is fetched once more from zero. The URL is used again for
`messagesDownloadAddressKeep`; a 403 on a kept one asks for a new one. Card, profile and group
pictures come down the same way; as long as each try gets further, a cut one goes on after the
ladder's first wait. A profile or group picture may hear nothing for `messagesPictureUploadTimeout`
on its way up, and past `messagesPictureUploadShare` it goes on only until a text is sent. A card's
picture has the `messagesCardUploadWait` its card waits. The notification extension makes the same
two calls for a photo's picture: `GET /v1/attachments/{id}` with the shared session token, then the
presigned URL, for the first photo of a `media` push up to 4 MiB sealed, with the same checks. The
server sees one more download, from a device it already pushed to; nothing else changes.

**Download.** A presigned GET valid 5 minutes (authorization in §3). Not `final`, or past 30 days: 410
`gone` ("No longer available"). An upload in parts whose row is `reserved` or `finalizing` can still
finish, and its message may come first: 503 `not_ready` with `Retry-After` (10 s) and
`retry_after_s`. A direct upload never answers that: its message goes after its finalize. A client asks again
after a 503 and never after a 410. Apps 1.0 and 1.1.0 take any 5xx here as a passing failure: a
photo is asked for again after 2, 10, 30, 120 and 600 s and then waits for a tap; a card's picture
after 2, 15 and 60 s and at the next connect; a notification stays text.

## 10. Typing

`POST /v1/conversations/{id}/typing` carries `ephemeral` envelopes (protocol §8) to the open
streams of the addressed devices, after the member and version checks of §5. Any subset of
devices may be addressed (no coverage rule), but every target MUST be a current, non-revoked
device of a current member; a request naming any other device is 403 `forbidden`. Targets
between blocked accounts are dropped.
A typing envelope has the bundle envelope's members; `notify` is optional and, when present,
`none`. The body may also carry `membership_hash`; when present it must be the head's (409
`membership_stale`). The check, the limit and the fan-out are one transaction under locks 2 and 3 (`FOR SHARE`).
Nothing is stored or retried. A device without an open stream gets nothing.
Targets whose member state is not `accepted` are dropped too, and every target when the sender's
own state is not `accepted`: nothing is relayed into or out of a request (§8). The answer is the
same 202.

**[app]** "Typing" on the first keystroke, again at most every 5 s while typing continues,
"stopped" when the field is cleared, the conversation leaves the screen or the app leaves the
foreground; never two requests of a conversation within 3.5 s (the limit below is 3 s), and no
retry after any refusal. After a request that took longer than 1.25 s, the next "typing" waits four
times that long, at most 30 s (one without an answer counts as 20 s), until the stream connects again: a slow link
is left to the messages. A message needs no "stopped". The rules for who is addressed are
protocol §9 `typing`.

## 11. Invites

Policy (code format, life, mint limits, redemption, attempt limits) is the moderation spec's §8;
redemption happens in sign-up (auth spec). The wire:

| Method and path | Session | Answer |
|---|---|---|
| `POST /v1/invites` (idem) | bound | 200 `{"id", "code", "url", "expires_at"}`. `id`: 16 random bytes, base64url. `code`: 12 Crockford base32 characters, returned only here (the server keeps its hash; the app shows it as `XXXX-XXXX-XXXX`). `url`: `https://plainbrowser.com/join#<code>` (the code in the fragment, which the `/join` page and the app read and no log sees). Over the mint limits: 409 `invite_limit` |
| `GET /v1/invites` | bound | `{"invites": [{"id", "expires_at", "state"}]}`: this account's codes; `state` `valid`, `used` or `expired` |
| `DELETE /v1/invites/{id}` | bound, the minter | 204 |
| `POST /v1/invites/preview`, body `{"code"}` | no session | The code travels in the body, so it is never in a request line or a log. 200 `{"state": "valid" \| "used" \| "expired", "inviter_handle"}` (`inviter_handle` only when valid; a deleted code, or one whose inviter is held or banned, previews as `expired`); 404 `not_found`. Counts against the same per-address redeem attempt limits as a failed redemption (moderation §8), so it is no cheaper oracle than redeeming |

Friend links (`https://plainbrowser.com/@handle#k=…`) are not invites; they resolve through `GET
/v1/handles/{handle}` and pin through the fragment (protocol §13).

## 12. Reports

`POST /v1/reports` (2 MiB). Fields and limits are the moderation spec's §5.1; the signed manifest
and item hashes are protocol §12:

```json
{"report_id": "…", "conversation_id": "…", "category": 2, "note": "…",
 "reported_account_ids": ["…"],
 "items": [{"role": "chosen", "h": "<base64url H>", "body": "<base64url>", "sig": "…"}],
 "created_at": 1796342400000, "manifest_sig": "…"}
```

Items carry no opening secret: the sender's signature covers the plaintext (protocol §8, §12).
A person from People Nearby is reported with `"profile": {"handle": "ana", "name": "Ana"}`: one
account in `reported_account_ids`, 0 to 10 chosen items, `conversation_id` the nil id when there is
no conversation, and the `plain.report.v2` manifest (protocol §12). A
server from before it refuses such a report (`400 malformed` with no item, `400 bad_signature`
with one), so the server ships first. A group's new name or photo goes as its own `group_meta`
envelope (class `control`), like any item. An answer of Plain Team goes as its `team_a` envelope, or
as a `team_shown` item (protocol §12). The answer to the request is the same
for every item: a server from before it takes the report and stores it, and its moderation tool
shows these items as "Could not be verified"; after its update the same stored report shows them.
`report_id` is the idempotency key (moderation: same hash returns the first answer, other hash 409
`report_conflict`). 202 `{"report_id", "status": "received"}`.

### 12a. AI summary reports

`POST /v1/ai-reports` (32 KiB), the Report row of a summary (docs/privacy.md, "Reporting a
summary"; shared with Android, whose plan calls it SRV-24). **No session is read**: the request
has no `Authorization`, no account and no device id, signed in or not. `Plain-Client` is required
as on every route. Every member below is required and no other is accepted (400 `malformed`);
`summarize` carries `page_url` only, `browse` carries `query` and `sources` only.

```json
{"report_id": "<UUIDv7>", "feature": "summarize" | "browse", "reason": 1,
 "answer": "Heading\n• A point.", "model": "apple-intelligence 27.2", "platform": "ios",
 "created_at": 1796745600,
 "page_url": "https://example.com/a"}
{"…common…", "feature": "browse", "query": "trail shoes", "sources": ["https://a.example/x"]}
```

- `reason` 1 Wrong or misleading, 2 Offensive, 3 Harmful or dangerous, 4 Something else.
- `answer` 1 to 8,192 bytes of UTF-8 (no NUL): the text as shown, without citation numbers. `model`
  1 to 64 printable ASCII bytes. `platform` `ios` or `android`. `created_at` Unix seconds, 1 to
  2^53 - 1.
- `page_url` the page's address by the URL rule, or `""` when it is not http or https. `sources`
  0 to 5 addresses by the URL rule, in citation order. The **URL rule**: http or https only;
  user info, query and fragment removed; scheme and host lowercased; an ASCII host only; over
  2,048 bytes, cut to scheme and host (port kept). The server refuses an address the rule
  would change.
- `query` 1 to 512 bytes. The **query rule** (device only): trimmed; up to 512 bytes as is;
  longer, the longest prefix of whole extended grapheme clusters within 509 bytes, then `…`
  (U+2026). The search itself is never cut.
- 200 `{"report_id", "status": "received"}`; the same `report_id` again is 200 and changes
  nothing (and counts nothing). 429 `rate_limited`: 10 a day per source address (its keyed hash in
  `rate_limits`) and 500 a day for everyone (health code `ai_reports_cap` while reached).
- Stored in `ai_reports` (migration 0028), listed by `plain-server reports list` after comment
  reports, shown by `reports show <id>`, closed with `--outcome no_action`; the owner's "New
  report" push as for other reports. Deleted 90 days after receipt (job `expire_ai_reports`).
- Fixture: `docs/messages-fixtures/ai-reports.json` (query cuts, URL cases, bodies and answers),
  read by the Go handler tests and the app's tests.

### 12b. Moderation notices

The affected person's side of moderation. What
Plain did to the person's own comment or account, the rule, and an appeal; and, for a person
who reported, whether Plain acted. The server records every decision, and the four routes below
always answer (an older server without them answers 404 `not_found`, and the app shows no
Notices row and keeps the ban notice's support link).

All four take any session of the account, **banned, unbound or without a handle too**
(`NeedBanOK`), read and write only the caller's own entries, and answer `Cache-Control:
no-store`. Another person's id, a silent entry and a retracted one are 404 `not_found`.

**Notice**, the one shape every route returns (times are Unix milliseconds):

```
Notice = {
  "id": "<uuid>",            // the decision
  "rev": 3,                  // rises at each change the person should hear of
  "kind": "comment" | "ban" | "report",
  "phase": "hidden" | "removed" | null,         // comment only
  "rule": 1..11 | null,                         // null for a hidden comment and for a report entry
  "auto": false,             // true only while a comment is hidden by the automatic hold (reports by 3+ people)
  "basis": "comments" | "messages" | "account" | null,  // ban only: what it was for
  "at": <ms>,                // when the restriction began (a report entry: when the report was sent)
  "changed_at": <ms>,
  "host": "example.com" | null,                 // comment, and a comment report's site
  "text": "…" | null,        // the person's own comment text as it was; null for a ban and a report entry
  "state": "active" | "reversed" | "closed",    // closed: the author deleted the comment; a report entry is always closed
  "restored": true | false | null,              // a reversed comment: readable again now or not
  "current": true,           // false once the target has a newer decision: an unban followed by a new ban, a restored comment held or removed again
  "outcome": "acted" | "no_action" | null,      // report entry only: "Plain acted on it." / "No rule was broken."
  "appeal": null | {"state": "waiting" | "upheld" | "reversed" | "withdrawn", "at": <ms>,
                    "answered_at": <ms> | null, "answer": "kept" | "rule" | "context" | null,
                    "note": "…" | null},        // of the current decision only
  "can_appeal": true,        // active, not yet appealed, shown, window open
  "appeal_until": <ms> | null,                  // null until the decision has been shown
  "seen": true,              // seen_rev >= rev
  "toast": false,            // this revision deserves a toast, no app has acknowledged it, and the decision is still its target's
  "claimed": false           // seen, this session's acknowledgment counted it, and the decision is still its target's: its toast alone
}
```

No member carries a reporter, a report's words or a count of reports. A value the app does not
know (`kind`, `phase`, `answer`, `outcome`) shows the entry's date and "Questions:
plainbrowser.com/support". Answer codes: `kept` "Plain kept its decision.", `rule` "This broke
the rule named above.", `context` "Plain looked at the comments around it."; `note` is the
operator's own words (at most 280 characters, no links, no other handles).

| Route | Answers |
|---|---|
| `GET /v1/account/notices[?before=<cursor>]` | 200 `{"notices": [Notice], "unseen": n, "next": "<cursor>" \| null}`. Order: the standing ban; entries with a waiting appeal; unseen ones; the rest; inside each, newest `changed_at` first. 50 a page; pass `next` as `before` for the next. A cursor the server did not make: 400 `bad_request`. Reading changes nothing |
| `GET /v1/account/notices/{id}` | 200 `{"notice": Notice}` |
| `POST /v1/account/notices/seen` `{"seen": [{"id": "<uuid>", "rev": 3}]}` | 1 to 50 entries. The app sends this **before** it draws an entry (a toast, or a row on Notices) at that revision. A `rev` equal to the entry's marks it seen and, the first time the current decision is shown, sets `appeal_until` (90 days). An older `rev` changes nothing; a higher one refuses the whole call, 400 `bad_request`. 200 `{"notices": [Notice]}`: each named entry as it now stands (a retracted or unknown id is left out). Show what comes back, and acknowledge a newer `rev` in turn. Of two phones that acknowledge the same revision at once, only the one whose entry comes back `"claimed": true` shows its toast |
| `POST /v1/account/notices/{id}/appeal` `{"text": "…", "phase": "hidden" \| "removed" \| "ban", "rev": 3}` | 200 `{"notice": Notice}`. 400 `bad_request` (text out of bounds, a member missing); 404 `not_found`; 409 `changed` with `"notice"` (the phase or revision moved on: show the new decision, keep the draft); 409 `appeal_exists` with `"notice"` (a lost answer: show it); 409 `appeal_closed` with `"notice"` (not active, not yet acknowledged as shown, or past `appeal_until`); 409 `moved` with `"notice"` (the decision's target changed since it, by the previous build during a deploy, and the server has not decided again yet: nothing is stored; the app, which does not know the code, keeps the words and offers Try Again); 429 `rate_limited` |

The appeal's text: line breaks become spaces; control, format and bidi characters are dropped;
the ends are trimmed; then 10 to 1,000 characters (Unicode scalars) and at most 4,000 bytes. The
app mirrors 10 and 1,000 in `FixedChoices` (`moderationAppealMinCharacters`,
`moderationAppealMaxCharacters`). One appeal per decision, ever: a hold and the removal after it
are two decisions, so a removal can be appealed after its hold was.

Limits (all on the server): reads 120 an hour per account (`notices_read`; every appeal call, refused
or malformed or not, counts as one, before its body is read); acknowledgments 120 an
hour per account (`notices_seen`); appeals 3 a day per account, 3 a day per device (a bound
session's), 10 a day per source address (`appeal_account`, `appeal_device`, `appeal_addr`). A
refused or failed appeal counts toward none of these three (only toward the reads, as every
signed-in, well-formed appeal call does).

**The push**: a plain alert, not the message pipeline, for a ban, an
unban, an appeal's answer, and the reversal of a removal the person was shown: payload exactly
`{"aps": {"alert": {"loc-key": "An update about your account"}, "mutable-content": 1}}`, collapse id
`plain.account`, no rule, site or handle. `mutable-content` lets the app's notification extension
show Plain's quiet signed-out row on a phone signed out since; an old build's extension passes it
on as it is. It waits 10 minutes after the action, at most 2 an account a day (more are
dropped; the toast covers them). The key is the approved English text itself, as the message
push sends `NEW_MESSAGE`: the app's strings give it in the phone's language, and an app with no
entry for it (old builds) shows exactly that text. A tap opens Plain; the app opens the Passport.
Old builds show the same text and open Plain.

**What the app does** (design §4): read the list when Plain becomes active with a session; a
Passport row "Notices" only while the list has an entry; the gravest unseen `toast: true` entry
(ban, then removal, then answers) becomes the shell's toast after a `seen` call agrees; opening
Notices acknowledges the entries on screen. A decision whose target changed since (an unban the
person has not seen, then a new ban; the previous build's change during a deploy) asks for no
toast and claims none: the newest decision tells. Such an acknowledgment counts the entry seen,
but spends no toast and starts no appeal window. If the server later takes the decision as it
stands (the backfill), that is always a new revision, so an app replaces what it read of the old
one: unseen, with its toast when one was owed and never claimed, and its window starting at the
next acknowledgment. A banned account keeps the Passport's ban notice,
whose "Ask for a Review" opens the appeal field when the ban's Notice has `can_appeal`. Report
entries ("Report reviewed") are quiet: never a toast.

## 13. Push payloads

Contract v1, moved here from the notifications spec §10:

| Class | Allowed `notify` | Pushes | Counts |
|---|---|---|---|
| `message` (text, card, media, file) | `normal`, `ping` | per precedence | yes |
| `message` (reaction) | `quiet` (to the recipient's message), `none` | per precedence | no |
| `control` (unsend) | `retract` (to recipients alerted for it), `none` | filtered, entitlement only | recount (§7) |
| `control` (receipts, edits, `group_meta`, `profile`, resends) | `none` | no | no |
| commits and other structural rows | (not envelopes) | no | no |
| `self` | `none` | no | no |
| `ephemeral` (typing) | not queued; open streams only | no | no |

The server refuses any other pair with 400 `bad_class_notify`. Requests and blocks override every
row; a request's one notification is kind `r` below. Clear and unsend pushes go only to devices that
registered `filtering: true`.

**Payload.** `aps`: `alert.loc-key` `NEW_MESSAGE`, `mutable-content` 1, `category` `msg`,
`thread-id` `<ref>`, `sound` (`default` or absent), `interruption-level` (`active` or `passive`),
`relevance-score` (0 to 1; omitted on `c` and `x`), `target-content-id` `<ref>`, `badge`. `p`, by
kind `k`:

| `k` | Meaning | Members of `p` |
|---|---|---|
| `m` | Messages row | `r`, `s`, `rs`, `n` (row count), `w` (other senders), and `e` or `f` |
| `p` | Mentions row | `r`, `s`, `rs`, `n`, `w`, and `e` or `f` |
| `c` | Clear (filtered) | `r`, `s`, `rs` |
| `x` | Unsend (filtered) | `r`, `s` (the retracted seq), `rs`, and `e` or `f` (the unsend envelope) |
| `r` | Friend request | `r` (the request conversation's ref), `s` 0, `rs` 0, `h` (sealed: who asks) |

- `e`: base64url of `prekey_id || enc || ct`, only when `ct` is at most 2,064 bytes and the whole
  payload stays within 4,096 bytes.
- `f`: the device's queue number of that envelope; the NSE fetches it with `GET
  /v1/queue/rows/{q}`.
- `<ref>` = base64url(`HMAC-SHA256(push_secret, label("plain.pushref.v1") || conversation_id)`[0:16])
  (protocol vector `push_ref`).
- `r` differs in `aps`: `alert.body` "New friend request" (no `loc-key`, so a build without kind `r`
  shows it as is), `category` `req`, `thread-id` `requests`, no `relevance-score` or
  `target-content-id`; collapse id `r.<ref>`, expiration 7 days. The first attempt is
  `interruption-level` `active` with `sound` `default`, priority 10; a retry is `passive` with no
  `sound`, priority 5 (older builds lower a request they can open to passive themselves).
  `h` = base64url(`nonce(12) || AES-256-GCM(key, nonce, {"a","c","h"}, label)`) with key =
  `HMAC-SHA256(push_secret, label("plain.pushreq.v1"))` and the label `plain.pushreq.v1` as
  additional data; `a` is the asker's account id, `c` the conversation, `h` their handle
  (`RequestPushSeal`, `devices.SealRequest`).

Headers: `apns-push-type: alert`, `apns-collapse-id` (`m.<ref>` or `p.<ref>`), `apns-priority` (10
for alerts, mentions and filtered pushes; 5 for passive updates), `apns-expiration` (7 days for
alerts; 0 otherwise), `apns-topic` (the environment's bundle id).

**Countdown pushes** (tier B, §5 "Countdowns"; Apple's pages are cited in
`server/internal/countdowns` and `server/internal/apns`). Nothing in them is user content: `c` is
the countdown key, `a` the recipient device's opaque `activity_tag`, `o` the origin (`"p"` for
pushed), `e` the end (server Unix seconds), `z` zero reached (`0` or `1`, always present), and `w`
the monotonic publish stamp in whole Unix seconds (`w == aps.timestamp` on every push). One stamp
names one published `(e, z)` content, kept on the `countdowns` row (`published_e`, `published_z`,
`published_w`): re-publishing the same `(e, z)` (including retries and starts) reuses `published_w`,
and publishing a different `(e, z)` takes `max(now in whole seconds, published_w + 1)`.

| Push | Where | Headers | `aps` |
|---|---|---|---|
| Push-to-start, one per target device | `/3/device/<activity_token>` on the device's environment | `apns-push-type: liveactivity`, `apns-topic: <bundle id>.push-type.liveactivity`, `apns-priority: 10`, `apns-expiration`: the end (an offline phone never starts one that is over) | `timestamp` (`w`), `event: "start"`, `content-state` `{"e": <end, Unix s>, "z": 0|1, "w": <w>}` (the current published content, allocated on first publish), `stale-date` (the end), `attributes-type: "CountdownActivityAttributes"`, `attributes` `{"c": <key>, "a": <activity_tag>, "o": "p"}`, `alert` `{"title": {"loc-key": "COUNTDOWN"}, "body": {"loc-key": "COUNTDOWN"}}` (no `sound`), `input-push-channel`: the channel |
| Channel create, once per countdown and environment used | `POST /1/apps/<bundle id>/channels` on `api-manage-broadcast[.sandbox].push.apple.com` (2196 production, 2195 sandbox) | provider token | body `{"message-storage-policy": 1, "push-type": "LiveActivity"}`; 201 with `apns-channel-id` |
| +5 Min | `POST /4/broadcasts/apps/<bundle id>` on the device push host (UNVERIFIED host, see `apns.go`) | `apns-channel-id`, `apns-push-type: liveactivity`, `apns-priority: 10`, `apns-expiration`: the start + 8 h | `timestamp` (`w`), `event: "update"`, `content-state` `{"e": <new end>, "z": 0, "w": <w>}`, `stale-date` |
| Zero | same, at the end (moved by each +5; dropped at cancel, replacement, unsend, account deletion) | same | `timestamp` (`w`), `event: "update"`, `content-state` `{"e": <end>, "z": 1, "w": <w>}` (drawn "Now") |
| Replace in place | same, at once when the sender's new countdown replaces their own running one and the old one's channel moved to it (below) | same | `timestamp` (`w`, above the old countdown's last), `event: "update"`, `content-state` `{"e": <new end>, "z": 0, "w": <w>, "k": <new key>}` |
| End | same, 15 min after zero, or at once after a cancel, replacement (one that did not move the card) or unsend | same | `timestamp` (`w`), `event: "end"`, `content-state` `{"e": <end>, "z": 0|1, "w": <w>}` (`"z": 1` when zero was reached, `0` otherwise), `dismissal-date`: now |
| Channel delete | `DELETE /1/apps/<bundle id>/channels` with `apns-channel-id` | provider token | 204. At the start + 8 h (the sweep), or at once after the end when the sender's account is deleted |
| Channel list | `GET /1/apps/<bundle id>/all-channels` | provider token | every 6 h (`countdown_reconcile`): a channel APNs holds that the database does not know is deleted (a crash between its creation and its row). Assumes no other server uses this bundle id |

Retries: a push-to-start is sent at most once per device (a target is claimed before its push; no
answer is not retried) and its job at most 5 times, never with under 30 s left; channel updates,
zero, end and purges are retried until the start + 8 h (backoff 5 s, 20 s, 80 s, then every 5
min). A banned sender's running countdowns are cancelled in the ban (their end goes at once). The
countdown worker runs apart from the message push worker.

No `alert` on any channel push. The content state is `{"e": Int, "z": Int, "w": Int}` (`z` is always
`0` or `1`, `w` equals `aps.timestamp`): `e` is Unix seconds, so the app's `ContentState` declares
it as a number, never a `Date` (the system decodes with a default `JSONDecoder`). Older clients
decoding only `{c}` and `{e, z?}` ignore the extra keys `a`, `o`, and `w`.

**A replace moves the card in place**. When a sender's new countdown B replaces
their own running A, the server hands A's channels to B (the channel rows' key, A's targets that
may hold the card, A's stamp floor + 1), drops A's zero and end jobs, and queues one `update` for B: the cards started for
A change to B's end and name it in `"k"` (B's key). Every later push of B (`+5`, zero, end) carries
`"k"` too. The app resolves a card's countdown as `k ?? c` (widget record, tap, answers, its own
rules). The hand-off happens only when A's start job is done, every A channel exists at APNs and has
not ended, no publisher of A is mid-call, and every device A's start may have reached (sent, or no
answer) registered `activity_in_place` and is in B's fan-out (accepted, not muted, not blocking);
else A ends and B starts its own cards, as before. A device
whose card moved is not started again and not counted by `DeviceStartsPerHour`.

## 14. Errors

| HTTP | `error` | Where | Client does |
|---|---|---|---|
| 400 | `malformed`, `bad_length`, `bad_class_notify`, `hash_mismatch`, `bad_signature`, `bad_version`, `bad_window`, `bad_retract`, `bad_seq`, `device_id_reused` | any | A bug: log, mark the item "Not Delivered", never retry unchanged |
| 400 | `ack_ahead` | §6 | The queue started again: read it from cursor 0 |
| 400 | `too_many_devices` | §4 | Show the account's devices; the user picks one to replace, and the app signs the enrollment list again without it (protocol §5) |
| 400 | `clock_ahead` | §4, §5 | The outbox waits until the device clock is within 10 minutes, then retries |
| 401 | `session_invalid` | any | Stop; "Sign in again to get messages." With `reason` (auth §7.7): `account_deleted` erases the account's data on the phone; `device_replaced` and `device_removed` say why on "Sign in again" |
| 403 | `device_required` | any | Enroll the device (§4) |
| 403 | `forbidden`, `not_allowed` | any | Show the action failed ("Couldn't add @ana.") |
| 403 | `not_member` | §5, §9 | Process the queue; if removed, "You were removed." |
| 403 | `request_pending` | §5, §8, §9 | Hold the item (a message, or a message's photos and files at their reserve) until a `request_accepted` row or a connect that finds the request accepted; show "Sends when Ana accepts" on it, never a failure |
| 403 | `reauth_required` | §4 | Re-authenticate (auth spec), then retry |
| 403 | `account_banned` | any | Moderation's notice (moderation §7.4). `send_banned` is reserved, unused in phase 1 |
| 404 | `not_found` | any | Item gone or never visible. For a send to a conversation the device holds: protocol §10 rule 9 (a DM is created again; a group shows "Can't verify this group.") |
| 409 | `membership_stale` | §5 | Validate the returned commits into the send state (protocol §10), reseal, resend with the same `client_id`. A head below the device's own version: protocol §10 rule 9 |
| 409 | `devices_changed` | §5 | Verify each returned list (protocol §5, §6); reseal; accounts whose list fails, is behind the pinned one, or whose key changed are excluded and shown "Not delivered to Ana" |
| 409 | `prekey_stale` | §5 | Verify the returned prekeys; reseal; resend |
| 409 | `id_reused` | §5 | Cannot happen in an honest flow (protocol §14). A bundle from this device with this id is committed, so the item is treated as sent with the returned `seq`, and logged |
| 409 | `version_conflict`, `exists`, `identity_exists` | §4, §5 | Rebuild on the returned state, sign anew, retry once |
| 409 | `not_uploaded` | §9 | Upload again, or reserve again |
| 409 | `idempotency_in_progress` | §3, §9 | Retry the same request after 1 s |
| 409 | `already_final` | §9 | The upload is finished and cannot be given up |
| 409 | `part_conflict` | §9 | Ask which ranges arrived and send only the missing ones; if the bytes changed, reserve again |
| 409 | `invite_limit`, `idempotency_conflict`, `report_conflict` | §3, §11, §12 | A bug or a limit: show or log |
| 409 | `revision_conflict` | §4A | Read the profile again (protocol §9A "Writing"); a save the person made is written again on the new revision |
| 410 | `expired` | §5 | "Not Delivered" (older than 30 days) |
| 410 | `gone` | §9 | "No longer available" |
| 413 | `too_large` | any | A bug: log |
| 422 | `checksum_mismatch` | §9 | Encrypt and upload again once, then "Not Delivered" |
| 426 | `upgrade_required` | any | "Update Plain to use Messages." |
| 429 | `rate_limited`, `quota` | any | Wait `retry_after_s`, then retry; the outbox shows "Waiting to send" |
| 503 | `not_ready` | §9 | The attachment's upload in parts has not finished: ask again after `retry_after_s` |
| 5xx | `internal`, `unavailable` | any | Retry with the backoff of §6, and not before `Retry-After` when it is there, believed for at most 60 s: bundles and acknowledgements each as a whole |

Auth's endpoints answer with auth §10's codes (a malformed body there is `bad_request`).

**Detail members.** The error bodies that carry state name it at the top level, beside `error`
and `message`. These shapes are the contract (the app's `Wire.ErrorBody` decodes exactly them):

| `error` | Members |
|---|---|
| `membership_stale` | `membership_version` (the head's), `commits`: [{`seq`, `commit`, `sig`}] |
| `devices_changed` | `accounts`: [{`account_id`, `list` {`dl`, `sig`}, `devices`}], one entry per differing account; `devices` as in §4's `GET …/devices` answer |
| `prekey_stale` | `devices`: [{`device_id`, `dormant`, `prekeys`: [{`pk`, `sig`}]}], the named devices' current prekeys, each entry as in §4's `devices` |
| `id_reused` | `seq` (the bundle first accepted with this client id) |
| `version_conflict` | `list` {`dl`, `sig`} (the account's current list) |
| `exists` | `commit`, `sig` (the conversation's existing version 1 commit) |
| `rate_limited`, `quota`, `not_ready` | `retry_after_s`, and the `Retry-After` header |

**Reseal rule.** A client reseals a bundle only after a 4xx above that proves nothing was accepted
(every 4xx except `id_reused`). After no answer, a timeout or a 5xx it resends the identical stored
bundle (protocol §14), so the dedup key answers.

## 15. Limits

| Limit | Value |
|---|---|
| Envelopes per bundle | 160 |
| Request bodies | §3 table |
| Messages | 30 `message` bundles a minute per account (moderation may tighten) |
| Other queued bundles | 120 `control` and `self` bundles a minute per account, counted like the message limit (moderation 4.2); the notification extension's receipts (protocol §14) count here too; typing is separate |
| DM requests | 1 pending `message` bundle per sender per DM request |
| Group requests | 5 pending per account from accounts it has not accepted |
| Pings | 3 a minute and 10 a clock hour per sender per conversation (one message counts once; the minute is checked first and a message it lowers does not count toward the hour); the rest become `normal` |
| Countdowns (tier B) | one running per conversation (a sender's own is replaced, anyone else's start is skipped), 2 running with cards per sender, 6 starts an hour per recipient device, 3 extensions, 8,000 live channels; all skip the countdown, never the message (§5 "Countdowns") |
| Typing | 1 request per 3 s per device per conversation |
| Handle lookups | 60 an hour per account |
| Start Fresh (§4D) | 3 in 24 hours per account (review accounts exempt) |
| Joins (§4D) | 20 registered an hour per account; blob polls 40 a minute per session; scans' reads 60 and answers 10 an hour per account; 2 live per session; 10 minutes each |
| People Nearby (§8A) | 60 publishes, 600 resolved ids and 900 `around` asks an hour per account; 16 ids a request; a token lives 10 minutes |
| Own profile (§4A) | blob ≤ 163,840 bytes; `GET` 120 and `PUT` 30 an hour per account |
| Settings (§4B) | blob ≤ 65,536 bytes; `GET` 240 and `PUT` 120 an hour per account |
| History log (§4C) | 100 records a request, blob ≤ 32,829 bytes; 64 MiB per account, 8 GiB per server; writes 1,200 and reads 600 an hour per account |
| Queue page | 500 rows; `bytes` 1,024 to 1,048,576, optional (§6), also for a history page |
| Stream | 1 per device (by generation); 256 events buffered; heartbeat 25 s; rollover 14 min |
| Attachments | image 25 MiB, video 100 MiB (encrypted); 1 GiB and 200 a day per account; upload URL 5 min; download URL 5 min; staging 1 h; final 30 days |
| Attachment parts | 1 MiB a part, 2,048 parts; 4 at once and 2,400 requests an hour per account; 64 MiB of bodies at once for all; 50 uploads and 512 MiB unfinished per account; 7 days; without a new part 1 h, 24 h once an eighth or 1 MiB is stored |
| Queue rows | 30 days; with long keeping (§6) 182 days, and past 30 days at most 50,000 envelopes in 64 MiB and 500,000 rows in 128 MiB per device |
| Prekey windows | 10 an upload; with long keeping 27 that have not ended |
| Dedup keys | 37 days; idempotency keys 24 h |
| Invites, reports | moderation spec |

## 16. Fixtures

`docs/messages-fixtures/`, generated with fixed test keys so every hash and signature in them is
real (the generator is throwaway, not committed; a fixture that needs opening carries its keys
under `_keys`). Each file is one JSON value; `.sse`
files are raw stream bytes. Members starting with `_` are notes for tests (paths, headers, keys) and
are never sent.

| File | Shows |
|---|---|
| `protocol-vectors.json` | Protocol test vectors (protocol §15) |
| `devices-get.json` | §4 answer for Ben (list, one device, two prekeys) |
| `bundle-request.json` | A DM text from Ana's phone: an envelope to Ben's phone (`message`, `normal`) and a `self` copy to Ana's phone, with the real bundle hash; `_keys` opens both |
| `bundle-response.json`, `bundle-duplicate.json` | 200 answers |
| `error-membership-stale.json`, `error-devices-changed.json`, `error-id-reused.json`, `error-expired.json`, `error-rate-limited.json` | Error bodies (real commit and list bytes) |
| `commit-create-request.json` | A group create commit (no name, so no `group_meta` bundle) |
| `queue-page.json` | A page with an `envelope`, a `commit` and a `device_list` row, and a retired prekey |
| `queue-row.json` | `GET /v1/queue/rows/{q}` |
| `ack-request.json`, `ack-response.json` | Acknowledgement |
| `events.sse` | Stream bytes: `meta`, two rows, a heartbeat, `read`, `rollover` |
| `unread.json` | Unread summary, with `last_seq` |
| `body-media.json`, `body-file.json` | Decrypted bodies (protocol §9): a photo and a video with a caption; a file with its name, type and caption. Illustrative keys and hashes, not openable |
| `body-receipt-group.json` | A decrypted group `read` with the reader's position `seq` (protocol §9 `receipt`): one `control` bundle to the other members' devices, `notify` none. The server sees the same as for any receipt: no change here |
| `body-group-name.json`, `body-group-name-again.json`, `body-group-photo.json`, `body-group-photo-removed.json`, `body-group-photo-again.json`, `body-group-photo-wanted.json` | Decrypted `group_meta` bodies (protocol §9): a name; a name said again (`of`); a photo with its ref and `photo_hash`, and no `name`; `no_photo`; a photo said again (`of`, the `seq` of the change it repeats); `want_photo`. Any member sends them. The server never sees a body: nothing in this document changed for group photos. Illustrative keys and hashes, not openable |
| `attachment-reserve-request.json`, `attachment-reserve-response.json`, `attachment-finalize-response.json`, `attachment-download-response.json` | Attachments |
| `push-message.json`, `push-fetch-hint.json`, `push-mention.json`, `push-clear.json`, `push-unsend.json` | APNs bodies with their headers under `_headers`. `push-fetch-hint.json` points at `queue-row.json`; the `f` values in the mention and unsend fixtures show shape only (`_note`) |
| `invite-create-response.json`, `invite-preview.json` | Invites (the create answer with its `id`) |
| `report-request.json` | A report with one chosen item and a real manifest signature |
| `accept-proof.json` | An accept statement (protocol §10A) with its keys, bytes and signature, the create commit it answers, and statements that must fail; read by the Go and Swift tests |

A Swift or Go test passes a fixture when it decodes it under §3's JSON rules, re-encodes it with
the same members, and, for bundles, rows, commits and reports, recomputes every hash, verifies
every signature and opens every `ct` with the vector keys.

## 16a. Site Comments

One public comment thread per host, on the same service.
Every comment route has a 16 KiB request limit (`413 too_large`). Times are integer Unix
milliseconds; ids are lowercase UUID strings.

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/comments/read` | none | `host`, optional `cursor` | `200` `{mode, comments, next?, index?}`: 30 top-level comments, newest first. `mode` is `open`, `slow`, `off`, `opted_out`, `read_only` or `global_off`; with `off`, `opted_out` and `global_off` the answer is `{mode}` alone. `next` is absent on the last page. `index` is on the first page only: base64url without padding of 20-byte records (4-byte author tag, 16-byte comment id) for up to 1,000 older comments, newest first; empty when there are none |
| `POST /v1/comments/replies` | none | `host`, `parent_id`, optional `cursor` | `200` `{replies, next?}`: 20, oldest first. `404 not_found` when the parent is not readable |
| `POST /v1/comments/get` | none | `host`, `ids`: exactly 8 distinct ids | `200` `{comments}`: the readable top-level comments of that host among them |
| `POST /v1/comments/one` | none | `host`, `id` | `200` `{comment, parent?}` (`parent` for a reply). `404 not_found` when it is gone, hidden or a "Deleted comment" |
| `POST /v1/comments` | bound | `id` (UUIDv7, the retry key), `host`, optional `parent_id`, optional `reply_to` (an account id), `body`, optional `mentions` (up to 5 `{account_id, s, l, name?}`, ranges in UTF-16 units of the body as sent) | `201` the comment. A repeat with the same id, account and content answers the stored comment; any other use of the id `409 id_reused`. A used id is answered before the body or host is judged |
| `DELETE /v1/comments/{id}` | bound, the author | | `204`; a repeat `204`; someone else's `403 forbidden` |
| `DELETE /v1/comments/{id}/mention` | signed in, banned too | none | `204` always: the session's account's mention in that comment is removed if there is one (Remove My Name). Works in every mode |
| `GET /v1/comments/mentions` | signed in, banned too | none; optional query `cursor` (the `cursor` of the page before; any other query, or a bad cursor, is `400 malformed`) | `200` `{mentions, cursor, count?}`: up to 50 `{comment_id, host, author_handle, created_at}`, the comments that show this account's name as readers see them now, newest first; `cursor` is null on the last page; `count` (all of them) on the first page only. No body, page or name. Limited as the reads, per account (Your Name in Comments) |
| `GET /v1/comments/{id}/mine` | signed in, banned too | none | `200` `{present}`: true while the comment is this account's, not deleted and still has its words; false otherwise, someone else's comment included (§2.2 step 5: settles a Delete whose answer was lost) |
| `PUT` / `DELETE /v1/comments/{id}/like` | bound | | `200` `{like_count, liked}`; repeats change nothing |
| `GET /v1/comments/liked` | bound | none; optional query `cursor` (the `next` of the page before; any other query is `400 malformed`) | `200` `{liked, next?}`: `liked` is up to 1,000 comment ids (top-level and replies) this account likes, newest like first; only comments still `visible`. `next` is absent on the last page. It names no host, so the read routes stay without an account (likes follow the account, not the phone) |
| `POST /v1/comments/{id}/report` | bound | `report_id` (UUIDv7), `category` (1 to 5), optional `note` | `202` `{report_id, status: "received"}`; a repeat for the same comment answers the first report's id |

- **A comment:** `id`, `author` {`account_id`, `handle`}, `parent_id` (replies), `reply_to_handle`
  (replies, when set and that account exists), `body`, `created_at`, `like_count`, `reply_count`,
  `state` (`visible` or `deleted`). A `deleted` comment has no `author` and no `body`.
  Every comment in every answer also carries `mentions` (a list, empty when none) of
  `{account_id, handle, s, l, name?}`: friends the author mentioned, shown while the account is
  active, not banned and not blocked either way with the author; and `read` and `one` carry a
  top-level `"mentions": true` (an older server's answers have neither).
- **No session on the read routes.** They never read the `Authorization` header, so a request
  with one is answered as one without. They are limited to 120 a minute per source address, in
  process memory. `replies`, `get` and `one` answer `403 comments_off` when the thread is off,
  opted out or globally off; `read` alone names the mode.
- **The host** is the thread key, always in the body. A value
  the key steps would change or refuse is `400 bad_host`, and so is any host with a `%` (an escape is refused, never decoded). Vectors: `comment-hosts.json`.
- **Host mapping.** A key is always ASCII; the mapping below runs only when a
  host has a character outside ASCII (a link typed in a comment, a host handed over as Unicode).
  It is the URL Standard's *domain to ASCII* with `beStrict` false: UTS #46 ToASCII,
  nontransitional (`ß`, `ς`, ZWJ and ZWNJ are kept, never mapped to `ss`, `σ` or nothing),
  CheckBidi and CheckJoiners on, CheckHyphens and UseSTD3ASCIIRules off, no DNS length check; then
  lowercase. Its result then meets the ASCII key steps: one trailing dot removed, every label 1 to
  63 bytes of `a-z 0-9 -`, no hyphen at either end of a label, `--` in places 3 and 4 only in an
  `xn--` label that is valid Punycode of a valid label, the private-name and top-level-domain
  checks, and the `www` fold. An ASCII host is never remapped, so no stored key changes. The
  server runs ICU-compatible `golang.org/x/net/idna`; the app runs Foundation's `URL` host (ICU,
  as WebKit) on NFC input. Both must pass `comment-host-idna.json` (`host`, `ascii`: the mapping's
  result or `null`, `key`: the thread key or `null`): it pins ß, ẞ, final sigma, dotted İ,
  ZWJ/ZWNJ (refused outside their context, kept after a virama), full-width letters and dots,
  ignored characters (soft hyphen, zero width space, byte order mark), combining marks, mixed case,
  trailing dots and bidi labels. The server accepts every `xn--` label it accepted before as well
  (the set of accepted keys never shrinks), and the app's key steps do too, so
  both key the same names; `ascii` stays the browser's mapping (`null` for such a label).
- **The cursor** is opaque: the app sends back the `next` it was given.
- **The author tag** is the first 4 bytes of SHA-256(`"plain-comment-author-v1"` ‖ the host ‖
  the account id's 16 bytes). Vectors: `comment-index.json`.
- **Links** in a body are found by one parser, the same in the app and the server
  (`comment-links.json`): the text is cut into words at white space; leading `(` are dropped;
  trailing `.,;:!?` are dropped, and a `)` while the word has more `)` than `(`; the rest is a
  link when it starts with `http://`, `https://` or `www.` (any case; `www.` is taken as
  `https://`) and its host has a thread key. Offsets in the fixture are UTF-16 code units.
- **Writes in each mode:** a post, a reply and a like are refused `403 comments_off` when the
  host is off, opted out or the service is off, and `403 read_only` when it is read-only. A
  report, an unlike and the author's delete work in every mode.

| HTTP | `error` | Where |
|---|---|---|
| 400 | `bad_host` | Every comment route with a `host` |
| 400 | `malformed` | A body outside the rules (1 to 500 scalars, control and bidi characters, line feeds), an id that is not a UUIDv7, a reply naming a reply as its parent, a `reply_to` outside the sub-thread, a report of one's own comment |
| 403 | `comments_off`, `read_only` | Above |
| 404 | `not_found` | A comment or parent that is gone, hidden, expired or of another host |
| 409 | `id_reused` | The comment id or report id belongs to something else |
| 422 | `blocked_text`, `links_not_allowed`, `too_many_links`, `blocked_link`, `duplicate` | `POST /v1/comments`: the word filter; a link from an account under 7 days old; over 2 links; a link to a blocked host; the same text by the same account on the same host within 24 hours |
| 429 | `host_busy` | 60 comments a minute on one host, all accounts; with `Retry-After` and `retry_after_s` like `rate_limited` |
| 429 | `rate_limited` | The limits of moderation 4.1, and the read limit |

Fixtures: `comment-hosts.json`, `comment-links.json`, `comment-index.json`,
`comment-read-response.json`, `comment-one-response.json`, `comment-post-request.json`.

## 16b. Site claims

A site's owner proves a host by a DNS record. Every
route needs a bound session, answers only about the caller's own claims, and names no other
account. The host travels in the body.

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/sites/claims` | `host` (a thread key) | `201` the claim; `200` the account's open claim for that host if there is one. `400 bad_host`; `403 not_claimable`; `429 rate_limited` with `limit`: `daily`, `open`, `held` or `server` |
| `GET /v1/sites/claims` | | `200` `{claims}`: those not ended, and those ended in the last 30 days |
| `POST /v1/sites/claims/{id}/check` | | `200` the claim after one look now; over a limit, within 30 s of the last look, or while the server is looking: the claim as it stands, never an error. `404 not_found` for a claim that is not the caller's |
| `DELETE /v1/sites/claims/{id}` | | `204` (Stop Managing). `404 not_found` as above |
| `PUT /v1/sites/claims/{id}/mode` | `mode`: `open`, `slow` or `off` | `200` the claim. `403 forbidden` while the claim does not manage the site |
| `PUT` / `DELETE /v1/comments/{id}/hide` | | `200` `{hidden_count}`: Hide and Unhide. `403 forbidden` unless the caller manages the comment's site; `404 not_found` |
| `PUT` / `DELETE /v1/comments/{id}/pin` | | `200` `{hidden_count}`: a visible top-level comment, in place of the one pinned before. Refusals as for hide |

The claim: `{id, host, state, record?: {type, name, full_name, value}, problem?, expires_at?,
paused_until?, end_reason?, other?: {value}, can_manage?, mode?, can_turn_on?}`. `can_manage` is
true while the caller can hide, pin and switch the thread; `can_turn_on` is true while the thread is
off by this claim alone. `state` is `pending`, `waiting`, `active`, `paused`
or `ended`; `problem` (a pending claim's last look) is `none_yet`, `wrong_value`, `alias` or
`unreadable`; `other.value` is the record of the claim that holds the host, for a `waiting` claim
only. The claimant's pushes ("nytimes.com is yours to manage.", "Plain can't find nytimes.com's
record.", "You no longer manage nytimes.com.") are of the owner push's kind (§13), each with a
collapse id of its own. Their alert is `loc-key` (the English words with `%@` for the site) and
`loc-args` (the site), so the phone's language decides the words and a build without the entry
still shows English; `site` beside `aps` names the site, and a tap opens its comments.

**What readers get (`site_tools`).** A build that shows what an owner did sends
`"site_tools": true` in the body of `read`, `replies`, `get` and `one` (§16a). A request without it
gets the answers it always got: the whole thread, hidden comments included, in its own order.
With it:

- Comments the owner hid, and replies under one, are left out of `read`, `replies` and `get`. `one` answers
  such a comment with `"hidden": true`.
- The first page of `read` always adds `"site_tools": true`: this server takes site claims. The app
  offers This Is My Site only after it, so against a server without claims it shows nothing of them.
- The first page of `read` adds `claimed` (true while someone manages the site), `hidden_count`
  (absent at 0) and `pinned` (the pinned comment, whole; it also keeps its place in the list).
- `POST /v1/comments/hidden` `{host, cursor?}`, no session, limited as the reads: `200`
  `{entries: [{comment, parent?}], next?}`, 30 a page, newest first. `parent` comes with a
  hidden reply whose own top-level comment is not hidden.

No answer says who manages a site.

## 17. Failure handling

- Every refusal writes nothing and names a code with one client action (§14).
- A server crash after commit and before the answer: the client resends the stored bundle or
  commit; the dedup key or commit hash returns the first answer.
- A lost notify: streams re-read every 30 s. A lost push: the queue and `GET /v1/unread` repair
  state on the next open.
- A deploy overlap: both processes hold streams; generations close the older one; `LISTEN/NOTIFY`
  wakes whichever holds the device's current stream.
- Clock skew on the device: `clock_ahead` and the recipient's 10-minute window bound it; ordering
  never uses client clocks (`seq` and `q` are the server's).
- Push delivery is not guaranteed by APNs. What the server guarantees, and the proofs test
  separately: exactly one queue row per recipient device per accepted bundle; exactly one
  notification job per eligible row, durable across crashes; at most one sound per reservation
  (notifications spec §5). An alert's arrival is asserted only when APNs delivers it.
