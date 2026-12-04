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
| `docs/messages-operations.md` (msg-ops lane) | The server keeps retired account keys and device lists for 90 days after retirement so reports can be checked (section 12) |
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

After commit the server revokes the sessions, push tokens, prekeys and queue rows of removed
devices, and enqueues a `device_list` row to every device of every account that shares a
conversation with this one, and to the account's own remaining devices (`messages-api.md` §6).

### Pinning [recipient, sender]

Per contact account, a device stores: the pinned account key, its state (`tofu`, `verified`,
`changed`, `conflict`), the accepted list (`DL`, `sig`), its version, and the set of device ids
ever removed from that contact's lists.

- **First contact:** fetch the list; check the layout; verify `sig` with the list's own
  `account_key`; pin it as `tofu`. Scanning the Passport code pins as `verified` when the code's
  key fingerprint (§13) matches; a mismatch refuses the add and shows the identity-changed state.
- **A newer list** (from a `device_list` row, a 409 from the server, or a fetch) is accepted only
  if: same `account_id`; `account_key` equals the pin; `sig` verifies; `version` > accepted
  version; no device id in the removed set; `n` ≤ 5. Then the removed set gains every device id
  that left.
- **Rollback:** a list with a lower `version` is refused and changes nothing.
- **Equivocation:** a list with the accepted `version` but different bytes, verified by the
  pinned key, sets the contact to `conflict`: the account key signed two histories, so it is
  treated as stolen. Sends to that account stop and incoming envelopes are held, as for `changed`
  (§6), until the user accepts the newest list.
- **Different account key:** section 6.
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
that device at once (above). Recipients refuse envelopes from it once they have processed the
new list; envelopes it sent earlier sit earlier in every queue (§11) and are processed first.
Revocation answers "my phone is lost and I believe it is locked". If the phone may have been
unlocked or its keys copied, the account key itself is exposed, and the user must replace it.

## 6. Account key replacement

Replacing is an identity change; revoking a device is not.

| | Revoke a device | Replace the account key |
|---|---|---|
| When | A device is lost or retired; the account key is safe | No device has the account key, or it may be stolen |
| Signed by | The current account key | A new account key, made on the replacing device |
| New list | `version + 1`, without the device | `version + 1`, only the replacing device, `added_in` = version |
| Server | Revokes that device | Needs a re-auth under 5 minutes old (auth spec); revokes every other device; marks the old key retired; refuses every later list signed by a retired key |
| Friends see | "Ana removed a device." | "Ana's identity changed." in every shared conversation |
| Friends' devices | Accept automatically | State `changed`: no sends to that account and incoming envelopes held, until the user taps Accept or Verify |

Rules **[recipient, sender]**:

1. A list whose `account_key` differs from the pin, with a higher `version`, verified by its own
   key, moves the contact to `changed` and stores the candidate list. It never replaces the pin by
   itself.
2. In `changed` and `conflict`: senders exclude the account from message bundles (the server
   accepts named exclusions, `messages-api.md` §5) and show "Not delivered to Ana" for it.
   Incoming envelopes that verify against the candidate list are decrypted, stored as `held`, and
   acknowledged; they show only after Accept. Block deletes them.
3. Accept pins the candidate key, sets the state to `tofu` (or `verified` after a code
   comparison), and adds every device of the old list to the removed set.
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
4. **Stale limit:** the server refuses an envelope sealed to a prekey whose `not_after + 10 min`
   has passed or whose `not_before − 10 min` has not arrived. So nothing is ever sealed to a prekey
   more than 7 days (plus 10 minutes of skew) after its window opened. **[server]**
5. **Dormant devices:** a device with no prekey whose window contains server time is dormant. It is
   not required in message bundles, and senders skip it. Its queue keeps what it already has.
6. **Deletion.** A device deletes its private prekey P when both hold: (a) now >
   `P.not_after + 20 min`; (b) a queue fetch that started after `P.not_after + 20 min` reached the
   head and every row up to that head is committed or recorded (§11). After (a) the server accepts
   nothing new for P (rule 4, with 10 minutes of margin for transactions in flight), so (b) means
   nothing sealed to P is pending. Hard limit: P is deleted at `P.not_after + 30 days + 20 min`
   whatever (b) says, because queue rows expire after 30 days. **[app]**
7. The NSE never deletes or creates prekeys.

Forward secrecy, honestly: a stolen device key and prekeys open what was sealed to the prekeys the
device still held: at most about 6 weeks of traffic (a window of 7 days plus up to 30 days of
undelivered rows), usually the current week, and nothing after the device is revoked. There is no
per-message healing; the app says so.

