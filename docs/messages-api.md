# Messages: wire contract v1

Status: spec, phase 0, 2026-12-04. Plan: `docs/research/messages.md` §8, §13 item 3. Every
cryptographic object named here (device lists, prekeys, commits, envelopes) is defined byte for
byte in `docs/messages-protocol.md`; this file says how they travel. JSON fixtures:
`docs/messages-fixtures/` (section 15), shared by the Swift and Go tests and later Android.

## 1. Purpose

Every endpoint, event and push payload between the Plain app (and its extensions) and the Go
server, version 1: requests, responses, errors, ordering, limits and what each side does on every
failure. A server and a client written only from this file and the protocol spec interoperate.

## 2. Depends on

| Spec | Assumption made here |
|---|---|
| `docs/messages-protocol.md` | All byte layouts, signature and sealing rules, classes and `notify` values, limits |
| `docs/messages-auth.md` (msg-auth lane) | Owns sign-up, sign-in (Apple, passkey), linking, handle claim and availability, invite redemption at sign-up, sessions and their rate limits. It issues a session token bound to one account and one `device_id` the client sends at sign-in, and offers a "re-authenticated within 5 minutes" check. This file defines only the header that carries the token (§3) |
| `docs/messages-moderation.md` (msg-ops lane) | Report policy, report limits beyond §10's, sanctions |
| `docs/messages-operations.md` (msg-ops lane) | Retention jobs (queue rows, staging and final attachments, dedup keys), deletion lists, monitoring |
| `docs/research/messages-notifications.md` | Push rows, sound gates, precedence, badge. Its contract table (§10) now lives in §12 here |

## 3. Conventions

- **Base URL:** `https://api.plainbrowser.com` (prod), and the `dev` environment's own host for
  Plain Dev. Every path starts with `/v1`. A breaking change gets `/v2`; v1 stays until no
  supported build uses it.
- **Transport:** HTTPS only, HTTP/2. Bodies are UTF-8 JSON, `Content-Type: application/json`,
  except the event stream (`text/event-stream`).
- **Encodings:** 16-byte ids (accounts, devices, conversations, client ids, attachments) are
  lowercase UUID strings (`8-4-4-4-12`). Prekey ids and every other binary value are base64url
  without padding. Times are integer Unix milliseconds. Handles are lowercase strings without `@`.
- **Unknown members:** the server ignores unknown request members; clients ignore unknown response
  members, unknown row kinds (§6, after acknowledging them) and unknown event types.
- **Headers on every request:**

| Header | Value |
|---|---|
| `Authorization` | `Bearer <token>`: the session token, 32 bytes as base64url (43 characters). Absent only on endpoints marked "no session" |
| `Plain-Client` | `ios/<CFBundleVersion>/<protocol version>`, e.g. `ios/412/1`. The server answers 426 `upgrade_required` to a protocol it no longer supports |

- **Errors:** a non-2xx response has the body
  `{"error": {"code": "<code>", "message": "<English for logs>", ...details}}`. Clients act on
  `code` only; `message` is never shown. Codes and what the client does: §13.
- **Rate limits:** 429 `rate_limited` with `Retry-After` (seconds) and `retry_after_ms` in the body.
- **Idempotency:** every write is safe to repeat: bundles and commits by their ids and hashes,
  everything else because it sets a state (`PUT`, monotonic positions, deletes).
- **Request size:** 4 MiB for `POST /v1/bundles` and commits, 64 KiB for everything else (413
  `too_large`).

