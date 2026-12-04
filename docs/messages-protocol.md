# Messages: protocol v1

Status: spec, phase 0, 2026-12-04. Plan: `docs/research/messages.md` §8 "Encryption", §13 item 1.
Wire format of every object named here: `docs/messages-api.md`. Test vectors:
`docs/messages-fixtures/protocol-vectors.json` (section 15).

## 1. Purpose

Exact rules for Plain's end-to-end encryption: keys and where they live, every signed and sealed
byte layout, device lists, prekeys, group membership, replay and time checks, envelope classes and
sizes, and what the extensions may trust. Two independent implementations (Swift with CryptoKit,
Go for the server's checks, later Kotlin) that follow this text produce and accept the same bytes.

Design in one paragraph: each account has an Ed25519 **account key** (synced through iCloud
Keychain) that signs a versioned **device list**. Each device has an Ed25519 **device key** and a
rolling set of X25519 **prekeys**, each signed by the device key for one 7-day window. A message is
signed by the sender's device key, then sealed with HPKE separately to every recipient device's
current prekey (pairwise, per device; no group keys). Group membership is a chain of signed
**commits** ordered by the server's per-conversation `seq`.

## 2. Depends on

| Spec | Assumption made here |
|---|---|
| `docs/messages-api.md` (this lane) | Carries every object below; enforces the server-side checks marked **[server]** |
| `docs/messages-auth.md` (msg-auth lane) | A session is bound to one account and one device id. Replacing the account key needs a re-authentication less than 5 minutes old. Sign Out revokes the device's sessions |
| Storage contract (msg-storage lane) | `messages.sqlite` stores pins, device lists, commit chains, replay records and failure records in the same transaction as the message they belong to |
| `docs/messages-operations.md` (msg-ops lane) | The server keeps every device list and account key an account ever published while the account exists and 90 days after it is deleted, so chains (§10) and reports (§12) can be checked |
| `docs/research/messages-notifications.md` | `notify` values, push rows and the NSE's "lower, never raise" rule |

## 3. Conventions

- MUST, MUST NOT, SHOULD as in RFC 2119. Each MUST names who checks it: **[sender]**,
  **[recipient]** (any receiving device, the NSE included), **[server]**, **[app]**, **[ext]**
  (an app extension).
- Times are Unix milliseconds, `u64`. "now" is the checking party's clock.
- **Encoding primitives** (all canonical bytes in this spec use only these):

| Name | Bytes |
|---|---|
| `u8`, `u16`, `u32`, `u64` | Unsigned, big-endian, fixed width |
| `id` | 16 raw bytes. Account, device, conversation and client message ids, prekey ids |
| `key` | 32 raw bytes. Ed25519 or X25519 public key (raw representation) |
| `sig` | 64 raw bytes. Ed25519 signature (RFC 8032) |
| `hash` | 32 raw bytes. SHA-256 output |
| `label(s)` | `u8` length, then the ASCII bytes of `s`. Every signed or hashed structure starts with its own label (domain separation) |

- A parser MUST reject trailing bytes, out-of-range enum values, unsorted or duplicate list items
  where the layout says sorted and unique, and counts outside the stated range. **[all]**
- Primitives come from CryptoKit only on Apple platforms (`Curve25519.Signing`,
  `Curve25519.KeyAgreement`, `HPKE`, `SHA256`, `SHA512`, `HMAC`, `ChaChaPoly`); Go's standard
  library on the server. Nothing hand-built: no own nonces outside section 10's attachment
  chunking, no own KDF.
- CryptoKit's Ed25519 signatures are randomized. Verifiers MUST NOT compare signatures for
  equality; they verify. Signature vectors are verify-only.

## 4. Keys and storage

| Key | Algorithm | Made | Keychain access group | Accessibility | Sync |
|---|---|---|---|---|---|
| Account key (private) | Ed25519 | First device, at sign-up | App-only group (the app's default group) | `kSecAttrAccessibleWhenUnlocked` | `kSecAttrSynchronizable` true (iCloud Keychain) |
| Device key (private) | Ed25519 | Each device, at registration | Shared group (app + `PlainShare` + `PlainNotifications`) | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` | No |
| Prekeys (private), one item each | X25519 | Each device, in batches (§7) | Shared group | `...AfterFirstUnlockThisDeviceOnly` | No |
| Session token | 32 random bytes | Auth (auth spec) | Shared group | `...AfterFirstUnlockThisDeviceOnly` | No |
| Push secret | 32 random bytes | Device registration | Shared group | `...AfterFirstUnlockThisDeviceOnly` | No |
| Snapshot key | 32 random bytes (HMAC-SHA256 key) | First snapshot write | Shared group | `...AfterFirstUnlockThisDeviceOnly` | No |

Rules:

1. Every item is a `kSecClassGenericPassword` with `kSecUseDataProtectionKeychain` true,
   `kSecAttrService` `<bundle-prefix>.messages`, `kSecAttrAccount` one of `account-key.<account
   id hex>`, `device-key`, `prekey.<prekey id hex>`, `session`, `push-secret`, `snapshot-key`,
   and `kSecValueData` the raw 32-byte value. Plain Dev and Plain use different bundle prefixes
   and access groups. **[app]**
2. The account key is reachable by the app only, never by an extension: no extension needs it, so
   a compromised extension process cannot rewrite the device list. It is `WhenUnlocked` because
   only foreground user actions use it (sign-up, adding or removing a device, replacing it). This
   tightens the plan's "after first unlock" for this one key. **[app]**
3. Device keys, prekeys, the session and the push secret are `AfterFirstUnlock` so the NSE can open
   envelopes and the app can top up prekeys in the background while the phone is locked.
   `ThisDeviceOnly` keeps them out of backups and off other devices: a phone restored from a
   backup has no device key and registers as a new device. **[app]**
4. Sign Out deletes every `ThisDeviceOnly` item and the trust snapshot, and MUST NOT delete the
   account key: deleting a synchronizable item deletes it on every device of the Apple Account.
   Delete Account deletes the account key too. **[app]**
5. The Secure Enclave is not used: it holds P-256 keys only, and the account key must sync.

Ids:

- `account_id`: 16 random bytes, assigned by the server at sign-up.
- `device_id`: 16 random bytes made by the device. **[server]** refuses a device id already used
  by any account, ever (a revoked id never returns).
- `conversation_id`: a group's is 16 random bytes (UUIDv4) made by its creator; **[server]**
  refuses a collision. A DM's is derived: `SHA-256(label("plain.dm.v1") || min(a, b) || max(a,
  b))[0:16]` over the two account ids compared as bytes, with the UUID version nibble set to 8 and
  the variant bits to `10` (UUIDv8). Two people opening a DM at once get the same id.
- `client_id`: a UUIDv7 (RFC 9562) made by the sender for each envelope bundle.
- `prekey_id`: `SHA-256(label("plain.prekeyid.v1") || prekey_pub)[0:16]`.

## 5. Device lists

### Layout

`DL` = the signed bytes; the account key signs `DL`; the wire carries `DL` and `sig`.

```
label("plain.devicelist.v1")
id    account_id
key   account_key            Ed25519 public key that signs this list
u64   version                >= 1
u64   issued_at
u8    n                      1..5
n x { id device_id ; key device_key ; u64 added_in }   sorted by device_id, unique
```

`added_in` is the list version in which that device first appeared.

### Publishing [server]

The server accepts a new list for an account only if all hold, in one transaction with a row lock
on the account:

1. `sig` verifies with the account's registered account key (or the new key of a replacement,
   §6).
2. `version` = stored version + 1 (compare-and-set; a race loses with 409 and the current list).
3. `issued_at` is within 10 minutes of server time.
4. `n` ≤ 5; device ids unique; no device id that any earlier list of any account removed.
5. Devices kept from the previous version keep their `device_key` and `added_in`; new devices have
   `added_in` = `version`.
6. The publishing session's device is in the new list, unless the change removes exactly that
   device (Sign Out with the account key present).

In the same transaction the server revokes the sessions, push tokens, prekeys and queue rows of
removed devices, and enqueues a `device_list` row to every device of every account that shares a
conversation with this one, and to the account's own remaining devices (`messages-api.md` §6).
The transaction takes `FOR UPDATE` on each removed device's row, and every bundle transaction takes
`FOR SHARE` on its sending device's row, so at every recipient each envelope a removed device got
accepted has a lower queue number than the `device_list` row that removes it.

A device that signed a list and lost the compare-and-set MUST discard that signed list and never
publish it; it signs a fresh one on top of the current list. **[app]**

### Pinning [recipient, sender]

Per contact account, a device stores: the pinned account key, its state (`tofu`, `verified`,
`changed`), the accepted list (`DL`, `sig`), its version, every earlier accepted list, and for each
device id ever removed from that contact's lists its `removed_at_q` (below).

- **First contact:** fetch the list; check the layout; verify `sig` with the list's own
  `account_key`; pin it as `tofu`. Scanning the Passport code pins as `verified` when the code's
  key fingerprint (§13) matches; a mismatch refuses the add and shows the identity-changed state.
- **A newer list** (from a `device_list` row, a 409 from the server, or a fetch) is accepted only
  if: same `account_id`; `account_key` equals the pin; `sig` verifies; `version` > accepted
  version; no device id that was ever removed; `n` ≤ 5; every device kept from the accepted list
  has the same `device_key` and `added_in`; every new device has `added_in` = `version`. The same
  checks hold against every intermediate version when it skips some (the device fetches them,
  `messages-api.md` §4); a gap it cannot fill is refused.
- **Rollback:** a list with a lower `version` is refused and changes nothing.
- **Same version, different bytes:** refused; the first accepted stays, and the event is logged.
  Two honest devices can each sign version `v + 1` while racing, and the server publishes only one
  (above), so a second signed list at one version is not proof of theft. The next version, signed
  by the pinned key, supersedes both.
- **Different account key:** section 6.

### Verification over time [recipient]

Removal takes effect at a place in the queue, not at the moment a device hears of it:

- A device processing a `device_list` row at queue number `q` sets `removed_at_q` = `q` for each
  device that left.
- A list learned out of band (first contact, a 409, a fetch) is used for **sending** at once. Its
  removals are `pending` for **receiving** until the matching `device_list` row arrives, which
  sets `removed_at_q`; a pending removal becomes final 30 days after it was learned (queue rows
  live 30 days).
- An envelope at queue number `q` from device `D` verifies against `D`'s key if `D` is or was in an
  accepted list of the sender and either was never removed, is `pending`, or has `removed_at_q` >
  `q`. The server's ordering (above) puts every envelope `D` legitimately sent before its row.
- Envelopes that do not come from the queue (the NSE's pushed envelope, a `resend`) verify only
  against the current accepted list.
- Own account: the app pins its own account key at sign-up or device registration and applies the
  same rules to its own list (`self` envelopes are verified against it).

### Adding a device

A new device of an existing account (same Apple Account, so the account key arrives through iCloud
Keychain): sign in (auth spec), make the device key and a prekey batch, sign the list `version + 1`
with itself added, publish the list, then the prekeys. Friends' devices learn of it from the
`device_list` row and show "Ana added a device." Envelopes sent before a sender accepted the new
list never reach it; history before is not moved in v1 (plan §5 tier 2).

A new device without the account key (iCloud Keychain off or wiped) cannot sign a list. Its only
path is replacing the account key (§6).

### Removing a device (revocation)

Any device holding the account key signs a list without the removed device. The server revokes
that device at once (above). Recipients refuse envelopes from it after the `device_list` row that
removes it; envelopes it sent earlier sit earlier in every queue and are processed first.
Revocation answers "my phone is lost and I believe it is locked". If the phone may have been
unlocked or its keys copied, the account key itself is exposed, and the user must replace it.

**What revocation guarantees, and what it needs.** With an honest server, nothing is sealed to a
revoked device after its revocation commits, and nothing it signs afterwards is delivered. A
malicious server can withhold the new list from some contacts: they keep sealing to the revoked
device and accepting what it signs until the list reaches them. Clients cannot detect withholding
without a transparency log, which v1 does not have (accepted limit; the external review revisits
it). The safety number and the visible "Ana removed a device." row are the user's checks.

## 6. Account key replacement

Replacing is an identity change; revoking a device is not.

| | Revoke a device | Replace the account key |
|---|---|---|
| When | A device is lost or retired; the account key is safe | No device has the account key, or it may be stolen |
| Signed by | The current account key | A new account key, made on the replacing device |
| New list | `version + 1`, without the device | `version + 1`, one device with a **new** device id and device key, `added_in` = version. The replacing phone drops its old device id |
| Server | Revokes that device | Needs a re-auth under 5 minutes old (auth spec); revokes every device of the old list, the replacing phone's old id included; marks the old key retired; refuses every later list signed by a retired key |
| Friends see | "Ana removed a device." | "Ana's identity changed." in every shared conversation |
| Friends' devices | Accept automatically | State `changed`: no sends to that account and incoming envelopes held, until the user taps Accept or Verify |

Rules **[recipient, sender]**:

1. A list whose `account_key` differs from the pin, with a higher `version`, verified by its own
   key, moves the contact to `changed` and stores the candidate list. It never replaces the pin by
   itself.
2. In `changed`: senders exclude the account from message bundles (the server accepts named
   exclusions, `messages-api.md` §5) and show "Not delivered to Ana" for it. Incoming envelopes
   that verify against the candidate list are decrypted, stored as `held`, and acknowledged; they
   show only after Accept. Block deletes them.
3. Accept pins the candidate key and list, sets the state to `tofu` (or `verified` after a code
   comparison), and marks every device of the old list removed (`removed_at_q` = the queue number
   of the row that carried the candidate, or `pending` if it came out of band). Device ids never
   repeat across a replacement, so no device is both old and new.
4. A list signed by a key that was pinned before and replaced is refused forever (rollback across
   a replacement).
5. Replacing gives no forward link from the old key. That is deliberate: a thief with the old key
   could sign that link too.

Accepted limit: a thief with the account key and a valid session for the account can sign a list
that adds their own device before the owner replaces the key. Friends see "Ana added a device".
The server's session check (auth spec) and that visible row are the defenses; the safety number
(§13) is the proof.

## 7. Prekeys

### Layout

`PK`, signed by the device key:

```
label("plain.prekey.v1")
id    account_id
id    device_id
u64   list_version           the device list version current when signed
key   prekey_pub             X25519
u64   not_before
u64   not_after              = not_before + 604_800_000 (7 days)
```

### Rules

1. A device keeps prekeys for 5 consecutive windows (35 days) ahead: each window's `not_before`
   equals the previous `not_after`; the first starts at registration. Whenever the app runs
   (launch, background refresh), it signs and uploads windows until 5 lie ahead. Pre-made future
   prekeys weaken nothing: a thief who reads them has the device key too. **[app]**
2. The server stores signed prekeys, refuses any whose signature, owner or window length is wrong
   or whose window overlaps an existing one of the same device, and returns for each device the
   prekey whose window contains server time and the next one. **[server]**
3. A sender seals to the prekey whose window contains its own clock. A sender MUST refuse a prekey
   whose signature does not verify with the device key from the accepted list, whose
   `account_id` or `device_id` disagree, or whose `list_version` exceeds the accepted list version
   (it fetches the list first). **[sender]**
4. **Stale limit and retirement.** A prekey is `active` until the server retires it. A server job
   (every minute) retires each prekey whose `not_after + 10 min` has passed, and a list update
   retires every prekey of a removed device. Retiring is one transaction that takes `FOR UPDATE` on
   the prekey's row, sets `retired_at`, and records `watermark` = the owning device's current
   `last_q`. Every bundle transaction takes `FOR SHARE` on the rows of the prekeys it uses and
   refuses retired ones (409 `prekey_stale`), and refuses prekeys whose `not_before − 10 min` has
   not arrived. So every envelope ever sealed to a prekey has a queue number ≤ its `watermark`, and
   nothing is sealed to a prekey more than 7 days and about 11 minutes after its window opened.
   **[server]**
5. **Dormant devices:** a device with no active prekey whose window contains server time is
   dormant. It is not required in message bundles, and senders skip it. Its queue keeps what it
   already has.
6. **Deletion.** The queue page (`messages-api.md` §6) lists this device's retired prekeys with
   their watermarks. A device deletes its private prekey P once it has committed or recorded
   (§11) every row up to P's `watermark`. No clock is involved. Hard limit: P is deleted 30 days and
   1 hour after its `not_after`, whatever the server says, because queue rows expire after 30 days
   and retirement runs every minute. **[app]**
7. The NSE never deletes or creates prekeys.
8. A revoked device's prekeys are retired with it, and the server accepts no new prekey from a
   revoked device (its sessions are gone). With a malicious server this holds only as far as §5's
   revocation does.

Forward secrecy, honestly: a stolen device key and prekeys open what was sealed to the prekeys the
device still held: at most about 6 weeks of traffic (a window of 7 days plus up to 30 days of
undelivered rows), usually the current week, and, with an honest server, nothing after the device
is revoked. There is no per-message healing; the app says so.

## 8. Envelopes

### Classes and `notify`

The complete matrix. Any kind, class and `notify` combination not in it is `malformed`
**[recipient]**; the server, which sees only class and `notify`, refuses pairs outside the
class's allowed set with 400 **[server]**.

| Kind (§9) | Class (`u8`) | Allowed `notify` | Queued | Audience the server enforces |
|---|---|---|---|---|
| `text`, `card`, `media` | `message` (1) | `normal`, `ping` | yes | every required device (below) |
| `reaction` | `message` (1) | `quiet`, `none` | yes | every required device |
| `unsend` | `control` (2) | `retract`, `none` | yes | any subset of member devices |
| `edit`, `receipt`, `group_meta`, `profile`, `resend_request`, `resend` | `control` (2) | `none` | yes | any subset of member devices |
| any kind above except `resend_request` and `resend` | `self` (3) | `none` | yes | the sender's own devices only |
| `typing` | `ephemeral` (4) | `none` | no, open streams only | any subset of member devices |
| unknown kind | `message` | `normal`, `none` | yes | as `message` |
| unknown kind | `control`, `self` | `none` | yes | as its class |

`notify` (`u8`): `none` 0, `normal` 1, `quiet` 2, `ping` 3, `retract` 4. The sender sets it per
recipient: `ping` when the text mentions that account or the reply target is that account's
message; `quiet` to the author of a reacted-to message and `none` to everyone else; `retract` to
every recipient of the original that got `normal` or `ping`. A recipient re-derives `ping` from
the decrypted body (the mention list or the signed reply target names it) and treats an
unjustified `ping` as `normal`; it never raises a value.

**Required devices** of a `message` bundle at membership version `v`: every non-dormant device in
the server's current list of every member at `v`, the sender's own devices included, minus the
devices of accounts the bundle names as excluded. The sender's own account cannot be excluded.
**[server]**

### Header

`H`, the envelope header:

```
u8    protocol_version       = 1
u8    class
u8    notify
id    conversation_id
u64   membership_version
hash  membership_hash        commit_hash (§10) of the commit that made membership_version
id    sender_account
id    sender_device
id    recipient_account
id    recipient_device
id    prekey_id
id    client_id              UUIDv7
u64   sender_ts              MUST equal client_id's 48-bit timestamp
u8    reply_flag             0 or 1
      if 1: id reply_client_id ; id reply_sender_account
u32   body_len               1..15000
hash  body_hash              SHA-256 of the body bytes
```

`H` is 200 bytes, or 232 with a reply target. `ephemeral` envelopes carry the same header.

### Signing and sealing [sender]

1. `S` = `label("plain.envelope.v1") || H`. `sig` = Ed25519(device key, `S`).
2. `P` = `H || body || sig`, then zero bytes up to the smallest bucket ≥ `len(P)`. Buckets: 256,
   512, 1024, 2048, 4096, 8192, 16384 bytes. `len(P)` > 16384 is not sendable; the body limit
   (15,000) keeps every valid envelope under it.
3. HPKE (RFC 9180) base mode, suite `DHKEM(X25519, HKDF-SHA256)` / `HKDF-SHA256` /
   `ChaCha20Poly1305` (ids 0x0020, 0x0001, 0x0003; CryptoKit
   `HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly`), single-shot, to the recipient device's
   prekey:
   - `info` = `label("plain.hpke.v1") || recipient_account || recipient_device || prekey_id`
   - `aad` = empty
   - output: `enc` (32 bytes) and `ct` (`len(P)` + 16 bytes).
4. One fresh HPKE context per envelope. Never reuse `enc`.

Why sign the plaintext, then seal (the plan said "sign the ciphertext"): a report must prove what
the sender wrote, and only a signature over the plaintext can do that without revealing keys
(§12); and a pushed envelope must carry no identifier in the clear (notifications spec §6), so the
header travels inside. Signing the recipient device and prekey id stops a recipient from
re-sealing a signed message to someone else as if the sender had sent it to them.

### Opening [recipient]

In this order; the first failure decides (§11 says what each failure does):

1. Find the private prekey for the outer `prekey_id`. Missing: `undecryptable`.
2. HPKE open with the same `info`. Failure: `undecryptable`.
3. Parse `H`; check `protocol_version` = 1; read `body_len` bytes of body and 64 of `sig`; every
   remaining byte MUST be zero and `len(P)` MUST be a bucket size. Failure: `malformed`.
4. Bindings: `recipient_account`, `recipient_device`, `prekey_id` are this device's;
   `SHA-256(body)` = `body_hash`; and, when the envelope came from the queue, `conversation_id`,
   `sender_account`, `sender_device`, `client_id` and `class` equal the queue row's cleartext
   fields, and `notify` equals the row's, except that a row may carry `normal` where the header
   says `ping` (the server's ping cap may lower it, never raise it). Failure: `malformed`.
5. Sender device: in the sender account's accepted list (own list for `self`), contact state
   `tofu` or `verified`. Not in the list: fetch the list and retry once (§5); still missing:
   `unverified`. Contact in `changed` and the device is in the candidate list:
   `held`.
6. Verify `sig` over `S` with that device key. Failure: `forged`.
7. Time: `sender_ts` ≤ now + 10 min and ≥ now − 61 days. Failure: `stale`.
8. Replay: `(sender_account, sender_device, client_id)` not already recorded. Failure:
   `duplicate`.
9. The body parses under §9's JSON rules; kind, class and `notify` are in the matrix above;
   `self` only when `sender_account` = own account; kind-specific checks (§9: edit and unsend
   windows, the author of the target). Failure: `malformed`.
10. Membership (§10): `membership_version` and `membership_hash` equal this device's current
    version and hash for the conversation, and the sender is a member there. Failure:
    `not_member`, `membership_gap` or `membership_fork`.
11. Commit the message and the replay record in one database transaction.

### Opening in the NSE [ext]

The NSE has no history, never fetches and never writes, so it runs a reduced procedure against
the trust snapshot (§14) and shows content only if every step passes; any failure shows the
passive generic "New message" with no sound:

1. Steps 1 to 3 above, with the prekey from the shared Keychain.
2. Step 4 for the fields it knows (`recipient_account`, `recipient_device`, `prekey_id`,
   `body_hash`).
3. The sender account is a snapshot contact in `tofu` or `verified`, not blocked; the sender
   device is in the snapshot's list for it (or the snapshot's own list for `self`); `sig`
   verifies.
4. Step 7 (time).
5. The conversation is in the snapshot, `accepted`; `membership_version` and `membership_hash`
   equal the snapshot's; the sender is a member there.
6. The kind is `text`, `card`, `media` or `reaction`, class `message`, and the matrix holds.
   Other kinds are never shown.
7. No replay check: a replayed push can at most redraw an existing row, which the server's row
   ids already collapse. The app runs the full procedure on the same envelope from its queue.

### Sizes and limits

| Item | Limit | Checked by |
|---|---|---|
| Body | 1 to 15,000 bytes (UTF-8 JSON) | sender, recipient |
| Plaintext `P` | one of 7 buckets, 256 to 16,384 bytes | recipient |
| `ct` | bucket + 16: 272, 528, 1040, 2064, 4112, 8208 or 16400 bytes. Any other length is refused | server, recipient |
| Envelopes per bundle | 160 (5 devices × 32 members) | server |
| Devices per account | 5 | server, recipient |
| Members per group | 32 | server, recipient |
| Bundle request | 4 MiB (`messages-api.md` §5) | server |
| `ephemeral` envelope | bucket 512 only (`ct` 528 bytes) | server |

The plan's "64 KB envelope, 2 MB bundle" could not hold at 160 envelopes (160 × 64 KB is 10 MB).
These limits are sized so the largest legal bundle (160 × 16,400 bytes, base64 in JSON) stays
under 4 MiB, and padding to 7 sizes keeps the server from learning lengths finer than a bucket.

## 9. Bodies

A body is UTF-8 JSON, one object with a string member `t` (the kind). It is not canonicalized:
the signature covers its exact bytes through `body_hash`.

**JSON rules [sender, recipient].** Every implementation parses bodies with the same strict rules,
so two clients never read one signed body two ways:

- I-JSON (RFC 7493): valid UTF-8, no lone surrogates, no duplicate member names (a body with one
  is `malformed`), the top level an object.
- Numbers are integers in 0 to 2^53 − 1 unless a member says otherwise; a fraction or exponent is
  `malformed`.
- Ids are lowercase UUID strings; binary values (keys, hashes) are base64url without padding of
  the stated length; booleans are JSON booleans. A wrong type or length is `malformed`.
- Members in the table are required unless marked optional. A missing required member is
  `malformed`; unknown members are ignored.
- An unknown `t` follows the matrix in §8: in class `message` it is stored and shown as "This
  message needs a newer version of Plain."; otherwise it is dropped. Either way the replay record
  is written.
- Strings MUST be NFC; senders strip C0/C1 controls (except line feed) and bidi overrides, and
  recipients do the same before display. Length limits count Unicode scalars after that.

| `t` | Members (all lengths in Unicode scalars unless bytes) | Rules |
|---|---|---|
| `text` | `text` (1 to 4,000), `mentions` (optional list of account ids, at most 32) | |
| `card` | `url` (https, ≤ 2,048 bytes); optional: `title` ≤ 300, `caption` ≤ 1,000, `author` ≤ 100, `handle` ≤ 100, `image` (attachment ref), `video` (bool), `duration_ms`, `pages`, `text` ≤ 4,000 | Platform comes from the recipient's own URL recognizer, never from the body. A `card` with only `url` (and `text`) is a card still being built |
| `media` | `items` (1 to 10 attachment refs); optional `text` ≤ 4,000 | |
| `reaction` | `target` (client id), `emoji` (one grapheme, ≤ 32 bytes), `remove` (bool) | Target must exist in the conversation |
| `edit` | `target`; `mode` (`text` or `card_data`); for `text`: the new `text`; for `card_data`: the card's optional members above, and `url` | Only the target's sender account and the target's conversation. `text`: within 15 min of the target's `sender_ts` (by the edit's own `sender_ts`), at most 5, applied in `sender_ts` order (ties by client id). `card_data`: once per target, within 24 h, only when the target is a `card` with only `url`; `url` MUST equal the target's; it fills the card and changes no text. Edits of an unsent target are dropped |
| `unsend` | `target`, `previous` (`seq`, `text` ≤ 500 bytes, optional) | Only the target's sender account; within 24 h of the target's `sender_ts`. `previous` rebuilds a notification row (notifications spec §5) |
| `receipt` | `state` (`delivered` or `read`), `targets` (1 to 100 client ids) | To the targets' senders only. `read` only when the sender's read-receipt switch is on |
| `group_meta` | `commit` (hash of the commit it describes, hex), `name` ≤ 64, `photo` (attachment ref, optional) | From an admin at that commit's version |
| `profile` | `name` ≤ 64, `avatar` (attachment ref, optional) | Names and avatars are never sent to the server in the clear |
| `resend_request` | `targets` (1 to 20 client ids) | §11 |
| `resend` | `original` (`client_id`, `sender_ts`, `membership_version`, `class`, `notify`, `reply` optional, `body` as a JSON string) | §11 |
| `typing` | `on` (bool) | Class `ephemeral` only; dropped if `sender_ts` is more than 30 s old; never recorded against replay |

**Attachment ref:** `id` (server attachment id), `key` (32 bytes, base64url), `sha256` (of the
whole encrypted object, base64url), `size` (encrypted bytes), `type` (`image/heic`,
`image/jpeg`, `image/png`, `video/mp4`), `w`, `h`, `duration_ms` (video), `thumb` (optional,
≤ 2,048 bytes JPEG, base64, for the bubble's first frame).

**Attachment encryption.** A fresh random 32-byte key per attachment, never reused. The file is
cut into 65,536-byte chunks (the last may be shorter, never empty unless the file is empty, then
one empty chunk). Chunk `i` (from 0) is sealed with ChaChaPoly under that key, nonce = 4 zero bytes
`|| u64(i)`, `aad` = `label("plain.attachment.v1") || u64(i) || u8(final)`, where `final` is 1
for the last chunk only. The object is the concatenation of `ct || tag` per chunk.

Reading **[recipient]**: the object length `L` sets the framing. Full chunks are 65,552 bytes
(65,536 + 16). `n` = ⌈`L` / 65,552⌉, at least 1; chunk `n − 1` is the final one and has length
`L − (n − 1) × 65,552`, which MUST be at least 16 (an empty file is one 16-byte chunk). Any other
length, an object whose size or SHA-256 differs from the ref, or a chunk that fails to open with
its index and `final` flag in the `aad`, is refused whole. Truncating at a chunk boundary changes
which chunk carries `final` = 1, so it fails to open. Chunking keeps a 100 MB video out of memory,
in the Share extension above all.

## 10. Membership

### Commit layout

`C`, signed by the actor's device key:

```
label("plain.commit.v1")
id    conversation_id
u8    kind                   1 dm, 2 group
u64   pred_version           0 for create
hash  pred_hash              commit_hash of the commit at pred_version; 32 zero bytes for create
u64   new_version            = pred_version + 1
u8    op                     1 create, 2 add, 3 remove, 4 leave, 5 promote, 6 demote
id    actor_account
id    actor_device
u64   issued_at
u8    t ; t x id targets     sorted, unique, 0..31
u8    m ; m x { id account ; u8 role }   role 1 member, 2 admin; sorted by account, unique, 0..32
```

The member list is the complete state after the commit. `commit_hash` =
`SHA-256(C || sig)`.

### Validity [server, recipient]

Against the state at `pred_version` (members `M`, roles):

| op | Valid when | Result |
|---|---|---|
| create | `pred_version` 0, `pred_hash` zero. DM: `kind` 1, `m` = 2, both admin, the actor is one of the two, the conversation id is the DM id of the two (§4), `t` = 0. Group: `kind` 2, the actor is in the list as admin, 1 ≤ `m` ≤ 32, `t` = 0 | the listed members |
| add | group; actor admin in `M`; targets not in `M`; new list = `M` + targets as members, other roles unchanged; ≤ 32 | |
| remove | group; actor admin; targets in `M`, actor not a target; new list = `M` − targets, other roles unchanged | |
| leave | group; `t` = 1, target = actor, actor in `M`; new list = `M` − actor, other roles unchanged, except: if the actor was the only admin and anyone remains, the remaining member with the lowest account id (bytewise) becomes admin. No other change is valid | |
| promote, demote | group; actor admin; targets in `M`; only the targets' roles change, to admin (promote) or member (demote); at least one admin remains | |

Also: `pred_hash` equals the checker's hash at `pred_version`; `actor_device` is in the actor's
accepted device list and `sig` verifies; `issued_at` within 10 minutes of the checker's clock
**[server only]**; `kind` matches the conversation's. DMs have no commit after create. Every role
in the new list is checked against the table, so an extra promotion or demotion makes the commit
invalid.

### Ordering [server]

The server applies a commit only if `pred_version` and `pred_hash` equal the conversation's
current version and hash, in the same transaction that takes the next `seq` (`messages-api.md`
§5). Two admins racing: the
first to take `seq` wins; the other gets 409 `membership_stale` with the commits it missed, and
its client re-validates its intent against the new state and re-signs a new commit. The server
queues each accepted commit as a `commit` row to every device of every account in `M` ∪ new list,
so a removed member learns of its removal.

### Sends against a version [sender, server]

Every envelope names `membership_version`. The server refuses a bundle whose version is not the
current one with 409 `membership_stale` and the missing commits; no row and no dedup record are
written, so the sender re-validates the commits, reseals to the new members with the **same**
`client_id`, and resends. A bundle and a commit on the same conversation serialize on the
conversation row, so every device sees a conversation's commits and envelopes in `seq` order.

### Recipient rules

1. A device keeps, per conversation, its current version, `commit_hash` and member list.
2. **Bootstrap.** A device that joins a conversation (its account was added, it created it, or it
   is a new device of a member) fetches the whole chain from version 1 (`GET .../commits?after=0`)
   and validates every commit in order against the table above. For commits before the device's
   own time, the actor device needs only to appear in some list of the actor's account that
   verifies with that account's pinned key (`messages-api.md` §4 serves list history), since
   devices are later revoked. A chain that fails validation leaves the conversation unusable:
   "Can't verify this group.", with Leave.
3. A `commit` row with `pred_version` = current and `pred_hash` = current hash is validated (actor
   device in the current accepted list) and applied. Higher version: fetch the missing commits,
   validate them in order, then apply. Any commit whose `pred_hash` differs from the device's hash
   at `pred_version`, or a second commit at a version it already has with a different hash, is
   `membership_fork`: refused and logged; the conversation shows "Can't verify this group." and
   accepts nothing more until a chain that extends the device's own arrives. Recovery in v1 is
   leaving and making a new group.
4. An envelope is accepted only if its `membership_version` and `membership_hash` equal the
   device's current ones and the sender is a member there. A higher version: fetch commits first
   (rule 3); until they validate, the envelope is pending (`membership_gap`, §11). A lower version:
   refused (`not_member`), since the server never accepts a send at an old version. Same version,
   different hash: `membership_fork`.
5. Removal stops routing at once on the server. Recipients refuse anything from the removed account
   at later versions. A removed member's devices keep their history and show "You were removed."
6. Rejoining is a new `add`. A new member, or a new device of a member, gets only envelopes sealed
   to it after the sender knew of it; it never sees earlier messages (the chain gives it the member
   history, not the messages).
7. The admin who adds or creates sends a `group_meta` (name, photo) in the same request, at the new
   version, to every member device (`messages-api.md` §5).
8. A malicious server can show different members different chains only by forking at some
   version; each side then refuses the other's commits and envelopes (rules 3 and 4), so a fork
   stops the conversation instead of adding a reader.

### Deleted accounts

The server cannot sign commits. When an account is deleted, the server sends an `account_deleted`
row to every device that shared a conversation with it and stops serving its list; senders stop
sealing to it. It stays in member lists, with its role, until an admin removes it. Accepted limit:
a group whose every admin deleted their account keeps working for sending and leaving (a leave by
a member keeps the deleted admins listed, so the leave rule holds), but nobody can add, remove,
promote or rename.

## 11. Replay, time and failures

### Replay records [recipient]

Kept per device: `(sender_account, sender_device, client_id)` for 61 days, in the same transaction
as the message, even if the message is later deleted or unsent. 61 days = 30 days the server
accepts an old client id (`messages-api.md` §5) + 30 days a row may wait in the queue + 1 day of
margin. The plan's 37 days did not cover a send at day 29 that waits 30 more; this spec changes it
to 61 (plan §8 "Encryption" updated).

The server keeps its own dedup key `(sender_account, sender_device, client_id)` for 37 days
(30 days of accepted age + 7 of margin). **[server]**

### Timestamps

| Check | Who | Window |
|---|---|---|
| `client_id` time vs server time at submit | server | not more than 10 min ahead, not more than 30 days behind (410 `expired`) |
| `sender_ts` vs recipient clock | recipient | not more than 10 min ahead, not more than 61 days behind |
| Device list, prekey and commit `issued_at` / windows | server | ± 10 min |
| `typing` | recipient | not more than 30 s old |

### What each failure does [app]

Acknowledgement (`messages-api.md` §6) is cumulative, so no failure may block the queue.

| Result | Stored | Acked | Shown |
|---|---|---|---|
| `undecryptable` | Failure record (sender, client id, time) | yes | "Waiting for this message." A `resend_request` goes to the sender's devices (below) |
| `malformed`, `forged`, `stale`, `not_member`, `membership_fork` | Failure record only (no content) | yes | nothing, logged locally |
| `duplicate` | nothing | yes | nothing |
| `unverified` | The decrypted envelope, marked pending, up to 7 days | yes | nothing until verified; after 7 days dropped and "This message couldn't be opened." |
| `held` | The decrypted envelope, marked held | yes | after Accept (§6) |
| `membership_gap` | The decrypted envelope, pending, until the commits arrive (7 days at most) | yes | after the commits validate |

Pending and held envelopes are re-checked from step 5 of "Opening" when the list or commits arrive;
the replay record is written when they are finally committed or dropped.

### Resend requests

1. A device that recorded `undecryptable` sends `resend_request` (class `control`) with the client
   ids to the sender account's devices, at most once per id per 24 h and 3 times in all, and stops
   after 7 days ("This message couldn't be opened.").
2. Every sending device keeps, for each envelope bundle it sent in the last 7 days, the set of
   device ids it sealed to (the audience). It answers a request only if: the requesting device is
   in that audience; the requester's account is not now in `changed`; the requesting device is in
   its account's current accepted list; the message is not unsent or deleted by its sender; and it
   has answered that id for that device fewer than 3 times. So a device added later, or an account
   excluded at send time, never gets earlier content.
3. The answer is a `resend` envelope (class `control`, `notify` `none`, new client id, the
   **current** membership version) to the requesting device only, carrying the original's client
   id, time, version, class, `notify`, reply target and body. The recipient accepts it only for a
   client id it holds an `undecryptable` record for, from the same sender device, runs §9's checks
   on the inner body, stores the message under the **original** client id and time without any
   notification, then writes the original's replay record.

## 12. Reports

A report sends, for each reported message, the decrypted `H`, body and `sig` as received
(`messages-api.md` §10; policy in `docs/messages-moderation.md`). Before showing any item, the
moderator's tool MUST check: `H` parses (§8); `body_len` = the body's length and `SHA-256(body)` =
`body_hash`; the body parses (§9); `sig` verifies over `label("plain.envelope.v1") || H` with
`sender_device`'s key from a list of `sender_account` that verifies with that account's key, from
the server's list history (`messages-api.md` §4; kept 90 days after an account is deleted,
`messages-operations.md`); `recipient_account` is the reporter; `conversation_id` is the reported
conversation. An item that fails is shown as "Could not be verified" and never as text. A report
cannot add or change words without failing these checks. It can omit messages: the up to 20
messages around each reported one are context, not proof that nothing is missing.

## 13. Safety numbers and the code

- **Fingerprint of one side:** `SHA-512(label("plain.safety.v1") || account_id || account_key)`,
  first 30 bytes, read as 6 chunks of 5 bytes; each chunk as a big-endian integer mod 100,000,
  written as 5 digits with leading zeros. 30 digits.
- **Safety number** of two accounts: the two fingerprints ordered by `account_id` (bytewise), 60
  digits, shown as 12 groups of 5. Both people see the same number.
- **Code fingerprint:** the Passport link and QR carry
  `#k=` + base64url(`SHA-256(label("plain.keyfp.v1") || account_key)[0:16]`). The fragment never
  reaches a server. A scan pins `verified` on match.

## 14. Trust snapshot for extensions

The app is the only writer of trust state. Extensions read a snapshot of it and fail closed.

### Contents

File `messages-trust.bin` in the App Group container, written by the app after every change to
anything below (one write per database transaction that changes it, coalesced to at most once a
second): 32 bytes of MAC, then UTF-8 JSON:

| Member | Holds |
|---|---|
| `v` | 1 |
| `generation` | `u64`, raised by one on every write |
| `generated_at` | ms |
| `account_id`, `device_id` | This device's identity |
| `contacts[]` | `account_id`, `handle`, `name`, `avatar` (file name, optional), `key_state` (`tofu`, `verified`, `changed`), `account_key`, `list` (`DL` and `sig`, base64), `list_version`, `removed[]` (device ids), `blocked` |
| `conversations[]` | `id`, `kind`, `name`, `avatar`, `membership_version`, `membership_hash`, `members[]` (account id, role), `state` (`accepted`, `request`), `muted_until` |
| `self_list` | This account's accepted list |

- MAC = `HMAC-SHA256(snapshot key, label("plain.snapshot.v1") || json bytes)`.
- Written to a temporary file, `fsync`ed, then renamed over the old one. File protection
  `completeUntilFirstUserAuthentication`. At most 1 MiB; avatars are separate files in
  `avatars/` named by the SHA-256 of their bytes, each ≤ 64 KiB, and a reader checks the name
  against the bytes.
- Deleted, with the snapshot key, on Sign Out and Delete Account.

### Generations and invalidation

- The snapshot has `generation`, a `u64` the app raises by one on every write. After each write
  the app posts the Darwin notification `<bundle-prefix>.messages.trust`. **[app]**
- An extension reads the snapshot when it starts, re-reads it on that notification, and re-reads
  it immediately before sealing and again before sending; if the generation changed in between, it
  re-runs its checks on the new one. **[ext]**
- Sign Out deletes the session token first, then the snapshot: a running extension's next request
  fails with 401 and it stops. Blocks and revocations are also enforced by the server (no rows,
  401), so a stale snapshot can at worst delay a refusal, never deliver past one.
- The NSE has no freshness limit: it only displays, and can only lower what the server chose.

### Fail-closed rules [ext]

| Condition | NSE | Share extension |
|---|---|---|
| File missing, MAC wrong, `v` unknown, parse error, or `account_id`/`device_id` differ from the Keychain's | Passive "New message", no sound | Does not send; keeps the handoff record for the app ("Queued") |
| Any step of "Opening in the NSE" (§8) fails | Passive "New message" | — |
| Recipient contact missing, `key_state` not `tofu`/`verified`, or `blocked` | — | Does not send; handoff record for the app |
| Fetched device list fails any rule of §5 "A newer list" against the snapshot's pin and list (another key, lower version, same version with other bytes, a removed device, changed keys of kept devices) | — | Does not send; handoff record for the app |
| Fetched list passes and is newer | — | Uses it for this send only; writes nothing |
| Server answers `membership_stale`, `devices_changed` or `prekey_stale` that it cannot satisfy by the rows above | — | Does not send; handoff record for the app |

### Handoff records [ext, app]

The Share extension sends only one-to-one (UX plan §4), so it needs no commit handling beyond
creating a DM with a contact already in the snapshot. Its sends follow these steps, and the app's
own outbox follows the same rules:

1. Write the handoff record atomically (conversation, content, a fresh client id, and a lease:
   the writer and an expiry 60 s ahead) before any network call.
2. Seal the bundle, then replace the record atomically with one that also holds the sealed bundle
   and its hash, then send. Any reseal (after a refusal that proves nothing was accepted,
   `messages-api.md` §13) replaces the stored bundle before the next send.
3. On 200 (first or `duplicate`), delete the record.
4. The app takes over a record only after its lease expired. It resends the stored bundle
   unchanged; a record without a stored bundle was never sent, so the app seals it fresh with the
   same client id.
5. Because every send of a client id carries the stored bundle, `id_reused` (same id, other hash)
   cannot happen in an honest flow: the app marks the message "Not Delivered" and logs it.
6. The `self` copy that later arrives from the queue is deduplicated by client id against the
   app's own outbox entry.
7. Records expire after 7 days unsent ("Not Delivered"), matching the UX plan's Save for Later.

## 15. Test vectors

`docs/messages-fixtures/protocol-vectors.json` holds fixed keys and inputs with expected outputs,
as hex. They were generated on 2026-12-04 by a throwaway Go 1.27 program (standard library
`crypto/ed25519`, `crypto/hpke`, `crypto/sha256`, `crypto/sha512`, `crypto/hmac`) that is not
committed, and every HPKE, Ed25519, SHA and HMAC value was then checked independently with
CryptoKit on macOS 27 (open, verify, hash): all passed. The attachment vector was made with
CryptoKit's `ChaChaPoly` (Go's standard library does not export it). CryptoKit also refused an
all-zero `enc` (a low-order point), as RFC 9180 §7.1.4 requires. Since CryptoKit signs and seals with fresh randomness, signature and HPKE vectors
are verify and open vectors: an implementation passes by producing identical canonical bytes,
verifying every signature, and opening every `ct` to the expected `P`.

| Vector | Inputs | Expected |
|---|---|---|
| `ids` | two account ids | the DM conversation id; a UUIDv7 client id and its `sender_ts` |
| `device_list` | account key seed, 2 devices | `DL` bytes; `sig` verifies |
| `device_list_rollback` | the same account, versions 3 and 2 | version 2 refused after 3 |
| `prekey` | device key seed, prekey seed, window | `PK` bytes, `prekey_id`; `sig` verifies |
| `envelope_text` | all header fields, a `text` body, recipient prekey private key | `H`, `S`, `P` (padded to 512), `info`, `enc`, `ct`; opening gives `P`; `sig` verifies |
| `envelope_reply` | as above with a reply target | `H` of 232 bytes |
| `envelope_tampered` | the text vector with one `ct` byte flipped, with `recipient_device` changed in `info`, and with an all-zero `enc` | open fails, each time |
| `commit_dm_create` | the DM of the two vector accounts | `C`, `commit_hash` (the envelopes' `membership_hash`) |
| `commit_create`, `commit_add` | group of 3, then add 1 (its `pred_hash` is the create's `commit_hash`) | `C` bytes, `commit_hash`; `sig` verifies |
| `safety_number` | two accounts | 60 digits; the code fingerprint |
| `push_ref` | push secret, conversation id | the 16-byte ref (notifications spec §6: `HMAC-SHA256(secret, label("plain.pushref.v1") || conversation_id)`, first 16 bytes, base64url) |
| `snapshot_mac` | key, JSON bytes | MAC |
| `attachment` | key, 70,000 bytes of a fixed pattern | 2 chunks, object SHA-256; chunk 0 nonce and `aad` |

## 16. Limits and constants

Every value below goes in `FixedChoices` (app) and the server's constants, with this table as the
reason.

| Name | Value |
|---|---|
| `maxDevicesPerAccount` | 5 |
| `maxGroupMembers` | 32 |
| `maxEnvelopesPerBundle` | 160 |
| `paddingBuckets` | 256, 512, 1024, 2048, 4096, 8192, 16384 |
| `maxBodyBytes` | 15,000 |
| `maxTextScalars` | 4,000 |
| `prekeyWindow` | 7 days |
| `prekeyWindowsAhead` | 5 |
| `prekeyGrace` | 10 min (server acceptance); deletion after 20 min |
| `clockSkewAhead` | 10 min |
| `submitMaxAge` | 30 days (server) |
| `queueTTL` | 30 days (server) |
| `recipientMaxAge`, `replayRecordTTL` | 61 days |
| `serverDedupTTL` | 37 days |
| `pendingVerificationTTL` | 7 days |
| `resendRequestsPerMessage` | 3, 24 h apart, within 7 days |
| `editWindow`, `maxEdits` | 15 min, 5 |
| `unsendWindow` | 24 h |
| `typingMaxAge` | 30 s |
| `snapshotMaxBytes`, `snapshotAvatarMaxBytes` | 1 MiB, 64 KiB |
| `attachmentChunkBytes` | 65,536 |

## 17. Plan §16 round-2 findings closed here

| Finding | Closed by |
|---|---|
| 1. Prekeys kept until nothing sealed to them is pending | §7 rules 4 and 6 (server stale limit, drain-based deletion, hard limit) |
| 2. Versioned, pinned device lists; lost device; key replacement | §5, §6 |
| 3. Ordered membership versions, stale sends, admin model | §10 |
| 4. Signatures over the whole context, replay records, timestamp skew | §8 (header and opening order), §11 |
| 5. UUIDv7 ids, reuse refused, per-device queue numbers | §4 ids, §8 `sender_ts`, §11; queue numbers in `messages-api.md` §6 |
| 9. Trust snapshot for extensions | §14 |
| 12. Device, group and envelope limits | §8 sizes, §16; the group load test stays a proof (plan §14) |
| 14. Envelope classes, mute and the mention flag | §8 classes and `notify`; mute in `messages-api.md` §7 |

## 18. Failure handling (summary)

- Every recipient failure has a row in §11 and none blocks acknowledgement.
- Every server refusal names a code, and the sender's response to it, in `messages-api.md` §11.
- Key state `changed` stops sends to that account and hold its envelopes until the
  user decides.
- Extensions never write trust state; any doubt becomes "New message" or a handoff to the app.

## 19. Open questions for the owner

None. Every decision above follows the plan or is recorded with its reason.

## 20. Review history

| Round | Date | Blocking | Polish | What changed |
|---|---|---|---|---|
| 1 | 2026-12-04 | 17 | 3 | Commits sign `pred_hash`; envelopes carry `membership_hash`; full chain bootstrap from version 1 with list history; DM actor must be one of the pair; deterministic admin on leave. Removal ordered in the queue (`removed_at_q`) with server locks; equal-version lists refused instead of a `conflict` state; kept devices' keys checked; replacement uses a new device id; revocation guarantee qualified as needing an honest server. Prekey retirement with server watermarks instead of clock margins. A separate NSE opening procedure; snapshot generations and Darwin notifications; handoff records store the sealed bundle, so `id_reused` is an error. Resends limited to the original audience. Report checks include the body hash. Card enrichment separated from text edits. Strict JSON rules and the full kind, class and `notify` matrix. `push_ref` label written into the notifications spec. Attachment framing by length. Report context is not proof of completeness |