## 8. Envelopes

### Classes and `notify`

| Class (`u8`) | Kinds (§9) | Allowed `notify` | Queued | Audience the server enforces |
|---|---|---|---|---|
| `message` (1) | `text`, `card`, `media` | `normal`, `ping` | yes | every required device (below) |
| `message` (1) | `reaction` | `quiet`, `none` | yes | every required device |
| `control` (2) | `unsend` | `retract`, `none` | yes | any subset of member devices |
| `control` (2) | `edit`, `receipt`, `group_meta`, `profile`, `resend_request`, `resend` | `none` | yes | any subset of member devices |
| `self` (3) | any kind except `resend_request` and `resend` | `none` | yes | the sender's own devices only |
| `ephemeral` (4) | `typing` | `none` | no, open streams only | any subset of member devices |

`notify` (`u8`): `none` 0, `normal` 1, `quiet` 2, `ping` 3, `retract` 4. The server refuses any
other class, kind and `notify` combination it can see (class and `notify`) with 400. The sender
sets `notify` per recipient: `ping` when the text mentions that account's handle or the reply
target is that account's message; `quiet` to the author of a reacted-to message and `none` to
everyone else; `retract` to every recipient of the original that got `normal` or `ping`.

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

`H` is 168 bytes, or 200 with a reply target.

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
   `unverified`. Contact in `changed` or `conflict` and the device is in the candidate list:
   `held`.
6. Verify `sig` over `S` with that device key. Failure: `forged`.
7. Time: `sender_ts` ≤ now + 10 min and ≥ now − 61 days. Failure: `stale`.
8. Replay: `(sender_account, sender_device, client_id)` not already recorded. Failure:
   `duplicate`.
9. Class and kind (§9) agree; `self` only when `sender_account` = own account; kind-specific
   checks (edit and unsend windows, the author of the target). Failure: `malformed`.
10. Membership (§10): the sender is a member at `membership_version`, and that version is this
    device's current version for the conversation. Failure: `not_member` or `membership_gap`.
11. Commit the message and the replay record in one database transaction.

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
| `ephemeral` envelope | bucket 256 or 512 only | server |

The plan's "64 KB envelope, 2 MB bundle" could not hold at 160 envelopes (160 × 64 KB is 10 MB).
These limits are sized so the largest legal bundle (160 × 16,400 bytes, base64 in JSON) stays
under 4 MiB, and padding to 7 sizes keeps the server from learning lengths finer than a bucket.

## 9. Bodies

A body is UTF-8 JSON, one object with a string member `t` (the kind). It is not canonicalized:
the signature covers its exact bytes through `body_hash`. Unknown members are ignored. An unknown
`t` in class `message` is stored and shown as "This message needs a newer version of Plain."; in
other classes it is dropped (and still recorded against replay). Strings MUST be NFC; senders
strip C0/C1 controls (except line feed) and bidi overrides; recipients do the same before display.

| `t` | Members (all lengths in Unicode scalars unless bytes) | Rules |
|---|---|---|
| `text` | `text` (1 to 4,000), `mentions` (optional list of account ids, at most 32) | |
| `card` | `url` (https, ≤ 2,048 bytes), `title` ≤ 300, `caption` ≤ 1,000, `author` ≤ 100, `handle` ≤ 100, `image` (attachment ref, optional), `video` (bool), `duration_ms`, `pages` (optional), `text` (optional, ≤ 4,000) | Platform comes from the recipient's own URL recognizer, never from the body |
| `media` | `items` (1 to 10 attachment refs), `text` (optional, ≤ 4,000) | |
| `reaction` | `target` (client id), `emoji` (one grapheme, ≤ 32 bytes), `remove` (bool) | Target must exist in the conversation |
| `edit` | `target`, then the new `text` or `card` members | Only the target's sender account; within 15 min of the target's `sender_ts`, at most 5 edits; a `card` edit may follow a `text`-only message at any time (the card follows the message, plan §6) |
| `unsend` | `target`, `previous` (`seq`, `text` ≤ 500 bytes, optional) | Only the target's sender account; within 24 h of the target's `sender_ts`. `previous` rebuilds a notification row (notifications spec §5) |
| `receipt` | `state` (`delivered` or `read`), `targets` (1 to 100 client ids) | To the targets' senders only. `read` only when the sender's read-receipt switch is on |
| `group_meta` | `commit` (hash of the commit it describes, hex), `name` ≤ 64, `photo` (attachment ref, optional) | From an admin at that commit's version |
| `profile` | `name` ≤ 64, `avatar` (attachment ref, optional) | Names and avatars are never sent to the server in the clear |
| `resend_request` | `targets` (1 to 20 client ids) | §11 |
| `resend` | `original` (`client_id`, `sender_ts`, `membership_version`, `reply` optional, `body` as a JSON string) | §11 |
| `typing` | `on` (bool) | Class `ephemeral` only; dropped if `sender_ts` is more than 30 s old; never recorded against replay |