## 4. Accounts, devices and prekeys

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/account/identity` | `account_key`, `list` {`dl`, `sig`}, `prekeys` [{`pk`, `sig`}] | 200 `{"version": 1}`. Once per account: 409 `identity_exists` after that |
| `GET /v1/accounts/{account_id}/devices` | — | 200, below. 404 `not_found` |
| `GET /v1/accounts/{account_id}/devices/history?after=v` | — | 200 `{"lists": [{"dl", "sig"}]}`: every list of the account with version > `v`, ascending, at most 100. Lists signed by a retired key are included, so chains and reports can be checked (protocol §10, §12) |
| `PUT /v1/account/devices` | `list` {`dl`, `sig`} | 200 `{"version": n}`. 409 `version_conflict` with the current `list` |
| `POST /v1/account/identity/replace` | `account_key`, `list`, `prekeys` | 200 `{"version": n}`. The list holds one device with a new device id (protocol §6); the session is rebound to it. 403 `reauth_required` if the session's last re-authentication is older than 5 minutes |
| `POST /v1/devices/me/prekeys` | `prekeys` [{`pk`, `sig`}], at most 10 | 200 `{"windows_ahead": n}` |
| `PUT /v1/devices/me/push` | `token` (hex), `environment` (`sandbox`, `production`), `push_secret`, `filtering` (bool) | 204 |
| `DELETE /v1/devices/me/push` | — | 204 |
| `DELETE /v1/devices/me` | — | 204. Sign Out without the account key: the device stays in the signed list but is marked signed out (dormant forever, no prekeys accepted), and its sessions, push token and queue are deleted |
| `GET /v1/handles/{handle}` | — | 200 `{"account_id", "handle"}`; 404 `not_found`. Exact match only. 60 lookups an hour per account |

`GET /v1/accounts/{account_id}/devices` answers:

```json
{"account_id": "…", "handle": "ana", "deleted": false,
 "list": {"dl": "<base64url DL>", "sig": "<base64url>"},
 "devices": [{"device_id": "…", "dormant": false,
              "prekeys": [{"pk": "<base64url PK>", "sig": "…"}]}]}
```

`prekeys` holds the prekey whose window contains server time and the next one (protocol §7). A
deleted account answers `deleted: true` with no list.

Server checks (all in protocol §5, §6, §7): signatures, the version compare-and-set, the 5-device
cap, `issued_at` skew, ids never reused, the publishing device in the list, prekey windows and
overlaps. Any failure is 400 with the matching code (§13) and changes nothing.

A session whose device is not in its account's current list may call only `POST
/v1/account/identity`, `PUT /v1/account/devices`, `POST /v1/account/identity/replace` and the auth
endpoints; anything else is 403 `device_not_listed`. A revoked or signed-out device's session is
401 `session_invalid`.

## 5. Conversations, commits and bundles

### Endpoints

| Method and path | Body | Answer |
|---|---|---|
| `GET /v1/conversations` | — | `{"conversations": [{"id", "kind", "membership_version", "state"}]}`: every conversation the account is in. A new device uses it to bootstrap chains (protocol §10) |
| `GET /v1/conversations/{id}` | — | `{"id", "kind", "membership_version", "last_seq", "members": [{"account_id", "role", "state"}], "muted_until"}`. 404 to non-members |
| `GET /v1/conversations/{id}/commits?after=v&limit=n` | — | `{"membership_version", "commits": [{"seq", "commit", "sig"}]}`, in version order, `limit` ≤ 100. Kept for the conversation's life |
| `POST /v1/conversations/{id}/commits` | `commit`, `sig`, optional `bundle` (a bundle object at the new version, class `control`, for `group_meta`) | `{"seq", "membership_version", "bundle_seq"}` |
| `POST /v1/bundles` | a bundle object | `{"seq", "accepted_at", "duplicate"}` |
| `POST /v1/conversations/{id}/typing` | `membership_version`, `envelopes` (class `ephemeral`, `ct` 528 bytes) | 202. Not stored; delivered only to open streams |
| `POST /v1/conversations/{id}/accept` | — | 204. Ends this account's `request` state |
| `DELETE /v1/conversations/{id}/request` | — | 204. Deletes a request: its queued rows for this account are dropped; a later message from that sender is a new request |

A commit with `pred_version` 0 creates the conversation; its id must not exist (409 `exists`
with the existing first commit), and a DM's id must be the DM id of its two members (protocol
§4). `member.state` is `accepted` or `request` for each member, as the server sees it (§8).

### The bundle object

```json
{"client_id": "0193…", "conversation_id": "…", "membership_version": 3,
 "excluded": ["<account id>"],
 "hash": "<base64url SHA-256>",
 "envelopes": [{"device_id": "…", "prekey_id": "…", "class": "message", "notify": "normal",
                "enc": "…", "ct": "…"}]}
