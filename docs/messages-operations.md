# Messages: deletion, restore and operations

Status: spec, draft 3 (2026-12-04). Plan section 13, item 6. Drafts 1 and 2 failed three
review rounds by adding machinery (a replayed ledger of eight entry kinds, epochs, a manifest
chain, a retention gate, an alert engine). This draft keeps one small deletion list, makes a
restore a blunt and safe reset, and moves the rest to section 13, gated on the first public
build.

## 1. Purpose

Say exactly what the server deletes and when; how a deleted account and a ban stay true after
a database restore; what backups exist and how to restore; how attachments are removed; and
how one person watches the one Go service on Railway. The owner pays nothing extra without
asking: every tool here is free or already included.

Phase 1 is a private alpha of invited friends run by one person. A restore is a rare, manual
disaster step. This spec makes it **safe** (nothing deleted comes back, nothing withheld gets
delivered) and accepts that it is **lossy** (section 7.7).

## 2. Depends on

| Spec | Assumption |
|---|---|
| Auth (`messages-auth.md` §8) | Delete Account is one transaction that ends with the account row deleted. This spec supplies two pieces of it: the deletion-list object, written inside that transaction right after the account lock and the re-authentication grant are taken and before anything is deleted (5.1, 6.2), and the routine `DeleteAccountData`, which runs as auth's step 5 (5.1). What the app does when the answer is lost is storage S11.6's and auth's; this spec adds no client rule. Auth's lock order (§6.6) comes first. Auth owns sessions, challenges, nonces, signup tickets, held handles, Apple revocation and their expiry rules; this spec only runs the jobs |
| Wire (`messages-api.md`) | Its lock order (§5), queue rows and `void` rows (§6), conversation `last_seq`, the attachment states and finalize (§9), `401 session_invalid` ("Sign in again to get messages."), device enrollment (§4), `PUT /v1/devices/me/push`, blocks (§8). A device whose session is gone comes back the way those specs define: it signs in (auth), gets an unbound session and enrolls as a **new** device id (wire §4), with storage's rebind (S11.1: new device keys, queue cursors reset to 0, history and blocks kept); its old device id never binds again, and its enrollment list drops the old entry, so the 5-device cap cannot block a return (protocol §5 "Returning"). The wire states what this spec relies on: (a) a conversation's `seq` only grows and may jump, below 2^53 (wire §6; 7.4 jumps it); (b) after any sign-in, before it registers its push token or reads its queue, the app re-sends the blocks its database holds (wire §8; 7.5); (c) a row this spec withdraws from a surviving device's queue becomes `void` (wire §6), never a gap; (d) the "device signed out" operation (wire §4), which the restore step runs for every device |
| Protocol (`messages-protocol.md`) | §2: the server keeps every device list an account published while the account exists, and after deletion while any commit it signed exists or for 90 days, whichever is longer (4, 5.4). §10 "Deleted accounts": a deleted account stays in member lists; `account_deleted` rows go to devices that shared a conversation. §5: a client refuses a device list with a lower version than it pinned, and a returning phone signs on top of the server's chain while carrying over the removals it knows; contacts whose chain that leaves accept once ("Ana's devices changed."). §10 rule 9: a DM is created again; a group whose chain the server lost stops, visibly. What that costs is in 7.7 |
| Moderation (`messages-moderation.md`) | Reports, bans, tombstones, pending cases, the `moderators` table and the owner push. A ban writes a `banned/` object here (6) |
| Notifications (`messages-notifications.md` §10) | Tables `read_positions`, `push_rows`, `push_jobs`, `mutes`, `visible`, `push_tokens` |

## 3. What the app may promise

Every line is true on a healthy server and after a point-in-time restore. The privacy text and
the app's strings promise this much and no more.

| Promise | Why it is true | After a restore |
|---|---|---|
| "Delete Account removes your account and what the server holds for it." | 5.1, in one transaction. Its encrypted attachment files follow within minutes (section 8) | The deletion-list entry is written before the database changes (6.2); the restore step deletes the account again before the server serves anything (7.4). A file whose record the restore lost goes by age instead, at most 32 days after its upload (8.2) |
| What stays after Delete Account, said in the privacy text: the account's public keys, for at least 90 days and for as long as a group it changed, or a report that names it, still exists; its entry in group member lists while those groups exist; reports it filed or that name it, 90 days, longer only while Plain holds one for a safety or legal reason; a ban record; if the account was reported and deleted itself before the owner decided, keyed hashes of its sign-in identifiers and its handle, kept only while such a report is open (moderation 7.5); the bare account id in the deletion list for 35 days | Protocol §2 and §10; moderation 7.5 and 9; section 6 | Same |
| "Unsend removes the message on devices that receive the unsend. It cannot remove copies others kept." | The server has no part in it: an unsend is a sealed envelope like any other (plan section 9). The server never holds message text | A restore deletes every queued envelope (7.4), so a message unsent before the restore is never delivered from the restored queue to a device that had not received it |
| "An unsent or deleted photo's encrypted file may stay on the server until its 30 days end. The server cannot open it." | The server cannot tell which file belongs to which message. Files of a deleted account go with the account | Same |
| "Messages wait on the server at most 30 days; attachments are kept 30 days." | 5.4, section 8. The file itself is gone at most 2 days later | A file whose record the restore lost is removed by age, at most 32 days after upload (8.2) |
| "Database backups may hold deleted data for about 4 weeks." | 7.1 | Same |
| "Blocking someone stops their messages." | Wire §8 | Each device re-sends the blocks it holds at sign-in, and nothing reaches a device before it signs in again (7.5). A block made on another device, after the restore point, that this device never received returns only when that other device signs in (accepted, 7.5) |

Not promised anywhere: that an unsend reaches every device (plan: best effort); that a restore
loses nothing (7.7).

## 4. The data and its life