**Attachment ref:** `id` (server attachment id), `key` (32 bytes, base64url), `sha256` (of the
whole encrypted object, base64url), `size` (encrypted bytes), `type` (`image/heic`,
`image/jpeg`, `image/png`, `video/mp4`), `w`, `h`, `duration_ms` (video), `thumb` (optional,
≤ 2,048 bytes JPEG, base64, for the bubble's first frame).

**Attachment encryption.** A fresh random 32-byte key per attachment, never reused. The file is
cut into 65,536-byte chunks (the last may be shorter, never empty unless the file is empty, then
one empty chunk). Chunk `i` (from 0) is sealed with ChaChaPoly under that key, nonce = 4 zero bytes
`|| u64(i)`, `aad` = `label("plain.attachment.v1") || u64(i) || u8(final)`, where `final` is 1
for the last chunk only. The object is the concatenation of `ct || tag` per chunk. A recipient
MUST check the whole object's SHA-256 against the ref before decrypting, and MUST refuse an
object whose last chunk lacks `final` = 1 (truncation) or has data after it. Chunking keeps a
100 MB video out of memory, in the Share extension above all.

## 10. Membership

### Commit layout

`C`, signed by the actor's device key:

```
label("plain.commit.v1")
id    conversation_id
u8    kind                   1 dm, 2 group
u64   pred_version           0 for create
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
| create | `pred_version` 0. DM: `kind` 1, `m` = 2, both admin, the conversation id is the DM id of the two (§4), `t` = 0. Group: `kind` 2, actor is admin, 1 ≤ `m` ≤ 32, `t` = 0 | the listed members |
| add | group; actor admin in `M`; targets not in `M`; new list = `M` + targets as members; ≤ 32 | |
| remove | group; actor admin; targets in `M`, actor not a target; new list = `M` − targets | |
| leave | group; `t` = 1, target = actor, actor in `M`; new list = `M` − actor; if anyone remains, at least one admin remains (the leaver promotes one in the same commit when needed) | |
| promote, demote | group; actor admin; targets in `M`; only their roles change; at least one admin remains | |

Also: `actor_device` is in the actor's accepted device list and `sig` verifies; `issued_at`
within 10 minutes of the checker's clock **[server only]**; `kind` matches the conversation's.
DMs have no commit after create.

### Ordering [server]

The server applies a commit only if `pred_version` equals the conversation's current version, in
the same transaction that takes the next `seq` (`messages-api.md` §5). Two admins racing: the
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

1. A device keeps, per conversation, its current version and member list, built from the commits
   it has processed, starting at the commit that added it (or created the conversation).
2. A `commit` row with `pred_version` = current is validated and applied. Higher: fetch the
   missing commits (`GET .../commits?after=`), validate the chain in order, then apply. Lower or
   equal with a different hash: `membership_fork`, refused and logged; the conversation shows
   "Can't verify this group." until the commits agree.
3. An envelope at version `v` is accepted only if `v` equals the device's current version and the
   sender is in the members at `v`. If `v` is higher, the device fetches commits first (rule 2).
   If `v` is lower, it is refused (`membership_gap`): the server never accepts a send at an old
   version, so a lower one means the server misbehaved or rows came out of order.
4. Removal stops routing at once on the server. Recipients refuse anything from the removed account
   at later versions. A removed member's devices keep their history and show "You were removed."
5. Rejoining is a new `add`. A new member, or a new device of a member, gets only envelopes sealed
   after the sender knew of it; it never sees earlier messages.
6. A new member trusts the member list in the commit that added it, signed by the admin who added
   it. It cannot check versions before its own.
7. The admin who adds or creates sends a `group_meta` (name, photo) in the same request, at the new
   version, to every member device (`messages-api.md` §5).

### Deleted accounts

The server cannot sign commits. When an account is deleted, its devices leave every list the server
serves (a `device_list` row with an empty device set is not signable, so the server sends an
`account_deleted` row instead) and senders stop sealing to it; it stays in member lists until an
admin removes it. Accepted limit: a group whose every admin deleted their account keeps working
for sending and leaving, but nobody can add or remove.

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
2. The original sending device answers only if: it sent that client id within the last 7 days;
   the requester's account was a member at the original `membership_version`; the requesting
   device is in the requester's accepted list; and it has answered that id for that device fewer
   than 3 times.
3. The answer is a `resend` envelope (class `control`, new client id) to the requesting device only,
   carrying the original's client id, time, version, reply target and body. The recipient accepts
   it only for a client id it holds a failure record for, from the same sender device, and stores
   the message under the **original** client id and time, then writes the original's replay
   record.

## 12. Reports

A report sends, for each reported message, the decrypted `H`, body and `sig` as received
(`messages-api.md` §10; policy in `docs/messages-moderation.md`). The moderator's tool checks each
`sig` against the sender device key from the server's device list history (kept 90 days after a
list is replaced, `messages-operations.md`), and that `recipient_account` is the reporter. A report
cannot add or change words without breaking a signature. It can omit messages; the 20 around each
reported message are sent so omissions show as gaps in `sender_ts` and client ids.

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
| `generated_at` | ms |
| `account_id`, `device_id` | This device's identity |
| `contacts[]` | `account_id`, `handle`, `name`, `avatar` (file name, optional), `key_state` (`tofu`, `verified`, `changed`, `conflict`), `account_key`, `list` (`DL` and `sig`, base64), `list_version`, `removed[]` (device ids), `blocked` |
| `conversations[]` | `id`, `kind`, `name`, `avatar`, `membership_version`, `members[]` (account id, role), `state` (`accepted`, `request`), `muted_until` |
| `self_list` | This account's accepted list |

- MAC = `HMAC-SHA256(snapshot key, label("plain.snapshot.v1") || json bytes)`.
- Written to a temporary file, `fsync`ed, then renamed over the old one. File protection
  `completeUntilFirstUserAuthentication`. At most 1 MiB; avatars are separate files in
  `avatars/` named by the SHA-256 of their bytes, each ≤ 64 KiB, and a reader checks the name
  against the bytes.
- Deleted, with the snapshot key, on Sign Out and Delete Account.

### Fail-closed rules [ext]

| Condition | NSE | Share extension |
|---|---|---|
| File missing, MAC wrong, `v` unknown, parse error, or `account_id`/`device_id` differ from the Keychain's | Passive "New message", no sound | Does not send; keeps the handoff record for the app ("Queued") |
| Sender account not in `contacts`, or `key_state` not `tofu`/`verified`, or `blocked` | Passive "New message" | — |
| Sender device not in the snapshot's list (the NSE never fetches) | Passive "New message" | — |
| Conversation missing, `state` `request`, or the sender not a member | Passive "New message" | — |
| Envelope version ≠ snapshot version and the sender is not in the snapshot's members | Passive "New message" | — |
| Recipient contact missing, `key_state` not `tofu`/`verified`, or `blocked` | — | Does not send; handoff record for the app |
| Fetched device list: not signed by the snapshot's `account_key`, version lower than the snapshot's, or contains a removed device | — | Does not send; handoff record for the app |
| Fetched list valid and newer | — | Uses it for this send only; writes nothing |
| Server answers `membership_stale` or `devices_changed` it cannot satisfy from the above | — | Does not send; handoff record for the app |

The Share extension sends only one-to-one (UX plan §4), so it needs no commit handling beyond
creating a DM with a contact already in the snapshot. It writes the handoff record (conversation,
content, a fresh client id) before any network call, and the app sends unfinished records with the
same client id. A 409 `id_reused` for a handoff record means the extension's send was accepted;
the app waits for its `self` copy, then deletes the record.

The NSE runs every opening step of §8 against the snapshot and its own Keychain, except that it
never fetches, never writes a replay record and never stores anything; the app processes the same
envelope from its queue later. The NSE may lower urgency and never raise it.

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
| `envelope_reply` | as above with a reply target | `H` of 200 bytes |
| `envelope_tampered` | the text vector with one `ct` byte flipped, with `recipient_device` changed in `info`, and with an all-zero `enc` | open fails, each time |
| `commit_create`, `commit_add` | group of 3, then add 1 | `C` bytes, `commit_hash`; `sig` verifies |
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
- Key states `changed` and `conflict` stop sends to that account and hold its envelopes until the
  user decides.
- Extensions never write trust state; any doubt becomes "New message" or a handoff to the app.

## 19. Open questions for the owner

None. Every decision above follows the plan or is recorded with its reason.

## 20. Review history

(Filled in after each Codex round.)