```

- `class` per envelope: `message`, `control` or `self`. The non-`self` envelopes of one bundle all
  have the same class, which is the bundle's class. A bundle of only `self` envelopes is a `self`
  bundle (e.g. telling the account's other devices that a conversation was deleted).
- **Bundle hash** = SHA-256 of:

```
label("plain.bundle.v1")
id    client_id
id    conversation_id
u64   membership_version
u8    e ; e x id excluded            sorted, unique
u16   n                              1..160
n x { id device_id ; id prekey_id ; u8 class ; u8 notify ; key enc ; u32 len ; ct }   sorted by device_id
```

The server recomputes it; a mismatch is 400 `hash_mismatch`.

### What the server checks, in order

1. Shape: 1 to 160 envelopes, one per device; class and `notify` pairs allowed (protocol §8); `ct`
   length one of the 7 legal sizes; `enc` 32 bytes. Else 400 (`malformed`, `bad_class_notify`,
   `bad_length`).
2. `hash` matches. Else 400 `hash_mismatch`.
3. `client_id` is a UUIDv7 whose time is at most 10 minutes ahead (400 `clock_ahead`) and at most
   30 days behind (410 `expired`).
4. Dedup key `(account, device, client_id)` exists: same hash, answer 200 with the first `seq` and
   `duplicate: true`; other hash, 409 `id_reused` with the first `seq`.
5. Sender is a member at the current version (403 `not_member`); `membership_version` is current
   (409 `membership_stale` with `membership_version` and the missing `commits`).
6. Audience (protocol §8): `message` bundles cover exactly the required devices, the sender's own
   included; `excluded` names only member accounts, never the sender; `control` bundles address
   only member devices; `self` envelopes only the sender's own devices. Else 409 `devices_changed`
   with, for each account whose devices differ, its current `list`, `devices` and prekeys (as in
   §4), so the sender can verify and reseal in one round trip.
7. Each `prekey_id` is a prekey of that device, inside its window ± 10 minutes. Else 409
   `prekey_stale` with those devices' current prekeys.
8. Requests (§8): a sender whose message would be a request may have one `message` bundle pending
   per conversation (403 `request_pending`), and a new account at most 20 new requests a day (429
   `rate_limited`).
9. Rate: 30 `message` bundles a minute per account (429).

Every refusal writes nothing, so the client may change the bundle and resend with the same
`client_id`.

### The accepting transaction

One Postgres transaction, in this lock order to rule out deadlocks:

1. `SELECT … FOR UPDATE` the conversation row; `FOR SHARE` the sending device's row (a revocation
   takes `FOR UPDATE` on it) and, sorted by id, the rows of the prekeys used (retirement takes `FOR
   UPDATE` on them, protocol §7); re-check steps 4 to 7 under the locks.
2. `UPDATE conversations SET last_seq = last_seq + 1 RETURNING last_seq` gives `seq`.
3. Insert the dedup key (kept 37 days).
4. For each recipient device, sorted by device id: `UPDATE device_queues SET last_q = last_q + 1
   RETURNING last_q` gives its queue number; insert the queue row. Rows to a device that blocked
   the sender, or that the sender blocked, are not inserted (§8); the sender is not told.
5. Insert one notification job per recipient row whose precedence row allows a push
   (notifications spec §5).
6. `NOTIFY queue, '<device id>'` per recipient device. Commit.

Because each device's counter row stays locked until commit, a device's queue numbers become
visible in increasing order with no gaps: a reader that has seen `q` never later finds a new row
below `q`. Commits (`POST …/commits`) run the same transaction shape, with the commit's own `seq`
and a `commit` row for every device of `M` ∪ new members.

## 6. Queue, acknowledgement and the event stream

### Rows

Every device has one queue across all its conversations, numbered from 1 by `q`. Row kinds:

| `kind` | Members |
|---|---|
| `envelope` | `q`, `seq`, `at`, `conversation_id`, `sender_account`, `sender_device`, `client_id`, `class`, `notify`, `prekey_id`, `enc`, `ct` |
| `commit` | `q`, `seq`, `at`, `conversation_id`, `commit`, `sig` |
| `device_list` | `q`, `at`, `account_id`, `list` {`dl`, `sig`} |
| `account_deleted` | `q`, `at`, `account_id` |

`notify` on a row may be `normal` where the sealed header says `ping` (the 3-a-minute ping cap);
never any other difference (protocol §8, opening step 4).

### Endpoints

| Method and path | Answer |
|---|---|
| `GET /v1/queue?after=q&limit=n` | `{"rows": [...], "head": h, "expired_through": x, "retired_prekeys": [{"prekey_id", "watermark"}]}`. `retired_prekeys` lists this device's retired prekeys not yet older than 31 days (protocol §7 rule 6). Rows with number > `after`, ascending, `limit` ≤ 500 (default 200). `head` is the device's latest number at read time. `expired_through` is the highest number deleted unacknowledged by the 30-day expiry |
| `POST /v1/queue/ack` `{"through": q}` | 200 `{"acked_through": q}`. Deletes rows ≤ `q`. Lower than the stored value: no change, 200. Above `head`: 400 `ack_ahead` |

Rules:

1. **[app]** Acknowledge through `q` only when every row ≤ `q` is committed to `messages.sqlite`
   (as a message, a pending or held record, or a failure record, protocol §11), with any photo or
   card image up to 2 MB stored. Extensions never acknowledge.
2. **[app]** If `expired_through` > the device's last processed `q`, rows were lost: the list shows
   "Some messages could not be delivered." once.
3. **[server]** Unacknowledged rows are deleted 30 days after insert; a revoked device's rows at
   once.
4. Pushes are wake-ups. The queue is the only source of messages.

### Event stream

`GET /v1/events` with `Accept: text/event-stream` and the cursor as `Last-Event-ID: <q>` (or
`?after=q` on the first connect). One stream per device: a new one closes the old with `replaced`.

| Event | `id` | `data` | Meaning |
|---|---|---|---|
| comment `: ok <head>` | — | — | First bytes, written at once |
| `row` | `q` | a row (above) | Rows after the cursor, ascending, then live ones |
| `typing` | — | `{"conversation_id", "sender_account", "sender_device", "prekey_id", "enc", "ct"}` | An `ephemeral` envelope. Never replayed |
| `read` | — | `{"conversation_id", "seq"}` | This account's read position moved (another device read) |
| comment `: hb` | — | — | Heartbeat, 25 s after the last bytes written |
| `rollover` | — | `{}` | Written at 14 minutes; the server then closes |
| `resync` | — | `{"head": h}` | The stream fell 256 rows behind; the server closes |
| `replaced` | — | `{}` | Another stream for this device opened; the server closes |
| `revoked` | — | `{}` | The session or device ended; the server closes |

Server rules:

1. On connect, send rows after the cursor from Postgres. More than 256 pending: send `resync` and
   close at once (the client pages with `GET /v1/queue`, then reconnects).
2. Each stream has one goroutine and a buffered channel of 256 events. A full channel means a slow
   consumer: send `resync` if possible, then close.
3. Wake-ups come from `LISTEN queue`; every stream also re-reads its queue every 30 s, so a lost
   notify only delays.
4. Railway ends requests at 15 minutes and after 5 minutes without data
   ([limits](https://docs.railway.com/networking/public-networking/specs-and-limits#technical-specifications)):
   heartbeats every 25 s and the 14-minute `rollover` stay inside both.

Client rules **[app]**:

1. Holds a stream only while Plain is active and signed in; never in the extensions.
2. After `rollover`: reconnect at once from the last processed `q`, no backoff.
3. After `resync`: page with `GET /v1/queue` to `head`, then reconnect.
4. After `replaced`, `revoked` or 401: do not reconnect (`revoked` and 401 show "Sign in again to
   get messages.").
5. Any other close, error or 60 s without a byte: reconnect with backoff 0.5, 1, 2, 5, 15, 30 s
   (then 30 s), each ±20 % random jitter; reset to the start after a stream has stayed up 60 s.
6. A `row` event is processed exactly like a `GET /v1/queue` row; duplicates (same `q`) are
   skipped.

## 7. Read positions, unread, mute and the visible signal

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/conversations/{id}/read` | `{"seq": s}` | 200 `{"seq": max}`. Monotonic per (device, conversation); only when message `seq` was on screen |
| `GET /v1/unread` | — | `{"badge", "conversations": [{"id", "unread", "pings", "read_seq"}]}` |
| `PUT /v1/conversations/{id}/mute` | `{"until": ms}` or `{"until": null}` (always) | 204 |
| `DELETE /v1/conversations/{id}/mute` | — | 204 |
| `POST /v1/conversations/{id}/visible` | — | 204. Sets a 15 s signal; the app repeats it every 10 s while the conversation is on screen |