| Kind | Place | Deleted by |
|---|---|---|
| Account row, handle, Apple identity, passkeys, sessions | Postgres | Delete Account (auth §8); a sign-in method also by its removal (auth §5.5), which a restore repeats (7.4); sessions also by sign-out, 90-day expiry, and every restore (7.4) |
| Account key and device-list history (public keys) | Postgres | `expire_history`: when the account is deleted, no commit it signed exists, no report names it in `reported_account_ids`, and 90 days have passed since the deletion (protocol §2; moderation 6.3) |
| Devices, prekeys, push tokens, `device_queues`, read positions (per device, and the per-account `account_read`), `unread_items`, mutes, `visible`, `push_rows`, `push_jobs` | Postgres | Delete Account (5.1); device revocation and sign-out (wire §4); every restore for the push and queue state (7.4) |
| Queue rows (sealed envelopes and structural rows), per recipient device | Postgres | Acknowledgement; 30 days (wire §6); Delete Account; every restore |
| Dedup keys, idempotency keys, `unread_items` | Postgres | 37 days; 24 hours; 30 days (wire §7) |
| Conversations, member lists, commits | Postgres | `expire_history`: when no account that was ever a member (named in any of its commits) exists any more, so a former member can still read its queue's commits and download what was shared before it left |
| Blocks, `accepted` pairs, requests | Postgres | Unblock; Delete Account of either side |
| Attachment rows and objects, with the ranges and SHA-256 of an unfinished upload's encrypted parts | Postgres, bucket | Section 8 |
| Reports, `sanctions`, tombstones, pending cases, `ops_log`, invites | Postgres | Moderation 8 and 9 |
| `rate_counters`, upload counters | Postgres | 2 days; 7 days |
| `deletion_list` rows | Postgres | 35 days |
| Deletion-list objects | Bucket | 35 days (`deleted/`, `removed/`); `unban` (`banned/`) |
| Application logs | Railway | Railway's retention; no message data, ids or tokens (9.4) |
| `comments`, `comment_likes` (Site Comments) | Postgres | Until the thread expires (`expire_comments`), the author deletes it, or the account is deleted |
| `comment_reports`, with a copy of the reported text | Postgres | 90 days, as reports (moderation 9) |
| `comment_hosts`, `comment_optouts` (the owner's switches) | Postgres | Until changed |
| `site_claims`, `site_claim_log`, `site_claim_hosts` (`research/site-claim-design.md` §5.1) | Postgres | `sweep_site_claims`: a claim that never held a site 30 days after it ended, any other 400 days after, log rows after 400 days. Delete Account ends the claims and clears the account and the record |
| `site_claim_hides`, and `owner_mode`, `pinned` in `site_claims` (what a site's owner set) | Postgres | They count only while the claim holds the site; `sweep_site_claims` deletes the hides of an ended one. A deleted comment takes its row with it |
| `site_claim_denied` (hosts nobody, or one account, may claim) | Postgres | Until changed; an account's own rows go with it |

Never stored anywhere, report evidence apart (moderation 9): message text, card text,
plaintext attachments, attachment keys, session tokens in the clear.

## 5. Deletion

### 5.1 Delete Account

`POST /v1/account/delete` is auth's one transaction (auth §8). This spec fixes two points in
it:

1. **The list entry, first.** After the transaction has locked the account row and consumed
   the re-authentication grant (auth §5.5), and before it deletes anything, it writes the
   deletion-list object `deleted/<account_id>.json` (6.2) with a 3-second timeout and checks
   the bucket's answer. Without a 2xx answer it rolls back and answers `503 unavailable`: the
   grant is unspent and the client retries. (If the write landed although no answer came, the
   entry exists for a deletion the account authorized, and the reconcile below finishes it.)
   So an entry is written only for a deletion the account authorized, under the lock that
   authorization was checked under. This
   is the one request path that makes a network call inside a transaction. At that point it
   holds the account row and auth's account counter (§6.6), so sign-ups wait up to 3 seconds;
   Delete Account is rare.
2. **`DeleteAccountData(tx, account)`**, auth's step 5:
   - Locks, in the wire's order: the account's `account_guard` row (1), its `account_identity`
     row (3), its `prekeys` rows (4), its own `device_queues` rows (5), all `FOR UPDATE`, each
     group by ascending id. No conversation row is taken.
   - Delete: its devices, prekeys, push tokens, `device_queues` rows and every queue row
     addressed to its devices; its dedup and idempotency keys; its per-device read positions,
     its `account_read` rows and its `unread_items`; its mutes, `visible`, `push_rows`,
     `push_jobs`; blocks and `accepted` pairs in both directions; its requests (with their
     `request_messages` and `request_controls` rows); Plain Team's `team_dms` row for its DM with
     the account (App Review 5.1.1(v), audit A12, 2026-12-20); its `rate_counters` and upload
     counters; its `account_guard` row.
   - Site Comments, after those locks: lock, top-level rows then replies, each in ascending id,
     the comments it wrote, the roots of its replies and the comments it liked. Delete its
     likes and its replies (each count follows). A root it wrote goes when it has no replies;
     with replies it loses its author, tag and text and becomes `deleted`, or `removed` when it
     was `held` or `removed` or the account is banned (`research/site-comments.md` §11).
   - Site claims, after the comments: its live claims end (`account_deleted`); the account and the
     record's value leave its claims, the account leaves the claim log, and its bars go.
   - Withdraw what it sent: every `envelope` row it sent that still sits in another device's
     queue becomes a `void` row in place (it keeps `q` and `at`; every other member is
     cleared), its `push_jobs` are deleted, and the `unread_items` rows for its messages are
     deleted. No queue number disappears, so no recipient's acknowledgement is stranded.
   - Set every attachment row it reserved to `failed` (section 8 then removes the objects), and
     clear the row's account id.
   - Mark its `account_identity` row deleted and keep it with the list history (protocol §10).
     Its member rows stay (protocol §10).
   - Insert `deletion_list(account_id, deleted_at = now(), notified_at = null, token_hash)`, the
     hash from the object.

A deadlock or serialization failure is retried as the wire spec says (§5). The answer `200` is
the only confirmation of a deletion. Answers after that are auth's (§8).

After the commit the `finish_deletes` job (5.4), woken at once and also run every 10 minutes:

- **Fan-out.** For each `deletion_list` row with `notified_at` null: one transaction that
  locks, in ascending id order, the `device_queues` rows (wire lock 5, the only lock group it
  takes) of every device that shares a conversation with the deleted account, inserts an
  `account_deleted` row in each queue, and sets `notified_at`.
- **Reconcile.** List the `deleted/` prefix. For each object whose account row still exists,
  run the deletion transaction for that account without a session (auth §8 steps 1 to 6; the
  object already exists). Then list `removed/`: for each object, lock its account row `FOR
  UPDATE` (auth §6.6) and, if the account still has a method with that tag, delete the
  **object** (the removal rolled back after its write, or the user linked that Apple identity
  again). Outside a restore the database is the truth about methods.

The reconcile covers one case: the object was written (or the write landed unanswered) and
the transaction did not commit. That deletion was authorized (point 1), so it is finished within 10 minutes
even if the client never retries. Reports that the account filed or that name it stay
(moderation 9). Apple token revocation is auth's (§4.5).

### 5.2 Unsend

The server does nothing special. An unsend is a `control` envelope with the 30-day life of any
other (plan section 9); queued copies of the original are delivered with it and the device
applies both (storage). The wire's `retract_seq` only recounts unread.

### 5.3 Other events

Device revocation, sign-out, leave, removal, block and unblock are defined by the wire and
protocol specs, each in its own transaction, and need nothing from this spec. A ban is
moderation 7.1.

### 5.4 Jobs

One scheduler goroutine wakes every 60 seconds and runs each job whose interval has passed.
Each job takes `pg_try_advisory_lock` on its own key, so a deploy overlap or a later second
replica never doubles it; it is idempotent; it writes `job_runs(name, last_ok_at,
last_error)`. The rules marked with a spec are that spec's; this table is the runner.

| Job | Interval | Deletes |
|---|---|---|
| `tick` | 60 s | Nothing. Sets `server_state.tick = now()` (7.3) |
| `attachments` | 60 s | Section 8.1 |
| `assemble` | 60 s, and at once after an upload's last part | Nothing. Writes each whole upload in parts as its final object (8.1, "Parts"). Beside the other jobs (`Job.Leased`), 2 uploads at once; a run takes new ones for 5 minutes and ends within 6 |
| `attachment_parts` | 60 s | Section 8.1, "Parts". Beside the other jobs (`Job.Leased`): one upload can hold 2,048 objects |
| `retire_prekeys` | 60 s | Nothing. Retires each prekey whose `not_after` + 10 minutes has passed, recording its watermark (protocol §7 rule 4; wire §5 lock order) |
| `finish_deletes` | 10 min, and at once after a Delete Account | 5.1: the reconcile, then the fan-out, which sets `notified_at` (until 2026-12-05 the fan-out ran inside the delete transaction and `notified_at` stayed null) |
| `reconcile_bans` | 1 h | Writes a banned account's missing tombstone rows (every tag of its sign-in methods, what its ban wrote), never removes one; it brings back rows the tag-only key lost before migration 0044 (moderation 7.5). A deleted account's rows are left: its object may be a stale one of an earlier ban. Makes each `banned/` object agree with the database (the truth outside a restore) where it records the ban: a live account's missing or stale object is written again (its time, rule, and its tombstones' and methods' tags), the object of a live account that is not banned is removed, and a deleted account with tombstones gets a lost object written again, or the tombstone tags an object lacks added to it (a restore rebuilds tombstones from the objects). A deleted account with no tombstones is never touched: its object may be the ban's only record (`auth/banreconcile.go`; moderation-cli "Known residual") |
| `expire_queue` | 10 min | Unacknowledged queue rows after 30 days, by the wire's contiguous-prefix rule (wire §6) |
| `expire_push` | 1 h | `push_jobs` done more than 24 hours ago; `visible` past `expires_at` |
| `expire_auth` | 1 h | Auth's expired sessions, challenges, nonces, signup tickets, held handles, 30-day `pending_handle` accounts (auth) |
| `expire_keys` | 1 day | Dedup keys after 37 days; idempotency keys after 24 hours; `unread_items` after 30 days (wire §7); `rate_counters` after 2 days; upload counters after 7 days; `deletion_list` rows after 35 days |
| `expire_ended_sessions` | 1 day | `ended_sessions` rows (why a session ended, auth §7.7) after 90 days, the longest a session lives; a deleted account's rows count from the deletion |
| `expire_reports` | 1 day | Moderation 9, comment reports too |
| `expire_comments` | 1 day | Site Comments threads past `expires_at`, in batches of 1,000; replies and likes go with their root. A thread stops being readable at `expires_at`, before the job |
| `check_site_claims` | 60 s | Nothing. Ends claims whose clock ran out, then asks the three public DNS services about at most 120 due hosts (16 at once, none started after 20 s). It runs beside the other jobs (`Job.Leased`) with no connection, advisory lock or transaction held during a lookup, and never locks a comment row |
| `reconcile_site_claims` | 1 h | Nothing. Ends the live claims of accounts that are banned or gone without the claims step having run (a restore, an older build) and of denied hosts, and clears a gone account from what is left |
| `sweep_site_claims` | 1 day | Ended claims, log rows and unused host rows (4.) |
| `report_reminder` | 1 h | Nothing. Moderation 6.1's one "Report waiting" push per report |
| `expire_history` | 1 day | Conversations (with their commits and counting rows) for which no account that was ever a member exists (every account in its member list, where deleted accounts stay, and every former member); then the list history, device rows and identity row of a deleted account that signed no remaining commit, is named in no remaining report, and was deleted more than 90 days ago. Built 2026-12-05 (M19, `devices/history.go`); attachment rows stay for section 8 |
| `sweep` | 1 day | Bucket objects by age (8.2) |
| `team_greetings` | 10 min | Nothing. A Plain Team greeting still pending an hour after its last `team_greet` row gets another, at most 3 times, and expires an hour after the third; one whose account is gone, banned or has every device signed out is cancelled (9.7) |
| `team_watch` | 5 min | Nothing. Plain Team's watchdog (9.7) |

## 6. The deletion list

Postgres point-in-time recovery returns the database to an earlier time; a deletion made since
then is undone. The deletion list lives outside the database, so it survives.

### 6.1 Where

Objects in the attachments bucket, under two prefixes that no presigned URL ever names. Only
the service's own credentials reach them.

| Key | Body (UTF-8 JSON) | Means |
|---|---|---|
| `deleted/<account_id>.json` | `{"v":1,"account_id":"…","at":<ms>,"token_hash":"<base64url>"}` | This account is deleted. `token_hash`: SHA-256 of the session token that asked, so a repeat of the call confirms (auth §8) |
| `banned/<account_id>.json` | `{"v":1,"account_id":"…","at":<ms>,"rule":n,"handle":"…","tags":["<base64url>",…]}` | This account is banned; `tags` are its tombstone tags (auth §6.3) |
| `removed/<account_id>/<tag hex>.json` | `{"v":1,"account_id":"…","tag":"<base64url>","at":<ms>}` | This account removed the sign-in method with this tag (auth §5.5, §6.3: a keyed hash of the Apple subject or the passkey's credential id) |
| `restores/<restore_id>.json` | `{"v":1,"restore_id":"…","at":<ms>}` | A restore step ran with this id (7.4) |

The list is a set of facts, not a log: an object's presence is the fact. There is no order to
replay and nothing to chain. Account ids are random and never reused (auth §6.1), so a key can
only ever mean one account.

### 6.2 Write before the database

Each change is one database transaction that makes its bucket call after it holds its locks
and before it commits:

- **Delete Account** writes `deleted/<id>` (5.1).
- **Ban** writes `banned/<id>` (moderation 7.1).
- **Unban** deletes `banned/<id>` (moderation 7.6).
- **Removing a sign-in method**, by the user or by Apple's `account-delete` notice, writes
  `removed/<id>/<tag>` (auth §5.5, §4.6), after the grant is consumed and before the row goes.

A bucket call counts only on a 2xx answer; otherwise the transaction rolls back. Each call is
idempotent. So the database never holds a deletion, ban or unban that the list lacks. The
reverse can happen when the commit fails after the bucket call, or when a call lands but its
answer is lost: the list is then ahead of the database. For `deleted/` and `removed/` the reconcile closes that within 10 minutes (5.1). For `banned/`,
the hourly `reconcile_bans` job (5.4) closes it where the database records the ban (a live
account, or a deleted one with tombstones); for a deleted account with no tombstones
`plain-server status` shows an object left after an unban and the owner reruns `unban`
(moderation 7.1, 7.6). A lost object of a deleted account banned with no sign-in method to tag
cannot be put back. One race
can leave the list behind the database instead: a stalled `ban` or `unban` whose bucket call
lands after a later one (moderation-cli "Known residual"); `reconcile_bans` repairs that the same
way. At a restore the list wins (7.4).

### 6.3 Retention

- `deleted/` and `removed/` objects are removed by the `sweep` job once their `LastModified` is
  more than 35 days old. Railway keeps the last 4 weekly full backups, so the oldest restorable point is at
  most about 4 weeks old ([docs](https://docs.railway.com/volumes/point-in-time-recovery)); the
  restore step refuses a database older than 34 days (7.4), so no restore can need an entry
  that has expired.
- `banned/` objects stay while the ban stands. `restores/` objects are never deleted.
- The list holds account ids, for bans a handle, a rule number and keyed hashes, and for a
  removed sign-in method its keyed hash. The
  privacy text says so (section 12).

## 7. Backups and restore

### 7.1 What exists

| Item | Detail |
|---|---|
| Postgres point-in-time recovery | Enabled on `prod` and `dev`. Railway archives the write-ahead log to its own bucket with pgBackRest: a full backup weekly, a differential daily, the last 4 fulls kept, about 4 weeks. A restore never happens in place: Railway creates a new sibling service `<source>-restored-YYYYMMDD-HHMM`, the source is untouched, cutover is manual, and the restored copy does not archive until PITR is enabled on it. No separate fee: the archive is billed as bucket storage and upload egress ([docs](https://docs.railway.com/volumes/point-in-time-recovery)) |
| Railway volume backups | Not enabled. They would keep deleted data outside this spec |
| The attachments bucket (with the deletion list) | No backup, no versioning |
| Manual dumps | Not taken in `prod`. One taken in an emergency is written in the incident note with its host and path and deleted within 24 hours |

### 7.2 When to restore

Only for data loss or corruption that cannot be fixed forward: a destructive migration, a bad
delete, a lost volume. Not for a bad deploy (redeploy the last good one), and not for one
user's problem.

### 7.3 How the server knows

`server_state` is one row: `db_host`, `restore_id`, `tick`. Two settings: `PLAIN_RESTORE_ID` (a
UUID the runbook sets to a fresh value for each restore) and `PLAIN_DB_MOVED` (optional). At
every start, before the API listener opens, with `host` = the host name in the database URL:

| `server_state` | `PLAIN_RESTORE_ID` | Start does |
|---|---|---|
| No row (a new database) | any | Inserts the row with `host` and the id (or null). Ordinary start |
| Row; id set and different from `restore_id` | — | **The restore step** (7.4), whatever the host |
| Row; `db_host` = `host`; id unset or equal to `restore_id` | — | Ordinary start |
| Row; `db_host` ≠ `host`; id unset or equal to `restore_id` | — | If `PLAIN_DB_MOVED` equals `host`: sets `db_host = host`, ordinary start (the same data under a new name). Otherwise **refuses**: the listener stays closed and `/readyz` reports `db_changed` |

Railway's restore always makes a sibling service with another name, so a cutover without the
runbook's id lands in the last row and the server refuses to serve, instead of serving a
restored database as if nothing happened. An ordinary start never runs the restore step.

### 7.4 The restore step

One transaction, run before the API listener, the stream registry and the push workers start.
If any part fails the transaction rolls back, `/readyz` reports `restore_failed` with the
part's name, and the process retries every 60 seconds; it never serves in between.

1. **Age.** If `now() − server_state.tick` is more than 34 days, stop with `restore_too_old`.
   (The tick is the restored database's own last minute of life.)
2. **Bans.** List `banned/`. The objects are the truth, and the database is made equal to
   them: for each object, the account (if its row exists) gets `banned_at` (kept if already
   set, else the object's `at`), `ban_rule` = the object's `rule`, and, if it was not banned,
   the rest of moderation 7.1's step 4; the tombstone rows of that account id become exactly
   the object's `tags` (another account's rows of the same tag stay: each ban owns its own,
   moderation 7.5). Then every banned account and every tombstone whose account id has no
   object is cleared (an unban made after the restore point).
3. **Deletions.** List `deleted/`. For each object whose account row exists, run the body of
   the deletion transaction (5.1) inside this one. Every object, also one whose account the
   restored database never had, gets its `deletion_list` row with the object's `token_hash`,
   so a repeat of Delete Account still confirms (auth §8). Then assert that no listed id has an
   account row.
4. **Removed sign-in methods.** List `removed/`. For each object, delete the Apple identity
   or passkey of that account whose tag (auth §6.3) equals the object's, if the restored
   database holds it, queue an Apple refresh token for revocation, and increment the account's
   `auth_version`. An account left with no method is deleted here by the deletion transaction
   (5.1), as auth §4.6 does when Apple removes the last method: nothing could ever sign in to
   it. Then assert that no listed tag has a row.
5. **Sign everyone out.** Delete every row of: sessions, ops sessions, challenges, nonces,
   signup tickets, invite reservations (auth), and idempotency keys (wire). A session or
   single-use value revoked or spent after the restore point must not work again. Session
   revocations made after the restore point need no list: no session survives.
6. **Stop every delivery.** Delete every queue row of every kind, every `push_jobs`,
   `push_rows` and `visible` row, and every push token, and mark every device signed out (wire
   §4: its prekeys retired, dormant for good). No existing device id ever reads a queue or is
   sealed to again; each phone returns as a new device (section 2), so nothing about the old
   queues needs repair, and nothing is accepted for a device that will never read it.
7. **Raise `seq`.** Write `restores/<restore_id>.json` (idempotent) and let `k` be the number
   of objects under `restores/`, this one included. Set every `conversations.last_seq` to `k ×
   2^40 + (last_seq mod 2^40)`. The low 40 bits count what the conversation issued; the high
   bits are the restore count, which lives outside the database. Store `server_state.seq_floor
   = k × 2^40`; every conversation created from now on starts its `last_seq` at `seq_floor`, so a
   DM made again after a restore (protocol §10 rule 9) is numbered above everything its members
   hold. Stop with `restore_failed` if `k` is over 8,000 (2^53).
8. **Record.** Insert `restores(restore_id, at, tick_before, k)`; set
   `server_state.restore_id`, `db_host = host`, `tick = now()`. Commit.

Then the server starts as usual; the jobs run on their schedule, `finish_deletes` first.

Why these are enough:

- **Nothing deleted returns.** Steps 2 to 4, from a list that was written before the database
  ever changed (6.2): no deleted account, no lifted or lost ban, no removed sign-in method.
- **Nothing withheld is delivered.** After step 6 the server holds no envelope from before the
  restore, so it cannot deliver a message that was unsent, a message from someone since
  blocked or banned, or a message to a device since removed.
- **Nothing reaches a device until it signs in again.** No session (step 5), no push token
  (step 6).
- **`seq` never goes back.** Clients keep `seq` values in their history and read positions.
  Any `seq` issued before this restore is `j × 2^40 + low` with `j < k` (an earlier restore
  count, or 0) and `low < 2^40`, as long as no conversation issues 2^40 numbers in its life
  (at 30 messages a minute from each of 32 members, 2,000 years). The new floor `k × 2^40` is
  above all of them, whichever point was restored and however often. So `read` never answers
  `bad_seq` for a stale value and order in a conversation holds (protocol §10).
- **Queue numbers need nothing.** They are per device id, and every device comes back under a
  new device id with a new queue (section 2).

### 7.5 Blocks after a restore

A block made after the restore point is gone from the restored database. The device it was
made on still holds it (storage: the contact's blocked state). The rule asked of the app in
section 2 (b) restores it: the app keeps its database through the forced sign-in, and after
any sign-in, before it registers a push token or reads its queue, it reads `GET /v1/blocks`.
Its `restores` (the restore count `k`) is above the one the device saved at its last read, so
the device `PUT`s every block it holds that the server lacks. Without a restore since, the
server's list is the account's and the device takes it, unblocks included (api §8). A restore
signs every device
out and removes every push token, so no blocked person's message is shown or pushed to a
device before that device has re-sent the blocks it holds.

Accepted limits:

- A block made after the restore point on device A, which the account's device B never
  received, is not on the server until A signs in. Until then the blocked person's messages
  can reach B. Most alpha accounts have one device.
- The union re-applies a block the user lifted after the restore point, when the server's
  copy still has it: the app shows that person as blocked, and the user unblocks again.

### 7.6 Procedure

Rehearsed on `dev` first (7.8).

1. **Stop the writer.** Remove the service's active deployment in the Railway dashboard.
   Confirm from outside that `/healthz` no longer answers.
2. **Pick `T`**, the last known good second, from the alert time and the logs. Earlier is
   safer and loses more. `T` must be less than 34 days ago.
3. **Restore** in the database's Backups tab to `T`. Railway creates the sibling service.
4. **Cut over.** Point the service's database variable at the restored service. Enable PITR on
   the restored service. Set `PLAIN_RESTORE_ID` to a fresh UUID.
5. **Start.** Redeploy. Railway's deploy healthcheck is `/startz`, which answers 200 only once
   the restore step finished and the API opened (9.2). Watch `/readyz` go from `starting` to
   `ok`; on `restore_failed`, `restore_too_old` or `db_changed`, read the service log and fix
   the named cause. If the step needs longer than Railway's healthcheck timeout (300 s by
   default), Railway marks the deploy failed and stops it: fix the cause, then redeploy.
6. **Read the old database**, if it still runs, from inside the new deployment:
   `plain-server reports list --database <old url>` and `plain-server status --database <old
   url>`. Re-enter the reports and holds made after `T` (moderation 15).
7. **After.** Run `plain-server status`. Tell the alpha group (7.7).
8. **Retire** the old database service and its archive bucket within 3 days, so no later
   restore can start from them. Leave `PLAIN_RESTORE_ID` as it is: a start with the same id is
   an ordinary start.

### 7.7 What a restore costs (accepted)

A restore is safe, not lossless. In the alpha the owner tells the group.

- Every device is signed out and shows "Sign in again to get messages." After signing in it
  enrolls as a new device and drops its old entry in the same list (protocol §5 "Returning"),
  so friends see "added a device" and "removed a device" for everyone who comes back. A phone
  that never comes back stays listed, dormant, until its owner removes it.
- A message sent to someone after the restore and before they sign in again is not delivered
  to them: they have no live device until then, and a new device gets only what is sent after
  it enrolls (protocol §10 rule 6). The sender sees "Sent", never "Delivered".
- Every message not yet delivered at the restore, and everything sent after `T`, is gone from
  the server. Nobody is told which; nothing is resent automatically. The owner tells the
  group.
- An unsend accepted after `T` and not yet delivered is lost; devices that already had the
  message keep it. The app's wording already says unsend is best effort.
- An account created after `T` does not exist. Its owner signs up again (the invite code it
  used is unused again if still inside its 7 days) and gets a new account id; its handle and
  member number may have gone to someone else.
- **Server behind the clients.** Device lists and group commits are signed chains held by
  clients. Where they changed after `T`, the server holds an older chain. The protocol's rules
  make this fail closed and visible, never silent:
  - *Device lists* (protocol §5). Until the account returns, contacts who saw its newer list
    refuse the server's older one and show "Not delivered to Ana". When its phone signs in, it
    signs a new list on top of the server's chain, without any device its own chain had
    removed. Contacts whose chain that leaves see "Ana's devices changed." and accept once;
    then messages flow again.
  - *DMs* (protocol §10 rule 9). A DM made after `T` is unknown to the server; the first send
    creates it again, and the other side adopts the new create commit. No prompt.
  - *Groups* (protocol §10 rule 9). A group made or changed after `T` shows "Can't verify this
    group." on its members' phones and stops; they make a new group. Nothing takes a group
    back to an earlier member list, because that would let a server return a removed member.
    Groups unchanged since `T` are not affected, and `T` is normally minutes or hours back.
- **Sign-in methods.** A method removed after `T` does not return (step 4). A method **added**
  after `T` is lost with the restore point; its owner links it again. An account that
  replaced every method it had at `T` is left with none and is deleted by step 4; its owner
  signs up again. The owner tells the group.
- A device removed after `T` is listed by the server again, signed out and dormant (step 6):
  nothing is sealed to it, and the account's next list drops it (protocol §5 "Returning").
- Unread counts and the badge may be too high until the user opens those conversations
  (notifications design, accepted limits).
- Reports and review decisions after `T`: moderation 15.
- A comment deleted after `T` comes back with the restore; its author deletes it again. Owner
  switches (`comments host`, `optout`, `mode`) set after `T` are set again by hand.

### 7.8 Drill

Before phase 1, before the first public build, and after any change to 7.3 or 7.4, on `dev`:
create accounts, send, block, ban one account, delete another, remove a passkey from a third,
change a device list and a group, wait 10 minutes, restore to a
time before those actions, cut over **without** `PLAIN_RESTORE_ID` (the server must refuse
with `db_changed`), then set it and start. Pass: the deleted account does not exist, the ban
holds, the removed passkey cannot sign in, no session works, queues are empty, every old device
is dormant, `last_seq` rose, a device signs in, enrolls as a new device in a list without its
old entry, re-sends its block before its push token, and receives a new message; the contact of
the changed list accepts once; the changed group shows "Can't verify this group." The drill also records two facts this spec assumes about
Railway: the restored service's host name differs from the source's, and `pg_stat_archiver`
is readable by the service's database user. If the first is false, 7.3's refusal cannot fire
and the runbook's id is the only signal; the spec is then corrected before phase 1. The same
scenario runs without Railway as an automated test (section 15).

## 8. Attachments

The wire spec (§9) owns reserve, finalize, download and the row states `reserved`,
`finalizing`, `final`, `failed`. This is the cleanup it refers to.

### 8.1 The `attachments` job, every 60 seconds

Each step is its own transaction over at most 500 rows.

1. **Stale reservations.** Rows `reserved`, or `finalizing` with an attempt older than 10
   minutes, whose reservation is older than 1 hour, an upload in parts only once it is 7 days old
   or, not whole, had no new part for 1 hour (24 hours once an eighth of it or 1 MiB is stored): set `failed` and `failed_at = now()`
   (conditionally on the state and attempt id read), and in the same transaction subtract the
   reservation from its upload counter, once; not one that stored a part, or reserving and giving
   up in turn would pass the day quota.
2. **Expiry.** Rows `final` with `finalized_at + 30 days <= now()`: set `failed`, `failed_at =
   now()`. Downloads already answer `410 gone` from that instant, whether or not the job has
   run (wire §9).
3. **Staging leftovers.** For rows `final` whose staging object is not yet marked gone: delete
   it (wire §9); 2xx or "not found" marks it.
4. **Objects.** For rows `failed` whose objects are not yet marked gone: delete the staging
   object and the final object. A 2xx or "not found" answer for both sets `objects_gone_at`;
   anything else leaves the row for the next pass. An upload in parts comes once its parts are
   gone, so the storage budget counts it until then.
5. **Rows.** Delete rows with `objects_gone_at` more than 24 hours old.

**Parts** (wire §9 "Parts") lie under `parts/<random>/`, one object each. The `assemble` job reads
an upload's parts in order, at most 4 MiB and 64 parts ahead, and streams them into the final object
in one PUT whose signature names the reserved SHA-256; nothing is written to disk. The process makes
at most 128 of these reads at once. A read that fails is made once more. An attempt holds a lease of
100 seconds from `attempt_at`, and renews it every 15 seconds while bytes move, for at most 5 minutes;
one that stands still ends 100 seconds after its last byte. It stops at once when a renewal finds the upload ended or
with another attempt. An attempt counts as dead 2 minutes after `attempt_at`, so none starts while
another may still write; one the server's stop cuts off is given back at once. An attempt that failed
is made again every minute, from the start, until the upload ends; the process remembers it and takes
the uploads without a failed attempt first. While one upload takes long, the other assembler goes on
looking for new ones. A PUT that got no answer may still be stored later: every PUT of an upload names
the same length and SHA-256, so the bytes are the same, and the sweep (8.2) removes one that comes
after the upload's end. Step 4 waits those 2 minutes for an
upload in parts, so an attempt its end overtook leaves no object. No attempt starts after the
upload's end; one that runs then may finish. A retry looks for the final object first and, if the
store reports the reserved size and SHA-256 for it, only makes the row final.

For an upload that is
`final` or `failed`, the `attachment_parts` job lists that prefix and deletes what it finds, then
sets `parts_gone_at` and deletes the ranges. It waits for a part still being written, at most 2
minutes. Every key names the part's place and hash, so no write replaces another part.

Delete Account sets the account's rows to `failed` (5.1), so its files go at the next pass.

### 8.2 The `sweep` job, daily

It lists the bucket and deletes by age, using each object's `LastModified`. Database rows can
only make it keep an object (the one exception in the table), so no restored or damaged
database can make it delete a live file.

| Prefix | Deleted when `LastModified` is older than | Why that is safe |
|---|---|---|
| The final-object prefix | 31 days, unless a `final` row that has not expired names the object | A final object's life is 30 days from finalize. A row can only spare an object, never condemn one. The job is daily, so an object with no such row is gone at most 32 days after it was written |
| The staging prefix | 1 day | A staging object lives 1 hour |
| `parts/` | 8 days | An upload in parts ends after 7 days |
| `deleted/`, `removed/` | 35 days | 6.3 |
| `banned/`, `restores/` | never | |

It catches what the row-driven job cannot: an object whose row a restore lost, and an object
written by a finalize that lost its race with the cleanup.

### 8.3 Rules

- A presigned download URL lives 5 minutes (wire). One issued just before a deletion may work
  until the object is removed, at most 5 minutes (accepted).
- "Not found" on delete is success.
- The plan's bucket proof gains one line: the bucket's list answer carries `LastModified`.

## 9. Monitoring

### 9.1 What exists, and what costs money

| Tool | Cost | Use |
|---|---|---|
| An external uptime monitor, free tier, checks every 5 minutes, phone push and email | Free | The one pager. It watches `/healthz` and `/readyz` |
| Railway deploy and crash notifications (email) | Included | Failed deploys, crash loops |
| Railway's usage alert and hard usage limit | Included | The cost cap. The lead sets both when the projects are created |
| Railway Observability Monitors (CPU, RAM, disk thresholds) | **Pro plan only** | Not used. If the plan moves to Pro for size reasons, they are added as a second line (section 13) |
| The owner push | Included | Reports only (moderation 6.1). Not an operations alert path in phase 1 |

The lead picks the uptime provider, limited to a free tier with a phone push. The check sends
no credentials and reads only the two paths below.

### 9.2 Endpoints and checks

Both are served by a small listener that starts first and answers in every state.

| Path | Answers |
|---|---|
| `/healthz` | `200 ok` while the process is up. No dependency. The monitor uses it |
| `/startz` | `200 {"status":"ok"}` once startup finished: migrations ran, the database check (7.3) and any restore step passed, and the API is open; otherwise `503 {"status":"starting"}`. It reads no other check, so a dependency's outage never fails a deploy. **Railway's deploy healthcheck** (M33, 2026-12-05): a build that cannot migrate or start never takes traffic, and Railway keeps the last good deployment serving |
| `/readyz` | `200 {"status":"ok"}` when the API listener is open and no check below is failing; otherwise `503 {"status":"fail","codes":[…]}`. The monitor alerts on two consecutive non-200 answers |

One goroutine evaluates the checks every 60 seconds and `/readyz` returns the last result. A
code is present exactly while its condition holds at the last evaluation. Each check has its own
10-second deadline, so a dependency that stops answering cannot hold the evaluation, and
`checks_stalled` shows when no evaluation finished for 3 minutes (review round 2: the last green
answer never stands during a stall). Codes carry no user
data and nothing about reports.

| Code | Condition | First action |
|---|---|---|
| `starting` | The API listener is not open yet | Wait; if it lasts, the log |
| `checks_stalled` | No evaluation of these checks finished in the last 3 minutes: one waits on a dependency that does not answer (a database network stall) | The database's network and the log |
| `db_changed`, `restore_too_old`, `restore_failed` | 7.3, 7.4 | 7.6 |
| `db` | A `SELECT 1` failed or took over 5 seconds | Database service |
| `bucket` | A list of the `banned/` prefix failed at 3 evaluations in a row | Bucket credentials. Until fixed, Delete Account and ban answer errors |
| `job` | A job's `last_ok_at` is older than 3 times its interval plus 5 minutes | That job's `last_error` |
| `objects` | A `failed` attachment row has waited over 1 hour for its objects or parts to go | Bucket errors |
| `deletes` | A `deletion_list` row has had `notified_at` null for over 1 hour (a reconcile that fails shows as `job`) | The log |
| `apns` | APNs refused the provider token, or over half of at least 20 pushes failed in the last 10 minutes | The key |
| `apns_off` | Prod runs with no push provider. Config refuses to start prod without the key, so this is the second line | `PLAIN_APNS_*` |
| `storage` | The attachment bytes the bucket holds reach 90 % of `PLAIN_STORAGE_BUDGET_BYTES` (default 50 GiB). Past 100 %, reserve answers `429 quota` | Raise the budget, or find the heavy sender |
| `accounts_cap` | Accounts with a handle reach 90 % of `max_accounts` | Raise `max_accounts`, or turn the invite gate on |
| `history_reads` | Today's history downloads reach 80 % of `PLAIN_HISTORY_READ_TOTAL_BYTES` (default 4 GiB). Past 100 %, history reads answer `429 quota` until the UTC day ends; new phones get their history the next day (review N17) | Look for one account reading over and over in the log; raise the budget if the egress bill allows |
| `history_space` | The stored history logs reach 90 % of the server's 8 GiB cap. Past it, history uploads answer `507 history_full`; messages still send | Raise the cap in code with the disk; find the heavy account |
| `email_budget` | Today's sign-in emails reach 80 % of the part new addresses may use: `PLAIN_MAIL_DAILY_BUDGET` (default 90) less the 20 kept for re-checks (auth §11). Past that part a new address answers `email_unavailable`; re-checks (Sign in again, Delete Account) still get codes until the whole budget is used, then everything waits for the UTC day's end | Look for abuse in the log; raise the budget and the Resend plan together |
| `accounts_day` | Today's new accounts with a handle reach 80 % of the 500 a day (auth §11). Past it, a new account answers `429 signups_paused` until the UTC day ends | Look for a sign-up wave in the log; raise the limit, or turn the invite gate on |
| `archive` | `pg_stat_archiver.last_failed_time` is later than `last_archived_time`, for the last 60 evaluations | The Backups tab; restores are at risk |
| `disk` | `pg_database_size` is over 85 % of the setting `PLAIN_DB_VOLUME_BYTES` | Grow the volume; find the growth |
| `errors` | Over 5 % of at least 100 API requests in the last 10 minutes answered 5xx. A 503 by design (`not_ready` of an upload in parts, wire §9) counts neither as a request nor as a failure, so many of them hide nothing | The log, by route |

### 9.3 The owner's routine

- **Daily:** `plain-server reports list` (moderation 6.1).
- **Weekly, five minutes:** `plain-server status`; in the Railway dashboard, the newest full
  backup is under 8 days old, memory and CPU are not climbing, usage is inside the cap.
- **On a monitor alert:** `/readyz` names the code; the table above names the first action.

### 9.4 Logs

Structured, one line per request: time, route template (never the raw path), status,
duration, a random request id, an error code. No bodies, no tokens, no handles, no account or
device ids, no addresses. A test sends a request with a sentinel token, id and body and
asserts none appears in any log line. Site Comments' read routes log the same and nothing
more: the host is in the body, never the path, and a test with a sentinel host asserts it.

### 9.5 The `plain-server` command

The service binary with a subcommand. The owner runs it inside the running service container
with `railway ssh -- ./plain-server <subcommand>`
([docs](https://docs.railway.com/cli/ssh)), so it uses the service's own database and bucket
settings. Whoever can do that already controls the project; the command is not reachable over
HTTP. `--database <url>` points a read-only subcommand at another database (7.6 step 6).

| Subcommand | Does |
|---|---|
| `status` | Prints `/readyz`'s codes; each job's `last_ok_at` and `last_error`; `server_state` and the `restores` rows; counts of accounts, open reports, held reports, `failed` attachment rows; every `banned/` object whose account is not banned, every banned account without an object, and every tombstone whose account id has no object (a deleted account's half-finished unban), and every deleted ban whose object holds tags its tombstones lack (rows lost before migration 0044, or a stale object; the owner settles it) |
| `claims list\|show\|probe\|revoke\|deny` | Site claims (`research/site-claim-design.md` §2.7). `probe` asks live DNS: by hand only |
| `accounts cap [<n>]` | With no number, prints `max_accounts` and the count of active accounts. With a whole number from 1 to 1,000,000, sets `max_accounts` (refused below the active count), prints old -> new and writes an `ops_log` row (`accounts cap`, note `old -> new`) |
| Moderation's subcommands | Moderation 6.2 |
| `team status`, `team backfill [--dry-run] [--account <id>]` | Plain Team (9.7). `team status` takes `--database` |
| `comments show\|hold\|remove\|restore <id>`, `comments host <host> open\|slow\|off`, `comments optout <host> add\|remove`, `comments mode on\|read-only\|off` | Site Comments (`research/site-comments.md` §10; moderation 6.2). `comments show` takes `--database` |

### 9.6 Deploys, rollbacks and fixing forward

Every deploy runs the migrations at start, before `/startz` answers (M33). A migration is
never undone: a binary older than the database's newest migration refuses to start
(`db.ErrSchemaAhead`). So:

- **A bad deploy:** `/startz` never answers 200, Railway marks the deploy failed and the last
  good deployment keeps serving. Read the log, fix forward on the branch, push.
- **A deploy that migrated, then failed to start:** the previous build keeps serving, but it
  cannot start again on the newer schema. Never restart or redeploy it; fix forward at once
  (review N1). Config errors (the `.p8` keys, the Apple ids, every required variable) stop the
  start before the database is touched, so this needs a failure past `config.Load`.
- **A bad build that started:** fix forward. Never use Railway's rollback past a deploy that
  added a migration: the older build cannot start on the newer schema. (Its `/startz` stays
  503, so Railway refuses it and keeps the current one serving; nothing breaks, but nothing is
  rolled back either.) A rollback is safe only to a build with the same migrations.
- **A broken migration:** never edit an applied one (the server refuses a changed checksum).
  Add the next migration that repairs it.

### 9.7 Plain Team

Plain Team is everyone's first friend, an account the `plain-team` bot runs
(`research/team-friend-design.md` §7, §8; wire `messages-api.md` §3B). Its variables, on the
`plain-server` service:

| Variable | Meaning |
|---|---|
| `PLAIN_TEAM_ACCOUNT` | Plain Team's account id. Unset: no Plain Team: nothing befriends, greets, watches or signs in as it |
| `PLAIN_TEAM_SECRET` | 32 random bytes, base64url (`openssl rand -base64 32 \| tr '+/' '-_' \| tr -d '='`), the same value on the bot's service. The bot's sign-in, `POST /v1/auth/team`. The server keeps only its hash. Rotation: a new value on both services, then redeploy both. Needs `PLAIN_TEAM_ACCOUNT` |

Commands:

- `plain-server team status`: the account, the provider, the team's devices and its oldest unread
  queue row, greetings by state with the oldest pending and today's backfill count, the watchdog.
- No switch for Plain Team's cloud answers (lead ruling 2026-12-15): they follow
  `PLAIN_TEAM_AI_PROVIDER` and its `PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>`, which a server with a Plain
  Team needs to start, as it needs `PLAIN_TEAM_AI_RETENTION_DAYS` (the policy page's `{N}`: `30` on
  dev and production, owner 2026-12-15; set again if the provider's terms change).
- `plain-server team backfill [--dry-run] [--account <id>]`: the friendship and a greeting for each
  eligible existing account (active, with keys, a session seen in the last 14 days, not Plain Team,
  not a review account, not banned, no block either way, no DM with Plain Team, never greeted),
  oldest first, at most 200 a UTC day
  across runs, counted under one lock inside each account's own short transaction, so runs at
  once never pass it. An account that blocked Plain Team, even before any greeting, is never
  greeted. `--dry-run` lists and writes nothing;
  `--account` limits it to one. Each run writes an `ops_log` row (`team backfill`). The
  `team_backfill` job runs the same backfill each hour (owner, 2026-12-16: every account has the
  chat), so nobody needs to run it again day after day. The job waits until Plain Team has a
  device signed in and has delivered one welcome it wrote on this server (not a greeting done
  because the person wrote first); the command does not wait, so the owner's own `team backfill
  --account <id>` is what opens it. `team status` counts expired greetings
  too: the `team_greetings` job arms each again once a day while its account can be welcomed.

**Watchdog** (`team_watch`, every 5 minutes, from the server's own data): Plain Team's device holds
an open event stream in this process (the service runs one replica), its oldest unacknowledged
queue row is under 15 minutes old, and no greeting is still pending after 2 hours. A failure that
lasts 15 minutes sends one email to `PLAIN_REPORT_ALERT_EMAIL`, and its end one more; both count
against the report alerts' 8 a day, and with those used the mail waits for the next run. Every
alert mail, report or watchdog, takes its place in that budget before it is sent. A watchdog mail
is stored in `team_state` with its place before the first try; a failed or unanswered send is
tried again at the next run with the same text and the same Resend idempotency key, keeps its one
place, and is recorded done only once a send answered. No
address: nothing is mailed; `team status` shows the state.

### 9.8 Checking uploads in parts on dev

`plain-friends parts` sends real uploads through dev's edge, server and bucket. It takes the dev
server or one on the same machine, and refuses every other host. On dev it acts as two of the test
friends (`plain-friends`) with the state they saved, and never makes an account. It prints ids, times
and counts, no token, key, address or account.

The friends run on test Mac 1 as a service, from a build that may be older than the heartbeat. The
program then **does not see that they run**, so stop the service first, by hand. Run the program
there, with their state (`~/Library/Application Support/plain-friends`), then start the service
again. These two commands keep its binary; `launchagent.sh uninstall` would delete it. A restart of
the Mac starts the service too.

```sh
launchctl bootout gui/$(id -u)/com.plainbrowser.plain-friends
pgrep -fl plain-friends                             # shows no friends any more
```

```sh
cd tools/plain-friends && go build -o /tmp/plain-friends .
/tmp/plain-friends parts -as ana,kai a              # one step first; then the rest, or: all
/tmp/plain-friends parts -as ana,kai b c d e h i
/tmp/plain-friends parts -as ana,kai f              # not twice in one clock hour; the second name sends
/tmp/plain-friends parts -as ana,kai -times 2 g     # memory: read it between START and END
/tmp/plain-friends parts -as ana,kai cleanup        # after a run that was killed; also lists what is final
```

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.plainbrowser.plain-friends.plist
tools/plain-friends/launchagent.sh status           # running again
```

- **It refuses**, with exit 2 and before any request: dev without `-as`, two equal names, a name
  without saved state, a halted friend, and a friend that runs. A friend runs when its heartbeat is
  under 3 minutes old, or its process lives, and it did not say it stopped: after a kill, wait 3 minutes.
  Without a heartbeat file, as with an older build, it goes on.
- **There is no lock.** A friend started during a run does not notice it. The run looks at the
  heartbeats before each step and each write of a friend's state, and stops there. Do not start one.
- **A session that has ended** is signed in again once for each friend, and the output says so. As
  when the friend does it, that is a new device and the friend's earlier one goes. The dev sign-in
  would make a missing account, so it is used only when the server gave a reason for the end or the
  other friend finds the account. When neither helps, start the friends once, stop them, run it again.
  The dev sign-in secret comes from `PLAIN_DEV_AUTH_SECRET` or the Keychain, as for the friends.
- **Their chat** is used as it is; without one it is made, with one message in it. Nothing is deleted.
- **On a server on this machine** it can go without `-as`: it makes two accounts of its own there.
  `-as` then needs `-state`, so the friends' dev sessions never go to another server.

| Step | What | Part requests | Other requests |
|---|---|---|---|
| a | 1 MiB in 16 parts, final, downloaded by the other account, compared | 16 | 5 |
| b | A repeat, other bytes for a stored range, an overlap; then a whole with another hash | 12 | 9 |
| c | A part cut in the middle; one cut before its answer, which may be kept or not (it prints which); then going on | 7 | 5 |
| d | The smallest object; says what shows of the bucket's SHA-256 | 1 | 5 |
| e | 503 with `Retry-After`, four wrong `Content-Range`, 4 KiB at 5,120 and at 819 bit/s | 8 | 6 |
| f | 2,048 parts of 4 KiB, timed; the second friend sends them | 2,048 | 15 |
| g | 100 MiB in 104 parts, each time | 104 | 5 |
| h | Giving up while parts are written, listed and deleted | 280 | 2 |
| i | A direct upload, as apps 1.0 and 1.1.0 make it | 2 | 5 |

- **Limit:** 2,400 part requests for one account in a UTC clock hour. The program counts its own and
  refuses a step that could pass it. `all` with one `g` needs about 430 and 2,048.
- **Time:** e takes 47 s and h 16 s wherever it runs. The rest depends on the line: f is 512 round
  trips one after another (about 1.5 minutes at 150 ms), g is 200 MiB of traffic each time, up and down.
- **Watch:** the service's memory during g; the log for `level` ERROR (a bucket whose HEAD lacks the
  SHA-256 shows only there and as a step that is "not final after 6m0s") and for the job `assemble`.
- **Stop:** Ctrl-C. It gives up what is open and lists the rest. It stops by itself at the first failure.
- **What stays:** final objects cannot be given up; they expire after 30 days (about 111 MiB from `all`).
- **Nothing left under `parts/`:** two minutes after the end the bucket lists no key with that prefix,
  and this answers 0 and 0:

```sql
SELECT count(*) FILTER (WHERE parts_gone_at IS NULL), (SELECT count(*) FROM attachment_parts)
FROM attachments WHERE parts_unit IS NOT NULL;
```

## 10. Failure handling

| Failure | Behavior |
|---|---|
| The bucket is down | Delete Account rolls back and answers `503`; `ban` and `unban` roll back; reserve and finalize fail (wire); sending and receiving text go on; `bucket` shows in `/readyz` |
| Delete Account: the object is written, then the commit fails or the process dies | The reconcile deletes the account within 10 minutes (5.1) |
| Delete Account: the answer is lost | The deletion stands or is finished by the reconcile. What the app does is storage S11.6 and auth §8 |
| The database is down | `/readyz` reports `db`; streams close; clients back off |
| A database appears under another host with no restore id | The server refuses to serve (`db_changed`) |
| The restore step fails part-way | Rolled back; retried every 60 seconds; never serving (7.4) |
| The restore step is interrupted after its commit | The next start sees its id recorded: an ordinary start |
| A job fails | It runs again at its next interval; `job` shows after 3 intervals |
| An object delete fails | Retried every pass; `objects` after 1 hour; the age sweep is the backstop |
| The process is down | The monitor's `/healthz` check; Railway restarts it |
| A deploy cannot migrate or start | `/startz` stays 503; Railway keeps the last good deployment (9.6) |
| The owner misses an alert | The monitor repeats by its own rules; the weekly routine |

## 11. Limits

| Quantity | Value |
|---|---|
| Deletion-list retention (`deleted/`) | 35 days |
| Oldest database a restore step accepts | 34 days |
| `seq` floor after restore number `k` | `k × 2^40`; at most 8,000 restores |
| Scheduler and check evaluation | 60 s |
| Reconcile and `account_deleted` fan-out | Within 10 minutes |
| Stale reservation | 1 hour; `finalizing` attempt 10 minutes (wire); an upload in parts 7 days, or without a new part 1 hour, 24 hours once an eighth or 1 MiB is stored |
| Attachment life | 30 days; age sweep at 31 days; staging sweep at 1 day, parts at 8 days |
| `failed` attachment rows | Deleted 24 hours after their objects are gone |
| Old database after a restore | Retired within 3 days |
| Drill | Before phase 1, before public, after any change to 7.3 or 7.4 |

## 12. Privacy text this spec requires

- Section 3's promises, in those words or weaker.
- The deletion list: deleted account ids are kept 35 days; a ban record (handle, rule, keyed
  hashes of the sign-in identifiers) is kept while the ban stands.
- After Delete Account, if the account was reported and no decision was made yet: keyed hashes
  of its sign-in identifiers and its handle stay while that report is open.
- After Delete Account: public keys stay at least 90 days and while a group the account
  changed, or a report naming it, exists; group member entries stay while those groups exist;
  reports stay 90 days, or longer while Plain holds one for a safety or legal reason.
- Database backups reach back about 4 weeks.

## 13. Before the first public build

Not built in phase 1. Each is a condition for lifting the invite gate (plan phase 2) and gets
its own spec text and review then.

| Item | Why it can wait for the alpha |
|---|---|
| Recovery of a group whose chain the server lost in a restore (clients re-submit their newer signed commits); senders resend what was lost (protocol and wire change) | A restore among friends is announced; the group is made again (7.7) |
| A restore that keeps undelivered messages | Needs the recovery above |
| Reports, holds and review decisions in the deletion list or another store that survives a restore | Moderation 15 |
| Alert tiers, thresholds for memory, goroutines, send latency, queue and push lag; Railway's Pro monitors if the plan is Pro by then | One person and `/readyz` suffice at alpha size; the load proof sets the thresholds |
| An operations alert path besides the external monitor | The monitor is independent of the service and of APNs |
| A scheduled drill (every 90 days) | The drill is tied to changes instead (7.8) |
| Evidence copies of reported attachments and their cleanup | Moderation 14 |
| A second replica | Plan risk 3 |

## 14. Accepted limits

- A restore is lossy: 7.7, all of it: undelivered messages, groups changed after `T`, sign-in
  methods added after `T`, and an account that replaced all its methods after `T`.
- A `removed/` object can outlive a re-link of the same Apple identity by up to 10 minutes
  (5.1); a restore run in that window removes the identity again, and its owner links it once
  more.
- A cutover that keeps the same database host name **and** skips `PLAIN_RESTORE_ID` is not
  detected. Railway's restore model does not produce one; the runbook forbids it.
- The deletion list can be ahead of the database, for up to 10 minutes (`deleted/`), or for
  `banned/` until the next successful `reconcile_bans` run (about an hour) or, for a deleted
  account with no tombstones, until the owner reruns `unban`. A stalled `ban` or `unban` can
  also leave `banned/` behind the database until that run; for a deleted account banned with no
  sign-in method to tag, for good (6.2).
- Blocks across an account's devices after a restore (7.5).
- A file whose row a restore lost stays until it is at most 32 days old (8.2), also when its
  uploader deleted the account in between. It is ciphertext whose key the server never had.
- A presigned URL outlives a deletion by up to 5 minutes (8.3).
- The archive check and the host rule rest on two Railway facts the drill must confirm (7.8).
- An account's public keys and member entries outlive Delete Account (section 3). This is the
  protocol's rule; the privacy text states it.
- Counters and rate windows return to older values in a restore.

## 15. Tests

Go tests with `-race`, a local Postgres, a fake bucket and the fake clock.

- **Delete Account**: before-and-after row counts per table of section 4, `account_read` and
  `unread_items` included; a failing bucket rolls back, leaves the grant unspent and changes
  nothing; a request without a valid grant writes no object; the commit failing after the
  object: the reconcile deletes the account; a send racing the deletion, both commit orders,
  leaves no row for the account and only `void` rows from it; a recipient with rows 10, 11, 12
  where 11 is from the deleted account acknowledges through 12;
  `account_deleted` reaches every sharing device once, also when the job dies mid-way; member
  rows and list history stay; the account's attachment rows are `failed` and their objects go.
- **Start table** (7.3): each row, including a restore id equal to the recorded one (ordinary
  start) and a changed host with and without `PLAIN_DB_MOVED`.
- **The restore test.** Create accounts A, B, C, D with devices, a group, queued messages, an
  attachment; C is banned. Copy the database as `S`. Then: delete A; ban B; unban C; D blocks C;
  D removes one of its two passkeys; a fifth account removes its only passkey after linking
  Apple;
  send and unsend a message still queued for a device; revoke a device; sign out a session;
  run 10 minutes. Replace the database with `S`, set a new restore id, start. Assert: A has no
  account row; B is banned with its tombstones; C is not banned and has no tombstone; D's removed
  passkey has no row and its sign-in answers `passkey_unknown`; the fifth account is deleted; every
  device is signed out with its prekeys retired; no session, challenge, ticket,
  idempotency key, queue row, push job or push token exists; every `last_seq` is 2^40 plus its
  value in `S`; an old session token gets `401`; a `read` with a pre-restore `seq` is accepted
  without `bad_seq`; a second start with the same id changes nothing. Then more traffic, and
  three more restores: of `S`, of a copy taken after the first restore, and of `S` again;
  after each, every `last_seq` is above every `seq` issued before it.
- **Ban reconcile**: an account banned in `S` under rule 3, then unbanned, given a new
  passkey and banned under rule 6: after restoring `S` its rule is 6 and its tombstones are
  exactly the new object's tags.
- **Restore failures**: the bucket unreachable (no commit, `restore_failed`, retry succeeds); a
  tick 35 days old (`restore_too_old`); a kill after the commit (ordinary start next).
- **Blocks after a restore** (with the scripted client): the device re-sends its block before
  it registers a push token; a message from the blocked account sent in between creates no
  envelope row and no push.
- **Deletion-list order**: ban and unban each interrupted between the object and the
  transaction; `status` lists the mismatch. A method removal interrupted after its object: the
  reconcile deletes the object; an Apple identity removed and linked again: the same.
- **Attachments**: a reservation at 59 and 61 minutes; quota released exactly once under two
  racing passes; expiry at the exact second and a download one second later (`410`) before the
  job runs; an object delete failing then succeeding; "not found" as success; row removal 24
  hours after; the sweep deletes a 32-day-old final object with no row, keeps a 30-day-old one, keeps a
  32-day-old object whose `final` row was finalized 29 days ago,
  never touches `banned/`, deletes a 36-day-old `deleted/` object.
- **Jobs**: each job twice in a row gives the same state; two schedulers at once run each job
  once.
- **Checks**: each code of 9.2 appears at its condition and clears after it; `/healthz`
  answers during the restore step while `/readyz` says `starting`.
- **Logs**: 9.4.

## Open questions for the owner

None. Two account steps go to the lead, not product decisions: set Railway's usage alert and
hard limit when the projects are created, and pick the free uptime provider.

## Review history

Draft 3 (this text):

- Whole-set reconciliation, 2026-12-04 (reconcile lane): the six specs were made consistent, then reviewed together by Codex in four rounds (23, 19, 10 and 6 blocking findings; the limit was four rounds). Every finding was fixed, by narrowing where possible. Round 5 reviewed round 4's fixes and found 5 more blocking findings, fixed the same day; round 6, the last, found 2 (edits and reactions applied only from the queue, in `seq` order, storage S6.15 and S6.18; a deleted account's last list stays readable for bootstrap, protocol §10, wire §4). Round 7 reviewed those and found 4 more (own self copies pass the body and membership checks before they apply; nothing at or below `cleared_seq` returns; bundles check a prekey's upper time bound themselves; conversation history is kept while any past member's account exists), fixed the same day. Round 8, the last, found 2 (an own edit or reaction applies from its self copy once, only while its outbox item exists; a handoff import discards a record whose message was deleted after its self copy came; storage S6.18, S6.21). **Those two fixes were not reviewed again.** Here: the three items round 3 below left open are closed elsewhere and in 7.4: a phone returns as a new device that drops its old entry (protocol §5); `removed/` objects stop a removed sign-in method from returning (6, 7.4 step 4); a server behind its clients fails closed and visibly (7.7). Also: every device is signed out by a restore; conversations made after a restore start at the `seq` floor; `token_hash` in `deleted/` objects; jobs `retire_prekeys` and `report_reminder`; `status` lists orphan tombstones.

- 2026-12-04, round 3 (Codex, 3 blocking, 2 polish; the last round allowed). **Not clean.**
  None of the three can be closed inside this spec; each is written as an open or accepted
  item, not re-reviewed: (1) storage S11.1 does not rebind a phone that keeps its device key
  after a forced sign-in; (2) wire §4 gives no way to replace the phone's old device entry, so
  an account at the 5-device cap cannot return (both in sections 2 and 14, for the lead); (3)
  a sign-in method removed after the restore point returns (7.7, section 13; needs an auth
  change to carry removals in the deletion list). Polish fixed: staging cleanup for `final`
  rows; the bucket call also holds auth's account counter.
- 2026-12-04, round 2 (Codex, 5 blocking, 2 polish). Fixed: the `seq` floor is absolute (`k ×
  2^40` plus the low 40 bits), so any order of repeated restores stays monotonic; queue
  numbers need no repair because every device returns under a new device id through the
  existing enrollment (the queue-counter jump and `expired_through` step are removed); the
  restore makes rule and tombstone tags equal to each ban object; the age sweep spares an
  object named by an unexpired `final` row; pending cases disclosed in the privacy text.
  Polish: an unanswered bucket write; `void` rows keep `q` and `at`.
- 2026-12-04, round 1 (Codex, 10 blocking, 2 polish). Fixed, mostly by narrowing: the
  deletion-list object is written inside auth's transaction after the grant is consumed, so
  only an authorized deletion leaves an entry; no client rule about `401` (storage S11.6 and
  auth own it); rows a deleted account sent become `void` instead of vanishing; `account_read`
  and `unread_items` named; the restore makes bans equal to the list both ways; the counter
  jump is `k × 2^40` with `k` counted from `restores/` objects outside the database; promises
  narrowed for files whose record a restore lost, for blocks across devices, and for retained
  keys and held reports; no repair claimed for chains ahead of the server. Polish: the old
  database is read after the new deployment starts; the age sweep's real bound (32 days).

Drafts 1 and 2, by the previous author of this lane, did not converge: three Codex rounds on
2026-12-04 found 12, 15 and 15 blocking findings. Each round's fixes added mechanism (ledger
entry kinds with per-subject versions and cutoffs, queue and seq epochs, a two-phase Delete
Account with receipts, a manifest hash chain, a retention gate fed by hand, an orphan sweep
with a confirm hash, a 30-code alert table with an owner push budget), and each addition drew
new findings. Draft 3 removes them: the list is two kinds of fact written before the
database, a restore deletes all delivery state and jumps the counters, the sweep works by age
alone, and monitoring is `/readyz` plus a free external monitor.