Counting, rows and the badge: notifications spec §4 and §5.

## 8. Requests and blocks

- The server keeps `accepted(a, b)`: account `a` accepted `b`. It is set when `a` creates a DM with
  `b`, sends a `message` bundle in their DM, or accepts a request from `b` (a DM, or a group `b`
  added `a` to).
- A DM message from `b` to `a` without `accepted(a, b)` makes the DM a request for `a`. Adding `a`
  to a group by `b` without `accepted(a, b)` makes `a`'s membership a request: `a` is a member (so
  the commit chain holds), its rows are queued, and nothing pushes.
- Requests never push (notifications spec §5). In a request, the sender may not reserve
  attachments (403 `request_pending`); recipients show text only.

| Method and path | Answer |
|---|---|
| `PUT /v1/blocks/{account_id}` | 204 |
| `DELETE /v1/blocks/{account_id}` | 204 |
| `GET /v1/blocks` | `{"accounts": [...]}` |

A block stops delivery both ways at the server: no queue rows between the two accounts'
devices, in any conversation, and no pushes. The blocked side is not told; its sends succeed.

## 9. Attachments

| Method and path | Body | Answer |
|---|---|---|
| `POST /v1/attachments` | `{"conversation_id", "size", "sha256", "kind"}`; `kind` `image`, `video`, `card_image`; `sha256` standard base64 of the encrypted object's SHA-256 | 200 `{"attachment_id", "upload": {"url", "method": "PUT", "headers": {...}, "expires_at"}}` |
| `POST /v1/attachments/{id}/finalize` | — | 200 `{"attachment_id", "size", "expires_at"}` |
| `GET /v1/attachments/{id}` | — | 200 `{"url", "expires_at"}` |

1. **Reserve.** Checks: current member of the conversation (403 `not_member`), not a request (403
   `request_pending`), `size` ≤ 25 MiB for `image` and `card_image` and ≤ 100 MiB for `video`
   (sizes of the encrypted object, protocol §9), and the account's day quota: 1 GiB and 200
   reservations, counted at reserve (429 `quota`). The `upload.headers` are exactly the signed
   ones: `Content-Length` and `x-amz-checksum-sha256`; storage refuses any other body (proof in
   plan §14). The URL names a random, single-use staging object and expires in 5 minutes.
2. **Finalize.** The server checks the staged object's size and checksum (422
   `checksum_mismatch`, and the staging object is deleted), copies it to its final name (only the
   server writes final names), deletes the staging object and records the attachment against the
   conversation. Not uploaded: 409 `not_uploaded`. Repeating a finalize answers the same.
3. **Download.** A presigned GET valid 5 minutes, only to current members of the conversation
   (403 `not_member`). Past 30 days, or never finalized: 410 `gone` ("No longer available").
4. Unfinalized reservations release their quota and staging objects after 1 hour; final objects
   are deleted 30 days after finalize (operations spec).

## 10. Reports

`POST /v1/reports` (shape only; policy and limits: moderation spec):

```json
{"conversation_id": "…", "reported_account": "…",
 "items": [{"h": "<base64url H>", "body": "<base64url>", "sig": "…"}],
 "reporter_sig": "…"}
```

`items` are the reported messages and up to 20 around each, as received (protocol §12), at most
200. `reporter_sig` is the reporter device's Ed25519 signature over `label("plain.report.v1") ||
id conversation_id || id reported_account || u16 n || n × SHA-256(h || body || sig)`, items in the
order sent. 10 reports a day per account (429). 202 `{"report_id"}`.

## 11. Invites

The alpha gate (plan §10): a new account needs an unused invite code. Redemption happens during
sign-up (auth spec).

| Method and path | Session | Answer |
|---|---|---|
| `POST /v1/invites` | yes | 200 `{"code", "url", "expires_at"}`. `code`: 16 random bytes, lowercase base32 without padding (26 characters). `url`: `https://plainbrowser.com/i/<code>`. Valid 14 days, single use. At most 5 unused codes per account (409 `invite_limit`) |
| `GET /v1/invites/{code}` | no session | 200 `{"state": "valid" \| "used" \| "expired", "inviter_handle"}` (`inviter_handle` only when valid). 404 `not_found`. 30 lookups an hour per IP address |
| `DELETE /v1/invites/{code}` | yes, the inviter | 204 |

Friend links (`https://plainbrowser.com/@handle#k=…`) are not invites; they resolve through `GET
/v1/handles/{handle}` and pin through the fragment (protocol §13).

## 12. Push payloads

Contract v1, moved here from the notifications spec §10:

| Class | Allowed `notify` | Pushes | Counts |
|---|---|---|---|
| `message` (text, card, media) | `normal`, `ping` | per precedence | yes |
| `message` (reaction) | `quiet` (to the recipient's message), `none` | per precedence | no |
| `control` (unsend) | `retract` (to recipients alerted for it), `none` | filtered, entitlement only | recount |
| `control` (receipts, edits, `group_meta`, `profile`, resends) | `none` | no | no |
| commits | (not an envelope) | no | no |
| `self` | `none` | no | no |
| `ephemeral` (typing) | not queued; open streams only | no | no |

The server refuses any other pair with 400 `bad_class_notify`. Requests and blocks override every
row. Device registration declares `filtering`; clear and unsend pushes go only to devices that
declare it.

**Payload.** `aps`: `alert.loc-key` `NEW_MESSAGE`, `mutable-content` 1, `category` `msg`,
`thread-id` `<ref>`, `sound` (`default` or absent), `interruption-level` (`active` or `passive`),
`relevance-score`, `target-content-id` `<ref>`, `badge`. `p`: `k` (`m` messages row, `p` mentions
row, `c` clear, `x` unsend), `r` (ref), `s` (seq), `rs` (account read seq), `n` (row count), `w`
(other senders), and either `e` or `f`:

- `e`: base64url of `prekey_id || enc || ct` of the row's latest envelope, only when `ct` is at
  most 2,064 bytes (bucket 2,048) and the whole payload stays within 4,096 bytes.
- `f`: the device's queue number of that envelope (a fetch hint).

`<ref>` = base64url(`HMAC-SHA256(push_secret, label("plain.pushref.v1") || conversation_id)`[0:16])
(protocol vector `push_ref`). Headers: `apns-push-type: alert`, `apns-collapse-id` (`m.<ref>` or
`p.<ref>`), `apns-priority` (10 for alerts, mentions and filtered pushes; 5 for passive updates),
`apns-expiration` (7 days for alerts; 0 otherwise), `apns-topic` (the bundle id of the
environment).

## 13. Errors

| HTTP | `code` | Where | Client does |
|---|---|---|---|
| 400 | `malformed`, `bad_length`, `bad_class_notify`, `hash_mismatch`, `bad_signature`, `bad_version`, `bad_window`, `device_id_reused`, `too_many_devices`, `clock_ahead`, `ack_ahead` | any | A bug: log, mark the item "Not Delivered", never retry unchanged. `clock_ahead`: same, and the outbox waits for the clock to be right |
| 401 | `session_invalid` | any | Stop; "Sign in again to get messages." |
| 403 | `device_not_listed` | §4 | Publish the device list first, or replace the key |
| 403 | `not_member` | §5, §9 | Fetch commits; if removed, "You were removed." |
| 403 | `request_pending` | §5, §9 | Keep the message queued until accepted; show "Waiting for Ana to accept." |
| 403 | `reauth_required` | §4 | Re-authenticate (auth spec), then retry |
| 404 | `not_found` | any | Item gone |
| 409 | `membership_stale` | §5 | Validate the returned commits, reseal for the new members, resend with the same `client_id` |
| 409 | `devices_changed` | §5 | Verify each returned list (protocol §5, §6); reseal; accounts whose list fails or whose key changed are excluded and shown "Not delivered to Ana" |
| 409 | `prekey_stale` | §5 | Verify the returned prekeys; reseal; resend |
| 409 | `id_reused` | §5 | Cannot happen in an honest flow (every resend carries the stored bundle, protocol §14): mark "Not Delivered" and log |
| 409 | `version_conflict`, `exists`, `identity_exists` | §4, §5 | Rebuild on the returned state, retry once |
| 409 | `not_uploaded`, `invite_limit` | §9, §11 | Upload, or say "You have 5 open invites." |
| 410 | `expired` | §5 | "Not Delivered" (older than 30 days) |
| 410 | `gone` | §9 | "No longer available" |
| 413 | `too_large` | any | A bug: log |
| 422 | `checksum_mismatch` | §9 | Upload again once, then "Not Delivered" |
| 426 | `upgrade_required` | any | "Update Plain to use Messages." |
| 429 | `rate_limited`, `quota` | any | Wait `retry_after_ms`, then retry; the outbox shows "Waiting to send" |
| 5xx | `internal`, `unavailable` | any | Retry with the backoff of §6 |

A retry never reseals unless the error proves nothing was accepted (every 4xx above except
`id_reused`); otherwise the outbox resends the identical stored bundle, so the
dedup key answers.

## 14. Limits

| Limit | Value |
|---|---|
| Envelopes per bundle | 160 |
| Bundle and commit request | 4 MiB |
| Other requests | 64 KiB |
| Messages | 30 `message` bundles a minute per account |
| New requests | 20 a day for accounts younger than 30 days (moderation spec may tighten) |
| Pings | 3 a minute per sender per conversation; the rest become `normal` |
| Typing | 1 request per 3 s per device per conversation |
| Handle lookups | 60 an hour per account |
| Queue page | 500 rows |
| Stream | 1 per device; 256 events buffered; heartbeat 25 s; rollover 14 min |
| Attachments | image 25 MiB, video 100 MiB (encrypted); 1 GiB and 200 a day per account; upload URL 5 min; download URL 5 min; staging 1 h; final 30 days |
| Queue rows | 30 days |
| Dedup keys | 37 days |
| Invites | 5 unused per account, 14 days, single use |
| Reports | 10 a day per account, 200 items each |

## 15. Fixtures

`docs/messages-fixtures/`, generated with the protocol vectors' keys so every hash and signature
in them is real (the generator is throwaway, not committed). Each file is one JSON value; `.sse`
files are raw stream bytes.

| File | Shows |
|---|---|
| `protocol-vectors.json` | Protocol test vectors (protocol §15) |
| `devices-get.json` | §4 answer for Ben (list, one device, two prekeys) |
| `bundle-request.json` | A DM text from Ana's phone: an envelope to Ben's phone (`message`, `normal`) and a `self` copy to Ana's phone, with the real bundle hash |
| `bundle-response.json`, `bundle-duplicate.json` | 200 answers |
| `error-membership-stale.json`, `error-devices-changed.json`, `error-id-reused.json`, `error-expired.json`, `error-rate-limited.json` | Error bodies |
| `commit-create-request.json` | A group create commit with its `group_meta` bundle omitted |
| `queue-page.json` | A page with one `envelope`, one `commit` and one `device_list` row |
| `ack-request.json`, `ack-response.json` | Acknowledgement |
| `events.sse` | Stream bytes: `ok`, two rows, a heartbeat, `read`, `rollover` |
| `unread.json` | Unread summary |
| `attachment-reserve-request.json`, `attachment-reserve-response.json`, `attachment-finalize-response.json`, `attachment-download-response.json` | Attachments |
| `push-message.json`, `push-fetch-hint.json`, `push-mention.json`, `push-clear.json` | APNs bodies with their headers under `_headers` |
| `invite-create-response.json`, `invite-preview.json` | Invites |
| `report-request.json` | A report with one item |

A Swift or Go test passes a fixture when it decodes it, re-encodes it with the same members, and
(for the bundle and rows) verifies every signature and opens every `ct` with the vector keys.

## 16. Failure handling

- Every refusal writes nothing and names a code with one client action (§13).
- A server crash after commit and before the answer: the client resends the stored bundle; the
  dedup key returns the first answer.
- A lost notify: streams re-read every 30 s. A lost push: the queue and `GET /v1/unread` repair
  state on the next open.
- A deploy overlap: two processes hold streams; `LISTEN/NOTIFY` wakes whichever holds the device's
  stream; a client on the old process gets a closed stream and reconnects from its cursor.
- Clock skew on the device: `clock_ahead` and the recipient's 10-minute window bound it; the server
  never trusts the client's clock for ordering (`seq` and `q` are the server's).

## 17. Open questions for the owner

None.

## 18. Review history

(Filled in after each Codex round.)
